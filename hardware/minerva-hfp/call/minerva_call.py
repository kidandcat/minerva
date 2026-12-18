#!/opt/homebrew/bin/python3.12
"""minerva-call — Real-time bidirectional phone call bridge for Minerva.

Connects the LilyGO T-Display ESP32 Bluetooth HFP Hands-Free USB-UART bridge
(`build/minerva-hfp daemon`) to the Gemini Live API (`google-genai` WebSocket
bidiGenerateContent) so Minerva can place and handle real two-way voice phone
calls with DTMF keypad tones, barge-in interruption handling, transcripts, and
automatic hangup.

Audio path (Gemini Live):
  RX: Phone -> BT eSCO (16 kHz s16le mono) -> ESP32 -> minerva-hfp daemon (--rx FIFO)
      -> 40 ms chunks -> Gemini Live API (audio/pcm;rate=16000)
  TX: Gemini Live API (24 kHz s16le mono PCM)
      -> 2:3 polyphase anti-aliased FIR resampler (24 kHz -> 16 kHz)
      -> 7.5 ms monotonic frame pacer (240 B/frame) -> minerva-hfp daemon (--tx FIFO)
      -> ESP32 -> BT eSCO -> Phone
"""

from __future__ import annotations

import argparse
import asyncio
import dataclasses
import datetime as dt
import errno
import glob
import json
import math
import os
import re
import shutil
import signal
import struct
import sys
import tempfile
import time
import wave
from pathlib import Path
from typing import Any, Optional

try:
    import numpy as np
except ImportError:  # pragma: no cover - pure-Python fallback exists
    np = None  # type: ignore[assignment]

try:
    from google import genai
    from google.genai import types
except ImportError:  # pragma: no cover - optional for pure-unit tests without google-genai
    genai = None  # type: ignore[assignment]
    types = None  # type: ignore[assignment]

# ---- Protocol & audio constants ---------------------------------------------

PROVIDER_GEMINI = "gemini"
VALID_PROVIDERS = (PROVIDER_GEMINI,)
DEFAULT_PROVIDER = PROVIDER_GEMINI

DEFAULT_MODEL = "gemini-live-1"
DEFAULT_VOICE = "Achernar"

DEFAULT_LANG = "es"
_BASE_DIR = Path(__file__).resolve().parent.parent
DEFAULT_CALLER_NAME = os.environ.get("MINERVA_CALLER_NAME", "")
DEFAULT_PORT = os.environ.get("MINERVA_HFP_PORT", "")
DEFAULT_HFP_BIN = os.environ.get("MINERVA_HFP_BIN", str(_BASE_DIR / "build" / "minerva-hfp"))
DEFAULT_TRANSCRIPT_DIR = os.environ.get(
    "MINERVA_CALL_TRANSCRIPT_DIR", str(_BASE_DIR / "call" / "transcripts")
)
SERIAL_PORT_PATTERNS = (
    "/dev/cu.usbserial-*",
    "/dev/cu.SLAB_USBtoUART*",
    "/dev/cu.wchusbserial*",
    "/dev/ttyUSB*",
)
DEFAULT_CONTROL_DIR = os.environ.get(
    "MINERVA_CALL_CONTROL_DIR", os.path.expanduser("~/.config/minerva-call")
)
DEFAULT_INCOMING_PROMPT_FILE = os.environ.get(
    "MINERVA_INCOMING_PROMPT_FILE",
    os.path.expanduser(
        "~/Library/Application Support/com.kidandcat.minerva/projects/minerva/incoming_call_prompt.md"
    ),
)
DEFAULT_API_KEY_FILE = os.path.expanduser("~/.config/minerva-call/gemini_api_key")

# HFP PCM stream format on minerva-hfp daemon --rx / --tx FIFOs
HFP_RATE_HZ = 16000
GEMINI_OUT_RATE_HZ = 24000
BYTES_PER_SAMPLE = 2  # signed 16-bit little-endian mono

# 120 samples @ 16 kHz = 240 bytes = 7.5 ms (exact mSBC eSCO slot)
TX_FRAME_SAMPLES = 120
TX_FRAME_BYTES = TX_FRAME_SAMPLES * BYTES_PER_SAMPLE  # 240
TX_FRAME_DURATION_S = TX_FRAME_SAMPLES / HFP_RATE_HZ  # 0.0075 s
TX_PREFILL_FRAMES = 14  # 105 ms jitter cushion (ESP32 primes at 97.5 ms / 13 slots, RB holds 512 ms)

# 40 ms chunks to Gemini Live = 640 samples = 1280 bytes (25 WS msgs/sec)
RX_CHUNK_BYTES = 1280

# HFP command packet IDs from core/protocol.kn (for ACK matching)
PKT_CMD_DIAL = 0x02
PKT_CMD_ANSWER = 0x03
PKT_CMD_HANGUP = 0x04
PKT_CMD_DTMF = 0x05
PKT_CMD_CONNECT_AUDIO = 0x07

VALID_DTMF_CHARS = set("0123456789*#ABCD")


# ---- Validation & provider helpers ------------------------------------------


def normalize_provider(raw: str) -> str:
    """Validate and normalize provider name (only 'gemini' is supported)."""
    p = (raw or "").strip().lower()
    if not p:
        return PROVIDER_GEMINI
    if p not in VALID_PROVIDERS:
        raise ValueError(f"Proveedor no soportado: {raw!r}. Solo se soporta 'gemini'.")
    return p


def default_model_for_provider(provider: str = PROVIDER_GEMINI) -> str:
    normalize_provider(provider)
    return os.environ.get("MINERVA_CALL_MODEL", "").strip() or DEFAULT_MODEL


def default_voice_for_provider(provider: str = PROVIDER_GEMINI) -> str:
    normalize_provider(provider)
    return os.environ.get("MINERVA_CALL_VOICE", "").strip() or DEFAULT_VOICE


def detect_serial_port(explicit_port: str = "") -> str:
    """Return explicit/env serial port, or auto-detect the first ESP32 USB-UART device."""
    candidate = explicit_port.strip() or os.environ.get("MINERVA_HFP_PORT", "").strip()
    if candidate:
        return candidate
    for pattern in SERIAL_PORT_PATTERNS:
        matches = sorted(glob.glob(pattern))
        if matches:
            return matches[0]
    return ""


def sanitize_phone_number(raw: str) -> str:
    """Sanitize a phone number to match core/protocol.kn hfp_sanitize_dial_number."""
    s = raw.strip()
    out: list[str] = []
    for ch in s:
        if ch in " \t\r\n-().":
            continue
        if ch == "+":
            if not out:
                out.append(ch)
            else:
                raise ValueError(f"Invalid '+' position in phone number: {raw!r}")
        elif ch.isdigit() or ch in "*#":
            out.append(ch)
        else:
            raise ValueError(f"Invalid character {ch!r} in phone number: {raw!r}")
    digits_only = [c for c in out if c.isdigit() or c in "*#"]
    if not digits_only or len(out) > 64:
        raise ValueError(f"Invalid phone number: {raw!r}")
    return "".join(out)


def sanitize_dtmf_digits(raw: str) -> str:
    """Filter and uppercase valid HFP DTMF characters (0-9, *, #, A-D)."""
    out = [ch.upper() for ch in raw.strip() if ch.upper() in VALID_DTMF_CHARS]
    return "".join(out)


def resolve_api_key(explicit_key: Optional[str] = None) -> str:
    """Resolve Gemini API key from explicit arg, environment, or 0600 config file."""
    if explicit_key and explicit_key.strip():
        return explicit_key.strip()
    for env_var in ("GEMINI_API_KEY", "GOOGLE_API_KEY"):
        val = os.environ.get(env_var, "").strip()
        if val:
            return val
    key_path = Path(DEFAULT_API_KEY_FILE)
    if key_path.is_file():
        val = key_path.read_text(encoding="utf-8").strip()
        if val:
            return val
    raise RuntimeError(
        "No se encontró GEMINI_API_KEY. Pásala en el entorno "
        "(por ejemplo: GEMINI_API_KEY=... minerva-call --to ... --goal ...)."
    )


def resolve_provider_api_key(provider: str = PROVIDER_GEMINI, explicit_key: Optional[str] = None) -> str:
    """Resolve the Gemini API key required by the voice provider."""
    normalize_provider(provider)
    return resolve_api_key(explicit_key)


# ---- 24 kHz -> 16 kHz polyphase anti-aliased FIR resampler ------------------


class Resampler24kTo16k:
    """Stateful streaming 24 kHz -> 16 kHz s16le mono PCM resampler (exact 2:3 ratio).

    Uses a 13-tap-per-phase windowed-sinc polyphase FIR anti-aliasing filter
    (cutoff 7.2 kHz, strong stopband rejection above 8 kHz, exact unity DC gain).
    Preserves filter history, odd-byte alignment, and 3-sample phase across chunks.
    """

    def __init__(self, taps_per_phase: int = 13, cutoff_hz: float = 7200.0) -> None:
        if taps_per_phase < 5 or taps_per_phase % 2 == 0:
            raise ValueError("taps_per_phase must be an odd integer >= 5")
        self.taps = taps_per_phase
        self.half = taps_per_phase // 2  # 6
        h0, h1 = self._build_branches(taps_per_phase, cutoff_hz)
        self._h0_list = h0
        self._h1_list = h1
        if np is not None:
            self._h0_np = np.asarray(h0, dtype=np.float64)
            self._h1_np = np.asarray(h1, dtype=np.float64)
        else:
            self._h0_np = None
            self._h1_np = None
        self.reset()

    @staticmethod
    def _build_branches(taps: int, cutoff_hz: float) -> tuple[list[float], list[float]]:
        half = taps // 2
        fc_24 = cutoff_hz / float(GEMINI_OUT_RATE_HZ)

        def branch(frac: float) -> list[float]:
            coeffs: list[float] = []
            for j in range(taps):
                # Tap j multiplies input[center - half + j], so its offset from
                # desired evaluation point (center + frac) is (j - half - frac).
                d = (j - half) - frac
                if abs(d) < 1e-12:
                    sinc_v = 2.0 * fc_24
                else:
                    sinc_v = math.sin(2.0 * math.pi * fc_24 * d) / (math.pi * d)
                # Symmetric Hann window centered on d = 0 over radius R = half + 1
                radius = float(half + 1)
                w = 0.5 * (1.0 + math.cos(math.pi * d / radius)) if abs(d) < radius else 0.0
                coeffs.append(sinc_v * w)
            total = sum(coeffs)
            return [c / total for c in coeffs]

        return branch(0.0), branch(0.5)

    def reset(self) -> None:
        """Reset streaming state (call on barge-in or new stream)."""
        self._byte_carry = b""
        if np is not None:
            self._history: Any = np.zeros(self.taps, dtype=np.float64)
        else:
            self._history = [0.0] * self.taps
        # Track output evaluation point in half-sample units (step = 3 = 1.5 input samples)
        self._next_half_idx = self.half * 2

    def process(self, pcm24_bytes: bytes) -> bytes:
        """Resample a chunk of 24 kHz s16le mono PCM to 16 kHz s16le mono PCM."""
        if not pcm24_bytes:
            return b""
        data = self._byte_carry + pcm24_bytes
        usable = len(data) - (len(data) % 2)
        self._byte_carry = data[usable:]
        if usable == 0:
            return b""

        if np is not None:
            return self._process_numpy(data[:usable])
        return self._process_pure_python(data[:usable])

    def _process_numpy(self, raw: bytes) -> bytes:
        assert np is not None and self._h0_np is not None and self._h1_np is not None
        new_samples = np.frombuffer(raw, dtype="<i2").astype(np.float64)
        buf = np.concatenate((self._history, new_samples))
        n_total = len(buf)
        max_center = n_total - 1 - self.half
        start_hi = self._next_half_idx
        max_hi = max_center * 2 + 1
        if start_hi > max_hi:
            self._history = buf
            return b""

        positions = np.arange(start_hi, max_hi + 1, 3, dtype=np.int64)
        centers = positions >> 1
        valid_mask = (centers + self.half) < n_total
        positions = positions[valid_mask]
        if len(positions) == 0:
            self._history = buf
            return b""

        centers = positions >> 1
        is_half = (positions & 1) == 1

        offsets = np.arange(-self.half, self.half + 1, dtype=np.int64)
        windows = buf[centers[:, None] + offsets[None, :]]

        out = np.empty(len(positions), dtype=np.float64)
        even_idx = ~is_half
        if np.any(even_idx):
            out[even_idx] = windows[even_idx] @ self._h0_np
        if np.any(is_half):
            out[is_half] = windows[is_half] @ self._h1_np

        next_hi = int(positions[-1]) + 3
        next_center = next_hi >> 1
        drop = max(0, next_center - self.half)
        self._history = buf[drop:].copy()
        self._next_half_idx = next_hi - drop * 2

        clipped = np.clip(np.rint(out), -32768.0, 32767.0).astype("<i2")
        return clipped.tobytes()

    def _process_pure_python(self, raw: bytes) -> bytes:
        count = len(raw) // 2
        new_samples = [float(v) for v in struct.unpack(f"<{count}h", raw)]
        buf: list[float] = list(self._history) + new_samples
        n_total = len(buf)
        out_samples: list[int] = []
        hi = self._next_half_idx
        half = self.half
        taps = self.taps
        h0 = self._h0_list
        h1 = self._h1_list

        while True:
            c = hi >> 1
            if c + half >= n_total:
                break
            coeffs = h1 if (hi & 1) else h0
            base = c - half
            acc = 0.0
            for j in range(taps):
                acc += buf[base + j] * coeffs[j]
            iv = int(round(acc))
            if iv < -32768:
                iv = -32768
            elif iv > 32767:
                iv = 32767
            out_samples.append(iv)
            hi += 3

        next_center = hi >> 1
        drop = max(0, next_center - half)
        self._history = buf[drop:]
        self._next_half_idx = hi - drop * 2
        if not out_samples:
            return b""
        return struct.pack(f"<{len(out_samples)}h", *out_samples)


# ---- TX Frame Buffer (240 B = 7.5 ms frames @ 16 kHz) -----------------------


class TxPacerBuffer:
    """Byte buffer dispensing exact 240-byte (7.5 ms) 16 kHz PCM frames."""

    def __init__(self, frame_bytes: int = TX_FRAME_BYTES) -> None:
        self.frame_bytes = frame_bytes
        self._buf = bytearray()

    def push(self, pcm16: bytes) -> None:
        if pcm16:
            self._buf.extend(pcm16)

    def pop_frame(self) -> Optional[bytes]:
        if len(self._buf) < self.frame_bytes:
            return None
        frame = bytes(self._buf[: self.frame_bytes])
        del self._buf[: self.frame_bytes]
        return frame

    def flush_tail_frame(self) -> None:
        """Pad a trailing partial frame with silence so the last <7.5 ms plays cleanly."""
        rem = len(self._buf) % self.frame_bytes
        if rem > 0:
            self._buf.extend(bytes(self.frame_bytes - rem))

    def clear(self) -> None:
        self._buf.clear()

    def __len__(self) -> int:
        return len(self._buf)

    def frame_count(self) -> int:
        return len(self._buf) // self.frame_bytes

    def buffered_seconds(self) -> float:
        return len(self._buf) / float(HFP_RATE_HZ * BYTES_PER_SAMPLE)


# ---- Transcript recorder ----------------------------------------------------


@dataclasses.dataclass
class TranscriptTurn:
    role: str  # "remote" | "minerva" | "dtmf" | "system"
    text: str
    started_at: str
    offset_s: float


class TranscriptLog:
    """Accumulates streaming input/output transcriptions and saves .md + .json."""

    def __init__(
        self,
        *,
        to_number: str,
        goal: str,
        model: str,
        lang: str,
        caller_name: str,
        provider: str = PROVIDER_GEMINI,
        direction: str = "outbound",
    ) -> None:
        self.to_number = to_number
        self.goal = goal
        self.model = model
        self.lang = lang
        self.caller_name = caller_name
        self.provider = provider
        self.direction = direction
        self.started_utc = dt.datetime.now(dt.timezone.utc)
        self._t0 = time.monotonic()
        self.turns: list[TranscriptTurn] = []
        self.dtmf_sent: list[str] = []

    def append_speech(self, role: str, chunk: str) -> None:
        """Append an incremental transcription fragment for `remote` or `minerva`."""
        if not chunk:
            return
        if self.turns and self.turns[-1].role == role:
            prev = self.turns[-1].text
            if not prev:
                self.turns[-1].text = chunk.lstrip()
            else:
                self.turns[-1].text = prev + chunk
            return
        text = chunk.lstrip()
        if not text:
            return
        now_iso = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
        self.turns.append(
            TranscriptTurn(
                role=role,
                text=text,
                started_at=now_iso,
                offset_s=round(time.monotonic() - self._t0, 2),
            )
        )

    def append_utterance(self, role: str, text: str) -> None:
        """Record a complete spoken utterance for `role`."""
        cleaned = text.strip()
        if not cleaned:
            return
        if self.turns and self.turns[-1].role == role:
            prev = self.turns[-1].text.rstrip()
            self.turns[-1].text = f"{prev} {cleaned}" if prev else cleaned
            return
        now_iso = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
        self.turns.append(
            TranscriptTurn(
                role=role,
                text=cleaned,
                started_at=now_iso,
                offset_s=round(time.monotonic() - self._t0, 2),
            )
        )

    def correct_last_speech(self, role: str, corrected_text: str) -> None:
        """Update the latest turn for `role` after an interruption correction event."""
        cleaned = corrected_text.strip()
        if not cleaned:
            return
        for turn in reversed(self.turns):
            if turn.role == role:
                turn.text = cleaned
                return
        self.append_utterance(role, cleaned)

    def add_event(self, role: str, text: str) -> None:
        now_iso = dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")
        if role == "dtmf":
            self.dtmf_sent.append(text)
        self.turns.append(
            TranscriptTurn(
                role=role,
                text=text,
                started_at=now_iso,
                offset_s=round(time.monotonic() - self._t0, 2),
            )
        )

    def fallback_summary(self, outcome: str) -> str:
        """Produce a short summary if the model did not call hangup(summary=...)."""
        spoken = [t for t in self.turns if t.role in ("remote", "minerva") and t.text.strip()]
        if not spoken:
            return f"Llamada finalizada ({outcome}) sin diálogo transcrito."
        last_lines = " | ".join(f"{t.role}: {t.text.strip()}" for t in spoken[-3:])
        if len(last_lines) > 260:
            last_lines = last_lines[:257] + "..."
        return f"Llamada finalizada ({outcome}). Últimos intercambios: {last_lines}"

    def save(
        self,
        *,
        transcript_dir: str,
        explicit_path: Optional[str],
        outcome: str,
        summary: str,
        duration_s: float,
    ) -> tuple[Path, Path]:
        """Write Markdown and JSON transcript files; returns (md_path, json_path)."""
        if explicit_path:
            md_path = Path(os.path.expanduser(explicit_path))
            md_path.parent.mkdir(parents=True, exist_ok=True)
            json_path = md_path.with_suffix(".json")
        else:
            out_dir = Path(os.path.expanduser(transcript_dir))
            out_dir.mkdir(parents=True, exist_ok=True)
            stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
            safe_num = re.sub(r"[^0-9A-Za-z+]+", "_", self.to_number).strip("_") or "call"
            prefix = f"{stamp}_in_{safe_num}" if self.direction == "incoming" else f"{stamp}_{safe_num}"
            base = out_dir / prefix
            md_path = base.with_suffix(".md")
            json_path = base.with_suffix(".json")

        role_labels = {
            "remote": "Interlocutor",
            "minerva": "Minerva",
            "dtmf": "DTMF",
            "system": "Sistema",
        }
        is_incoming = self.direction == "incoming"
        heading = f"# Llamada entrante — {self.to_number}" if is_incoming else f"# Llamada telefónica — {self.to_number}"
        num_label = "Remitente" if is_incoming else "Número"
        md_lines = [
            heading,
            "",
            f"- **Fecha (UTC):** {self.started_utc.isoformat(timespec='seconds')}",
            f"- **Dirección:** `{self.direction}`",
            f"- **{num_label}:** `{self.to_number}`",
            f"- **Objetivo:** {self.goal}",
            f"- **Proveedor:** `{self.provider}`",
            f"- **Modelo:** `{self.model}`",
            f"- **Idioma:** `{self.lang}`",
            f"- **Resultado:** `{outcome}`",
            f"- **Duración:** {duration_s:.1f} s",
            f"- **DTMF enviados:** `{''.join(self.dtmf_sent) or '(ninguno)'}`",
            "",
            "## Resumen",
            "",
            summary,
            "",
            "## Transcripción",
            "",
        ]
        if not self.turns:
            md_lines.append("_(Sin eventos ni diálogo transcrito)_")
        else:
            for t in self.turns:
                label = role_labels.get(t.role, t.role)
                md_lines.append(f"- **[{t.offset_s:6.1f}s] {label}:** {t.text.strip()}")
        md_lines.append("")
        md_path.write_text("\n".join(md_lines), encoding="utf-8")

        payload = {
            "direction": self.direction,
            "from": self.to_number if self.direction == "incoming" else "",
            "to": self.to_number,
            "goal": self.goal,
            "provider": self.provider,
            "model": self.model,
            "lang": self.lang,
            "caller_name": self.caller_name,
            "started_utc": self.started_utc.isoformat(timespec="seconds"),
            "duration_s": round(duration_s, 2),
            "outcome": outcome,
            "summary": summary,
            "dtmf_sent": self.dtmf_sent,
            "turns": [dataclasses.asdict(t) for t in self.turns],
        }
        json_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        return md_path, json_path


# ---- System prompt & provider tool declarations -----------------------------


def build_system_instruction(
    *,
    goal: str,
    lang: str,
    caller_name: str,
    to_number: str,
    hangup_tool: str = "hangup",
) -> str:
    """Build a concise, natural phone-call system instruction."""
    lang_code = lang.lower().split("-")[0]
    caller = caller_name.strip()
    if lang_code == "en":
        behalf = f"on behalf of {caller}" if caller else "on behalf of your user"
        intro = f"Hello, I'm calling on behalf of {caller}..." if caller else "Hello, I'm Minerva, calling..."
        return (
            f"You are Minerva, an AI voice assistant making a real phone call {behalf} "
            f"to {to_number}.\n"
            f"Goal of this call: {goal}\n\n"
            "Rules for this phone call:\n"
            "1. Speak naturally, concisely, and politely in English, like a real person on the phone. "
            "Keep each turn short (1-2 sentences) so the conversation flows naturally.\n"
            f"2. Briefly introduce yourself when appropriate (e.g., '{intro}'). "
            "Never read markdown, bullet points, or stage directions aloud.\n"
            "3. If an automated phone menu (IVR) asks you to press a key, immediately call the "
            "`send_dtmf(digits)` tool with the required digit(s).\n"
            "4. If you reach voicemail, leave a concise, clear message covering the goal (unless the goal "
            f"cannot be solved via voicemail), then call `{hangup_tool}(summary)`.\n"
            "5. As soon as the goal is completed, clearly declined, or the other person says goodbye, "
            f"say a brief polite goodbye and call `{hangup_tool}(summary)` with a concrete summary of the outcome "
            "(dates, times, confirmation numbers, names, prices, or next steps)."
        )
    lang_note = "en español" if lang_code == "es" else f"en el idioma '{lang}'"
    behalf_es = (
        f"de {caller}, haciendo una llamada telefónica real al número {to_number} en nombre de {caller}"
        if caller
        else f"haciendo una llamada telefónica real al número {to_number}"
    )
    intro_es = f"Hola, llamo en nombre de {caller}..." if caller else "Hola, soy Minerva..."
    return (
        "RESPOND IN SPANISH (SPAIN). YOU MUST SPEAK UNMISTAKABLY IN PENINSULAR CASTELLANO ACCENT "
        f"(España, pronunciación y vocabulario de España, nunca acento latinoamericano). "
        f"Eres Minerva, asistente de voz {behalf_es}.\n"
        f"Objetivo de la llamada: {goal}\n\n"
        "Reglas para la llamada:\n"
        f"1. Habla {lang_note}, de forma natural, educada, clara y breve, como en una llamada telefónica real. "
        "Usa frases cortas (1 o 2 frases por turno) y deja hablar a la otra persona.\n"
        f"2. Preséntate brevemente cuando proceda (por ejemplo: '{intro_es}'). "
        "Nunca pronuncies formato markdown, listas ni acotaciones.\n"
        "3. Si salta una centralita o menú automático (IVR) que pide pulsar teclas, llama de inmediato a la "
        "herramienta `send_dtmf(digits)` con los dígitos necesarios.\n"
        "4. Si salta el buzón de voz, deja un mensaje breve y claro con el objetivo si tiene sentido, "
        f"despídete y llama a `{hangup_tool}(summary)`.\n"
        "5. En cuanto cumplas el objetivo, te digan que no es posible, o la otra persona se despida, "
        f"despídete brevemente con educación y llama a `{hangup_tool}(summary)` incluyendo un resumen concreto "
        "(fechas, horas, nombres, confirmaciones, importes o siguientes pasos)."
    )


_FIRST_MESSAGE_RE = re.compile(
    r"<!--\s*first_message\s*:\s*(.+?)\s*-->",
    re.IGNORECASE | re.DOTALL,
)
_HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)


def default_incoming_first_message(lang: str = DEFAULT_LANG, caller_name: str = "") -> str:
    """Default initial greeting spoken when answering an incoming phone call."""
    lang_code = (lang or DEFAULT_LANG).lower().split("-")[0]
    owner = caller_name.strip()
    if lang_code == "en":
        if owner:
            return f"Hello, this is Minerva, {owner}'s assistant. How can I help you?"
        return "Hello, this is Minerva. How can I help you?"
    if owner:
        return f"Hola, buenas, soy Minerva, la asistente de {owner}. ¿En qué puedo ayudarte?"
    return "Hola, buenas, soy Minerva. ¿En qué puedo ayudarte?"


def default_incoming_prompt_text(lang: str = DEFAULT_LANG, caller_name: str = "") -> str:
    """Fallback incoming-call instructions when no prompt file is configured or found."""
    lang_code = (lang or DEFAULT_LANG).lower().split("-")[0]
    owner = caller_name.strip()
    if lang_code == "en":
        role = f"Minerva, {owner}'s voice assistant" if owner else "Minerva, a voice assistant"
        return (
            f"You are {role}, answering an incoming phone call.\n"
            "Speak politely, concisely, and naturally in English (1-2 short sentences per turn).\n"
            "Take a clear message (caller name, reason for calling, contact details, and whether "
            "they would like a callback). Never share private data or commit to payments or "
            "appointments without explicit permission."
        )
    role = f"Minerva, la asistente de voz de {owner}" if owner else "Minerva, asistente de voz"
    return (
        "RESPOND IN SPANISH (SPAIN). YOU MUST SPEAK UNMISTAKABLY IN PENINSULAR CASTELLANO ACCENT "
        "(España, pronunciación y vocabulario de España, nunca acento latinoamericano).\n"
        f"Eres {role} y estás contestando una llamada telefónica entrante.\n"
        "Habla con tono amable, natural y profesional en frases cortas (1 o 2 frases por turno).\n"
        "Recoge el recado con claridad (nombre, motivo de la llamada, datos de contacto y si desea "
        "que le devuelvan la llamada). Nunca des datos privados ni comprometas pagos ni citas sin permiso."
    )


def load_incoming_prompt(
    prompt_file: Optional[str],
    *,
    lang: str = DEFAULT_LANG,
    caller_number: str = "",
    caller_name: str = "",
    hangup_tool: str = "hangup",
    explicit_first_message: str = "",
) -> tuple[str, str]:
    """Read incoming-call system prompt fresh from disk and build runtime instruction + greeting.

    Supports an optional `<!-- first_message: ... -->` directive inside the Markdown prompt file.
    Reloaded on every incoming call so edits take effect immediately without restarting `--listen`.
    """
    raw_text = ""
    if prompt_file:
        p = Path(os.path.expanduser(prompt_file))
        if p.is_file():
            raw_text = p.read_text(encoding="utf-8")

    first_message = (explicit_first_message or "").strip()
    if not first_message and raw_text:
        m = _FIRST_MESSAGE_RE.search(raw_text)
        if m:
            first_message = " ".join(m.group(1).split()).strip()
    if not first_message:
        first_message = default_incoming_first_message(lang=lang, caller_name=caller_name)

    body = _HTML_COMMENT_RE.sub("", raw_text).strip() if raw_text else ""
    if not body:
        body = default_incoming_prompt_text(lang=lang, caller_name=caller_name)

    lang_code = (lang or DEFAULT_LANG).lower().split("-")[0]
    now_local = dt.datetime.now().strftime("%Y-%m-%d %H:%M")
    caller_display = caller_number.strip() or ("unknown" if lang_code == "en" else "desconocido")

    if lang_code == "en":
        runtime_footer = (
            "\n\n---\n"
            f"Incoming call context: caller ID is {caller_display}; local time is {now_local}.\n"
            "Phone call rules:\n"
            "- Never read markdown formatting, headings, or bullet markers aloud.\n"
            "- Keep each turn brief (1-2 natural sentences).\n"
            "- If an automated system asks you to press keys, call `send_dtmf(digits)`.\n"
            f"- When the call is finished or the caller says goodbye, say a brief polite goodbye and "
            f"immediately call `{hangup_tool}(summary)` with a structured summary (who called, reason, "
            "contact info, and next steps)."
        )
    else:
        accent_header = (
            "RESPOND IN SPANISH (SPAIN). YOU MUST SPEAK UNMISTAKABLY IN PENINSULAR CASTELLANO ACCENT "
            "(España, pronunciación y vocabulario de España, nunca acento latinoamericano).\n\n"
            if "PENINSULAR CASTELLANO" not in body.upper()
            else ""
        )
        body = f"{accent_header}{body}"
        runtime_footer = (
            "\n\n---\n"
            f"Contexto de esta llamada entrante: identificador del llamante `{caller_display}`; "
            f"fecha y hora local {now_local}.\n"
            "Reglas técnicas de la llamada:\n"
            "- Nunca pronuncies formato markdown, encabezados, asteriscos ni guiones.\n"
            "- Mantén cada turno breve (1 o 2 frases naturales).\n"
            "- Si necesitas pulsar teclas DTMF, llama a `send_dtmf(digits)`.\n"
            f"- En cuanto termine la conversación o la otra persona se despida, despídete brevemente y "
            f"llama de inmediato a `{hangup_tool}(summary)` con un resumen concreto (quién llamó, motivo, "
            "datos recogidos y siguientes pasos)."
        )

    return body + runtime_footer, first_message


def build_live_tools() -> list[Any]:
    """Declare non-blocking phone control tools for Gemini Live."""
    if types is None:
        raise RuntimeError("El paquete google-genai no está instalado; instálalo para usar Gemini Live.")
    send_dtmf_decl = types.FunctionDeclaration(
        name="send_dtmf",
        description=(
            "Press telephone keypad DTMF tones (0-9, *, #, A-D) on the active call, "
            "for navigating automated IVR menus or entering extensions."
        ),
        behavior="NON_BLOCKING",
        parameters={
            "type": "OBJECT",
            "properties": {
                "digits": {
                    "type": "STRING",
                    "description": "DTMF digits to send in order, e.g. '1' or '204#'.",
                }
            },
            "required": ["digits"],
        },
    )
    hangup_decl = types.FunctionDeclaration(
        name="hangup",
        description=(
            "End the phone call once the goal is completed, cannot be completed, "
            "or the other party has said goodbye. Always say a brief goodbye right before or with this call."
        ),
        behavior="NON_BLOCKING",
        parameters={
            "type": "OBJECT",
            "properties": {
                "summary": {
                    "type": "STRING",
                    "description": (
                        "Concise summary of the call outcome in the call language, "
                        "including key details such as times, confirmations, or next steps."
                    ),
                }
            },
            "required": ["summary"],
        },
    )
    return [types.Tool(function_declarations=[send_dtmf_decl, hangup_decl])]


# ---- HFP Daemon Subprocess + FIFO Bridge ------------------------------------


class HfpDaemonBridge:
    """Async controller for `minerva-hfp daemon --rx <fifo> --tx <fifo>`."""

    def __init__(
        self,
        *,
        hfp_bin: str = DEFAULT_HFP_BIN,
        port: str = DEFAULT_PORT,
        show_logs: bool = False,
        log_fn: Any = None,
    ) -> None:
        self.hfp_bin = os.path.expanduser(hfp_bin)
        self.port = port
        self.show_logs = show_logs
        self._log = log_fn or (lambda msg: print(msg, file=sys.stderr, flush=True))

        self._tmpdir: Optional[str] = None
        self._rx_path: Optional[str] = None
        self._tx_path: Optional[str] = None
        self._rx_fd: int = -1
        self._tx_fd: int = -1
        self._proc: Optional[asyncio.subprocess.Process] = None
        self._stdout_task: Optional[asyncio.Task[None]] = None
        self._stderr_task: Optional[asyncio.Task[None]] = None
        self._loop: Optional[asyncio.AbstractEventLoop] = None

        # Live HFP state updated from NDJSON events
        self.bt_state: str = "unknown"
        self.peer_mac: str = ""
        self.call_state: str = "idle"
        self.caller_clip: str = ""
        self.audio_state: str = "disconnected"
        self.rate_hz: int = 0
        self.last_status: dict[str, Any] = {}

        # Events & queues
        self.status_evt = asyncio.Event()
        self.pong_evt = asyncio.Event()
        self.incoming_ring_evt = asyncio.Event()
        self.clip_evt = asyncio.Event()
        self.call_dialing_evt = asyncio.Event()
        self.call_active_evt = asyncio.Event()
        self.call_ended_evt = asyncio.Event()
        self.audio_open_evt = asyncio.Event()
        self.bt_connected_evt = asyncio.Event()
        self.bt_disconnected_evt = asyncio.Event()
        self.daemon_exited_evt = asyncio.Event()

        self._ack_waiters: dict[int, asyncio.Future[str]] = {}
        self.rx_queue: asyncio.Queue[bytes] = asyncio.Queue(maxsize=256)
        self.rx_forward_enabled: bool = False
        self.rx_bytes_total: int = 0
        self.tx_bytes_total: int = 0

    @property
    def is_audio_open(self) -> bool:
        return self.audio_state in ("msbc_16k", "cvsd_8k")

    async def start(self) -> None:
        if not os.path.isfile(self.hfp_bin):
            raise FileNotFoundError(f"No se encontró el binario minerva-hfp en {self.hfp_bin}")

        self._loop = asyncio.get_running_loop()
        self._tmpdir = tempfile.mkdtemp(prefix="minerva-call-")
        self._rx_path = os.path.join(self._tmpdir, "rx.pcm")
        self._tx_path = os.path.join(self._tmpdir, "tx.pcm")
        os.mkfifo(self._rx_path, 0o600)
        os.mkfifo(self._tx_path, 0o600)

        # Open both FIFOs O_RDWR | O_NONBLOCK BEFORE launching daemon so daemon's
        # blocking open() on --rx (O_WRONLY) and --tx (O_RDONLY) never deadlocks.
        self._rx_fd = os.open(self._rx_path, os.O_RDWR | os.O_NONBLOCK)
        self._tx_fd = os.open(self._tx_path, os.O_RDWR | os.O_NONBLOCK)

        self._loop.add_reader(self._rx_fd, self._on_rx_readable)

        port = detect_serial_port(self.port)
        if not port:
            raise RuntimeError(
                "No se encontró ningún puerto serie ESP32 (/dev/cu.usbserial-*). "
                "Conecta la placa o pasa --port / MINERVA_HFP_PORT."
            )
        args = [self.hfp_bin, "--port", port]
        if self.show_logs:
            args.append("--logs")
        args.extend(["daemon", "--rx", self._rx_path, "--tx", self._tx_path])

        self._proc = await asyncio.create_subprocess_exec(
            *args,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        self._stdout_task = asyncio.create_task(self._read_stdout_loop(), name="hfp-stdout")
        self._stderr_task = asyncio.create_task(self._read_stderr_loop(), name="hfp-stderr")

    def _on_rx_readable(self) -> None:
        if self._rx_fd < 0:
            return
        while True:
            try:
                chunk = os.read(self._rx_fd, 4096)
            except BlockingIOError:
                break
            except OSError:
                break
            if not chunk:
                break
            self.rx_bytes_total += len(chunk)
            if not self.rx_forward_enabled:
                continue
            try:
                self.rx_queue.put_nowait(chunk)
            except asyncio.QueueFull:
                try:
                    self.rx_queue.get_nowait()
                except asyncio.QueueEmpty:
                    pass
                try:
                    self.rx_queue.put_nowait(chunk)
                except asyncio.QueueFull:
                    pass

    def write_tx_frame(self, pcm16_frame: bytes) -> bool:
        """Write one 240-byte (7.5 ms) 16 kHz PCM frame into the non-blocking TX FIFO."""
        if self._tx_fd < 0 or not pcm16_frame:
            return False
        try:
            n = os.write(self._tx_fd, pcm16_frame)
            self.tx_bytes_total += n
            return n == len(pcm16_frame)
        except OSError as exc:
            if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                return False
            return False

    async def _read_stderr_loop(self) -> None:
        assert self._proc and self._proc.stderr
        while True:
            line = await self._proc.stderr.readline()
            if not line:
                break
            text = line.decode("utf-8", errors="replace").strip()
            if text:
                self._log(f"[hfp-stderr] {text}")

    async def _read_stdout_loop(self) -> None:
        assert self._proc and self._proc.stdout
        try:
            while True:
                raw = await self._proc.stdout.readline()
                if not raw:
                    break
                text = raw.decode("utf-8", errors="replace").strip()
                if not text:
                    continue
                try:
                    evt = json.loads(text)
                except json.JSONDecodeError:
                    self._log(f"[hfp-raw] {text}")
                    continue
                self._handle_event(evt)
        finally:
            self.daemon_exited_evt.set()
            for fut in self._ack_waiters.values():
                if not fut.done():
                    fut.set_result("daemon_exited")
            self._ack_waiters.clear()

    def _handle_event(self, evt: dict[str, Any]) -> None:
        kind = evt.get("event", "")
        if kind == "status":
            self.last_status = evt
            self.bt_state = str(evt.get("bt", "unknown"))
            self.peer_mac = str(evt.get("peer_mac", ""))
            self.call_state = str(evt.get("call", "idle"))
            clip = str(evt.get("clip", "") or "").strip()
            if clip:
                self.caller_clip = clip
                self.clip_evt.set()
            elif self.call_state == "idle":
                self.caller_clip = ""
            self.audio_state = str(evt.get("audio", "disconnected"))
            self.rate_hz = int(evt.get("rate_hz", 0) or 0)
            if self.bt_state == "slc_connected":
                self.bt_disconnected_evt.clear()
                self.bt_connected_evt.set()
            if self.call_state == "incoming":
                self.incoming_ring_evt.set()
            if self.call_state == "active":
                self.call_active_evt.set()
            if self.is_audio_open:
                self.audio_open_evt.set()
            self.status_evt.set()
        elif kind == "pong":
            self.pong_evt.set()
        elif kind == "ack":
            cmd_id = int(evt.get("cmd", -1))
            status = str(evt.get("status", "unknown"))
            fut = self._ack_waiters.pop(cmd_id, None)
            if fut and not fut.done():
                fut.set_result(status)
        elif kind == "ring":
            if self.call_state not in ("active", "dialing"):
                self.call_state = "incoming"
                self.incoming_ring_evt.set()
                self._log("[hfp] Llamada entrante (ring)")
        elif kind == "clip":
            num = str(evt.get("number", "") or "").strip()
            if num:
                self.caller_clip = num
                self.clip_evt.set()
                self._log(f"[hfp] Identificador de llamada (CLIP): {num}")
        elif kind == "call_dialing":
            self.call_state = "dialing"
            self.call_dialing_evt.set()
            self._log("[hfp] Marcando (call_dialing)...")
        elif kind == "call_active":
            self.call_state = "active"
            self.call_active_evt.set()
            self._log("[hfp] Llamada contestada (call_active)")
        elif kind == "call_ended":
            self.call_state = "idle"
            self.caller_clip = ""
            self.incoming_ring_evt.clear()
            self.clip_evt.clear()
            self.call_ended_evt.set()
            self._log("[hfp] Llamada terminada (call_ended)")
        elif kind == "audio_state":
            self.audio_state = str(evt.get("state", "disconnected"))
            self.rate_hz = int(evt.get("rate_hz", 0) or 0)
            if self.is_audio_open:
                self.audio_open_evt.set()
                self._log(f"[hfp] Audio SCO abierto: {self.audio_state} ({self.rate_hz} Hz)")
            else:
                self.audio_open_evt.clear()
                self._log(f"[hfp] Audio SCO: {self.audio_state}")
        elif kind == "bt_connected":
            self.bt_state = "slc_connected"
            self.peer_mac = str(evt.get("mac", ""))
            self.bt_disconnected_evt.clear()
            self.bt_connected_evt.set()
            self._log(f"[hfp] BT conectado: {self.peer_mac}")
        elif kind == "bt_disconnected":
            self.bt_state = "disconnected"
            self.audio_state = "disconnected"
            self.audio_open_evt.clear()
            self.bt_disconnected_evt.set()
            self._log("[hfp] BT desconectado")
        elif kind == "log":
            if self.show_logs:
                self._log(f"[esp32] {evt.get('msg', '')}")
        elif kind == "error":
            self._log(f"[hfp-error] {evt.get('msg', '')}")

    async def send_command(self, line: str) -> None:
        if not self._proc or not self._proc.stdin or self._proc.returncode is not None:
            raise RuntimeError("minerva-hfp daemon no está en ejecución")
        self._proc.stdin.write((line.rstrip("\r\n") + "\n").encode("utf-8"))
        await self._proc.stdin.drain()

    async def send_and_wait_ack(self, line: str, cmd_id: int, timeout_s: float = 3.0) -> str:
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[str] = loop.create_future()
        self._ack_waiters[cmd_id] = fut
        await self.send_command(line)
        try:
            return await asyncio.wait_for(fut, timeout=timeout_s)
        except asyncio.TimeoutError:
            self._ack_waiters.pop(cmd_id, None)
            return "timeout"

    async def query_status(self, timeout_s: float = 3.0) -> dict[str, Any]:
        self.status_evt.clear()
        await self.send_command("STATUS")
        await asyncio.wait_for(self.status_evt.wait(), timeout=timeout_s)
        return dict(self.last_status)

    async def wait_initial_status(self, timeout_s: float = 3.0) -> dict[str, Any]:
        try:
            await asyncio.wait_for(self.status_evt.wait(), timeout=timeout_s)
            return dict(self.last_status)
        except asyncio.TimeoutError:
            return await self.query_status(timeout_s=timeout_s)

    async def ping(self, timeout_s: float = 2.0) -> float:
        self.pong_evt.clear()
        t0 = time.monotonic()
        await self.send_command("PING")
        await asyncio.wait_for(self.pong_evt.wait(), timeout=timeout_s)
        return (time.monotonic() - t0) * 1000.0

    def drain_rx_queue(self) -> None:
        """Discard any buffered RX audio chunks before starting a new call."""
        while True:
            try:
                self.rx_queue.get_nowait()
            except asyncio.QueueEmpty:
                break

    def reset_call_events(self) -> None:
        """Reset per-call events between consecutive calls in --listen mode."""
        self.rx_forward_enabled = False
        self.drain_rx_queue()
        self.incoming_ring_evt.clear()
        self.clip_evt.clear()
        self.call_dialing_evt.clear()
        self.call_active_evt.clear()
        self.call_ended_evt.clear()
        if self.call_state == "idle":
            self.caller_clip = ""

    async def dial(self, number: str) -> str:
        clean = sanitize_phone_number(number)
        self.call_dialing_evt.clear()
        self.call_active_evt.clear()
        self.call_ended_evt.clear()
        return await self.send_and_wait_ack(f"DIAL {clean}", PKT_CMD_DIAL, timeout_s=4.0)

    async def answer(self) -> str:
        self.call_active_evt.clear()
        self.call_ended_evt.clear()
        return await self.send_and_wait_ack("ANSWER", PKT_CMD_ANSWER, timeout_s=4.0)

    async def connect_audio(self) -> str:
        return await self.send_and_wait_ack("AUDIO_ON", PKT_CMD_CONNECT_AUDIO, timeout_s=3.0)

    async def send_dtmf(self, digits: str, spacing_s: float = 0.25) -> str:
        clean = sanitize_dtmf_digits(digits)
        if not clean:
            return ""
        sent: list[str] = []
        for idx, ch in enumerate(clean):
            st = await self.send_and_wait_ack(f"DTMF {ch}", PKT_CMD_DTMF, timeout_s=2.5)
            if st == "ok":
                sent.append(ch)
            else:
                self._log(f"[hfp] DTMF {ch!r} devolvió {st}")
            if idx + 1 < len(clean):
                await asyncio.sleep(spacing_s)
        return "".join(sent)

    async def hangup(self) -> str:
        return await self.send_and_wait_ack("HANGUP", PKT_CMD_HANGUP, timeout_s=3.0)

    async def close(self, *, force_hangup: bool = False) -> None:
        self.rx_forward_enabled = False
        if self._proc and self._proc.returncode is None:
            if force_hangup and self.call_state != "idle":
                try:
                    await self.hangup()
                    await asyncio.sleep(0.35)
                except Exception:
                    pass
            try:
                await self.send_command("QUIT")
            except Exception:
                pass
            try:
                await asyncio.wait_for(self._proc.wait(), timeout=2.5)
            except asyncio.TimeoutError:
                self._proc.terminate()
                try:
                    await asyncio.wait_for(self._proc.wait(), timeout=1.5)
                except asyncio.TimeoutError:
                    self._proc.kill()

        for task in (self._stdout_task, self._stderr_task):
            if task and not task.done():
                task.cancel()
                try:
                    await task
                except asyncio.CancelledError:
                    pass

        if self._loop and self._rx_fd >= 0:
            try:
                self._loop.remove_reader(self._rx_fd)
            except Exception:
                pass
        for fd_attr in ("_rx_fd", "_tx_fd"):
            fd = getattr(self, fd_attr)
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
                setattr(self, fd_attr, -1)

        if self._tmpdir and os.path.isdir(self._tmpdir):
            shutil.rmtree(self._tmpdir, ignore_errors=True)
            self._tmpdir = None


# ---- Optional WAV debug recorder --------------------------------------------


class WavTap:
    """Optional 16 kHz mono WAV recorder when --save-audio is passed."""

    def __init__(self, path: Optional[Path], rate_hz: int = HFP_RATE_HZ) -> None:
        self._wf: Optional[wave.Wave_write] = None
        if path is not None:
            path.parent.mkdir(parents=True, exist_ok=True)
            wf = wave.open(str(path), "wb")
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(rate_hz)
            self._wf = wf

    def write(self, pcm: bytes) -> None:
        if self._wf and pcm:
            self._wf.writeframes(pcm)

    def close(self) -> None:
        if self._wf:
            self._wf.close()
            self._wf = None


# ---- Call Runner (Gemini Live <-> HFP Bridge) -------------------------------


@dataclasses.dataclass
class CallConfig:
    to_number: str
    goal: str
    lang: str = DEFAULT_LANG
    max_seconds: int = 300
    ring_timeout: int = 45
    provider: str = PROVIDER_GEMINI
    model: str = ""
    voice: str = ""
    caller_name: str = DEFAULT_CALLER_NAME
    port: str = DEFAULT_PORT
    hfp_bin: str = DEFAULT_HFP_BIN
    transcript_dir: str = DEFAULT_TRANSCRIPT_DIR
    transcript_path: Optional[str] = None
    save_audio: bool = False
    show_logs: bool = False
    as_json: bool = False
    api_key: Optional[str] = None
    direction: str = "outbound"
    system_prompt: Optional[str] = None
    first_message: str = ""
    control_dir: str = DEFAULT_CONTROL_DIR

    def __post_init__(self) -> None:
        self.provider = normalize_provider(self.provider)
        if not self.model:
            self.model = default_model_for_provider(self.provider)
        if not self.voice:
            self.voice = default_voice_for_provider(self.provider)


class MinervaCallRunner:
    """Orchestrates a single outbound or incoming phone call bridged to Gemini Live."""

    def __init__(
        self,
        cfg: CallConfig,
        *,
        hfp: Optional[HfpDaemonBridge] = None,
    ) -> None:
        self.cfg = cfg
        self.resampler = Resampler24kTo16k()
        self.tx_buf = TxPacerBuffer()
        self.transcript = TranscriptLog(
            to_number=cfg.to_number,
            goal=cfg.goal,
            model=cfg.model,
            lang=cfg.lang,
            caller_name=cfg.caller_name,
            provider=cfg.provider,
            direction=cfg.direction,
        )
        self._owns_hfp = hfp is None
        self.hfp = hfp or HfpDaemonBridge(
            hfp_bin=cfg.hfp_bin,
            port=cfg.port,
            show_logs=cfg.show_logs,
            log_fn=self._log,
        )
        self._rx_bytes_start: int = self.hfp.rx_bytes_total
        self._tx_bytes_start: int = self.hfp.tx_bytes_total
        self._stop_evt = asyncio.Event()
        self._hangup_requested_evt = asyncio.Event()
        self._hangup_summary: Optional[str] = None
        self._outcome: str = "completed"
        self._first_activity_evt = asyncio.Event()
        self._call_answered_at: Optional[float] = None
        self._tx_pushed_bytes: int = 0
        self._tx_pushed_at_hangup: int = 0
        self._tx_last_push_t: float = 0.0
        self._rx_wav: Optional[WavTap] = None
        self._tx_wav: Optional[WavTap] = None

    def _log(self, msg: str) -> None:
        ts = dt.datetime.now().strftime("%H:%M:%S")
        print(f"[{ts}] {msg}", file=sys.stderr, flush=True)

    def _push_tx_pcm16(self, pcm16: bytes) -> None:
        if not pcm16:
            return
        self.tx_buf.push(pcm16)
        self._tx_pushed_bytes += len(pcm16)
        self._tx_last_push_t = time.monotonic()
        if self._tx_wav:
            self._tx_wav.write(pcm16)

    def _build_live_config(self) -> Any:
        if types is None:
            raise RuntimeError("El paquete google-genai no está instalado; instálalo para usar Gemini Live.")
        system_text = (
            self.cfg.system_prompt
            if self.cfg.system_prompt
            else build_system_instruction(
                goal=self.cfg.goal,
                lang=self.cfg.lang,
                caller_name=self.cfg.caller_name,
                to_number=self.cfg.to_number,
                hangup_tool="hangup",
            )
        )
        return types.LiveConnectConfig(
            response_modalities=[types.Modality.AUDIO],
            system_instruction=types.Content(parts=[types.Part(text=system_text)]),
            speech_config=types.SpeechConfig(
                voice_config=types.VoiceConfig(
                    prebuilt_voice_config=types.PrebuiltVoiceConfig(voice_name=self.cfg.voice)
                )
            ),
            input_audio_transcription=types.AudioTranscriptionConfig(),
            output_audio_transcription=types.AudioTranscriptionConfig(),
            context_window_compression=types.ContextWindowCompressionConfig(
                sliding_window=types.SlidingWindow()
            ),
            tools=build_live_tools(),
        )

    async def run_preflight_check(self) -> dict[str, Any]:
        """Verify HFP bridge hardware + Gemini Live connectivity WITHOUT dialing."""
        api_key = resolve_api_key(self.cfg.api_key)
        paused_listener_pid = await _pause_external_listener(self.cfg.control_dir, log_fn=self._log)
        try:
            await self.hfp.start()
            try:
                st = await self.hfp.wait_initial_status(timeout_s=4.0)
                ping_ms = await self.hfp.ping(timeout_s=2.0)
            finally:
                await self.hfp.close(force_hangup=False)
        finally:
            _resume_external_listener(paused_listener_pid, log_fn=self._log)

        ready = st.get("bt") == "slc_connected" and st.get("call") == "idle"
        base_res: dict[str, Any] = {
            "ok": ready,
            "provider": self.cfg.provider,
            "bt": st.get("bt"),
            "peer_mac": st.get("peer_mac"),
            "call": st.get("call"),
            "signal": st.get("signal"),
            "battery": st.get("battery"),
            "hfp_ping_ms": round(ping_ms, 2),
        }

        if genai is None:
            raise RuntimeError("El paquete google-genai no está instalado; instálalo para usar Gemini Live.")
        client = genai.Client(api_key=api_key)
        live_cfg = self._build_live_config()
        t0 = time.monotonic()
        async with client.aio.live.connect(model=self.cfg.model, config=live_cfg):
            live_connect_ms = (time.monotonic() - t0) * 1000.0
        base_res.update(
            {
                "gemini_model": self.cfg.model,
                "gemini_live_connect_ms": round(live_connect_ms, 1),
            }
        )
        return base_res

    async def _ensure_sco_audio_open(self) -> None:
        if not self.hfp.is_audio_open:
            try:
                await asyncio.wait_for(self.hfp.audio_open_evt.wait(), timeout=1.5)
            except asyncio.TimeoutError:
                self._log("SCO aún no abierto tras contestar; enviando AUDIO_ON...")
                await self.hfp.connect_audio()
                try:
                    await asyncio.wait_for(self.hfp.audio_open_evt.wait(), timeout=3.5)
                except asyncio.TimeoutError:
                    self._log("Aviso: continuando sin confirmación explícita de AUDIO_STATE.")

    async def _run_gemini_call_session(self, api_key: str) -> None:
        if genai is None:
            raise RuntimeError("El paquete google-genai no está instalado; instálalo para usar Gemini Live.")
        client = genai.Client(api_key=api_key)
        live_cfg = self._build_live_config()
        self._log(f"Conectando a Gemini Live ({self.cfg.model}, voz={self.cfg.voice})...")
        t_live = time.monotonic()

        async with client.aio.live.connect(model=self.cfg.model, config=live_cfg) as session:
            live_ms = (time.monotonic() - t_live) * 1000.0
            self._log(f"Gemini Live conectado en {live_ms:.0f} ms.")
            await self._ensure_sco_audio_open()

            self.resampler.reset()
            self.tx_buf.clear()
            self.hfp.drain_rx_queue()
            self._tx_pushed_bytes = 0
            self.hfp.rx_forward_enabled = True
            self._log(
                f"Audio bidireccional activo (SCO={self.hfp.audio_state} "
                f"{self.hfp.rate_hz} Hz, límite={self.cfg.max_seconds}s)"
            )
            await self._run_active_session_loops(session)

    async def run_call(self) -> dict[str, Any]:
        api_key = resolve_api_key(self.cfg.api_key)
        clean_number = sanitize_phone_number(self.cfg.to_number)
        self.cfg.to_number = clean_number
        self.transcript.to_number = clean_number

        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, self._on_signal, sig)
            except NotImplementedError:
                pass

        t_start = time.monotonic()
        dialed = False

        if self.cfg.save_audio:
            stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
            tdir = Path(os.path.expanduser(self.cfg.transcript_dir))
            self._rx_wav = WavTap(tdir / f"{stamp}_rx_16k.wav")
            self._tx_wav = WavTap(tdir / f"{stamp}_tx_16k.wav")

        paused_listener_pid = await _pause_external_listener(self.cfg.control_dir, log_fn=self._log)
        try:
            # 1) Start minerva-hfp daemon and verify phone Bluetooth HFP SLC is up
            await self.hfp.start()
            st = await self.hfp.wait_initial_status(timeout_s=4.0)
            bt = st.get("bt")
            call_st = st.get("call")
            if bt != "slc_connected":
                self._outcome = "bt_not_connected"
                raise RuntimeError(
                    f"El teléfono no está conectado por HFP (estado BT: {bt}). "
                    "Conecta 'Minerva Phone' en Bluetooth antes de llamar."
                )
            if call_st != "idle":
                self._outcome = "line_busy"
                raise RuntimeError(f"Ya hay una llamada en curso en el teléfono (estado: {call_st}).")

            self._log(f"HFP listo: {bt} (peer {st.get('peer_mac')}, señal={st.get('signal')})")

            # 2) Dial first, wait for answer + SCO audio, THEN open the live voice session
            #    (avoids keeping an idle WebSocket open while the phone rings).
            self._log(f"Marcando {clean_number}...")
            self.transcript.add_event("system", f"Marcando {clean_number}")

            ack = await self.hfp.dial(clean_number)
            if ack != "ok":
                self._outcome = f"dial_failed_{ack}"
                raise RuntimeError(f"Error al marcar {clean_number}: ACK={ack}")
            dialed = True

            # 3) Wait for call answer (call_active), remote reject/end, or ring timeout
            answered = await self._wait_for_answer()
            if not answered:
                return self._finalize_result(t_start)

            self._call_answered_at = time.monotonic()
            self.transcript.add_event("system", "Llamada contestada")

            # 4) Connect Gemini Live and bridge bidirectional audio
            try:
                await self._run_gemini_call_session(api_key)
            finally:
                self.hfp.rx_forward_enabled = False
                if dialed and self.hfp.call_state != "idle":
                    self._log("Colgando llamada (HANGUP)...")
                    await self.hfp.hangup()
                    dialed = False
                    try:
                        await asyncio.wait_for(self.hfp.call_ended_evt.wait(), timeout=2.5)
                    except asyncio.TimeoutError:
                        pass

            return self._finalize_result(t_start)
        finally:
            if self._rx_wav:
                self._rx_wav.close()
            if self._tx_wav:
                self._tx_wav.close()
            if self._owns_hfp:
                await self.hfp.close(force_hangup=dialed)
            _resume_external_listener(paused_listener_pid, log_fn=self._log)

    async def run_answered_incoming_call(
        self,
        *,
        api_key: str,
    ) -> dict[str, Any]:
        """Bridge an already-answered incoming call using the shared HfpDaemonBridge."""
        t_start = time.monotonic()
        self._call_answered_at = t_start
        self._rx_bytes_start = self.hfp.rx_bytes_total
        self._tx_bytes_start = self.hfp.tx_bytes_total
        self.transcript.add_event("system", f"Llamada entrante contestada ({self.cfg.to_number})")

        if self.cfg.save_audio:
            stamp = dt.datetime.now().strftime("%Y%m%d_%H%M%S")
            tdir = Path(os.path.expanduser(self.cfg.transcript_dir))
            self._rx_wav = WavTap(tdir / f"{stamp}_in_rx_16k.wav")
            self._tx_wav = WavTap(tdir / f"{stamp}_in_tx_16k.wav")

        try:
            await self._run_gemini_call_session(api_key)
        except Exception as exc:
            if self._outcome == "completed":
                self._outcome = "error"
            self.transcript.add_event("system", f"Error en sesión de voz: {exc}")
            self._log(f"Error en llamada entrante: {type(exc).__name__}: {exc}")
        finally:
            self.hfp.rx_forward_enabled = False
            if self.hfp.call_state != "idle":
                self._log("Colgando llamada entrante (HANGUP)...")
                try:
                    await self.hfp.hangup()
                    await asyncio.wait_for(self.hfp.call_ended_evt.wait(), timeout=2.5)
                except Exception:
                    pass
            if self._rx_wav:
                self._rx_wav.close()
            if self._tx_wav:
                self._tx_wav.close()

        return self._finalize_result(t_start)

    def _on_signal(self, sig: signal.Signals) -> None:
        self._log(f"Señal recibida ({sig.name}); colgando y cerrando...")
        self._outcome = "interrupted"
        self._stop_evt.set()

    async def _wait_for_answer(self) -> bool:
        """Wait until call_active, call_ended, bt_disconnected, stop, or ring_timeout."""
        waiters = [
            asyncio.create_task(self.hfp.call_active_evt.wait(), name="wait-active"),
            asyncio.create_task(self.hfp.call_ended_evt.wait(), name="wait-ended"),
            asyncio.create_task(self.hfp.bt_disconnected_evt.wait(), name="wait-bt-drop"),
            asyncio.create_task(self._stop_evt.wait(), name="wait-stop"),
        ]
        try:
            done, pending = await asyncio.wait(
                waiters,
                timeout=float(self.cfg.ring_timeout),
                return_when=asyncio.FIRST_COMPLETED,
            )
            for p in pending:
                p.cancel()
            await asyncio.gather(*pending, return_exceptions=True)

            if not done:
                self._outcome = "no_answer_timeout"
                self.transcript.add_event("system", f"Sin respuesta tras {self.cfg.ring_timeout}s")
                self._log(f"Sin respuesta tras {self.cfg.ring_timeout}s; colgando...")
                await self.hfp.hangup()
                return False
            if self.hfp.call_active_evt.is_set():
                return True
            if self.hfp.bt_disconnected_evt.is_set():
                self._outcome = "bt_disconnected"
                self.transcript.add_event("system", "Bluetooth desconectado durante la llamada")
                return False
            if self._stop_evt.is_set():
                self._outcome = "interrupted"
                await self.hfp.hangup()
                return False
            self._outcome = "unanswered_or_rejected"
            self.transcript.add_event("system", "Llamada finalizada antes de contestar")
            return False
        finally:
            for w in waiters:
                if not w.done():
                    w.cancel()

    # ---- Gemini Live active session loops -----------------------------------

    async def _rx_to_gemini_loop(self, session: Any) -> None:
        """Batch 16 kHz PCM from phone/ESP32 into 40 ms chunks and stream to Gemini Live."""
        acc = bytearray()
        while not self._stop_evt.is_set():
            try:
                chunk = await asyncio.wait_for(self.hfp.rx_queue.get(), timeout=0.1)
            except asyncio.TimeoutError:
                continue
            if self._rx_wav:
                self._rx_wav.write(chunk)
            acc.extend(chunk)
            while len(acc) >= RX_CHUNK_BYTES:
                frame = bytes(acc[:RX_CHUNK_BYTES])
                del acc[:RX_CHUNK_BYTES]
                await session.send_realtime_input(
                    audio=types.Blob(data=frame, mime_type="audio/pcm;rate=16000")
                )

    async def _run_active_session_loops(self, session: Any) -> None:
        """Run Gemini Live call loops while keeping one-shot pickup nudge out of FIRST_COMPLETED."""
        core_tasks = [
            asyncio.create_task(self._rx_to_gemini_loop(session), name="rx-to-gemini"),
            asyncio.create_task(self._gemini_to_tx_loop(session), name="gemini-to-tx"),
            asyncio.create_task(self._tx_pacer_loop(), name="tx-pacer"),
            asyncio.create_task(self._lifecycle_monitor(), name="lifecycle-monitor"),
        ]
        # Helper task: finishes after 2s/first-activity and must NEVER terminate the call!
        nudge_task = asyncio.create_task(self._silent_pickup_nudge(session), name="pickup-nudge")
        await self._supervise_call_tasks(core_tasks, nudge_task)

    async def _supervise_call_tasks(
        self,
        core_tasks: list[asyncio.Task[None]],
        nudge_task: asyncio.Task[None],
    ) -> None:
        try:
            done, pending = await asyncio.wait(core_tasks, return_when=asyncio.FIRST_COMPLETED)
            for t in done:
                exc = t.exception()
                if exc and not isinstance(exc, asyncio.CancelledError):
                    self._log(f"Tarea {t.get_name()} terminó con error: {type(exc).__name__}: {exc}")
                    if self._outcome == "completed" and not self._hangup_requested_evt.is_set():
                        self._outcome = "error"
                else:
                    self._log(f"Tarea {t.get_name()} finalizó (outcome={self._outcome}).")
            self._stop_evt.set()
            for t in pending:
                t.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
        finally:
            if not nudge_task.done():
                nudge_task.cancel()
            await asyncio.gather(nudge_task, return_exceptions=True)

    @staticmethod
    def _describe_ws_close(session: Any) -> str:
        ws = getattr(session, "_ws", session)
        if ws is None:
            return "sin detalle WS"
        code = getattr(ws, "close_code", None)
        reason = getattr(ws, "close_reason", None)
        state = getattr(ws, "state", None)
        return f"close_code={code!r}, close_reason={reason!r}, state={state!r}"

    async def _gemini_to_tx_loop(self, session: Any) -> None:
        """Receive Gemini Live audio, transcripts, barge-in, and tool calls across all turns.

        Note: google-genai AsyncSession.receive() yields messages for a SINGLE turn
        and breaks on turn_complete=True, so we loop until _stop_evt or WS close.
        """
        turn_idx = 0
        try:
            while not self._stop_evt.is_set():
                got_any_msg = False
                async for msg in session.receive():
                    got_any_msg = True
                    if self._stop_evt.is_set():
                        return

                    # 1) Tool calls (send_dtmf, hangup)
                    if msg.tool_call and msg.tool_call.function_calls:
                        responses: list[Any] = []
                        for fc in msg.tool_call.function_calls:
                            args = dict(fc.args or {})
                            if fc.name == "send_dtmf":
                                raw_digits = str(args.get("digits", ""))
                                sent = await self.hfp.send_dtmf(raw_digits)
                                self._log(f"[tool] send_dtmf({raw_digits!r}) -> enviado={sent!r}")
                                if sent:
                                    self.transcript.add_event("dtmf", sent)
                                responses.append(
                                    types.FunctionResponse(
                                        id=fc.id,
                                        name=fc.name,
                                        response={"ok": bool(sent), "sent_digits": sent},
                                    )
                                )
                            elif fc.name == "hangup":
                                summary = str(args.get("summary", "")).strip()
                                self._log(f"[tool] hangup(summary={summary!r})")
                                if summary:
                                    self._hangup_summary = summary
                                self._outcome = "completed"
                                self._tx_pushed_at_hangup = self._tx_pushed_bytes
                                self._hangup_requested_evt.set()
                                responses.append(
                                    types.FunctionResponse(
                                        id=fc.id,
                                        name=fc.name,
                                        response={"ok": True, "hanging_up": True},
                                    )
                                )
                            else:
                                self._log(f"[tool] herramienta desconocida: {fc.name}")
                                responses.append(
                                    types.FunctionResponse(
                                        id=fc.id,
                                        name=fc.name,
                                        response={"ok": False, "error": f"unknown tool {fc.name}"},
                                    )
                                )
                        if responses:
                            await session.send_tool_response(function_responses=responses)

                    # 2) Server content (audio, transcriptions, barge-in interruption)
                    sc = msg.server_content
                    if sc:
                        if sc.interrupted:
                            self._log("[live] Barge-in detectado: limpiando cola TX")
                            self.tx_buf.clear()
                            self.resampler.reset()

                        if sc.input_transcription and sc.input_transcription.text:
                            self._first_activity_evt.set()
                            self.transcript.append_speech("remote", sc.input_transcription.text)

                        if sc.output_transcription and sc.output_transcription.text:
                            self._first_activity_evt.set()
                            self.transcript.append_speech("minerva", sc.output_transcription.text)

                        if sc.model_turn and sc.model_turn.parts:
                            self._first_activity_evt.set()
                            # Always process ALL parts in each server event
                            for part in sc.model_turn.parts:
                                if part.inline_data and part.inline_data.data:
                                    pcm16 = self.resampler.process(part.inline_data.data)
                                    self._push_tx_pcm16(pcm16)

                        if sc.turn_complete:
                            turn_idx += 1
                            self.tx_buf.flush_tail_frame()
                            last_m = next(
                                (t.text.strip() for t in reversed(self.transcript.turns) if t.role == "minerva"),
                                "",
                            )
                            if last_m:
                                self._log(f"[live] Turno {turn_idx} completo — Minerva: {last_m}")

                    # 3) Server GoAway notice
                    if getattr(msg, "go_away", None):
                        self._log("[live] Servidor envió GoAway; cerrando llamada.")
                        self._outcome = "gemini_go_away"
                        self._stop_evt.set()
                        return

                if not got_any_msg:
                    ws_info = self._describe_ws_close(session)
                    self._log(f"[live] session.receive() cerró sin más mensajes ({ws_info}).")
                    if not self._hangup_requested_evt.is_set() and not self._stop_evt.is_set():
                        self._outcome = "gemini_closed"
                    return
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            ws_info = self._describe_ws_close(session)
            rcvd = getattr(exc, "rcvd", None)
            extra = f", rcvd={rcvd!r}" if rcvd is not None else ""
            self._log(f"[live] Excepción en receive(): {type(exc).__name__}: {exc} ({ws_info}{extra})")
            raise

    # ---- Shared TX pacer, pickup nudge, lifecycle monitor -------------------

    async def _tx_pacer_loop(self) -> None:
        """Pace 240-byte (7.5 ms) 16 kHz PCM frames into minerva-hfp --tx FIFO.

        Uses a monotonic credit bucket capped at TX_PREFILL_FRAMES (105 ms) so:
        - Speech bursts immediately prefill ESP32's 97.5 ms (13-slot) jitter buffer
          even when the first audio chunk is small and followed by more chunks.
        - Short mid-utterance pauses only top up the slots ESP32 drained, preventing
          underruns without accumulating runaway latency.
        """
        max_credit = float(TX_PREFILL_FRAMES)
        credit = max_credit
        last_t = time.monotonic()

        while not self._stop_evt.is_set():
            now = time.monotonic()
            if not self.hfp.is_audio_open:
                credit = max_credit
                last_t = now
                await asyncio.sleep(0.004)
                continue

            elapsed = max(0.0, now - last_t)
            last_t = now
            credit = min(max_credit, credit + elapsed / TX_FRAME_DURATION_S)

            if self.tx_buf.frame_count() == 0:
                if len(self.tx_buf) > 0 and (
                    self._hangup_requested_evt.is_set()
                    or (self._tx_last_push_t > 0.0 and now - self._tx_last_push_t >= 0.04)
                ):
                    self.tx_buf.flush_tail_frame()
                else:
                    await asyncio.sleep(0.004)
                    continue

            sent = 0
            while credit >= 1.0 and sent < TX_PREFILL_FRAMES:
                frame = self.tx_buf.pop_frame()
                if frame is None:
                    break
                self.hfp.write_tx_frame(frame)
                credit -= 1.0
                sent += 1

            if self.tx_buf.frame_count() == 0:
                await asyncio.sleep(0.004)
            else:
                wait = max(0.001, (1.0 - credit) * TX_FRAME_DURATION_S)
                await asyncio.sleep(wait)

    def _pickup_nudge_text(self) -> str:
        if self.cfg.direction == "incoming":
            if self.cfg.first_message.strip():
                if self.cfg.lang.lower().startswith("en"):
                    return (
                        f"[You just answered an incoming phone call. Greet the caller right now by saying: "
                        f"{self.cfg.first_message.strip()}]"
                    )
                return (
                    f"[Acabas de descolgar una llamada entrante. Saluda ahora mismo diciendo: "
                    f"{self.cfg.first_message.strip()}]"
                )
            return (
                "[You just answered an incoming phone call. Greet the caller warmly and ask how you can help.]"
                if self.cfg.lang.lower().startswith("en")
                else "[Acabas de descolgar una llamada entrante. Saluda con amabilidad y pregunta en qué puedes ayudar.]"
            )
        return (
            "[The call is now connected and the other person is silent. Greet them briefly now.]"
            if self.cfg.lang.lower().startswith("en")
            else "[La llamada ya ha conectado y la otra persona está en silencio. Saluda brevemente ahora.]"
        )

    async def _silent_pickup_nudge(self, session: Any) -> None:
        """Prompt Minerva to greet: immediately on incoming pickup, or after 2.0 s silence outbound."""
        delay = 0.15 if self.cfg.direction == "incoming" else 2.0
        try:
            await asyncio.wait_for(self._first_activity_evt.wait(), timeout=delay)
            return
        except asyncio.TimeoutError:
            pass
        if self._stop_evt.is_set() or self._hangup_requested_evt.is_set():
            return
        self._log("Silencio inicial tras contestar; indicando a Minerva que salude...")
        try:
            await session.send_realtime_input(text=self._pickup_nudge_text())
        except Exception as exc:
            self._log(f"[live] Error enviando nudge inicial: {type(exc).__name__}: {exc}")

    async def _lifecycle_monitor(self) -> None:
        """Watch for remote hangup, model hangup (draining goodbye audio), BT drop, or timeout."""
        call_deadline = time.monotonic() + float(self.cfg.max_seconds)

        while not self._stop_evt.is_set():
            if self.hfp.call_ended_evt.is_set():
                self._log("La otra parte colgó la llamada.")
                if self._hangup_summary is None:
                    self._outcome = "remote_hangup"
                self._stop_evt.set()
                return

            if self.hfp.bt_disconnected_evt.is_set() or self.hfp.daemon_exited_evt.is_set():
                self._log("Enlace Bluetooth/daemon cerrado.")
                self._outcome = "bt_disconnected"
                self._stop_evt.set()
                return

            if self._hangup_requested_evt.is_set():
                self._log("Esperando a que termine la despedida antes de colgar...")
                drain_deadline = time.monotonic() + 10.0
                quiet_since: Optional[float] = None
                had_audio = len(self.tx_buf) > 0
                while time.monotonic() < drain_deadline:
                    if self.hfp.call_ended_evt.is_set() or self._stop_evt.is_set():
                        break
                    if self._tx_pushed_bytes > self._tx_pushed_at_hangup or len(self.tx_buf) > 0:
                        had_audio = True
                    if len(self.tx_buf) == 0:
                        if quiet_since is None:
                            quiet_since = time.monotonic()
                        # Wait 1.0 s SCO tail after goodbye audio, or 1.8 s if waiting for post-tool goodbye
                        needed_quiet = 1.0 if had_audio else 1.8
                        if time.monotonic() - quiet_since >= needed_quiet:
                            break
                    else:
                        quiet_since = None
                    await asyncio.sleep(0.05)
                self._stop_evt.set()
                return

            if time.monotonic() >= call_deadline:
                self._log(f"Límite máximo de llamada alcanzado ({self.cfg.max_seconds}s); colgando.")
                self._outcome = "max_seconds_reached"
                self.transcript.add_event("system", f"Límite máximo alcanzado ({self.cfg.max_seconds}s)")
                self._stop_evt.set()
                return

            await asyncio.sleep(0.1)

    def _finalize_result(self, t_start: float) -> dict[str, Any]:
        duration_s = (
            time.monotonic() - self._call_answered_at
            if self._call_answered_at is not None
            else time.monotonic() - t_start
        )
        summary = self._hangup_summary or self.transcript.fallback_summary(self._outcome)
        md_path, json_path = self.transcript.save(
            transcript_dir=self.cfg.transcript_dir,
            explicit_path=self.cfg.transcript_path,
            outcome=self._outcome,
            summary=summary,
            duration_s=duration_s,
        )
        rx_bytes = max(0, self.hfp.rx_bytes_total - self._rx_bytes_start)
        tx_bytes = max(0, self.hfp.tx_bytes_total - self._tx_bytes_start)
        return {
            "ok": self._outcome in ("completed", "remote_hangup"),
            "direction": self.cfg.direction,
            "from": self.cfg.to_number if self.cfg.direction == "incoming" else "",
            "provider": self.cfg.provider,
            "to": self.cfg.to_number,
            "goal": self.cfg.goal,
            "model": self.cfg.model,
            "voice": self.cfg.voice,
            "outcome": self._outcome,
            "duration_s": round(duration_s, 1),
            "summary": summary,
            "dtmf_sent": "".join(self.transcript.dtmf_sent),
            "transcript_md": str(md_path),
            "transcript_json": str(json_path),
            "rx_bytes": rx_bytes,
            "tx_bytes": tx_bytes,
        }



# ---- Cooperative serial-port handoff between --listen and outbound calls ----


def _listener_control_paths(control_dir: str) -> tuple[Optional[Path], Optional[Path]]:
    if not control_dir or not control_dir.strip():
        return None, None
    base = Path(os.path.expanduser(control_dir.strip()))
    return base / "listener.pid", base / "listener.active"


def _pid_is_alive(pid: int) -> bool:
    if pid <= 0 or pid == os.getpid():
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


async def _pause_external_listener(control_dir: str, *, log_fn: Any = None, timeout_s: float = 3.5) -> Optional[int]:
    """If a background `minerva-call --listen` holds the serial port, pause it via SIGUSR1."""
    pid_path, active_path = _listener_control_paths(control_dir)
    if pid_path is None or active_path is None or not pid_path.is_file():
        return None
    try:
        pid = int(pid_path.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return None
    if not _pid_is_alive(pid) or not active_path.exists():
        return None
    if log_fn:
        log_fn(f"Pausando listener de llamadas entrantes (pid={pid}) para ceder el puerto serie...")
    try:
        os.kill(pid, signal.SIGUSR1)
    except OSError:
        return None
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if not active_path.exists() or not _pid_is_alive(pid):
            return pid
        await asyncio.sleep(0.05)
    if log_fn:
        log_fn("Aviso: el listener de llamadas entrantes tardó en liberar el puerto serie.")
    return pid


def _resume_external_listener(pid: Optional[int], *, log_fn: Any = None) -> None:
    """Resume a previously paused background `minerva-call --listen` via SIGUSR2."""
    if pid is None or not _pid_is_alive(pid):
        return
    if log_fn:
        log_fn(f"Reanudando listener de llamadas entrantes (pid={pid})...")
    try:
        os.kill(pid, signal.SIGUSR2)
    except OSError:
        pass


# ---- Incoming Call Listener Daemon (--listen) -------------------------------


@dataclasses.dataclass
class ListenConfig:
    prompt_file: str = DEFAULT_INCOMING_PROMPT_FILE
    provider: str = PROVIDER_GEMINI
    lang: str = DEFAULT_LANG
    max_seconds: int = 300
    answer_delay: float = 0.4
    model: str = ""
    voice: str = ""
    caller_name: str = DEFAULT_CALLER_NAME
    first_message: str = ""
    port: str = DEFAULT_PORT
    hfp_bin: str = DEFAULT_HFP_BIN
    transcript_dir: str = DEFAULT_TRANSCRIPT_DIR
    control_dir: str = DEFAULT_CONTROL_DIR
    save_audio: bool = False
    show_logs: bool = False
    as_json: bool = False
    max_calls: int = 0
    reconnect_delay: float = 2.0
    api_key: Optional[str] = None


class IncomingCallListenerDaemon:
    """Listens on the ESP32 HFP bridge, auto-answers incoming calls, and yields the port on pause."""

    def __init__(
        self,
        cfg: ListenConfig,
        *,
        emit_fn: Any = None,
        log_fn: Any = None,
        runner_factory: Any = None,
        bridge_factory: Any = None,
    ) -> None:
        self.cfg = cfg
        self._emit_fn = emit_fn
        self._log_fn = log_fn
        self._runner_factory = runner_factory
        self._bridge_factory = bridge_factory

        self.hfp: Optional[HfpDaemonBridge] = None
        self._active_runner: Optional[MinervaCallRunner] = None
        self._stop_evt = asyncio.Event()
        self._pause_evt = asyncio.Event()
        self._resume_evt = asyncio.Event()
        self._in_call: bool = False
        self._paused: bool = False
        self.calls_handled: int = 0
        self._stdin_task: Optional[asyncio.Task[None]] = None

    def _log(self, msg: str) -> None:
        if self._log_fn is not None:
            self._log_fn(msg)
            return
        ts = dt.datetime.now().strftime("%H:%M:%S")
        print(f"[{ts}] {msg}", file=sys.stderr, flush=True)

    def _emit(self, payload: dict[str, Any]) -> None:
        if self._emit_fn is not None:
            self._emit_fn(payload)
            return
        if self.cfg.as_json:
            print(json.dumps(payload, ensure_ascii=False), flush=True)
            return
        ev = payload.get("event", "")
        if ev == "listening":
            self._log(
                f"Escuchando llamadas entrantes (bt={payload.get('bt')}, "
                f"proveedor={payload.get('provider')}, prompt={payload.get('prompt_file')})"
            )
        elif ev == "paused":
            self._log("Listener pausado (puerto serie liberado).")
        elif ev == "incoming_call":
            self._log(f"Llamada entrante de {payload.get('from')} ({payload.get('provider')})...")
        elif ev == "call_ended":
            self._log(
                f"Llamada entrante finalizada ({payload.get('outcome')}, "
                f"{payload.get('duration_s')}s): {payload.get('summary')}"
            )

    def _resolve_call_provider_and_key(self) -> tuple[str, str]:
        provider = normalize_provider(self.cfg.provider)
        return provider, resolve_api_key(self.cfg.api_key)

    def request_pause(self) -> None:
        self._resume_evt.clear()
        self._pause_evt.set()
        if self._in_call:
            self._emit({"event": "busy", "reason": "call_in_progress"})

    def request_resume(self) -> None:
        self._pause_evt.clear()
        self._resume_evt.set()

    def request_hangup_active(self) -> None:
        runner = self._active_runner
        if runner is not None:
            self._log("Colgando llamada entrante activa por petición del controlador...")
            runner._outcome = "interrupted"
            runner._stop_evt.set()

    def request_stop(self) -> None:
        self._stop_evt.set()
        self._resume_evt.set()
        runner = self._active_runner
        if runner is not None:
            runner._outcome = "interrupted"
            runner._stop_evt.set()

    def _write_pid_file(self) -> None:
        pid_path, _ = _listener_control_paths(self.cfg.control_dir)
        if pid_path is None:
            return
        try:
            pid_path.parent.mkdir(parents=True, exist_ok=True)
            pid_path.write_text(f"{os.getpid()}\n", encoding="utf-8")
        except OSError:
            pass

    def _set_active_marker(self, active: bool) -> None:
        _, active_path = _listener_control_paths(self.cfg.control_dir)
        if active_path is None:
            return
        try:
            if active:
                active_path.parent.mkdir(parents=True, exist_ok=True)
                active_path.write_text(f"{os.getpid()}\n", encoding="utf-8")
            elif active_path.exists():
                active_path.unlink()
        except OSError:
            pass

    def _cleanup_control_files(self) -> None:
        pid_path, active_path = _listener_control_paths(self.cfg.control_dir)
        for p in (active_path, pid_path):
            if p is None:
                continue
            try:
                if p.exists() and p.read_text(encoding="utf-8").strip() == str(os.getpid()):
                    p.unlink()
            except OSError:
                pass

    def _create_bridge(self) -> HfpDaemonBridge:
        if self._bridge_factory is not None:
            return self._bridge_factory()
        return HfpDaemonBridge(
            hfp_bin=self.cfg.hfp_bin,
            port=self.cfg.port,
            show_logs=self.cfg.show_logs,
            log_fn=self._log,
        )

    async def _start_bridge(self) -> dict[str, Any]:
        bridge = self._create_bridge()
        await bridge.start()
        self.hfp = bridge
        self._set_active_marker(True)
        try:
            st = await bridge.wait_initial_status(timeout_s=4.0)
            return st
        except Exception:
            await self._close_bridge(force_hangup=False)
            raise

    async def _close_bridge(self, *, force_hangup: bool = False) -> None:
        bridge = self.hfp
        self.hfp = None
        if bridge is not None:
            try:
                await bridge.close(force_hangup=force_hangup)
            finally:
                self._set_active_marker(False)
        else:
            self._set_active_marker(False)

    async def _watch_stdin_commands(self) -> None:
        """Read cooperative PAUSE / RESUME / HANGUP / QUIT control commands from stdin."""
        if sys.stdin is None or sys.stdin.isatty():
            return
        loop = asyncio.get_running_loop()
        reader = asyncio.StreamReader()
        protocol = asyncio.StreamReaderProtocol(reader)
        try:
            await loop.connect_read_pipe(lambda: protocol, sys.stdin)
        except Exception:
            return
        while not self._stop_evt.is_set():
            try:
                raw = await reader.readline()
            except Exception:
                break
            if not raw:
                self.request_stop()
                break
            cmd = raw.decode("utf-8", errors="replace").strip().upper()
            if cmd == "PAUSE":
                self.request_pause()
            elif cmd == "RESUME":
                self.request_resume()
            elif cmd == "HANGUP":
                self.request_hangup_active()
            elif cmd in ("QUIT", "EXIT", "STOP"):
                self.request_stop()
                break

    async def _handle_incoming_ring(self, bridge: HfpDaemonBridge) -> None:
        """Answer an incoming call, reload the editable prompt, and run the voice session."""
        if not bridge.clip_evt.is_set() and self.cfg.answer_delay > 0:
            waiters = [
                asyncio.create_task(bridge.clip_evt.wait(), name="wait-clip"),
                asyncio.create_task(bridge.call_ended_evt.wait(), name="wait-early-end"),
                asyncio.create_task(self._stop_evt.wait(), name="wait-stop"),
            ]
            try:
                await asyncio.wait(
                    waiters,
                    timeout=float(self.cfg.answer_delay),
                    return_when=asyncio.FIRST_COMPLETED,
                )
            finally:
                for w in waiters:
                    if not w.done():
                        w.cancel()
                await asyncio.gather(*waiters, return_exceptions=True)

        if self._stop_evt.is_set():
            return
        if bridge.call_ended_evt.is_set() or bridge.call_state == "idle":
            self._log("La llamada entrante terminó antes de descolgar.")
            self._emit({"event": "call_missed", "from": bridge.caller_clip or "desconocido", "outcome": "missed"})
            bridge.reset_call_events()
            return

        caller_number = bridge.caller_clip.strip() or (
            "unknown" if self.cfg.lang.lower().startswith("en") else "desconocido"
        )

        try:
            provider, api_key = self._resolve_call_provider_and_key()
        except Exception as exc:
            self._log(f"Sin clave API para atender llamada entrante de {caller_number}: {exc}")
            self._emit({"event": "error", "error": str(exc), "from": caller_number})
            bridge.reset_call_events()
            return

        system_prompt, first_message = load_incoming_prompt(
            self.cfg.prompt_file,
            lang=self.cfg.lang,
            caller_number=caller_number,
            caller_name=self.cfg.caller_name,
            hangup_tool="hangup",
            explicit_first_message=self.cfg.first_message,
        )

        model = self.cfg.model or default_model_for_provider(provider)
        voice = self.cfg.voice or default_voice_for_provider(provider)

        self._in_call = True
        try:
            self._emit(
                {
                    "event": "incoming_call",
                    "from": caller_number,
                    "provider": provider,
                    "model": model,
                    "voice": voice,
                    "prompt_file": self.cfg.prompt_file,
                }
            )
            self._log(f"Descolgando llamada entrante de {caller_number} ({provider})...")
            ack = await bridge.answer()
            if ack != "ok":
                self._log(f"ANSWER devolvió ACK={ack}; esperando breve confirmación...")

            ans_waiters = [
                asyncio.create_task(bridge.call_active_evt.wait(), name="in-wait-active"),
                asyncio.create_task(bridge.call_ended_evt.wait(), name="in-wait-ended"),
                asyncio.create_task(bridge.bt_disconnected_evt.wait(), name="in-wait-bt-drop"),
                asyncio.create_task(self._stop_evt.wait(), name="in-wait-stop"),
            ]
            try:
                await asyncio.wait(ans_waiters, timeout=8.0, return_when=asyncio.FIRST_COMPLETED)
            finally:
                for w in ans_waiters:
                    if not w.done():
                        w.cancel()
                await asyncio.gather(*ans_waiters, return_exceptions=True)

            if not bridge.call_active_evt.is_set():
                outcome = (
                    "interrupted"
                    if self._stop_evt.is_set()
                    else ("bt_disconnected" if bridge.bt_disconnected_evt.is_set() else f"answer_failed_{ack}")
                )
                self._log(f"No se pudo activar la llamada entrante de {caller_number} ({outcome}).")
                self._emit({"event": "call_missed", "from": caller_number, "outcome": outcome})
                return

            self._emit({"event": "call_active", "from": caller_number})

            call_cfg = CallConfig(
                to_number=caller_number,
                goal=f"Atender llamada entrante de {caller_number}",
                lang=self.cfg.lang,
                max_seconds=self.cfg.max_seconds,
                provider=provider,
                model=model,
                voice=voice,
                caller_name=self.cfg.caller_name,
                port=self.cfg.port,
                hfp_bin=self.cfg.hfp_bin,
                transcript_dir=self.cfg.transcript_dir,
                save_audio=self.cfg.save_audio,
                show_logs=self.cfg.show_logs,
                as_json=self.cfg.as_json,
                api_key=api_key,
                direction="incoming",
                system_prompt=system_prompt,
                first_message=first_message,
                control_dir="",
            )
            runner = (
                self._runner_factory(call_cfg, bridge)
                if self._runner_factory is not None
                else MinervaCallRunner(call_cfg, hfp=bridge)
            )
            self._active_runner = runner
            try:
                result = await runner.run_answered_incoming_call(
                    api_key=api_key,
                )
            finally:
                self._active_runner = None

            self.calls_handled += 1
            self._emit({"event": "call_ended", **result})
        finally:
            self._in_call = False
            bridge.reset_call_events()

    async def run(self, *, watch_stdin: bool = True) -> int:
        """Main async listen loop; returns 0 on clean shutdown."""
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, self.request_stop)
            except NotImplementedError:
                pass
        if hasattr(signal, "SIGUSR1"):
            try:
                loop.add_signal_handler(signal.SIGUSR1, self.request_pause)
            except NotImplementedError:
                pass
        if hasattr(signal, "SIGUSR2"):
            try:
                loop.add_signal_handler(signal.SIGUSR2, self.request_resume)
            except NotImplementedError:
                pass

        self._write_pid_file()
        if watch_stdin:
            self._stdin_task = asyncio.create_task(self._watch_stdin_commands(), name="listen-stdin")

        try:
            while not self._stop_evt.is_set():
                if self.cfg.max_calls > 0 and self.calls_handled >= self.cfg.max_calls:
                    break

                if self._pause_evt.is_set():
                    await self._close_bridge(force_hangup=False)
                    if not self._paused:
                        self._paused = True
                        self._emit({"event": "paused"})
                    await self._resume_evt.wait()
                    self._paused = False
                    if self._stop_evt.is_set():
                        break

                if self.hfp is None:
                    try:
                        st = await self._start_bridge()
                    except Exception as exc:
                        self._log(
                            f"No se pudo iniciar puente HFP ({exc}); reintentando en {self.cfg.reconnect_delay:.1f}s..."
                        )
                        self._emit({"event": "error", "error": str(exc)})
                        try:
                            await asyncio.wait_for(self._stop_evt.wait(), timeout=self.cfg.reconnect_delay)
                        except asyncio.TimeoutError:
                            pass
                        continue

                    eff_provider = normalize_provider(self.cfg.provider)
                    self._emit(
                        {
                            "event": "listening",
                            "port": detect_serial_port(self.cfg.port),
                            "bt": st.get("bt", "unknown"),
                            "peer_mac": st.get("peer_mac", ""),
                            "provider": eff_provider,
                            "model": self.cfg.model or default_model_for_provider(eff_provider),
                            "voice": self.cfg.voice or default_voice_for_provider(eff_provider),
                            "prompt_file": self.cfg.prompt_file,
                        }
                    )

                bridge = self.hfp
                assert bridge is not None

                if bridge.incoming_ring_evt.is_set() or bridge.call_state == "incoming":
                    await self._handle_incoming_ring(bridge)
                    continue

                waiters = [
                    asyncio.create_task(bridge.incoming_ring_evt.wait(), name="listen-ring"),
                    asyncio.create_task(self._pause_evt.wait(), name="listen-pause"),
                    asyncio.create_task(self._stop_evt.wait(), name="listen-stop"),
                    asyncio.create_task(bridge.daemon_exited_evt.wait(), name="listen-daemon-exit"),
                ]
                try:
                    await asyncio.wait(waiters, return_when=asyncio.FIRST_COMPLETED)
                finally:
                    for w in waiters:
                        if not w.done():
                            w.cancel()
                    await asyncio.gather(*waiters, return_exceptions=True)

                if self._stop_evt.is_set():
                    break
                if self._pause_evt.is_set():
                    continue
                if bridge.daemon_exited_evt.is_set():
                    self._log("El subproceso minerva-hfp daemon se cerró; reconectando...")
                    await self._close_bridge(force_hangup=False)
                    self._emit({"event": "disconnected", "error": "hfp_daemon_exited"})
                    try:
                        await asyncio.wait_for(self._stop_evt.wait(), timeout=self.cfg.reconnect_delay)
                    except asyncio.TimeoutError:
                        pass
                    continue
                if bridge.incoming_ring_evt.is_set():
                    await self._handle_incoming_ring(bridge)
            return 0
        finally:
            if self._stdin_task and not self._stdin_task.done():
                self._stdin_task.cancel()
                try:
                    await self._stdin_task
                except asyncio.CancelledError:
                    pass
            await self._close_bridge(force_hangup=self._in_call)
            self._cleanup_control_files()


# ---- CLI --------------------------------------------------------------------


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="minerva-call",
        description=(
            "Puente de llamadas telefónicas bidireccionales de Minerva: "
            "LilyGO ESP32 HFP (minerva-hfp daemon) <-> Gemini Live API."
        ),
    )
    p.add_argument(
        "--provider",
        choices=list(VALID_PROVIDERS),
        default=DEFAULT_PROVIDER,
        help=f"Proveedor de voz en tiempo real (único soportado: {DEFAULT_PROVIDER})",
    )
    p.add_argument("--to", help="Número de teléfono a marcar (ej. +34600112233)")
    p.add_argument("--goal", help="Objetivo de la llamada para Minerva")
    p.add_argument("--lang", default=DEFAULT_LANG, help="Idioma de la llamada (default: es)")
    p.add_argument(
        "--max-seconds",
        type=int,
        default=300,
        help="Duración máxima de la llamada en segundos (default: 300)",
    )
    p.add_argument(
        "--ring-timeout",
        type=int,
        default=45,
        help="Tiempo máximo esperando respuesta en segundos (default: 45)",
    )
    p.add_argument(
        "--model",
        default="",
        help=f"Modelo de Gemini Live (default: {DEFAULT_MODEL})",
    )
    p.add_argument(
        "--voice",
        default="",
        help=f"Voz de Gemini Live (default: {DEFAULT_VOICE})",
    )
    p.add_argument(
        "--caller-name",
        default=DEFAULT_CALLER_NAME,
        help="Nombre de la persona en cuyo nombre llama Minerva (opcional, o MINERVA_CALLER_NAME)",
    )
    p.add_argument(
        "--port",
        default=DEFAULT_PORT,
        help="Puerto serie ESP32 (default: autodetectar /dev/cu.usbserial-* o MINERVA_HFP_PORT)",
    )
    p.add_argument("--hfp-bin", default=DEFAULT_HFP_BIN, help=f"Ruta a minerva-hfp (default: {DEFAULT_HFP_BIN})")
    p.add_argument(
        "--transcript-dir",
        default=DEFAULT_TRANSCRIPT_DIR,
        help=f"Carpeta donde guardar transcripciones (default: {DEFAULT_TRANSCRIPT_DIR})",
    )
    p.add_argument("--transcript", help="Ruta explícita (.md) para guardar la transcripción")
    p.add_argument("--save-audio", action="store_true", help="Guardar WAV 16 kHz de RX y TX para diagnóstico")
    p.add_argument("--logs", action="store_true", help="Mostrar logs del firmware ESP32 en stderr")
    p.add_argument("--json", action="store_true", help="Imprimir el resultado final en JSON por stdout")
    p.add_argument(
        "--check",
        action="store_true",
        help="Comprobación sin marcar: verifica minerva-hfp status + conexión al proveedor de voz",
    )
    p.add_argument(
        "--listen",
        action="store_true",
        help="Modo escucha en segundo plano: descuelga y atiende automáticamente llamadas entrantes",
    )
    p.add_argument(
        "--prompt-file",
        default=DEFAULT_INCOMING_PROMPT_FILE,
        help=(
            "Fichero editable con el system prompt para llamadas entrantes "
            f"(se recarga en cada llamada; default: {DEFAULT_INCOMING_PROMPT_FILE})"
        ),
    )
    p.add_argument(
        "--first-message",
        default="",
        help="Saludo inicial opcional al descolgar una llamada entrante (anula <!-- first_message: ... -->)",
    )
    p.add_argument(
        "--answer-delay",
        type=float,
        default=0.4,
        help="Espera máxima (segundos) tras el primer ring para capturar CLIP antes de descolgar (default: 0.4)",
    )
    p.add_argument(
        "--max-calls",
        type=int,
        default=0,
        help="Número máximo de llamadas entrantes a atender en --listen antes de salir (0 = infinito)",
    )
    p.add_argument(
        "--control-dir",
        default=DEFAULT_CONTROL_DIR,
        help=f"Carpeta de control PID/pausa cooperativa entre --listen y llamadas salientes (default: {DEFAULT_CONTROL_DIR})",
    )
    return p


def main(argv: Optional[list[str]] = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.listen:
        listen_cfg = ListenConfig(
            prompt_file=args.prompt_file,
            provider=args.provider or DEFAULT_PROVIDER,
            lang=args.lang,
            max_seconds=max(10, args.max_seconds),
            answer_delay=max(0.0, args.answer_delay),
            model=args.model,
            voice=args.voice,
            caller_name=args.caller_name,
            first_message=args.first_message,
            port=args.port,
            hfp_bin=args.hfp_bin,
            transcript_dir=args.transcript_dir,
            control_dir=args.control_dir,
            save_audio=args.save_audio,
            show_logs=args.logs,
            as_json=args.json,
            max_calls=max(0, args.max_calls),
        )
        daemon = IncomingCallListenerDaemon(listen_cfg)
        try:
            return asyncio.run(daemon.run())
        except KeyboardInterrupt:
            return 130
        except Exception as exc:
            if args.json:
                print(json.dumps({"event": "error", "ok": False, "error": str(exc)}, ensure_ascii=False))
            else:
                print(f"Error: {exc}", file=sys.stderr)
            return 1

    if not args.check and (not args.to or not args.goal):
        parser.error("Se requieren --to y --goal (o usa --check / --listen).")

    cfg = CallConfig(
        to_number=args.to or "",
        goal=args.goal or "Comprobación de conectividad",
        lang=args.lang,
        max_seconds=max(10, args.max_seconds),
        ring_timeout=max(5, args.ring_timeout),
        provider=args.provider or DEFAULT_PROVIDER,
        model=args.model,
        voice=args.voice,
        caller_name=args.caller_name,
        port=args.port,
        hfp_bin=args.hfp_bin,
        transcript_dir=args.transcript_dir,
        transcript_path=args.transcript,
        save_audio=args.save_audio,
        show_logs=args.logs,
        as_json=args.json,
        control_dir=args.control_dir,
    )

    runner = MinervaCallRunner(cfg)
    try:
        if args.check:
            res = asyncio.run(runner.run_preflight_check())
            if args.json:
                print(json.dumps(res, ensure_ascii=False, indent=2))
            else:
                state_str = "LISTO" if res["ok"] else "NO LISTO"
                print(f"Estado:       {state_str}")
                print(f"Proveedor:    {res['provider']}")
                print(f"BT HFP:       {res['bt']} (peer {res['peer_mac']}, call={res['call']})")
                print(f"UART ping:    {res['hfp_ping_ms']} ms")
                print(
                    f"Gemini Live:  {res['gemini_model']} "
                    f"(conectado en {res['gemini_live_connect_ms']} ms)"
                )
            return 0 if res["ok"] else 1

        res = asyncio.run(runner.run_call())
        if args.json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(f"Proveedor:     {res['provider']}")
            print(f"Resultado:     {res['outcome']} ({res['duration_s']} s)")
            print(f"Resumen:       {res['summary']}")
            if res["dtmf_sent"]:
                print(f"DTMF:          {res['dtmf_sent']}")
            print(f"Transcripción: {res['transcript_md']}")
        return 0 if res["ok"] else 1
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        if args.json:
            print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        else:
            print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
