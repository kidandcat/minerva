/*
 * Minerva Bluetooth Classic HFP Hands-Free USB-UART Bridge Firmware
 * Target: LilyGO T-Display ESP32 (ESP32-D0WDQ6, CH9102 USB-UART)
 *
 * All framing, CRC-16/CCITT-FALSE, status serialization, call/BT state
 * transitions, dial/DTMF validation, and PCM resampling live in pure Kernite
 * (`../../core/protocol.kn` -> `hfp_protocol_kn.c`).
 * This C99 layer only bridges ESP-IDF Bluedroid `esp_hf_client` + UART0.
 */

#include <inttypes.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "driver/uart.h"
#include "esp_bt.h"
#include "esp_bt_device.h"
#include "esp_bt_main.h"
#include "esp_err.h"
#include "esp_gap_bt_api.h"
#include "esp_hf_client_api.h"
#include "esp_log.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"

#include "tft_ui.h"

/* Route Kernite runtime traps through ESP-IDF abort(). */
#define KN_TRAP() do { abort(); } while (0)

/* Pure freestanding C99 emitted by `kernc build --emit-c ../../core/protocol.kn`. */
#include "hfp_protocol_kn.c"

/* Wire constants mirroring `../../core/protocol.kn` (inlined by kernc). */
#define HFP_MAX_PAYLOAD             512u
#define HFP_MAX_CLIP_LEN            64u
#define HFP_FLAG_NONE               0u
#define HFP_FLAG_AUDIO_8K           1u

#define PKT_CMD_STATUS              0x01u
#define PKT_CMD_DIAL                0x02u
#define PKT_CMD_ANSWER              0x03u
#define PKT_CMD_HANGUP              0x04u
#define PKT_CMD_DTMF                0x05u
#define PKT_CMD_PING                0x06u
#define PKT_CMD_CONNECT_AUDIO       0x07u
#define PKT_CMD_DISCONNECT_AUDIO    0x08u
#define PKT_CMD_BT_DISCOVERABLE     0x09u
#define PKT_CMD_REDIAL              0x0Au
#define PKT_CMD_VOLUME              0x0Bu

#define PKT_EVT_READY               0x10u
#define PKT_EVT_STATUS              0x11u
#define PKT_EVT_BT_CONNECTED        0x12u
#define PKT_EVT_BT_DISCONNECTED     0x13u
#define PKT_EVT_RING                0x14u
#define PKT_EVT_CLIP                0x15u
#define PKT_EVT_CALL_ACTIVE         0x16u
#define PKT_EVT_CALL_ENDED          0x17u
#define PKT_EVT_AUDIO_STATE         0x18u
#define PKT_EVT_ACK                 0x19u
#define PKT_EVT_PONG                0x1Au
#define PKT_EVT_LOG                 0x1Bu

#define PKT_AUDIO_PCM_RX            0x30u
#define PKT_AUDIO_PCM_TX            0x31u

#define HFP_ACK_OK                  0u
#define HFP_ACK_ERR_NOT_CONNECTED   1u
#define HFP_ACK_ERR_INVALID_ARG     2u
#define HFP_ACK_ERR_BT_FAIL         4u
#define HFP_ACK_ERR_UNKNOWN_CMD     5u

#define HFP_BT_SLC_CONNECTED        3u
#define HFP_ST_FLAG_DISCOVERABLE    1u
#define HFP_CALL_IDLE               0u
#define HFP_CALL_ACTIVE             4u

#define HFP_AUDIO_DISCONNECTED      0u
#define HFP_AUDIO_CVSD_8K           2u
#define HFP_AUDIO_MSBC_16K          3u

#define HFP_PARSE_FRAME             1u

static const char *TAG = "minerva_hfp";
static const char *BT_DEV_NAME = "Minerva Phone";

#define HFP_UART_PORT       UART_NUM_0
#define HFP_UART_BAUD       1500000
#define HFP_UART_RX_BUF     8192
#define HFP_UART_TX_BUF     8192

/* Lock-free/spinlock power-of-2 PCM byte ringbuffers (16 KB = ~512 ms @ 16 kHz). */
#define PCM_RB_SIZE               16384u
#define TX_PREFILL_SLOTS          13u     /* 13 * 7.5 ms = 97.5 ms jitter cushion before playback */
#define TX_MAX_WAIT_SLOTS         13u     /* Flush short trailing snippets after ~97.5 ms */
#define TX_UNDERRUN_FADE_SAMPLES  48u     /* 3 ms @ 16 kHz smooth fade-out on underrun */
#define TX_RESUME_FADE_SAMPLES    32u     /* 2 ms @ 16 kHz smooth fade-in on burst start/resume */
#define PCM_RB_MASK               (PCM_RB_SIZE - 1u)

typedef struct {
    uint8_t buf[PCM_RB_SIZE];
    uint32_t head;
    uint32_t tail;
    portMUX_TYPE mux;
} pcm_ring_t;

static pcm_ring_t s_rx_pcm_rb = { .head = 0, .tail = 0, .mux = portMUX_INITIALIZER_UNLOCKED };
static pcm_ring_t s_tx_pcm_rb = { .head = 0, .tail = 0, .mux = portMUX_INITIALIZER_UNLOCKED };

static SemaphoreHandle_t s_uart_tx_mu = NULL;
static SemaphoreHandle_t s_state_mu = NULL;
static TaskHandle_t s_audio_rx_task = NULL;
static QueueHandle_t s_uart_evt_q = NULL;

static HfpState s_state;
static DynBuf_uint8_t s_uart_tx_wire;
static uint8_t s_tx_seq = 0;

static esp_bd_addr_t s_peer_bda = {0};
static char s_call_number[32] = {0};
static int64_t s_call_start_us = 0;
static volatile uint8_t s_audio_state_fast = HFP_AUDIO_DISCONNECTED;
static volatile uint32_t s_rx_audio_frames = 0;
static volatile uint32_t s_tx_audio_frames = 0;
static volatile uint32_t s_tx_underruns = 0;
static volatile uint32_t s_tx_slot_credits = 0;
static volatile bool s_tx_primed = false;
static volatile bool s_tx_fade_in = false;
static volatile uint32_t s_tx_wait_slots = 0;
static volatile int16_t s_tx_last_sample = 0;
static volatile uint32_t s_last_rx_sz = 0;
static volatile uint32_t s_last_tx_sz = 0;
static volatile bool s_uart_framed_ready = false;

/* ---- PCM ringbuffer helpers (ISR/callback safe, zero heap) ---- */

static void pcm_rb_reset(pcm_ring_t *rb)
{
    portENTER_CRITICAL(&rb->mux);
    rb->head = 0;
    rb->tail = 0;
    portEXIT_CRITICAL(&rb->mux);
}

static uint32_t pcm_rb_available(pcm_ring_t *rb)
{
    portENTER_CRITICAL(&rb->mux);
    uint32_t avail = rb->head - rb->tail;
    portEXIT_CRITICAL(&rb->mux);
    return avail;
}

static void pcm_rb_write_drop_oldest(pcm_ring_t *rb, const uint8_t *src, uint32_t len)
{
    if (len == 0u) {
        return;
    }
    if (len > PCM_RB_SIZE) {
        src += (len - PCM_RB_SIZE);
        len = PCM_RB_SIZE;
    }
    portENTER_CRITICAL(&rb->mux);
    uint32_t used = rb->head - rb->tail;
    if (used + len > PCM_RB_SIZE) {
        rb->tail = (rb->head + len) - PCM_RB_SIZE;
    }
    uint32_t pos = rb->head & PCM_RB_MASK;
    uint32_t first = PCM_RB_SIZE - pos;
    if (first >= len) {
        memcpy(&rb->buf[pos], src, len);
    } else {
        memcpy(&rb->buf[pos], src, first);
        memcpy(&rb->buf[0], src + first, len - first);
    }
    rb->head += len;
    portEXIT_CRITICAL(&rb->mux);
}

static uint32_t pcm_rb_read_exact(pcm_ring_t *rb, uint8_t *dst, uint32_t len)
{
    portENTER_CRITICAL(&rb->mux);
    uint32_t used = rb->head - rb->tail;
    if (used < len) {
        portEXIT_CRITICAL(&rb->mux);
        return 0u;
    }
    uint32_t pos = rb->tail & PCM_RB_MASK;
    uint32_t first = PCM_RB_SIZE - pos;
    if (first >= len) {
        memcpy(dst, &rb->buf[pos], len);
    } else {
        memcpy(dst, &rb->buf[pos], first);
        memcpy(dst + first, &rb->buf[0], len - first);
    }
    rb->tail += len;
    portEXIT_CRITICAL(&rb->mux);
    return len;
}

/* ---- TFT UI state snapshot callback (runs on low-priority UI task) ---- */

static void ui_snapshot_cb(tft_ui_snapshot_t *out)
{
    if (out == NULL || s_state_mu == NULL) {
        return;
    }
    if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(30)) != pdTRUE) {
        return;
    }
    out->bt_state = s_state.bt_state;
    out->discoverable = ((s_state.flags & HFP_ST_FLAG_DISCOVERABLE) != 0u);
    out->call_state = s_state.call_state;
    out->audio_state = s_state.audio_state;
    out->signal_strength = s_state.signal_strength;
    out->battery_level = s_state.battery_level;
    if (s_call_start_us > 0 && s_state.call_state == HFP_CALL_ACTIVE) {
        int64_t delta_us = esp_timer_get_time() - s_call_start_us;
        out->call_elapsed_s = (delta_us > 0) ? (uint32_t)(delta_us / 1000000LL) : 0u;
    } else {
        out->call_elapsed_s = 0u;
    }
    if (s_state.clip.len > 0u) {
        size_t clen = (size_t)s_state.clip.len;
        if (clen >= sizeof(out->number)) {
            clen = sizeof(out->number) - 1u;
        }
        memcpy(out->number, s_state.clip.data, clen);
        out->number[clen] = '\0';
    } else {
        memcpy(out->number, s_call_number, sizeof(out->number));
        out->number[sizeof(out->number) - 1u] = '\0';
    }
    xSemaphoreGive(s_state_mu);
}

/* ---- UART framed transmission (always serialized by s_uart_tx_mu) ---- */

static void uart_send_payload(uint8_t pkt_type, uint8_t flags, const uint8_t *data, uint32_t len)
{
    if (!s_uart_framed_ready || s_uart_tx_mu == NULL) {
        return;
    }
    if (len > HFP_MAX_PAYLOAD) {
        len = HFP_MAX_PAYLOAD;
    }
    if (xSemaphoreTake(s_uart_tx_mu, pdMS_TO_TICKS(100)) != pdTRUE) {
        return;
    }
    uint8_t seq = s_tx_seq++;
    if (len == 0u || data == NULL) {
        hfp_encode_empty(&s_uart_tx_wire, pkt_type, flags, seq);
    } else {
        DynBuf_uint8_t view = { .data = (uint8_t *)data, .len = len, .cap = len };
        hfp_encode_frame(&s_uart_tx_wire, pkt_type, flags, seq, &view);
    }
    if (s_uart_tx_wire.len > 0u) {
        uart_write_bytes(HFP_UART_PORT, (const char *)s_uart_tx_wire.data, (size_t)s_uart_tx_wire.len);
    }
    xSemaphoreGive(s_uart_tx_mu);
}

static void uart_send_ack(uint8_t cmd_type, uint8_t ack_code)
{
    uint8_t payload[2] = { cmd_type, ack_code };
    uart_send_payload(PKT_EVT_ACK, HFP_FLAG_NONE, payload, 2u);
}

static void uart_send_status(void)
{
    if (!s_uart_framed_ready || s_state_mu == NULL || s_uart_tx_mu == NULL) {
        return;
    }
    uint8_t raw[24 + HFP_MAX_CLIP_LEN];
    uint32_t raw_len = 24u;

    if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(50)) != pdTRUE) {
        return;
    }
    uint32_t up_ms = (uint32_t)(esp_timer_get_time() / 1000LL);
    s_state.uptime_ms = up_ms;
    s_state.rx_audio_frames = s_rx_audio_frames;
    s_state.tx_audio_frames = s_tx_audio_frames;

    DynBuf_uint8_t tmp_wire = DynBuf_uint8_t_new(128u);
    hfp_encode_status_frame(&tmp_wire, 0u, &s_state);
    uint32_t clen = s_state.clip.len;
    if (clen > HFP_MAX_CLIP_LEN) {
        clen = HFP_MAX_CLIP_LEN;
    }
    if (tmp_wire.len >= 9u + 24u) {
        raw_len = 24u + clen;
        memcpy(raw, tmp_wire.data + 7u, raw_len);
    }
    free(tmp_wire.data);
    xSemaphoreGive(s_state_mu);

    uart_send_payload(PKT_EVT_STATUS, HFP_FLAG_NONE, raw, raw_len);
}

/* Route ESP_LOG* cleanly inside PKT_EVT_LOG binary frames so UART framing never breaks. */
static int hfp_log_vprintf(const char *fmt, va_list args)
{
    char line[256];
    int n = vsnprintf(line, sizeof(line), fmt, args);
    if (n <= 0) {
        return n;
    }
    uint32_t len = (uint32_t)n;
    if (len >= sizeof(line)) {
        len = sizeof(line) - 1u;
    }
    while (len > 0u && (line[len - 1u] == '\n' || line[len - 1u] == '\r')) {
        len--;
    }
    if (len == 0u || !s_uart_framed_ready || s_uart_tx_mu == NULL) {
        return n;
    }
    if (xSemaphoreTake(s_uart_tx_mu, pdMS_TO_TICKS(5)) != pdTRUE) {
        return n;
    }
    uint8_t seq = s_tx_seq++;
    DynBuf_uint8_t view = { .data = (uint8_t *)line, .len = len, .cap = len };
    hfp_encode_frame(&s_uart_tx_wire, PKT_EVT_LOG, HFP_FLAG_NONE, seq, &view);
    if (s_uart_tx_wire.len > 0u) {
        uart_write_bytes(HFP_UART_PORT, (const char *)s_uart_tx_wire.data, (size_t)s_uart_tx_wire.len);
    }
    xSemaphoreGive(s_uart_tx_mu);
    return n;
}

/* ---- HFP SCO Voice-over-HCI callbacks (non-blocking!) ---- */

static void tx_audio_state_reset(void)
{
    portENTER_CRITICAL(&s_tx_pcm_rb.mux);
    s_tx_pcm_rb.head = 0u;
    s_tx_pcm_rb.tail = 0u;
    s_tx_slot_credits = 0u;
    s_tx_primed = false;
    s_tx_fade_in = false;
    s_tx_wait_slots = 0u;
    s_tx_last_sample = 0;
    portEXIT_CRITICAL(&s_tx_pcm_rb.mux);
}

static void hf_incoming_audio_cb(const uint8_t *buf, uint32_t sz)
{
    if (buf == NULL || sz == 0u) {
        return;
    }
    s_last_rx_sz = sz;
    pcm_rb_write_drop_oldest(&s_rx_pcm_rb, buf, sz);
    s_rx_audio_frames++;
    if (s_audio_rx_task != NULL) {
        xTaskNotifyGive(s_audio_rx_task);
    }
    /* Grant exactly one outgoing SCO slot credit per incoming 7.5 ms BT slot (cap=2). */
    portENTER_CRITICAL(&s_tx_pcm_rb.mux);
    if (s_tx_slot_credits < 2u) {
        s_tx_slot_credits++;
    }
    portEXIT_CRITICAL(&s_tx_pcm_rb.mux);
    esp_hf_client_outgoing_data_ready();
}

static uint32_t hf_outgoing_audio_cb(uint8_t *p_buf, uint32_t sz)
{
    if (p_buf == NULL || sz == 0u) {
        return 0u;
    }
    s_last_tx_sz = sz;

    /* Bluedroid calls this callback inside while(true) until we return 0 or HCI overflows!
     * Consume at most 1 slot credit per incoming BT radio slot, then return 0 immediately. */
    bool have_credit = false;
    uint32_t avail = 0u;
    bool primed = false;
    bool do_fade_in = false;
    portENTER_CRITICAL(&s_tx_pcm_rb.mux);
    if (s_tx_slot_credits > 0u) {
        s_tx_slot_credits--;
        have_credit = true;
        avail = s_tx_pcm_rb.head - s_tx_pcm_rb.tail;
        if (!s_tx_primed) {
            uint32_t prefill_bytes = sz * TX_PREFILL_SLOTS;
            if (avail >= prefill_bytes) {
                s_tx_primed = true;
                s_tx_fade_in = true;
                s_tx_wait_slots = 0u;
            } else if (avail >= sz) {
                s_tx_wait_slots++;
                if (s_tx_wait_slots >= TX_MAX_WAIT_SLOTS) {
                    s_tx_primed = true;
                    s_tx_fade_in = true;
                    s_tx_wait_slots = 0u;
                }
            } else {
                s_tx_wait_slots = 0u;
            }
        }
        primed = s_tx_primed;
        if (primed && s_tx_fade_in) {
            do_fade_in = true;
            s_tx_fade_in = false;
        }
    }
    portEXIT_CRITICAL(&s_tx_pcm_rb.mux);

    if (!have_credit) {
        return 0u;
    }

    if (primed) {
        if (pcm_rb_read_exact(&s_tx_pcm_rb, p_buf, sz) == sz) {
            if (do_fade_in && sz >= 2u) {
                uint32_t total_samples = sz / 2u;
                uint32_t fade_n = (total_samples < TX_RESUME_FADE_SAMPLES)
                    ? total_samples
                    : TX_RESUME_FADE_SAMPLES;
                for (uint32_t i = 0u; i < fade_n; i++) {
                    int16_t s = 0;
                    memcpy(&s, p_buf + (i * 2u), sizeof(s));
                    s = (int16_t)(((int32_t)s * (int32_t)(i + 1u)) / (int32_t)fade_n);
                    memcpy(p_buf + (i * 2u), &s, sizeof(s));
                }
            }
            if (sz >= 2u) {
                int16_t tail = 0;
                memcpy(&tail, p_buf + (sz - 2u), sizeof(tail));
                s_tx_last_sample = tail;
            }
            s_tx_audio_frames++;
            return sz;
        }
        /* Ringbuffer drained mid-utterance: drop back to unprimed, log underrun,
         * and smoothly fade out from the last played sample to 0 (no abrupt cut/click). */
        portENTER_CRITICAL(&s_tx_pcm_rb.mux);
        s_tx_primed = false;
        s_tx_fade_in = false;
        s_tx_wait_slots = 0u;
        portEXIT_CRITICAL(&s_tx_pcm_rb.mux);
        s_tx_underruns++;

        memset(p_buf, 0, sz);
        int16_t last = s_tx_last_sample;
        s_tx_last_sample = 0;
        if (last != 0 && sz >= 2u) {
            uint32_t total_samples = sz / 2u;
            uint32_t fade_n = (total_samples < TX_UNDERRUN_FADE_SAMPLES)
                ? total_samples
                : TX_UNDERRUN_FADE_SAMPLES;
            for (uint32_t i = 0u; i < fade_n; i++) {
                int32_t remain = (int32_t)(fade_n - 1u - i);
                int16_t s = (int16_t)(((int32_t)last * remain) / (int32_t)fade_n);
                memcpy(p_buf + (i * 2u), &s, sizeof(s));
            }
        }
        return sz;
    }

    /* Send one clock-aligned slot of clean digital silence while idle/priming. */
    s_tx_last_sample = 0;
    memset(p_buf, 0, sz);
    return sz;
}

/* ---- Dedicated task streaming incoming SCO PCM -> UART0 ---- */

static void audio_rx_task(void *arg)
{
    (void)arg;
    uint8_t chunk[240];
    for (;;) {
        ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(50));
        uint8_t astate = s_audio_state_fast;
        if (astate != HFP_AUDIO_MSBC_16K && astate != HFP_AUDIO_CVSD_8K) {
            continue;
        }
        uint32_t frame_sz = (astate == HFP_AUDIO_MSBC_16K) ? 240u : 120u;
        uint8_t flags = (astate == HFP_AUDIO_MSBC_16K) ? HFP_FLAG_NONE : HFP_FLAG_AUDIO_8K;

        while (pcm_rb_available(&s_rx_pcm_rb) >= frame_sz) {
            if (pcm_rb_read_exact(&s_rx_pcm_rb, chunk, frame_sz) == frame_sz) {
                uart_send_payload(PKT_AUDIO_PCM_RX, flags, chunk, frame_sz);
            }
        }
    }
}

/* ---- Bluetooth GAP & HFP Client callbacks ---- */

static void bt_gap_cb(esp_bt_gap_cb_event_t event, esp_bt_gap_cb_param_t *param)
{
    switch (event) {
    case ESP_BT_GAP_AUTH_CMPL_EVT:
        if (param->auth_cmpl.stat == ESP_BT_STATUS_SUCCESS) {
            ESP_LOGI(TAG, "BT paired/auth OK: %s", param->auth_cmpl.device_name);
        } else {
            ESP_LOGW(TAG, "BT auth failed: status=%d", param->auth_cmpl.stat);
        }
        break;

    case ESP_BT_GAP_PIN_REQ_EVT: {
        esp_bt_pin_code_t pin = {0};
        if (param->pin_req.min_16_digit) {
            esp_bt_gap_pin_reply(param->pin_req.bda, true, 16, pin);
        } else {
            pin[0] = '0'; pin[1] = '0'; pin[2] = '0'; pin[3] = '0';
            esp_bt_gap_pin_reply(param->pin_req.bda, true, 4, pin);
        }
        break;
    }

    case ESP_BT_GAP_CFM_REQ_EVT:
        ESP_LOGI(TAG, "SSP confirm auto-accept passkey=%06" PRIu32, param->cfm_req.num_val);
        esp_bt_gap_ssp_confirm_reply(param->cfm_req.bda, true);
        break;

    case ESP_BT_GAP_KEY_NOTIF_EVT:
        ESP_LOGI(TAG, "SSP passkey=%06" PRIu32, param->key_notif.passkey);
        break;

    case ESP_BT_GAP_KEY_REQ_EVT:
        ESP_LOGI(TAG, "SSP key request");
        break;

    default:
        break;
    }
}

static void bt_hf_client_cb(esp_hf_client_cb_event_t event, esp_hf_client_cb_param_t *param)
{
    switch (event) {
    case ESP_HF_CLIENT_CONNECTION_STATE_EVT: {
        uint8_t raw_st = (uint8_t)param->conn_stat.state;
        uint8_t bda[6];
        memcpy(bda, param->conn_stat.remote_bda, 6);
        uint8_t edge_evt = 0u;

        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(50)) == pdTRUE) {
            edge_evt = hfp_state_apply_conn(&s_state, raw_st);
            if (raw_st == ESP_HF_CLIENT_CONNECTION_STATE_SLC_CONNECTED ||
                raw_st == ESP_HF_CLIENT_CONNECTION_STATE_CONNECTED) {
                memcpy(s_peer_bda, bda, 6);
                hfp_state_set_bda(&s_state, bda[0], bda[1], bda[2], bda[3], bda[4], bda[5]);
            } else if (raw_st == ESP_HF_CLIENT_CONNECTION_STATE_DISCONNECTED) {
                memset(s_peer_bda, 0, 6);
                hfp_state_set_bda(&s_state, 0, 0, 0, 0, 0, 0);
                s_call_number[0] = '\0';
                s_call_start_us = 0;
                s_audio_state_fast = HFP_AUDIO_DISCONNECTED;
                pcm_rb_reset(&s_rx_pcm_rb);
                tx_audio_state_reset();
            }
            xSemaphoreGive(s_state_mu);
        }
        tft_ui_notify();

        if (edge_evt == PKT_EVT_BT_CONNECTED) {
            ESP_LOGI(TAG, "HFP SLC connected %02x:%02x:%02x:%02x:%02x:%02x",
                     bda[0], bda[1], bda[2], bda[3], bda[4], bda[5]);
            uart_send_payload(PKT_EVT_BT_CONNECTED, HFP_FLAG_NONE, bda, 6u);
            uart_send_status();
        } else if (edge_evt == PKT_EVT_BT_DISCONNECTED) {
            ESP_LOGI(TAG, "HFP disconnected");
            esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE);
            if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
                hfp_state_set_discoverable(&s_state, true);
                xSemaphoreGive(s_state_mu);
            }
            tft_ui_notify();
            uart_send_payload(PKT_EVT_BT_DISCONNECTED, HFP_FLAG_NONE, bda, 6u);
            uart_send_status();
        }
        break;
    }

    case ESP_HF_CLIENT_AUDIO_STATE_EVT: {
        uint8_t raw_audio = (uint8_t)param->audio_stat.state;
        uint16_t rate = 0u;
        uint8_t astate = HFP_AUDIO_DISCONNECTED;

        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(50)) == pdTRUE) {
            rate = hfp_state_apply_audio(&s_state, raw_audio);
            astate = s_state.audio_state;
            xSemaphoreGive(s_state_mu);
        }

        if (astate == HFP_AUDIO_MSBC_16K || astate == HFP_AUDIO_CVSD_8K) {
            pcm_rb_reset(&s_rx_pcm_rb);
            tx_audio_state_reset();
            s_tx_underruns = 0u;
            esp_hf_client_register_data_callback(hf_incoming_audio_cb, hf_outgoing_audio_cb);
            s_audio_state_fast = astate;
            ESP_LOGI(TAG, "SCO audio open: %u Hz (%s)", (unsigned)rate,
                     (astate == HFP_AUDIO_MSBC_16K) ? "mSBC" : "CVSD");
        } else {
            s_audio_state_fast = astate;
            if (astate == HFP_AUDIO_DISCONNECTED) {
                ESP_LOGI(TAG, "SCO audio closed (rx_sz=%" PRIu32 " tx_sz=%" PRIu32
                         " tx_frames=%" PRIu32 " tx_underruns=%" PRIu32 ")",
                         s_last_rx_sz, s_last_tx_sz, s_tx_audio_frames, s_tx_underruns);
                pcm_rb_reset(&s_rx_pcm_rb);
                tx_audio_state_reset();
            }
        }

        uint8_t apay[3] = { astate, (uint8_t)(rate & 0xFFu), (uint8_t)((rate >> 8) & 0xFFu) };
        uart_send_payload(PKT_EVT_AUDIO_STATE, HFP_FLAG_NONE, apay, 3u);
        tft_ui_notify();
        break;
    }

    case ESP_HF_CLIENT_CIND_CALL_EVT: {
        uint8_t edge_evt = 0u;
        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(50)) == pdTRUE) {
            edge_evt = hfp_state_apply_cind_call(&s_state, (uint8_t)param->call.status);
            if (edge_evt == PKT_EVT_CALL_ACTIVE) {
                s_call_start_us = esp_timer_get_time();
            } else if (edge_evt == PKT_EVT_CALL_ENDED) {
                s_call_start_us = 0;
                s_call_number[0] = '\0';
            }
            xSemaphoreGive(s_state_mu);
        }
        tft_ui_notify();
        if (edge_evt == PKT_EVT_CALL_ACTIVE) {
            ESP_LOGI(TAG, "Call active");
            uart_send_payload(PKT_EVT_CALL_ACTIVE, HFP_FLAG_NONE, NULL, 0u);
        } else if (edge_evt == PKT_EVT_CALL_ENDED) {
            ESP_LOGI(TAG, "Call ended");
            uart_send_payload(PKT_EVT_CALL_ENDED, HFP_FLAG_NONE, NULL, 0u);
        }
        break;
    }

    case ESP_HF_CLIENT_CIND_CALL_SETUP_EVT: {
        uint8_t edge_evt = 0u;
        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(50)) == pdTRUE) {
            edge_evt = hfp_state_apply_cind_setup(&s_state, (uint8_t)param->call_setup.status);
            if (s_state.call_state == HFP_CALL_IDLE) {
                s_call_start_us = 0;
                s_call_number[0] = '\0';
            }
            xSemaphoreGive(s_state_mu);
        }
        tft_ui_notify();
        if (edge_evt != 0u) {
            uart_send_payload(edge_evt, HFP_FLAG_NONE, NULL, 0u);
        }
        break;
    }

    case ESP_HF_CLIENT_RING_IND_EVT:
        uart_send_payload(PKT_EVT_RING, HFP_FLAG_NONE, NULL, 0u);
        break;

    case ESP_HF_CLIENT_CLIP_EVT: {
        const char *num = param->clip.number;
        if (num != NULL && num[0] != '\0') {
            uint32_t nlen = (uint32_t)strlen(num);
            if (nlen > HFP_MAX_CLIP_LEN) {
                nlen = HFP_MAX_CLIP_LEN;
            }
            if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(50)) == pdTRUE) {
                hfp_state_clear_clip(&s_state);
                for (uint32_t i = 0; i < nlen; i++) {
                    hfp_state_set_clip_byte(&s_state, (uint8_t)num[i]);
                }
                xSemaphoreGive(s_state_mu);
            }
            uart_send_payload(PKT_EVT_CLIP, HFP_FLAG_NONE, (const uint8_t *)num, nlen);
            tft_ui_notify();
        }
        break;
    }

    case ESP_HF_CLIENT_CIND_SIGNAL_STRENGTH_EVT:
        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
            s_state.signal_strength = (uint8_t)param->signal_strength.value;
            xSemaphoreGive(s_state_mu);
        }
        tft_ui_notify();
        break;

    case ESP_HF_CLIENT_CIND_BATTERY_LEVEL_EVT:
        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
            s_state.battery_level = (uint8_t)param->battery_level.value;
            xSemaphoreGive(s_state_mu);
        }
        tft_ui_notify();
        break;

    case ESP_HF_CLIENT_BSIR_EVT:
        if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
            hfp_state_set_inband_ring(&s_state,
                param->bsir.state == ESP_HF_CLIENT_IN_BAND_RINGTONE_PROVIDED);
            xSemaphoreGive(s_state_mu);
        }
        break;

    default:
        break;
    }
}

/* ---- UART RX command & audio TX dispatcher task ---- */

static bool is_slc_connected(void)
{
    bool ok = false;
    if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
        ok = (s_state.bt_state == HFP_BT_SLC_CONNECTED);
        xSemaphoreGive(s_state_mu);
    }
    return ok;
}

static void handle_host_frame(const HfpParser *p, DynBuf_uint8_t *scratch_clean,
                              DynBuf_uint8_t *scratch_pcm, int32_t *up_prev_sample)
{
    uint8_t ptype = hfp_parser_type(p);
    uint8_t flags = hfp_parser_flags(p);
    const DynBuf_uint8_t *pay = &p->payload;

    switch (ptype) {
    case PKT_CMD_STATUS:
        uart_send_status();
        break;

    case PKT_CMD_PING:
        uart_send_payload(PKT_EVT_PONG, HFP_FLAG_NONE, pay->data, pay->len);
        break;

    case PKT_CMD_DIAL: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        if (!hfp_sanitize_dial_number(pay, scratch_clean)) {
            uart_send_ack(ptype, HFP_ACK_ERR_INVALID_ARG);
            break;
        }
        char num[HFP_MAX_CLIP_LEN + 1u];
        memcpy(num, scratch_clean->data, scratch_clean->len);
        num[scratch_clean->len] = '\0';
        esp_err_t err = esp_hf_client_dial(num);
        if (err == ESP_OK && xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
            size_t nlen = strlen(num);
            if (nlen >= sizeof(s_call_number)) {
                nlen = sizeof(s_call_number) - 1u;
            }
            memcpy(s_call_number, num, nlen);
            s_call_number[nlen] = '\0';
            xSemaphoreGive(s_state_mu);
            tft_ui_notify();
        }
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_REDIAL: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        esp_err_t err = esp_hf_client_dial(NULL);
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_ANSWER: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        esp_err_t err = esp_hf_client_answer_call();
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_HANGUP: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        esp_err_t err = esp_hf_client_reject_call();
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_DTMF: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        if (pay->len != 1u || !hfp_validate_dtmf(pay->data[0])) {
            uart_send_ack(ptype, HFP_ACK_ERR_INVALID_ARG);
            break;
        }
        esp_err_t err = esp_hf_client_send_dtmf((char)pay->data[0]);
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_CONNECT_AUDIO: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        esp_err_t err = esp_hf_client_connect_audio(s_peer_bda);
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_DISCONNECT_AUDIO: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        esp_err_t err = esp_hf_client_disconnect_audio(s_peer_bda);
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_BT_DISCOVERABLE: {
        if (pay->len < 1u) {
            uart_send_ack(ptype, HFP_ACK_ERR_INVALID_ARG);
            break;
        }
        bool on = (pay->data[0] != 0u);
        esp_err_t err = esp_bt_gap_set_scan_mode(
            ESP_BT_CONNECTABLE,
            on ? ESP_BT_GENERAL_DISCOVERABLE : ESP_BT_NON_DISCOVERABLE);
        if (err == ESP_OK && xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
            hfp_state_set_discoverable(&s_state, on);
            xSemaphoreGive(s_state_mu);
            tft_ui_notify();
        }
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_CMD_VOLUME: {
        if (!is_slc_connected()) {
            uart_send_ack(ptype, HFP_ACK_ERR_NOT_CONNECTED);
            break;
        }
        if (pay->len < 2u || pay->data[0] > 1u || pay->data[1] > 15u) {
            uart_send_ack(ptype, HFP_ACK_ERR_INVALID_ARG);
            break;
        }
        esp_hf_volume_control_target_t tgt = (pay->data[0] == 0u)
            ? ESP_HF_VOLUME_CONTROL_TARGET_SPK
            : ESP_HF_VOLUME_CONTROL_TARGET_MIC;
        esp_err_t err = esp_hf_client_volume_update(tgt, (int)pay->data[1]);
        uart_send_ack(ptype, (err == ESP_OK) ? HFP_ACK_OK : HFP_ACK_ERR_BT_FAIL);
        break;
    }

    case PKT_AUDIO_PCM_TX: {
        uint8_t astate = s_audio_state_fast;
        if ((astate != HFP_AUDIO_MSBC_16K && astate != HFP_AUDIO_CVSD_8K) || pay->len == 0u) {
            break;
        }
        bool host_is_8k = ((flags & HFP_FLAG_AUDIO_8K) != 0u);
        if (astate == HFP_AUDIO_MSBC_16K && !host_is_8k) {
            pcm_rb_write_drop_oldest(&s_tx_pcm_rb, pay->data, pay->len);
        } else if (astate == HFP_AUDIO_CVSD_8K && host_is_8k) {
            pcm_rb_write_drop_oldest(&s_tx_pcm_rb, pay->data, pay->len);
        } else if (astate == HFP_AUDIO_CVSD_8K && !host_is_8k) {
            hfp_pcm_downsample_16k_to_8k(pay, scratch_pcm);
            pcm_rb_write_drop_oldest(&s_tx_pcm_rb, scratch_pcm->data, scratch_pcm->len);
        } else {
            *up_prev_sample = hfp_pcm_upsample_8k_to_16k(pay, *up_prev_sample, scratch_pcm);
            pcm_rb_write_drop_oldest(&s_tx_pcm_rb, scratch_pcm->data, scratch_pcm->len);
        }
        /* Outgoing SCO is clocked strictly by hf_incoming_audio_cb() slot credits. */
        break;
    }

    default:
        uart_send_ack(ptype, HFP_ACK_ERR_UNKNOWN_CMD);
        break;
    }
}

static void uart_rx_task(void *arg)
{
    (void)arg;
    HfpParser parser = hfp_parser_new();
    DynBuf_uint8_t scratch_clean = DynBuf_uint8_t_new(HFP_MAX_CLIP_LEN);
    DynBuf_uint8_t scratch_pcm = DynBuf_uint8_t_new(HFP_MAX_PAYLOAD * 2u);
    int32_t up_prev_sample = 0;
    uint8_t rx_buf[512];
    uart_event_t evt;

    for (;;) {
        if (xQueueReceive(s_uart_evt_q, &evt, pdMS_TO_TICKS(100)) == pdTRUE) {
            if (evt.type == UART_DATA) {
                size_t rem = evt.size;
                while (rem > 0u) {
                    size_t chunk = (rem > sizeof(rx_buf)) ? sizeof(rx_buf) : rem;
                    int n = uart_read_bytes(HFP_UART_PORT, rx_buf, chunk, 0);
                    if (n <= 0) {
                        break;
                    }
                    rem -= (size_t)n;
                    for (int i = 0; i < n; i++) {
                        uint32_t res = hfp_parser_feed(&parser, rx_buf[i]);
                        if (res == HFP_PARSE_FRAME) {
                            handle_host_frame(&parser, &scratch_clean, &scratch_pcm, &up_prev_sample);
                        }
                    }
                }
            } else if (evt.type == UART_FIFO_OVF || evt.type == UART_BUFFER_FULL) {
                uart_flush_input(HFP_UART_PORT);
                xQueueReset(s_uart_evt_q);
                hfp_parser_reset(&parser);
            }
        }
    }
}

/* ---- Entry point ---- */

void app_main(void)
{
    /* 1) Initialize NVS (stores BT pairing link keys across reboots). */
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ret = nvs_flash_init();
    }
    ESP_ERROR_CHECK(ret);

    /* 2) Initialize Kernite shared state & UART0 binary transport @ 921600 bps. */
    s_uart_tx_mu = xSemaphoreCreateMutex();
    s_state_mu = xSemaphoreCreateMutex();
    configASSERT(s_uart_tx_mu != NULL && s_state_mu != NULL);

    s_state = hfp_state_new();
    s_uart_tx_wire = DynBuf_uint8_t_new(HFP_MAX_PAYLOAD + 16u);

    const uart_config_t uart_cfg = {
        .baud_rate = HFP_UART_BAUD,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .rx_flow_ctrl_thresh = 0,
        .source_clk = UART_SCLK_DEFAULT,
        .flags = { .allow_pd = 0, .backup_before_sleep = 0 },
    };
    ESP_ERROR_CHECK(uart_driver_install(HFP_UART_PORT, HFP_UART_RX_BUF, HFP_UART_TX_BUF, 32, &s_uart_evt_q, 0));
    ESP_ERROR_CHECK(uart_param_config(HFP_UART_PORT, &uart_cfg));
    ESP_ERROR_CHECK(uart_set_rx_timeout(HFP_UART_PORT, 2));
    s_uart_framed_ready = true;
    esp_log_set_vprintf(hfp_log_vprintf);

    /* 3) Release unused BLE memory and bring up Classic BT + Bluedroid. */
    ESP_ERROR_CHECK(esp_bt_controller_mem_release(ESP_BT_MODE_BLE));

    esp_bt_controller_config_t bt_cfg = BT_CONTROLLER_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_bt_controller_init(&bt_cfg));
    ESP_ERROR_CHECK(esp_bt_controller_enable(ESP_BT_MODE_CLASSIC_BT));

    esp_bluedroid_config_t bluedroid_cfg = BT_BLUEDROID_INIT_CONFIG_DEFAULT();
    bluedroid_cfg.ssp_en = true;
    ESP_ERROR_CHECK(esp_bluedroid_init_with_cfg(&bluedroid_cfg));
    ESP_ERROR_CHECK(esp_bluedroid_enable());

    /* 4) Configure GAP ("Minerva Phone", Hands-Free CoD, Just-Works SSP, discoverable). */
    ESP_ERROR_CHECK(esp_bt_gap_register_callback(bt_gap_cb));
    ESP_ERROR_CHECK(esp_bt_gap_set_device_name(BT_DEV_NAME));

    esp_bt_cod_t cod = {0};
    cod.major = ESP_BT_COD_MAJOR_DEV_AV;
    cod.minor = 0x02; /* Hands-Free Device */
    cod.service = ESP_BT_COD_SRVC_AUDIO | ESP_BT_COD_SRVC_TELEPHONY;
    ESP_ERROR_CHECK(esp_bt_gap_set_cod(cod, ESP_BT_INIT_COD));

    esp_bt_io_cap_t iocap = ESP_BT_IO_CAP_NONE; /* Just Works: zero PIN prompt on phone */
    ESP_ERROR_CHECK(esp_bt_gap_set_security_param(ESP_BT_SP_IOCAP_MODE, &iocap, sizeof(uint8_t)));

    esp_bt_pin_code_t pin_code = { '0', '0', '0', '0' };
    ESP_ERROR_CHECK(esp_bt_gap_set_pin(ESP_BT_PIN_TYPE_FIXED, 4, pin_code));

    /* 5) Register and initialize HFP Hands-Free Client profile + Voice-over-HCI callbacks. */
    ESP_ERROR_CHECK(esp_hf_client_register_callback(bt_hf_client_cb));
    ESP_ERROR_CHECK(esp_hf_client_init());
    ESP_ERROR_CHECK(esp_hf_client_register_data_callback(hf_incoming_audio_cb, hf_outgoing_audio_cb));

    ESP_ERROR_CHECK(esp_bt_gap_set_scan_mode(ESP_BT_CONNECTABLE, ESP_BT_GENERAL_DISCOVERABLE));
    if (xSemaphoreTake(s_state_mu, pdMS_TO_TICKS(20)) == pdTRUE) {
        hfp_state_set_discoverable(&s_state, true);
        xSemaphoreGive(s_state_mu);
    }

    /* 5b) Bring up LilyGO T-Display ST7789V 135x240 TFT status screen (low-priority task). */
    tft_ui_start(ui_snapshot_cb);

    /* 6) Start UART RX command/audio task and SCO->UART RX audio task. */
    xTaskCreatePinnedToCore(audio_rx_task, "hfp_audio_rx", 4096, NULL, 10, &s_audio_rx_task, 1);
    xTaskCreatePinnedToCore(uart_rx_task, "hfp_uart_rx", 6144, NULL, 9, NULL, 1);

    /* 7) Announce READY + initial STATUS over framed UART0. */
    const uint8_t *mac = esp_bt_dev_get_address();
    char ready_msg[96];
    int rlen = snprintf(ready_msg, sizeof(ready_msg),
                        "Minerva Phone v1.0 MAC=%02x:%02x:%02x:%02x:%02x:%02x",
                        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
    if (rlen > 0) {
        uart_send_payload(PKT_EVT_READY, HFP_FLAG_NONE, (const uint8_t *)ready_msg, (uint32_t)rlen);
    }
    ESP_LOGI(TAG, "Ready & discoverable as '%s' (%02x:%02x:%02x:%02x:%02x:%02x)",
             BT_DEV_NAME, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
    uart_send_status();

    /* 8) Auto-reconnect to the most recently bonded phone (if any) on boot. */
    int bond_num = esp_bt_gap_get_bond_device_num();
    if (bond_num > 0) {
        esp_bd_addr_t bonded[4];
        int req = (bond_num > 4) ? 4 : bond_num;
        if (esp_bt_gap_get_bond_device_list(&req, bonded) == ESP_OK && req > 0) {
            ESP_LOGI(TAG, "Auto-reconnecting HFP to bonded peer %02x:%02x:%02x:%02x:%02x:%02x",
                     bonded[0][0], bonded[0][1], bonded[0][2],
                     bonded[0][3], bonded[0][4], bonded[0][5]);
            vTaskDelay(pdMS_TO_TICKS(500));
            esp_hf_client_connect(bonded[0]);
        }
    }
}
