/*
 * LilyGO T-Display ST7789V (135x240) TFT Status UI for Minerva Phone HFP Bridge
 *
 * Uses landscape 240x135 (MADCTL = 0x60, col offset 40, row offset 53, INVON),
 * 15-line DMA strip rendering (7,200 B DMA buffer, zero flicker, tiny RAM footprint),
 * and an embedded crisp 5x7 ASCII + Spanish Latin-1/ellipsis bitmap font.
 */

#include "tft_ui.h"

#include <stdio.h>
#include <string.h>

#include "driver/gpio.h"
#include "driver/spi_master.h"
#include "esp_err.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

static const char *TFT_TAG = "minerva_tft";

/* LilyGO T-Display standard ST7789V pinout */
#define TFT_PIN_MOSI    19
#define TFT_PIN_SCLK    18
#define TFT_PIN_CS       5
#define TFT_PIN_DC      16
#define TFT_PIN_RST     23
#define TFT_PIN_BL       4

#define TFT_SPI_HOST    SPI2_HOST
#define TFT_SPI_CLK_HZ  (26 * 1000 * 1000)

/* Landscape 240x135 (MADCTL 0x60: MX | MV) on 135x240 ST7789V panel */
#define TFT_WIDTH       240
#define TFT_HEIGHT      135
#define TFT_COL_OFFSET   40
#define TFT_ROW_OFFSET   53
#define TFT_BAND_ROWS    15   /* 135 / 15 = 9 strips, 240*15*2 = 7,200 B DMA buffer */

/* Protocol state constants (mirroring core/protocol.kn) */
#define UI_BT_DISCONNECTED   0u
#define UI_BT_CONNECTING     1u
#define UI_BT_CONNECTED      2u
#define UI_BT_SLC_CONNECTED  3u

#define UI_CALL_IDLE         0u
#define UI_CALL_INCOMING     1u
#define UI_CALL_DIALING      2u
#define UI_CALL_ALERTING     3u
#define UI_CALL_ACTIVE       4u
#define UI_CALL_HELD         5u

#define UI_AUDIO_OFF         0u
#define UI_AUDIO_CONNECTING  1u
#define UI_AUDIO_CVSD_8K     2u
#define UI_AUDIO_MSBC_16K    3u

/* Byte-swapped RGB565 helper (ST7789V expects big-endian RGB565 over SPI) */
#define RGB565_BE(r, g, b) \
    ((uint16_t)( \
        ((((uint16_t)(r) & 0xF8u) << 8) | (((uint16_t)(g) & 0xFCu) << 3) | (((uint16_t)(b) & 0xF8u) >> 3)) >> 8 | \
        (((((uint16_t)(r) & 0xF8u) << 8) | (((uint16_t)(g) & 0xFCu) << 3) | (((uint16_t)(b) & 0xF8u) >> 3)) << 8) \
    ))

/* Minerva Dark Theme Palette */
#define COL_BG           RGB565_BE(13, 10, 20)     /* #0D0A14 deep obsidian */
#define COL_CARD         RGB565_BE(24, 19, 38)     /* #181326 elevated card */
#define COL_BORDER       RGB565_BE(48, 38, 74)     /* #30264A subtle violet border */
#define COL_DIVIDER      RGB565_BE(38, 30, 60)     /* #261E3C hairline */
#define COL_VIOLET       RGB565_BE(167, 139, 250)  /* #A78BFA Minerva violet */
#define COL_VIOLET_DIM   RGB565_BE(76, 56, 130)    /* #4C3882 violet halo */
#define COL_CYAN         RGB565_BE(56, 189, 248)   /* #38BDF8 mSBC / live cyan */
#define COL_CYAN_BG      RGB565_BE(16, 46, 66)     /* #102E42 cyan pill fill */
#define COL_GREEN        RGB565_BE(52, 211, 153)   /* #34D399 connected / active */
#define COL_GREEN_BG     RGB565_BE(16, 54, 42)     /* #10362A green pill fill */
#define COL_AMBER        RGB565_BE(251, 191, 36)   /* #FBBF24 searching / dialing / CVSD */
#define COL_AMBER_BG     RGB565_BE(62, 46, 16)     /* #3E2E10 amber pill fill */
#define COL_RED          RGB565_BE(248, 113, 113)  /* #F87171 disconnected */
#define COL_RED_BG       RGB565_BE(64, 24, 28)     /* #40181C red pill fill */
#define COL_WHITE        RGB565_BE(248, 250, 252)  /* #F8FAFC primary text */
#define COL_MUTED        RGB565_BE(148, 163, 184)  /* #94A3B8 secondary text */
#define COL_DIM          RGB565_BE(78, 86, 108)    /* #4E566C dim text/pill */
#define COL_PILL_DIM     RGB565_BE(34, 29, 50)     /* #221D32 neutral pill */

/* ---- Minimal ST7789V SPI Transport ---- */

static spi_device_handle_t s_spi = NULL;
static uint16_t *s_band_buf = NULL;
static TaskHandle_t s_ui_task = NULL;
static tft_ui_snapshot_fn s_snapshot_cb = NULL;

static void tft_cmd(uint8_t cmd)
{
    gpio_set_level(TFT_PIN_DC, 0);
    spi_transaction_t t;
    memset(&t, 0, sizeof(t));
    t.length = 8;
    t.tx_buffer = &cmd;
    spi_device_polling_transmit(s_spi, &t);
}

static void tft_data(const uint8_t *data, size_t len)
{
    if (len == 0u) {
        return;
    }
    gpio_set_level(TFT_PIN_DC, 1);
    spi_transaction_t t;
    memset(&t, 0, sizeof(t));
    t.length = len * 8u;
    t.tx_buffer = data;
    spi_device_polling_transmit(s_spi, &t);
}

static void tft_data_u8(uint8_t val)
{
    tft_data(&val, 1u);
}

static void tft_set_window(uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1)
{
    uint16_t xa = (uint16_t)(x0 + TFT_COL_OFFSET);
    uint16_t xb = (uint16_t)(x1 + TFT_COL_OFFSET);
    uint16_t ya = (uint16_t)(y0 + TFT_ROW_OFFSET);
    uint16_t yb = (uint16_t)(y1 + TFT_ROW_OFFSET);

    uint8_t col_data[4] = {
        (uint8_t)(xa >> 8), (uint8_t)(xa & 0xFFu),
        (uint8_t)(xb >> 8), (uint8_t)(xb & 0xFFu),
    };
    uint8_t row_data[4] = {
        (uint8_t)(ya >> 8), (uint8_t)(ya & 0xFFu),
        (uint8_t)(yb >> 8), (uint8_t)(yb & 0xFFu),
    };
    tft_cmd(0x2Au); /* CASET */
    tft_data(col_data, 4u);
    tft_cmd(0x2Bu); /* RASET */
    tft_data(row_data, 4u);
    tft_cmd(0x2Cu); /* RAMWR */
}

static void tft_flush_band(int band_y0, int rows)
{
    tft_set_window(0u, (uint16_t)band_y0, (uint16_t)(TFT_WIDTH - 1), (uint16_t)(band_y0 + rows - 1));
    gpio_set_level(TFT_PIN_DC, 1);
    spi_transaction_t t;
    memset(&t, 0, sizeof(t));
    t.length = (size_t)(TFT_WIDTH * rows) * 16u;
    t.tx_buffer = s_band_buf;
    spi_device_polling_transmit(s_spi, &t);
}

static esp_err_t tft_hw_init(void)
{
    gpio_config_t io_cfg = {
        .pin_bit_mask = (1ULL << TFT_PIN_DC) | (1ULL << TFT_PIN_RST) | (1ULL << TFT_PIN_BL),
        .mode = GPIO_MODE_OUTPUT,
        .pull_up_en = GPIO_PULLUP_DISABLE,
        .pull_down_en = GPIO_PULLDOWN_DISABLE,
        .intr_type = GPIO_INTR_DISABLE,
    };
    esp_err_t err = gpio_config(&io_cfg);
    if (err != ESP_OK) {
        return err;
    }
    gpio_set_level(TFT_PIN_BL, 0);

    spi_bus_config_t bus_cfg = {
        .mosi_io_num = TFT_PIN_MOSI,
        .miso_io_num = -1,
        .sclk_io_num = TFT_PIN_SCLK,
        .quadwp_io_num = -1,
        .quadhd_io_num = -1,
        .max_transfer_sz = TFT_WIDTH * TFT_BAND_ROWS * 2 + 16,
    };
    err = spi_bus_initialize(TFT_SPI_HOST, &bus_cfg, SPI_DMA_CH_AUTO);
    if (err != ESP_OK) {
        return err;
    }

    spi_device_interface_config_t dev_cfg = {
        .clock_speed_hz = TFT_SPI_CLK_HZ,
        .mode = 0,
        .spics_io_num = TFT_PIN_CS,
        .queue_size = 1,
    };
    err = spi_bus_add_device(TFT_SPI_HOST, &dev_cfg, &s_spi);
    if (err != ESP_OK) {
        return err;
    }

    s_band_buf = (uint16_t *)heap_caps_malloc((size_t)(TFT_WIDTH * TFT_BAND_ROWS * 2), MALLOC_CAP_DMA);
    if (s_band_buf == NULL) {
        return ESP_ERR_NO_MEM;
    }

    /* Hardware reset */
    gpio_set_level(TFT_PIN_RST, 0);
    vTaskDelay(pdMS_TO_TICKS(20));
    gpio_set_level(TFT_PIN_RST, 1);
    vTaskDelay(pdMS_TO_TICKS(120));

    /* ST7789V initialization for LilyGO T-Display 135x240 IPS */
    tft_cmd(0x11u); /* SLPOUT */
    vTaskDelay(pdMS_TO_TICKS(120));

    tft_cmd(0x36u); /* MADCTL: landscape 240x135 (MX | MV, RGB) */
    tft_data_u8(0x60u);

    tft_cmd(0x3Au); /* COLMOD: 16-bit RGB565 */
    tft_data_u8(0x55u);

    tft_cmd(0xB2u); /* Porch control */
    const uint8_t porch[5] = { 0x0Cu, 0x0Cu, 0x00u, 0x33u, 0x33u };
    tft_data(porch, sizeof(porch));

    tft_cmd(0xB7u); /* Gate control */
    tft_data_u8(0x35u);

    tft_cmd(0xBBu); /* VCOM setting */
    tft_data_u8(0x28u);

    tft_cmd(0xC0u); /* LCM control */
    tft_data_u8(0x2Cu);

    tft_cmd(0xC2u); /* VDV and VRH command enable */
    tft_data_u8(0x01u);

    tft_cmd(0xC3u); /* VRH set */
    tft_data_u8(0x0Bu);

    tft_cmd(0xC4u); /* VDV set */
    tft_data_u8(0x20u);

    tft_cmd(0xC6u); /* Frame rate control (60 Hz) */
    tft_data_u8(0x0Fu);

    tft_cmd(0xD0u); /* Power control 1 */
    const uint8_t pwr[2] = { 0xA4u, 0xA1u };
    tft_data(pwr, sizeof(pwr));

    tft_cmd(0x21u); /* INVON (required for LilyGO T-Display IPS panel) */
    tft_cmd(0x13u); /* NORON */
    vTaskDelay(pdMS_TO_TICKS(10));
    tft_cmd(0x29u); /* DISPON */
    vTaskDelay(pdMS_TO_TICKS(20));

    return ESP_OK;
}

/* ---- Band-clipped 2D drawing primitives ---- */

typedef struct {
    int y0;
    int y1; /* exclusive */
} band_ctx_t;

static inline void band_px(const band_ctx_t *b, int x, int y, uint16_t color)
{
    if (x < 0 || x >= TFT_WIDTH || y < b->y0 || y >= b->y1) {
        return;
    }
    s_band_buf[(y - b->y0) * TFT_WIDTH + x] = color;
}

static void band_fill_rect(const band_ctx_t *b, int x, int y, int w, int h, uint16_t color)
{
    int x0 = (x < 0) ? 0 : x;
    int x1 = (x + w > TFT_WIDTH) ? TFT_WIDTH : (x + w);
    int y0 = (y < b->y0) ? b->y0 : y;
    int y1 = (y + h > b->y1) ? b->y1 : (y + h);
    if (x0 >= x1 || y0 >= y1) {
        return;
    }
    for (int py = y0; py < y1; py++) {
        uint16_t *row = &s_band_buf[(py - b->y0) * TFT_WIDTH + x0];
        for (int px = x0; px < x1; px++) {
            *row++ = color;
        }
    }
}

static void band_fill_round_rect(const band_ctx_t *b, int x, int y, int w, int h, int r,
                                 uint16_t fill, uint16_t border)
{
    if (y + h <= b->y0 || y >= b->y1 || w <= 0 || h <= 0) {
        return;
    }
    int y0 = (y < b->y0) ? b->y0 : y;
    int y1 = (y + h > b->y1) ? b->y1 : (y + h);
    for (int py = y0; py < y1; py++) {
        int dy = py - y;
        int inset = 0;
        if (r >= 2) {
            if (dy == 0 || dy == h - 1) {
                inset = (r >= 4) ? 2 : 1;
            } else if ((dy == 1 || dy == h - 2) && r >= 4) {
                inset = 1;
            }
        }
        int lx = x + inset;
        int rx = x + w - 1 - inset;
        bool is_top_or_bot = (dy == 0 || dy == h - 1);
        for (int px = lx; px <= rx; px++) {
            if (px < 0 || px >= TFT_WIDTH) {
                continue;
            }
            bool is_edge = is_top_or_bot || px == lx || px == rx;
            if (!is_edge && r >= 4 && (dy == 1 || dy == h - 2) && (px == lx + 1 || px == rx - 1)) {
                is_edge = true;
            }
            s_band_buf[(py - b->y0) * TFT_WIDTH + px] = is_edge ? border : fill;
        }
    }
}

static void band_fill_circle(const band_ctx_t *b, int cx, int cy, int r, uint16_t color)
{
    if (cy + r < b->y0 || cy - r >= b->y1) {
        return;
    }
    int r2 = r * r;
    int y0 = (cy - r < b->y0) ? b->y0 : (cy - r);
    int y1 = (cy + r >= b->y1) ? (b->y1 - 1) : (cy + r);
    for (int py = y0; py <= y1; py++) {
        int dy = py - cy;
        for (int dx = -r; dx <= r; dx++) {
            if (dx * dx + dy * dy <= r2) {
                band_px(b, cx + dx, py, color);
            }
        }
    }
}

static void band_draw_ring(const band_ctx_t *b, int cx, int cy, int r_out, int r_in, uint16_t color)
{
    if (cy + r_out < b->y0 || cy - r_out >= b->y1) {
        return;
    }
    int ro2 = r_out * r_out;
    int ri2 = r_in * r_in;
    int y0 = (cy - r_out < b->y0) ? b->y0 : (cy - r_out);
    int y1 = (cy + r_out >= b->y1) ? (b->y1 - 1) : (cy + r_out);
    for (int py = y0; py <= y1; py++) {
        int dy = py - cy;
        for (int dx = -r_out; dx <= r_out; dx++) {
            int d2 = dx * dx + dy * dy;
            if (d2 <= ro2 && d2 >= ri2) {
                band_px(b, cx + dx, py, color);
            }
        }
    }
}

/* ---- Compact crisp 5x7 column-major bitmap font (ASCII 0x20..0x7E + extras) ---- */

static const uint8_t FONT5X7[95][5] = {
    {0x00, 0x00, 0x00, 0x00, 0x00}, /* ' ' */
    {0x00, 0x00, 0x5F, 0x00, 0x00}, /* '!' */
    {0x00, 0x07, 0x00, 0x07, 0x00}, /* '"' */
    {0x14, 0x7F, 0x14, 0x7F, 0x14}, /* '#' */
    {0x24, 0x2A, 0x7F, 0x2A, 0x12}, /* '$' */
    {0x23, 0x13, 0x08, 0x64, 0x62}, /* '%' */
    {0x36, 0x49, 0x55, 0x22, 0x50}, /* '&' */
    {0x00, 0x05, 0x03, 0x00, 0x00}, /* ''' */
    {0x00, 0x1C, 0x22, 0x41, 0x00}, /* '(' */
    {0x00, 0x41, 0x22, 0x1C, 0x00}, /* ')' */
    {0x14, 0x08, 0x3E, 0x08, 0x14}, /* '*' */
    {0x08, 0x08, 0x3E, 0x08, 0x08}, /* '+' */
    {0x00, 0x50, 0x30, 0x00, 0x00}, /* ',' */
    {0x08, 0x08, 0x08, 0x08, 0x08}, /* '-' */
    {0x00, 0x60, 0x60, 0x00, 0x00}, /* '.' */
    {0x20, 0x10, 0x08, 0x04, 0x02}, /* '/' */
    {0x3E, 0x51, 0x49, 0x45, 0x3E}, /* '0' */
    {0x00, 0x42, 0x7F, 0x40, 0x00}, /* '1' */
    {0x42, 0x61, 0x51, 0x49, 0x46}, /* '2' */
    {0x21, 0x41, 0x45, 0x4B, 0x31}, /* '3' */
    {0x18, 0x14, 0x12, 0x7F, 0x10}, /* '4' */
    {0x27, 0x45, 0x45, 0x45, 0x39}, /* '5' */
    {0x3C, 0x4A, 0x49, 0x49, 0x30}, /* '6' */
    {0x01, 0x71, 0x09, 0x05, 0x03}, /* '7' */
    {0x36, 0x49, 0x49, 0x49, 0x36}, /* '8' */
    {0x06, 0x49, 0x49, 0x29, 0x1E}, /* '9' */
    {0x00, 0x36, 0x36, 0x00, 0x00}, /* ':' */
    {0x00, 0x56, 0x36, 0x00, 0x00}, /* ';' */
    {0x08, 0x14, 0x22, 0x41, 0x00}, /* '<' */
    {0x14, 0x14, 0x14, 0x14, 0x14}, /* '=' */
    {0x00, 0x41, 0x22, 0x14, 0x08}, /* '>' */
    {0x02, 0x01, 0x51, 0x09, 0x06}, /* '?' */
    {0x32, 0x49, 0x79, 0x41, 0x3E}, /* '@' */
    {0x7E, 0x11, 0x11, 0x11, 0x7E}, /* 'A' */
    {0x7F, 0x49, 0x49, 0x49, 0x36}, /* 'B' */
    {0x3E, 0x41, 0x41, 0x41, 0x22}, /* 'C' */
    {0x7F, 0x41, 0x41, 0x22, 0x1C}, /* 'D' */
    {0x7F, 0x49, 0x49, 0x49, 0x41}, /* 'E' */
    {0x7F, 0x09, 0x09, 0x09, 0x01}, /* 'F' */
    {0x3E, 0x41, 0x49, 0x49, 0x7A}, /* 'G' */
    {0x7F, 0x08, 0x08, 0x08, 0x7F}, /* 'H' */
    {0x00, 0x41, 0x7F, 0x41, 0x00}, /* 'I' */
    {0x20, 0x40, 0x41, 0x3F, 0x01}, /* 'J' */
    {0x7F, 0x08, 0x14, 0x22, 0x41}, /* 'K' */
    {0x7F, 0x40, 0x40, 0x40, 0x40}, /* 'L' */
    {0x7F, 0x02, 0x0C, 0x02, 0x7F}, /* 'M' */
    {0x7F, 0x04, 0x08, 0x10, 0x7F}, /* 'N' */
    {0x3E, 0x41, 0x41, 0x41, 0x3E}, /* 'O' */
    {0x7F, 0x09, 0x09, 0x09, 0x06}, /* 'P' */
    {0x3E, 0x41, 0x51, 0x21, 0x5E}, /* 'Q' */
    {0x7F, 0x09, 0x19, 0x29, 0x46}, /* 'R' */
    {0x46, 0x49, 0x49, 0x49, 0x31}, /* 'S' */
    {0x01, 0x01, 0x7F, 0x01, 0x01}, /* 'T' */
    {0x3F, 0x40, 0x40, 0x40, 0x3F}, /* 'U' */
    {0x1F, 0x20, 0x40, 0x20, 0x1F}, /* 'V' */
    {0x3F, 0x40, 0x38, 0x40, 0x3F}, /* 'W' */
    {0x63, 0x14, 0x08, 0x14, 0x63}, /* 'X' */
    {0x07, 0x08, 0x70, 0x08, 0x07}, /* 'Y' */
    {0x61, 0x51, 0x49, 0x45, 0x43}, /* 'Z' */
    {0x00, 0x7F, 0x41, 0x41, 0x00}, /* '[' */
    {0x02, 0x04, 0x08, 0x10, 0x20}, /* '\' */
    {0x00, 0x41, 0x41, 0x7F, 0x00}, /* ']' */
    {0x04, 0x02, 0x01, 0x02, 0x04}, /* '^' */
    {0x40, 0x40, 0x40, 0x40, 0x40}, /* '_' */
    {0x00, 0x01, 0x02, 0x04, 0x00}, /* '`' */
    {0x20, 0x54, 0x54, 0x54, 0x78}, /* 'a' */
    {0x7F, 0x48, 0x44, 0x44, 0x38}, /* 'b' */
    {0x38, 0x44, 0x44, 0x44, 0x20}, /* 'c' */
    {0x38, 0x44, 0x44, 0x48, 0x7F}, /* 'd' */
    {0x38, 0x54, 0x54, 0x54, 0x18}, /* 'e' */
    {0x08, 0x7E, 0x09, 0x01, 0x02}, /* 'f' */
    {0x0C, 0x52, 0x52, 0x52, 0x3E}, /* 'g' */
    {0x7F, 0x08, 0x04, 0x04, 0x78}, /* 'h' */
    {0x00, 0x44, 0x7D, 0x40, 0x00}, /* 'i' */
    {0x20, 0x40, 0x44, 0x3D, 0x00}, /* 'j' */
    {0x7F, 0x10, 0x28, 0x44, 0x00}, /* 'k' */
    {0x00, 0x41, 0x7F, 0x40, 0x00}, /* 'l' */
    {0x7C, 0x04, 0x18, 0x04, 0x78}, /* 'm' */
    {0x7C, 0x08, 0x04, 0x04, 0x78}, /* 'n' */
    {0x38, 0x44, 0x44, 0x44, 0x38}, /* 'o' */
    {0x7C, 0x14, 0x14, 0x14, 0x08}, /* 'p' */
    {0x08, 0x14, 0x14, 0x18, 0x7C}, /* 'q' */
    {0x7C, 0x08, 0x04, 0x04, 0x08}, /* 'r' */
    {0x48, 0x54, 0x54, 0x54, 0x20}, /* 's' */
    {0x04, 0x3F, 0x44, 0x40, 0x20}, /* 't' */
    {0x3C, 0x40, 0x40, 0x20, 0x7C}, /* 'u' */
    {0x1C, 0x20, 0x40, 0x20, 0x1C}, /* 'v' */
    {0x3C, 0x40, 0x30, 0x40, 0x3C}, /* 'w' */
    {0x44, 0x28, 0x10, 0x28, 0x44}, /* 'x' */
    {0x0C, 0x50, 0x50, 0x50, 0x3C}, /* 'y' */
    {0x44, 0x64, 0x54, 0x4C, 0x44}, /* 'z' */
    {0x00, 0x08, 0x36, 0x41, 0x00}, /* '{' */
    {0x00, 0x00, 0x7F, 0x00, 0x00}, /* '|' */
    {0x00, 0x41, 0x36, 0x08, 0x00}, /* '}' */
    {0x10, 0x08, 0x08, 0x10, 0x08}, /* '~' */
};

static const uint8_t GLYPH_ELLIPSIS[5] = { 0x60, 0x00, 0x60, 0x00, 0x60 };
static const uint8_t GLYPH_A_ACUTE[5]  = { 0x20, 0x54, 0x56, 0x55, 0x78 };
static const uint8_t GLYPH_E_ACUTE[5]  = { 0x38, 0x54, 0x56, 0x55, 0x18 };
static const uint8_t GLYPH_I_ACUTE[5]  = { 0x00, 0x44, 0x7A, 0x41, 0x00 };
static const uint8_t GLYPH_O_ACUTE[5]  = { 0x38, 0x44, 0x46, 0x45, 0x38 };
static const uint8_t GLYPH_U_ACUTE[5]  = { 0x3C, 0x40, 0x42, 0x21, 0x7C };
static const uint8_t GLYPH_N_TILDE[5]  = { 0x7A, 0x09, 0x06, 0x05, 0x78 };

/* Decode next UTF-8 codepoint (ASCII + Spanish accents + horizontal ellipsis). */
static uint32_t next_utf8_cp(const char **p)
{
    const uint8_t *s = (const uint8_t *)(*p);
    uint8_t c0 = s[0];
    if (c0 == 0u) {
        return 0u;
    }
    if ((c0 & 0x80u) == 0u) {
        *p += 1;
        return c0;
    }
    if ((c0 & 0xE0u) == 0xC0u && s[1] != 0u) {
        *p += 2;
        return ((uint32_t)(c0 & 0x1Fu) << 6) | (uint32_t)(s[1] & 0x3Fu);
    }
    if ((c0 & 0xF0u) == 0xE0u && s[1] != 0u && s[2] != 0u) {
        *p += 3;
        return ((uint32_t)(c0 & 0x0Fu) << 12) | ((uint32_t)(s[1] & 0x3Fu) << 6) | (uint32_t)(s[2] & 0x3Fu);
    }
    *p += 1;
    return '?';
}

static const uint8_t *glyph_for_cp(uint32_t cp)
{
    if (cp >= 0x20u && cp <= 0x7Eu) {
        return FONT5X7[cp - 0x20u];
    }
    switch (cp) {
    case 0x2026u: return GLYPH_ELLIPSIS; /* … */
    case 0x00E1u: return GLYPH_A_ACUTE;  /* á */
    case 0x00E9u: return GLYPH_E_ACUTE;  /* é */
    case 0x00EDu: return GLYPH_I_ACUTE;  /* í */
    case 0x00F3u: return GLYPH_O_ACUTE;  /* ó */
    case 0x00FAu: return GLYPH_U_ACUTE;  /* ú */
    case 0x00F1u: return GLYPH_N_TILDE;  /* ñ */
    default:      return FONT5X7['?' - 0x20u];
    }
}

static int text_width_px(const char *s, int scale)
{
    int count = 0;
    const char *p = s;
    while (next_utf8_cp(&p) != 0u) {
        count++;
    }
    if (count == 0) {
        return 0;
    }
    return count * (6 * scale) - scale;
}

static void band_draw_text(const band_ctx_t *b, int x, int y, const char *s, int scale, uint16_t color)
{
    if (y + 7 * scale <= b->y0 || y >= b->y1) {
        return;
    }
    int cx = x;
    const char *p = s;
    uint32_t cp;
    while ((cp = next_utf8_cp(&p)) != 0u) {
        const uint8_t *cols = glyph_for_cp(cp);
        for (int col = 0; col < 5; col++) {
            uint8_t bits = cols[col];
            if (bits == 0u) {
                continue;
            }
            for (int row = 0; row < 7; row++) {
                if ((bits & (1u << row)) != 0u) {
                    if (scale == 1) {
                        band_px(b, cx + col, y + row, color);
                    } else {
                        band_fill_rect(b, cx + col * scale, y + row * scale, scale, scale, color);
                    }
                }
            }
        }
        cx += 6 * scale;
    }
}

static void band_draw_pill(const band_ctx_t *b, int x, int y, int w, int h,
                           const char *label, uint16_t fg, uint16_t bg, uint16_t border)
{
    band_fill_round_rect(b, x, y, w, h, 4, bg, border);
    int tw = text_width_px(label, 1);
    int tx = x + (w - tw) / 2;
    int ty = y + (h - 7) / 2;
    band_draw_text(b, tx, ty, label, 1, fg);
}

/* ---- Minerva Phone Screen Composition ---- */

static void draw_signal_bars(const band_ctx_t *b, int x, int y_bottom, uint8_t sig)
{
    if (sig > 5u) {
        sig = 5u;
    }
    for (int i = 0; i < 5; i++) {
        int bh = 3 + i * 2;
        uint16_t col = ((uint8_t)(i + 1) <= sig) ? COL_GREEN : COL_DIM;
        band_fill_rect(b, x + i * 4, y_bottom - bh, 2, bh, col);
    }
}

static void render_band(const band_ctx_t *b, const tft_ui_snapshot_t *st, uint32_t pulse_tick)
{
    /* 1. Obsidian background */
    band_fill_rect(b, 0, b->y0, TFT_WIDTH, b->y1 - b->y0, COL_BG);

    /* 2. Top 2px Minerva accent gradient bar (violet -> cyan) */
    if (b->y0 < 2) {
        band_fill_rect(b, 0, 0, 120, 2, COL_VIOLET);
        band_fill_rect(b, 120, 0, 120, 2, COL_CYAN);
    }

    /* 3. Header: Minerva Orb + "MINERVA PHONE" */
    bool bt_ok = (st->bt_state == UI_BT_SLC_CONNECTED || st->bt_state == UI_BT_CONNECTED);
    bool bt_searching = (!bt_ok && (st->discoverable || st->bt_state == UI_BT_CONNECTING));
    bool call_active = (st->call_state == UI_CALL_ACTIVE || st->call_state == UI_CALL_HELD);
    bool call_ringing = (st->call_state == UI_CALL_DIALING || st->call_state == UI_CALL_ALERTING ||
                         st->call_state == UI_CALL_INCOMING);

    uint16_t orb_core = COL_VIOLET;
    uint16_t orb_halo = COL_VIOLET_DIM;
    if (call_active) {
        orb_core = COL_GREEN;
        orb_halo = ((pulse_tick & 1u) != 0u) ? COL_CYAN : COL_GREEN_BG;
    } else if (call_ringing || bt_searching) {
        orb_core = COL_AMBER;
        orb_halo = ((pulse_tick & 1u) != 0u) ? COL_AMBER_BG : COL_DIVIDER;
    } else if (!bt_ok) {
        orb_core = COL_DIM;
        orb_halo = COL_DIVIDER;
    }

    band_draw_ring(b, 18, 17, 9, 6, orb_halo);
    band_fill_circle(b, 18, 17, 5, orb_core);
    band_px(b, 16, 15, COL_WHITE);
    band_px(b, 17, 15, COL_WHITE);

    band_draw_text(b, 34, 10, "MINERVA", 2, COL_WHITE);
    band_draw_text(b, 126, 10, "PHONE", 2, COL_VIOLET);

    /* Subtle header divider */
    band_fill_rect(b, 8, 32, TFT_WIDTH - 16, 1, COL_DIVIDER);

    /* 4. Bluetooth Status Card (y = 38..68, h = 30) */
    uint16_t bt_col = COL_RED;
    const char *bt_label = "Desconectado";
    if (bt_ok) {
        bt_col = COL_GREEN;
        bt_label = "Conectado";
    } else if (bt_searching) {
        bt_col = COL_AMBER;
        bt_label = "Buscando…";
    }

    band_fill_round_rect(b, 8, 38, TFT_WIDTH - 16, 30, 4, COL_CARD, COL_BORDER);
    band_fill_circle(b, 21, 53, 4, bt_col);
    band_draw_text(b, 31, 49, "BT", 1, COL_MUTED);
    band_draw_text(b, 50, 46, bt_label, 2, bt_col);

    /* Right side of BT card: signal bars when connected, or HFP badge */
    if (bt_ok) {
        if (st->signal_strength > 0u) {
            draw_signal_bars(b, 206, 59, st->signal_strength);
        } else {
            band_draw_pill(b, 196, 45, 28, 15, "HFP", COL_VIOLET, COL_PILL_DIM, COL_BORDER);
        }
    }

    /* 5. Call & SCO Codec Card (y = 74..129, h = 55) */
    uint16_t call_border = COL_BORDER;
    uint16_t call_col = COL_WHITE;
    const char *call_label = "En espera";

    switch (st->call_state) {
    case UI_CALL_DIALING:
    case UI_CALL_ALERTING:
        call_label = "Marcando…";
        call_col = COL_AMBER;
        call_border = COL_AMBER;
        break;
    case UI_CALL_INCOMING:
        call_label = "Entrante…";
        call_col = COL_AMBER;
        call_border = COL_AMBER;
        break;
    case UI_CALL_ACTIVE:
        call_label = "En llamada";
        call_col = COL_GREEN;
        call_border = COL_GREEN;
        break;
    case UI_CALL_HELD:
        call_label = "Retenida";
        call_col = COL_AMBER;
        call_border = COL_AMBER;
        break;
    default:
        call_label = "En espera";
        call_col = bt_ok ? COL_WHITE : COL_MUTED;
        break;
    }

    band_fill_round_rect(b, 8, 74, TFT_WIDTH - 16, 55, 4, COL_CARD, call_border);
    band_draw_text(b, 16, 82, call_label, 2, call_col);

    /* Top-right of Call card: live MM:SS duration during active call */
    if (call_active) {
        uint32_t mins = st->call_elapsed_s / 60u;
        uint32_t secs = st->call_elapsed_s % 60u;
        if (mins > 99u) {
            mins = 99u;
        }
        char dur[8];
        snprintf(dur, sizeof(dur), "%02u:%02u", (unsigned)mins, (unsigned)secs);
        int dw = text_width_px(dur, 2);
        band_draw_text(b, TFT_WIDTH - 16 - dw, 82, dur, 2, COL_WHITE);
    }

    /* Bottom-left of Call card: phone number or helpful subtitle */
    char sub[24];
    if (st->number[0] != '\0' && (call_active || call_ringing)) {
        size_t nlen = strlen(st->number);
        if (nlen <= 20u) {
            memcpy(sub, st->number, nlen + 1u);
        } else {
            memcpy(sub, st->number, 19u);
            sub[19] = '\0';
        }
    } else if (bt_ok) {
        snprintf(sub, sizeof(sub), "Listo (HFP 1.7)");
    } else if (bt_searching) {
        snprintf(sub, sizeof(sub), "Minerva Phone");
    } else {
        snprintf(sub, sizeof(sub), "Sin enlace BT");
    }
    band_draw_text(b, 16, 110, sub, 1, (st->number[0] != '\0' && (call_active || call_ringing)) ? COL_WHITE : COL_MUTED);

    /* Bottom-right of Call card: SCO Codec pill */
    const char *sco_text = "SCO off";
    uint16_t sco_fg = COL_MUTED;
    uint16_t sco_bg = COL_PILL_DIM;
    uint16_t sco_bd = COL_BORDER;
    if (st->audio_state == UI_AUDIO_MSBC_16K) {
        sco_text = "mSBC 16k";
        sco_fg = COL_CYAN;
        sco_bg = COL_CYAN_BG;
        sco_bd = COL_CYAN;
    } else if (st->audio_state == UI_AUDIO_CVSD_8K) {
        sco_text = "CVSD 8k";
        sco_fg = COL_AMBER;
        sco_bg = COL_AMBER_BG;
        sco_bd = COL_AMBER;
    } else if (st->audio_state == UI_AUDIO_CONNECTING) {
        sco_text = "SCO…";
        sco_fg = COL_VIOLET;
        sco_bg = COL_PILL_DIM;
        sco_bd = COL_VIOLET;
    }
    band_draw_pill(b, 162, 105, 62, 17, sco_text, sco_fg, sco_bg, sco_bd);
}

static void tft_render_frame(const tft_ui_snapshot_t *st, uint32_t pulse_tick)
{
    for (int y0 = 0; y0 < TFT_HEIGHT; y0 += TFT_BAND_ROWS) {
        int rows = (y0 + TFT_BAND_ROWS <= TFT_HEIGHT) ? TFT_BAND_ROWS : (TFT_HEIGHT - y0);
        band_ctx_t ctx = { .y0 = y0, .y1 = y0 + rows };
        render_band(&ctx, st, pulse_tick);
        tft_flush_band(y0, rows);
    }
}

static void tft_ui_task(void *arg)
{
    (void)arg;
    tft_ui_snapshot_t cur;
    tft_ui_snapshot_t prev;
    memset(&prev, 0xFF, sizeof(prev));
    uint32_t pulse_tick = 0u;
    uint32_t prev_pulse = 0xFFFFFFFFu;
    bool backlight_on = false;

    for (;;) {
        if (s_snapshot_cb != NULL) {
            memset(&cur, 0, sizeof(cur));
            s_snapshot_cb(&cur);

            bool active_or_anim =
                (cur.call_state == UI_CALL_ACTIVE || cur.call_state == UI_CALL_HELD ||
                 cur.call_state == UI_CALL_DIALING || cur.call_state == UI_CALL_ALERTING ||
                 cur.call_state == UI_CALL_INCOMING ||
                 (cur.bt_state != UI_BT_SLC_CONNECTED && cur.bt_state != UI_BT_CONNECTED && cur.discoverable));

            if (memcmp(&cur, &prev, sizeof(cur)) != 0 || (active_or_anim && pulse_tick != prev_pulse)) {
                tft_render_frame(&cur, pulse_tick);
                if (!backlight_on) {
                    gpio_set_level(TFT_PIN_BL, 1);
                    backlight_on = true;
                }
                prev = cur;
                prev_pulse = pulse_tick;
            }

            TickType_t wait_ticks = active_or_anim ? pdMS_TO_TICKS(500) : pdMS_TO_TICKS(2000);
            uint32_t notified = ulTaskNotifyTake(pdTRUE, wait_ticks);
            if (notified == 0u && active_or_anim) {
                pulse_tick++;
            }
        } else {
            vTaskDelay(pdMS_TO_TICKS(500));
        }
    }
}

void tft_ui_start(tft_ui_snapshot_fn snapshot_cb)
{
    s_snapshot_cb = snapshot_cb;
    esp_err_t err = tft_hw_init();
    if (err != ESP_OK) {
        ESP_LOGW(TFT_TAG, "ST7789V TFT init skipped: %s", esp_err_to_name(err));
        return;
    }
    ESP_LOGI(TFT_TAG, "ST7789V 240x135 TFT initialized (BL=GPIO%d)", TFT_PIN_BL);
    xTaskCreatePinnedToCore(tft_ui_task, "minerva_tft", 4096, NULL, 2, &s_ui_task, 1);
}

void tft_ui_notify(void)
{
    if (s_ui_task != NULL) {
        xTaskNotifyGive(s_ui_task);
    }
}
