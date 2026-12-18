# minerva-hfp

Bluetooth Classic **HFP Hands-Free** USB-UART bridge and real-time voice-call runner (**Gemini Live API**) for **Minerva**, running on a Classic-BT **ESP32** board (tested on LilyGO T-Display `ESP32-D0WDQ6` with CH9102 USB-UART). Shared protocol framing and the native macOS CLI/daemon are written in **Kernite**, and the real-time WebSocket call bridge is written in Python (`google-genai` for Gemini Live).

When the bridge executable (`~/.local/bin/minerva-call`) and an ESP32 USB-UART serial port (`/dev/cu.usbserial-*`, `/dev/cu.SLAB_USBtoUART*`, `/dev/cu.wchusbserial*`, or `MINERVA_HFP_PORT`) are detected, Minerva automatically exposes the `phone_call` tool under **More tools**. Without the hardware, the tool stays hidden.

## Architecture

```text
[Phone (Android / iOS)]
        ▲  Bluetooth Classic HFP 1.7 ("Minerva Phone", Just-Works SSP)
        │  • Control: ATD, ATA, AT+CHUP, AT+VTS (DTMF), RING, +CLIP
        │  • Audio:   eSCO mSBC 16 kHz mono (or CVSD 8 kHz fallback)
        ▼
[ESP32 Classic — firmware/ (ESP-IDF v5.4+)]
        │  • Core framing, CRC-16, state machine & PCM resampler: core/protocol.kn -> C99
        │  • Minimal C99 glue: esp_hf_client + Voice-over-HCI + event-driven UART0 @ 1,500,000 bps
        ▼  USB-UART (/dev/cu.usbserial-*, 1.5 Mbps exact divisor, ~1 ms RTT)
[macOS Host — build/minerva-hfp (host/main.kn + host/hfp_sys.c)]
        │  • Pure Kernite CLI & NDJSON/PCM daemon (0 warnings, 0 leaks)
        ▼  NDJSON control + named FIFOs (16 kHz s16le mono PCM)
[Real-Time Voice Call Bridge — call/minerva_call.py (~/.local/bin/minerva-call)]
        │  • Gemini Live (gemini-live-1): RX 16 kHz PCM (40 ms chunks), TX 24 kHz -> 16 kHz
        │    2:3 polyphase FIR anti-aliased resampler, tools send_dtmf(digits) & hangup(summary)
        │  • 7.5 ms (240 B) monotonic TX pacer + automatic Markdown & JSON transcripts
        ▼  WebSocket TLS
[Gemini Live API]
```

## Layout

- `core/protocol.kn` — Freestanding pure Kernite binary framing (`MH` magic, version/flags, type, seq, length `0..512`, CRC-16/CCITT-FALSE), shared `HfpState` state machine, dial/DTMF validation, and 8 kHz ↔ 16 kHz linear PCM resamplers. Compiled with `kernc build --emit-c` into both ESP32 firmware and macOS host.
- `firmware/` — ESP-IDF project (`esp_hf_client`, Voice-over-HCI mSBC 16 kHz / CVSD 8 kHz, CoD Hands-Free, Just-Works SSP, framed log output, live LilyGO T-Display ST7789V 135×240 TFT status UI in `tft_ui.c`, 2 MB app partition, `sdkconfig.defaults`).
- `host/` — Pure Kernite native macOS binary (`host/main.kn`, `host/sys.kn`) + minimal C99 POSIX/Darwin `termios`/`IOSSIOSPEED`/`poll(2)` shim (`host/hfp_sys.c`).
- `tests/protocol_test.kn` — Kernite unit tests (CRC-16 vector `0x29B1`, framing round-trips, boot noise resync, bad CRC/header recovery, 240 B audio flags, state machine, dial/DTMF validation, and 8k↔16k resampling).
- `call/minerva_call.py` — Bidirectional outbound & incoming (`--listen`) phone call bridge (`minerva-hfp daemon` ↔ Gemini Live API).
- `call/incoming_call_prompt.example.md` — Editable system-prompt template for incoming calls (reloaded on every call in `--listen` mode).
- `call/test_minerva_call.py` — Unit & mock-FIFO integration tests (24 kHz → 16 kHz polyphase resampler, >40 dB anti-aliasing, odd-chunk streaming parity, TX framing/barge-in flush, DTMF/number sanitization, transcripts, mock daemon FIFO round-trip, fake Gemini Live tool loop, and incoming-call listener lifecycle).

## Build, Test & Flash

```sh
# Build macOS host binary & run Kernite unit tests (ASan + UBSan)
# Set KERNC=/path/to/kernc if kernc is not on PATH
make host test-asan

# Static check & canonical formatting (Kernite)
make check

# Run Python call bridge unit & mock-integration tests (no real calls)
pytest call/test_minerva_call.py

# Build & flash ESP32 firmware (requires ESP-IDF)
make firmware
make flash PORT=/dev/cu.usbserial-XXXX
```

Install the `~/.local/bin/minerva-call` wrapper so Minerva detects it automatically:

```sh
mkdir -p ~/.local/bin
cat <<'EOF' > ~/.local/bin/minerva-call
#!/bin/sh
exec python3 "/path/to/minerva/hardware/minerva-hfp/call/minerva_call.py" "$@"
EOF
chmod +x ~/.local/bin/minerva-call
```

## Usage — Real Phone Calls (`minerva-call`)

Minerva automatically injects `GEMINI_API_KEY` (from vault `gemini.api_key`):

```sh
# Safe preflight check (verifies BT HFP slc_connected + UART ping + Gemini Live WS handshake; does NOT dial)
GEMINI_API_KEY="..." minerva-call --check

# Place a real bidirectional voice call with Gemini Live API
GEMINI_API_KEY="..." minerva-call \
  --to "+34600112233" \
  --goal "Reservar una mesa para dos personas mañana a las 21:00 a nombre de Alex" \
  --lang es \
  --max-seconds 300

# Optional flags:
#   --provider gemini            (only supported provider; default: gemini)
#   --port /dev/cu.usbserial-*   (auto-detected by default, or set MINERVA_HFP_PORT)
#   --model <model>              (Gemini Live default: gemini-live-1)
#   --voice <voice>              (Gemini Live default: Achernar)
#   --caller-name "Alex"         (person Minerva is calling on behalf of, or MINERVA_CALLER_NAME)
#   --ring-timeout 45            (seconds before hanging up unanswered call)
#   --save-audio                 (also write 16 kHz RX/TX WAV diagnostics)
#   --json                       (machine-readable JSON result on stdout)

# Incoming-call auto-answer daemon (reloads prompt file on every call; pauses cleanly for outbound calls)
GEMINI_API_KEY="..." minerva-call \
  --listen \
  --prompt-file /path/to/incoming_call_prompt.md \
  --lang es \
  --json
```

Transcripts (`.md` + `.json`) are saved automatically under `hardware/minerva-hfp/call/transcripts/` (ignored by git).

## Usage — Low-Level HFP CLI (`minerva-hfp`)

```sh
./build/minerva-hfp --port /dev/cu.usbserial-XXXX status
./build/minerva-hfp --port /dev/cu.usbserial-XXXX --json status
./build/minerva-hfp --port /dev/cu.usbserial-XXXX ping
./build/minerva-hfp --port /dev/cu.usbserial-XXXX dial "+34600112233"
./build/minerva-hfp --port /dev/cu.usbserial-XXXX answer
./build/minerva-hfp --port /dev/cu.usbserial-XXXX hangup
./build/minerva-hfp --port /dev/cu.usbserial-XXXX dtmf "123#"
./build/minerva-hfp --port /dev/cu.usbserial-XXXX monitor --logs
./build/minerva-hfp --port /dev/cu.usbserial-XXXX audio --rx call_in.pcm --tx voice_out.pcm
./build/minerva-hfp --port /dev/cu.usbserial-XXXX daemon --rx /tmp/hfp_rx.pcm --tx /tmp/hfp_tx.pcm
```

## Pairing with your Phone

1. Open **Settings → Bluetooth** on your phone and pair with **`Minerva Phone`** (*Just Works* SSP, no PIN; make sure **Phone calls / Call audio** is enabled).
2. Verify the connection from macOS with `./build/minerva-hfp --port /dev/cu.usbserial-XXXX status` (it should report `BT: slc_connected`).
