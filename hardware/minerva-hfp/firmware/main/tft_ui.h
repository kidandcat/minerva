/*
 * LilyGO T-Display ST7789V (135x240) TFT Status UI for Minerva Phone HFP Bridge
 *
 * Standard LilyGO T-Display SPI pins:
 *   MOSI = GPIO 19, SCLK = GPIO 18, CS = GPIO 5,
 *   DC   = GPIO 16, RST  = GPIO 23, BL = GPIO 4
 *
 * Renders in 15-row DMA strips (7.2 KB RAM) on a low-priority task so real-time
 * Bluetooth HFP eSCO audio and 1.5 Mbps UART framing are never impacted.
 */

#ifndef MINERVA_TFT_UI_H
#define MINERVA_TFT_UI_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint8_t bt_state;        /* HFP_BT_* (0=disc, 1=conn, 2=conn, 3=slc) */
    bool discoverable;       /* GAP discoverable active */
    uint8_t call_state;      /* HFP_CALL_* (0=idle, 1=in, 2=dial, 3=alert, 4=act, 5=held) */
    uint8_t audio_state;     /* HFP_AUDIO_* (0=off, 1=conn, 2=cvsd8k, 3=msbc16k) */
    uint8_t signal_strength; /* 0..5 */
    uint8_t battery_level;   /* 0..5 */
    uint32_t call_elapsed_s; /* seconds since call became active (0 when idle) */
    char number[32];         /* dialed or incoming CLIP number (NUL-terminated) */
} tft_ui_snapshot_t;

typedef void (*tft_ui_snapshot_fn)(tft_ui_snapshot_t *out);

/* Initialize ST7789V SPI panel, backlight, and low-priority UI refresh task. */
void tft_ui_start(tft_ui_snapshot_fn snapshot_cb);

/* Request an immediate screen redraw after any BT/call/audio state change. */
void tft_ui_notify(void);

#endif /* MINERVA_TFT_UI_H */
