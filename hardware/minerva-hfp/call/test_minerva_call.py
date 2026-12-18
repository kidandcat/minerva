#!/usr/bin/env python3
"""Unit and mock-integration tests for minerva_call.py (ZERO real phone calls)."""

from __future__ import annotations

import asyncio
import json
import math
import os
import stat
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import minerva_call as mc


def gen_sine_pcm(freq_hz: float, rate_hz: int, n_samples: int, amp: float = 16000.0) -> bytes:
    t = np.arange(n_samples, dtype=np.float64) / float(rate_hz)
    samples = np.rint(amp * np.sin(2.0 * math.pi * freq_hz * t)).astype("<i2")
    return samples.tobytes()


class TestValidation(unittest.TestCase):
    def test_sanitize_phone_number(self) -> None:
        self.assertEqual(mc.sanitize_phone_number("+34 600-11-22-33"), "+34600112233")
        self.assertEqual(mc.sanitize_phone_number("(91) 123.45.67"), "911234567")
        self.assertEqual(mc.sanitize_phone_number(" *123# "), "*123#")
        for bad in ("", "   ", "+", "12+34", "600abc123", "1" * 65):
            with self.assertRaises(ValueError):
                mc.sanitize_phone_number(bad)

    def test_sanitize_dtmf_digits(self) -> None:
        self.assertEqual(mc.sanitize_dtmf_digits("1 2 a b # * z"), "12AB#*")
        self.assertEqual(mc.sanitize_dtmf_digits("xyz"), "")

    def test_provider_and_gemini_defaults(self) -> None:
        self.assertEqual(mc.normalize_provider(""), "gemini")
        self.assertEqual(mc.normalize_provider("GEMINI"), "gemini")
        for unsupported in ("elevenlabs", "auto", "openai"):
            with self.assertRaises(ValueError):
                mc.normalize_provider(unsupported)

        self.assertEqual(mc.DEFAULT_PROVIDER, "gemini")
        self.assertEqual(mc.DEFAULT_MODEL, "gemini-live-1")
        self.assertEqual(mc.DEFAULT_VOICE, "Achernar")

        cfg_gem = mc.CallConfig(to_number="600112233", goal="Test")
        self.assertEqual(cfg_gem.provider, "gemini")
        self.assertEqual(cfg_gem.model, "gemini-live-1")
        self.assertEqual(cfg_gem.voice, "Achernar")

        listen_cfg = mc.ListenConfig()
        self.assertEqual(listen_cfg.provider, "gemini")

        prompt_es = mc.build_system_instruction(
            goal="Pedir cita", lang="es", caller_name="", to_number="+34600112233"
        )
        self.assertIn("hangup(summary)", prompt_es)
        self.assertIn("send_dtmf(digits)", prompt_es)
        self.assertIn("PENINSULAR CASTELLANO", prompt_es)

        prompt_en = mc.build_system_instruction(
            goal="Book a table", lang="en", caller_name="Alex", to_number="+34600112233"
        )
        self.assertIn("hangup(summary)", prompt_en)
        self.assertIn("Alex", prompt_en)

    def test_resolve_gemini_api_key(self) -> None:
        self.assertEqual(mc.resolve_api_key("gem-explicit"), "gem-explicit")
        prev = os.environ.get("GEMINI_API_KEY")
        try:
            os.environ["GEMINI_API_KEY"] = "gem-from-env"
            self.assertEqual(mc.resolve_provider_api_key("gemini"), "gem-from-env")
        finally:
            if prev is None:
                os.environ.pop("GEMINI_API_KEY", None)
            else:
                os.environ["GEMINI_API_KEY"] = prev


class TestResampler24kTo16k(unittest.TestCase):
    def test_dc_unity_gain(self) -> None:
        r = mc.Resampler24kTo16k()
        val = 12345
        pcm24 = struct.pack("<3000h", *([val] * 3000))
        out = r.process(pcm24)
        samples = np.frombuffer(out, dtype="<i2")
        # After initial filter warmup (~10 samples), DC must be exact within ±1 LSB
        steady = samples[20:]
        self.assertGreater(len(steady), 1900)
        self.assertTrue(np.all(np.abs(steady.astype(np.int32) - val) <= 1))

    def test_sine_1khz_accuracy_and_ratio(self) -> None:
        r = mc.Resampler24kTo16k()
        n_in = 24000  # 1.0 s @ 24 kHz
        pcm24 = gen_sine_pcm(1000.0, 24000, n_in, amp=16000.0)
        out = r.process(pcm24)
        samples = np.frombuffer(out, dtype="<i2").astype(np.float64)
        # Expected ~16000 output samples (minus causal lookahead of half=6 input samples -> ~4 samples)
        self.assertAlmostEqual(len(samples), 16000, delta=10)
        # Verify dominant FFT bin is 1000 Hz and amplitude preserved within 2%
        steady = samples[64 : 64 + 8192]
        spec = np.abs(np.fft.rfft(steady * np.hanning(len(steady))))
        freqs = np.fft.rfftfreq(len(steady), d=1.0 / 16000.0)
        peak_freq = freqs[int(np.argmax(spec))]
        self.assertAlmostEqual(peak_freq, 1000.0, delta=5.0)
        rms_in = 16000.0 / math.sqrt(2.0)
        rms_out = float(np.sqrt(np.mean(steady**2)))
        self.assertAlmostEqual(rms_out, rms_in, delta=rms_in * 0.02)

    def test_anti_aliasing_10khz_rejection(self) -> None:
        # 10 kHz tone at 24 kHz is above 16 kHz Nyquist (8 kHz) and would alias to 6 kHz
        # without anti-aliasing low-pass filtering.
        r = mc.Resampler24kTo16k()
        pcm24 = gen_sine_pcm(10000.0, 24000, 12000, amp=20000.0)
        out = r.process(pcm24)
        steady = np.frombuffer(out, dtype="<i2").astype(np.float64)[32:]
        rms_in = 20000.0 / math.sqrt(2.0)
        rms_out = float(np.sqrt(np.mean(steady**2)))
        attenuation_db = 20.0 * math.log10(rms_in / max(rms_out, 1e-6))
        self.assertGreater(attenuation_db, 40.0)

    def test_streaming_odd_chunk_invariance(self) -> None:
        pcm24 = gen_sine_pcm(440.0, 24000, 3600, amp=18000.0)
        r_bulk = mc.Resampler24kTo16k()
        out_bulk = r_bulk.process(pcm24)

        r_stream = mc.Resampler24kTo16k()
        chunk_sizes = [1, 3, 2, 7, 19, 101, 255, 13, 5, 64]
        out_parts = bytearray()
        idx = 0
        ci = 0
        while idx < len(pcm24):
            sz = chunk_sizes[ci % len(chunk_sizes)]
            out_parts.extend(r_stream.process(pcm24[idx : idx + sz]))
            idx += sz
            ci += 1
        self.assertEqual(bytes(out_parts), out_bulk)

    def test_numpy_and_pure_python_parity(self) -> None:
        pcm24 = gen_sine_pcm(777.0, 24000, 2400, amp=15000.0)
        r_np = mc.Resampler24kTo16k()
        out_np = r_np.process(pcm24)

        r_py = mc.Resampler24kTo16k()
        out_py = r_py._process_pure_python(pcm24)
        self.assertEqual(out_np, out_py)

    def test_reset_and_clipping(self) -> None:
        r = mc.Resampler24kTo16k()
        # Feed odd byte + extreme square wave, then reset
        r.process(b"\x01")
        extreme = struct.pack("<600h", *([32767] * 300 + [-32768] * 300))
        out1 = r.process(extreme)
        self.assertGreater(len(out1), 0)
        r.reset()
        r_fresh = mc.Resampler24kTo16k()
        probe = gen_sine_pcm(500.0, 24000, 900)
        self.assertEqual(r.process(probe), r_fresh.process(probe))


class TestTxPacerBuffer(unittest.TestCase):
    def test_framing_tail_and_clear(self) -> None:
        buf = mc.TxPacerBuffer(frame_bytes=240)
        buf.push(b"\x11" * 500)
        self.assertEqual(buf.frame_count(), 2)
        self.assertAlmostEqual(buf.buffered_seconds(), 500 / 32000.0, places=6)

        f1 = buf.pop_frame()
        f2 = buf.pop_frame()
        self.assertEqual(f1, b"\x11" * 240)
        self.assertEqual(f2, b"\x11" * 240)
        self.assertIsNone(buf.pop_frame())
        self.assertEqual(len(buf), 20)

        buf.flush_tail_frame()
        self.assertEqual(buf.frame_count(), 1)
        f3 = buf.pop_frame()
        assert f3 is not None
        self.assertEqual(len(f3), 240)
        self.assertEqual(f3[:20], b"\x11" * 20)
        self.assertEqual(f3[20:], b"\x00" * 220)

        buf.push(b"\x22" * 600)
        buf.clear()
        self.assertEqual(len(buf), 0)
        self.assertIsNone(buf.pop_frame())


class TestTranscriptLog(unittest.TestCase):
    def test_merge_and_save(self) -> None:
        log = mc.TranscriptLog(
            to_number="+34600112233",
            goal="Reservar mesa para dos a las 21:00",
            model="gemini-live-1",
            lang="es",
            caller_name="Alex",
        )
        log.append_speech("remote", "Hola, ")
        log.append_speech("remote", "restaurante Sol.")
        log.append_speech("minerva", "Buenas, quería mesa para dos.")
        log.add_event("dtmf", "1")
        log.append_speech("remote", "Confirmado a las nueve.")

        self.assertEqual(len(log.turns), 4)
        self.assertEqual(log.turns[0].text, "Hola, restaurante Sol.")
        self.assertEqual(log.dtmf_sent, ["1"])

        with tempfile.TemporaryDirectory() as td:
            md_path, json_path = log.save(
                transcript_dir=td,
                explicit_path=None,
                outcome="completed",
                summary="Mesa confirmada a las 21:00.",
                duration_s=18.4,
            )
            md = md_path.read_text(encoding="utf-8")
            self.assertIn("Mesa confirmada a las 21:00.", md)
            self.assertIn("Hola, restaurante Sol.", md)
            self.assertIn("DTMF", md)
            self.assertIn("**Proveedor:** `gemini`", md)

            data = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual(data["provider"], "gemini")
            self.assertEqual(data["outcome"], "completed")
            self.assertEqual(data["dtmf_sent"], ["1"])
            self.assertEqual(len(data["turns"]), 4)

    def test_utterance_and_correction(self) -> None:
        log = mc.TranscriptLog(
            to_number="+34600112233",
            goal="Confirmar horario",
            model="gemini-live-1",
            lang="es",
            caller_name="",
            provider="gemini",
        )
        log.append_utterance("remote", "Hola.")
        log.append_utterance("remote", "¿En qué puedo ayudarle?")
        log.append_utterance("minerva", "Hola, quería saber el horario completo de hoy y mañana.")
        log.correct_last_speech("minerva", "Hola, quería saber el horario...")

        self.assertEqual(len(log.turns), 2)
        self.assertEqual(log.turns[0].text, "Hola. ¿En qué puedo ayudarle?")
        self.assertEqual(log.turns[1].text, "Hola, quería saber el horario...")


MOCK_DAEMON_SCRIPT = """#!/usr/bin/env python3
import json, os, sys, time

args = sys.argv[1:]
rx_path = args[args.index("--rx") + 1]
tx_path = args[args.index("--tx") + 1]
rx_fd = os.open(rx_path, os.O_WRONLY)
tx_fd = os.open(tx_path, os.O_RDONLY | os.O_NONBLOCK)

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\\n")
    sys.stdout.flush()

emit({
    "event": "status", "bt": "slc_connected", "peer_mac": "aa:bb:cc:dd:ee:ff",
    "call": "idle", "audio": "disconnected", "rate_hz": 0, "signal": 5, "battery": 4
})

tx_seen = 0
for raw in sys.stdin:
    line = raw.strip()
    if line == "QUIT":
        break
    elif line == "PING":
        emit({"event": "pong"})
    elif line == "STATUS":
        emit({
            "event": "status", "bt": "slc_connected", "peer_mac": "aa:bb:cc:dd:ee:ff",
            "call": "idle", "audio": "disconnected", "rate_hz": 0, "signal": 5, "battery": 4
        })
    elif line.startswith("DIAL "):
        emit({"event": "ack", "cmd": 2, "status": "ok"})
        emit({"event": "call_dialing"})
        # Write pre-answer ringback audio that bridge must discard before forwarding
        os.write(rx_fd, b"\\x55" * 480)
        time.sleep(0.05)
        emit({"event": "call_active"})
        emit({"event": "audio_state", "state": "msbc_16k", "rate_hz": 16000})
    elif line == "SEND_RX_NOW":
        os.write(rx_fd, b"\\x77" * 240)
    elif line == "CHECK_TX":
        try:
            data = os.read(tx_fd, 4096)
            tx_seen += len(data)
        except BlockingIOError:
            pass
        emit({"event": "log", "msg": f"tx_seen={tx_seen}"})
        emit({"event": "pong"})
    elif line.startswith("DTMF "):
        emit({"event": "ack", "cmd": 5, "status": "ok"})
    elif line == "ANSWER":
        emit({"event": "ack", "cmd": 3, "status": "ok"})
        time.sleep(0.02)
        emit({"event": "call_active"})
        emit({"event": "audio_state", "state": "msbc_16k", "rate_hz": 16000})
    elif line.startswith("SIMULATE_RING "):
        num = line.split(" ", 1)[1].strip()
        emit({"event": "ring"})
        if num:
            time.sleep(0.02)
            emit({"event": "clip", "number": num})
    elif line == "HANGUP":
        emit({"event": "ack", "cmd": 4, "status": "ok"})
        emit({"event": "call_ended"})

os.close(rx_fd)
os.close(tx_fd)
"""


class TestHfpDaemonBridgeMock(unittest.IsolatedAsyncioTestCase):
    async def test_mock_daemon_fifo_and_commands(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mock_bin = Path(td) / "mock-hfp"
            mock_bin.write_text(MOCK_DAEMON_SCRIPT, encoding="utf-8")
            os.chmod(mock_bin, stat.S_IRWXU)

            logs: list[str] = []
            bridge = mc.HfpDaemonBridge(
                hfp_bin=str(mock_bin),
                port="/dev/null",
                show_logs=True,
                log_fn=logs.append,
            )
            await bridge.start()
            tmpdir_path = bridge._tmpdir
            assert tmpdir_path is not None
            try:
                st = await bridge.wait_initial_status(timeout_s=3.0)
                self.assertEqual(st["bt"], "slc_connected")

                rtt = await bridge.ping(timeout_s=2.0)
                self.assertGreaterEqual(rtt, 0.0)

                ack = await bridge.dial("+34 600 11 22 33")
                self.assertEqual(ack, "ok")
                await asyncio.wait_for(bridge.call_active_evt.wait(), timeout=2.0)
                await asyncio.wait_for(bridge.audio_open_evt.wait(), timeout=2.0)
                self.assertEqual(bridge.audio_state, "msbc_16k")

                # Ringback bytes arrived before rx_forward_enabled -> queue must still be empty
                await asyncio.sleep(0.05)
                self.assertTrue(bridge.rx_queue.empty())

                # Enable forwarding and receive active audio
                bridge.rx_forward_enabled = True
                await bridge.send_command("SEND_RX_NOW")
                rx_chunk = await asyncio.wait_for(bridge.rx_queue.get(), timeout=2.0)
                self.assertEqual(rx_chunk, b"\x77" * 240)

                # Write TX frame and verify mock daemon reads it
                ok_tx = bridge.write_tx_frame(b"\x33" * 240)
                self.assertTrue(ok_tx)
                bridge.pong_evt.clear()
                await bridge.send_command("CHECK_TX")
                await asyncio.wait_for(bridge.pong_evt.wait(), timeout=2.0)
                self.assertTrue(any("tx_seen=240" in m for m in logs))

                # Multi-digit DTMF
                sent = await bridge.send_dtmf("12#", spacing_s=0.02)
                self.assertEqual(sent, "12#")

                # Hangup
                h_ack = await bridge.hangup()
                self.assertEqual(h_ack, "ok")
                await asyncio.wait_for(bridge.call_ended_evt.wait(), timeout=2.0)
            finally:
                await bridge.close(force_hangup=False)

            self.assertFalse(os.path.exists(tmpdir_path))


class _FakeLiveSession:
    """In-memory fake Gemini Live session mimicking google-genai per-turn receive()."""

    def __init__(self, messages: list[Any]) -> None:
        self._messages = list(messages)
        self._idx = 0
        self.tool_responses: list[Any] = []
        self.realtime_inputs: list[Any] = []
        self._ws = SimpleNamespace(close_code=1000, close_reason="normal", state="CLOSED")

    async def receive(self):
        while self._idx < len(self._messages):
            m = self._messages[self._idx]
            self._idx += 1
            await asyncio.sleep(0.01)
            yield m
            sc = getattr(m, "server_content", None)
            if sc and getattr(sc, "turn_complete", False):
                break

    async def send_tool_response(self, *, function_responses: list[Any]) -> None:
        self.tool_responses.extend(function_responses)

    async def send_realtime_input(self, **kwargs: Any) -> None:
        self.realtime_inputs.append(kwargs)


class TestRunnerLiveLoop(unittest.IsolatedAsyncioTestCase):
    async def test_audio_barge_in_and_tools(self) -> None:
        pcm24_1 = gen_sine_pcm(600.0, 24000, 2400)
        pcm24_2 = gen_sine_pcm(440.0, 24000, 1200)

        msg_audio = SimpleNamespace(
            tool_call=None,
            go_away=None,
            server_content=SimpleNamespace(
                interrupted=False,
                input_transcription=SimpleNamespace(text="Pulse uno para reservas."),
                output_transcription=SimpleNamespace(text="Claro, pulso el uno."),
                model_turn=SimpleNamespace(
                    parts=[SimpleNamespace(inline_data=SimpleNamespace(data=pcm24_1))]
                ),
                turn_complete=False,
            ),
        )
        msg_barge_in = SimpleNamespace(
            tool_call=None,
            go_away=None,
            server_content=SimpleNamespace(
                interrupted=True,
                input_transcription=None,
                output_transcription=None,
                model_turn=None,
                turn_complete=False,
            ),
        )
        msg_dtmf = SimpleNamespace(
            tool_call=SimpleNamespace(
                function_calls=[SimpleNamespace(id="c1", name="send_dtmf", args={"digits": "1"})]
            ),
            go_away=None,
            server_content=None,
        )
        msg_hangup = SimpleNamespace(
            tool_call=SimpleNamespace(
                function_calls=[
                    SimpleNamespace(
                        id="c2",
                        name="hangup",
                        args={"summary": "Reserva confirmada para las 21:00."},
                    )
                ]
            ),
            go_away=None,
            server_content=SimpleNamespace(
                interrupted=False,
                input_transcription=None,
                output_transcription=SimpleNamespace(text="Gracias, hasta luego."),
                model_turn=SimpleNamespace(
                    parts=[SimpleNamespace(inline_data=SimpleNamespace(data=pcm24_2))]
                ),
                turn_complete=True,
            ),
        )

        cfg = mc.CallConfig(to_number="+34600112233", goal="Reservar mesa")
        runner = mc.MinervaCallRunner(cfg)

        dtmf_calls: list[str] = []

        async def fake_send_dtmf(digits: str, spacing_s: float = 0.25) -> str:
            dtmf_calls.append(digits)
            return mc.sanitize_dtmf_digits(digits)

        runner.hfp.send_dtmf = fake_send_dtmf  # type: ignore[method-assign]

        fake_session = _FakeLiveSession([msg_audio, msg_barge_in, msg_dtmf, msg_hangup])
        await runner._gemini_to_tx_loop(fake_session)

        # Verify barge-in cleared msg_audio and only msg_hangup audio remains (padded to 240 B multiple)
        self.assertEqual(len(runner.tx_buf) % 240, 0)
        self.assertGreater(len(runner.tx_buf), 0)
        # msg_audio had ~1600 samples (3200 B); msg_hangup had ~800 samples (~1600 B -> padded <= 1920 B)
        self.assertLessEqual(len(runner.tx_buf), 1920)
        self.assertEqual(dtmf_calls, ["1"])
        self.assertTrue(runner._hangup_requested_evt.is_set())
        self.assertEqual(runner._hangup_summary, "Reserva confirmada para las 21:00.")
        self.assertEqual(len(fake_session.tool_responses), 2)
        self.assertEqual(runner.transcript.dtmf_sent, ["1"])

    async def test_multiturn_and_nudge_does_not_terminate_call(self) -> None:
        """Regression: pickup-nudge finishing & turn_complete must NOT hang up the call."""
        pcm24_turn1 = gen_sine_pcm(500.0, 24000, 1200)
        pcm24_turn2 = gen_sine_pcm(700.0, 24000, 1200)

        turn1_msg = SimpleNamespace(
            tool_call=None,
            go_away=None,
            server_content=SimpleNamespace(
                interrupted=False,
                input_transcription=None,
                output_transcription=SimpleNamespace(text="Hola, soy Minerva. ¿Cómo te llamas?"),
                model_turn=SimpleNamespace(
                    parts=[SimpleNamespace(inline_data=SimpleNamespace(data=pcm24_turn1))]
                ),
                turn_complete=True,
            ),
        )
        turn2_msg = SimpleNamespace(
            tool_call=SimpleNamespace(
                function_calls=[
                    SimpleNamespace(
                        id="h1",
                        name="hangup",
                        args={"summary": "Contesto Alex."},
                    )
                ]
            ),
            go_away=None,
            server_content=SimpleNamespace(
                interrupted=False,
                input_transcription=SimpleNamespace(text="Me llamo Alex."),
                output_transcription=SimpleNamespace(text="Muchas gracias, Alex. ¡Hasta luego!"),
                model_turn=SimpleNamespace(
                    parts=[SimpleNamespace(inline_data=SimpleNamespace(data=pcm24_turn2))]
                ),
                turn_complete=True,
            ),
        )

        class _GatedLiveSession:
            def __init__(self) -> None:
                self.nudge_seen = asyncio.Event()
                self.tool_responses: list[Any] = []
                self.realtime_inputs: list[Any] = []
                self._turn = 0
                self._ws = SimpleNamespace(close_code=1000, close_reason="", state="OPEN")

            async def send_realtime_input(self, **kwargs: Any) -> None:
                self.realtime_inputs.append(kwargs)
                if "text" in kwargs:
                    self.nudge_seen.set()

            async def send_tool_response(self, *, function_responses: list[Any]) -> None:
                self.tool_responses.extend(function_responses)

            async def receive(self):
                if self._turn == 0:
                    await self.nudge_seen.wait()
                    await asyncio.sleep(0.05)
                    self._turn = 1
                    yield turn1_msg
                    return
                if self._turn == 1:
                    await asyncio.sleep(0.1)
                    self._turn = 2
                    yield turn2_msg
                    return
                await asyncio.sleep(5.0)

        cfg = mc.CallConfig(to_number="+34600112233", goal="Pedir nombre y despedirse", max_seconds=15)
        runner = mc.MinervaCallRunner(cfg)
        runner.hfp.audio_state = "msbc_16k"
        runner.hfp.rate_hz = 16000

        written_frames: list[bytes] = []
        runner.hfp.write_tx_frame = lambda f: (written_frames.append(f) or True)  # type: ignore[method-assign]

        async def fast_nudge(session: Any) -> None:
            await asyncio.sleep(0.05)
            await session.send_realtime_input(text="[nudge]")

        runner._silent_pickup_nudge = fast_nudge  # type: ignore[method-assign]

        fake_session = _GatedLiveSession()
        await asyncio.wait_for(runner._run_active_session_loops(fake_session), timeout=6.0)

        # Must have survived fast_nudge returning AND survived turn 1's turn_complete!
        self.assertEqual(runner._outcome, "completed")
        self.assertEqual(runner._hangup_summary, "Contesto Alex.")
        self.assertGreater(len(written_frames), 6)
        self.assertEqual(len(fake_session.tool_responses), 1)
        self.assertTrue(any("text" in r for r in fake_session.realtime_inputs))


class TestTxPacerPrefill(unittest.IsolatedAsyncioTestCase):
    async def test_prefill_burst_and_steady_pacing(self) -> None:
        self.assertGreaterEqual(mc.TX_PREFILL_FRAMES, 12)
        cfg = mc.CallConfig(to_number="600112233", goal="Test prefill")
        runner = mc.MinervaCallRunner(cfg)
        runner.hfp.audio_state = "msbc_16k"
        runner.hfp.rate_hz = 16000

        written: list[bytes] = []
        runner.hfp.write_tx_frame = lambda f: (written.append(f) or True)  # type: ignore[method-assign]

        # Push 20 frames (150 ms) before starting the pacer
        runner.tx_buf.push(b"\x42" * (mc.TX_FRAME_BYTES * 20))
        task = asyncio.create_task(runner._tx_pacer_loop())
        try:
            # Immediately after first loop tick, TX_PREFILL_FRAMES (~105 ms) should be dispatched
            await asyncio.sleep(0.015)
            self.assertGreaterEqual(len(written), mc.TX_PREFILL_FRAMES)
            self.assertLess(len(written), 20)
            # After another ~80 ms, all 20 frames should be paced out cleanly
            await asyncio.sleep(0.09)
            self.assertEqual(len(written), 20)
        finally:
            runner._stop_evt.set()
            await asyncio.wait_for(task, timeout=1.0)



class TestIncomingCallListener(unittest.IsolatedAsyncioTestCase):
    def test_load_incoming_prompt_reloads_and_parses_first_message(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pfile = Path(td) / "incoming.md"
            pfile.write_text(
                "<!-- first_message: Hola, soy Minerva, ¿en qué puedo ayudarte? -->\n"
                "# Prompt v1\nAtiende sobre Producto Alpha.\n",
                encoding="utf-8",
            )
            prompt1, greet1 = mc.load_incoming_prompt(
                str(pfile), lang="es", caller_number="+34600112233"
            )
            self.assertEqual(greet1, "Hola, soy Minerva, ¿en qué puedo ayudarte?")
            self.assertIn("Producto Alpha", prompt1)
            self.assertIn("+34600112233", prompt1)
            self.assertIn("hangup(summary)", prompt1)
            self.assertNotIn("<!--", prompt1)

            # Edit on disk -> immediately reflected on next load
            pfile.write_text(
                "<!-- first_message: Buenas tardes, soy Minerva. -->\n"
                "# Prompt v2\nAtiende sobre Producto Beta.\n",
                encoding="utf-8",
            )
            prompt2, greet2 = mc.load_incoming_prompt(
                str(pfile), lang="es", caller_number="desconocido"
            )
            self.assertEqual(greet2, "Buenas tardes, soy Minerva.")
            self.assertIn("Producto Beta", prompt2)
            self.assertNotIn("Producto Alpha", prompt2)
            self.assertIn("hangup(summary)", prompt2)

            # Missing file falls back cleanly
            prompt_fb, greet_fb = mc.load_incoming_prompt(
                str(Path(td) / "missing.md"), lang="en", caller_number=""
            )
            self.assertIn("Hello, this is Minerva", greet_fb)
            self.assertIn("hangup(summary)", prompt_fb)

    async def test_listen_answers_incoming_call_reloads_prompt_and_hangs_up(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mock_bin = Path(td) / "mock-hfp"
            mock_bin.write_text(MOCK_DAEMON_SCRIPT, encoding="utf-8")
            os.chmod(mock_bin, stat.S_IRWXU)

            prompt_file = Path(td) / "incoming_call_prompt.md"
            prompt_file.write_text(
                "<!-- first_message: Hola, versión uno. -->\n"
                "Instrucciones versión UNO para llamadas entrantes.\n",
                encoding="utf-8",
            )
            transcript_dir = Path(td) / "transcripts"
            control_dir = Path(td) / "ctrl"

            seen_prompts: list[str] = []
            seen_greetings: list[str] = []
            emitted: list[dict[str, Any]] = []
            listening_evt = asyncio.Event()
            call_ended_evts: list[dict[str, Any]] = []
            call_ended_signal = asyncio.Event()

            def on_emit(ev: dict[str, Any]) -> None:
                emitted.append(ev)
                if ev.get("event") == "listening":
                    listening_evt.set()
                elif ev.get("event") == "call_ended":
                    call_ended_evts.append(ev)
                    call_ended_signal.set()

            class _FakeIncomingRunner(mc.MinervaCallRunner):
                async def _run_gemini_call_session(self, api_key: str) -> None:
                    seen_prompts.append(self.cfg.system_prompt or "")
                    seen_greetings.append(self.cfg.first_message)
                    self.transcript.append_utterance("remote", "Hola, llamo por Acme Studio.")
                    self.transcript.append_utterance("minerva", "Perfecto, tomo nota para el equipo.")
                    self._hangup_summary = f"Recado recibido de {self.cfg.to_number}."
                    self._outcome = "completed"
                    await asyncio.sleep(0.02)

            cfg = mc.ListenConfig(
                prompt_file=str(prompt_file),
                lang="es",
                max_seconds=30,
                answer_delay=0.3,
                port="/dev/null",
                hfp_bin=str(mock_bin),
                transcript_dir=str(transcript_dir),
                control_dir=str(control_dir),
                as_json=True,
                max_calls=2,
                api_key="fake-gemini-key",
            )
            daemon = mc.IncomingCallListenerDaemon(
                cfg,
                emit_fn=on_emit,
                log_fn=lambda _: None,
                runner_factory=lambda call_cfg, bridge: _FakeIncomingRunner(call_cfg, hfp=bridge),
            )
            task = asyncio.create_task(daemon.run(watch_stdin=False))
            try:
                await asyncio.wait_for(listening_evt.wait(), timeout=3.0)
                assert daemon.hfp is not None

                # 1st incoming call with prompt v1
                await daemon.hfp.send_command("SIMULATE_RING +34600112233")
                await asyncio.wait_for(call_ended_signal.wait(), timeout=4.0)
                self.assertEqual(len(call_ended_evts), 1)
                ev1 = call_ended_evts[0]
                self.assertTrue(ev1["ok"])
                self.assertEqual(ev1["direction"], "incoming")
                self.assertEqual(ev1["provider"], "gemini")
                self.assertEqual(ev1["model"], "gemini-live-1")
                self.assertEqual(ev1["from"], "+34600112233")
                self.assertIn("Recado recibido de +34600112233", ev1["summary"])
                self.assertTrue(Path(ev1["transcript_md"]).is_file())
                self.assertTrue(Path(ev1["transcript_json"]).is_file())
                self.assertIn("versión UNO", seen_prompts[0])
                self.assertEqual(seen_greetings[0], "Hola, versión uno.")
                # Verify HANGUP was sent and HFP returned to idle
                self.assertEqual(daemon.hfp.call_state, "idle")

                # Edit prompt on disk BEFORE 2nd incoming call (hot reload without restart)
                prompt_file.write_text(
                    "<!-- first_message: Hola, versión dos. -->\n"
                    "Instrucciones versión DOS actualizadas.\n",
                    encoding="utf-8",
                )
                call_ended_signal.clear()
                await daemon.hfp.send_command("SIMULATE_RING +34600998877")
                await asyncio.wait_for(call_ended_signal.wait(), timeout=4.0)
                self.assertEqual(len(call_ended_evts), 2)
                self.assertEqual(call_ended_evts[1]["from"], "+34600998877")
                self.assertIn("versión DOS", seen_prompts[1])
                self.assertNotIn("versión UNO", seen_prompts[1])
                self.assertEqual(seen_greetings[1], "Hola, versión dos.")

                rc = await asyncio.wait_for(task, timeout=3.0)
                self.assertEqual(rc, 0)
            finally:
                if not task.done():
                    daemon.request_stop()
                    await asyncio.wait_for(task, timeout=3.0)

            event_names = [e.get("event") for e in emitted]
            self.assertIn("listening", event_names)
            self.assertEqual(event_names.count("incoming_call"), 2)
            self.assertEqual(event_names.count("call_active"), 2)
            self.assertEqual(event_names.count("call_ended"), 2)

    async def test_listen_pause_and_resume_releases_serial_port(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mock_bin = Path(td) / "mock-hfp"
            mock_bin.write_text(MOCK_DAEMON_SCRIPT, encoding="utf-8")
            os.chmod(mock_bin, stat.S_IRWXU)

            control_dir = Path(td) / "ctrl"
            listening_evt = asyncio.Event()
            paused_evt = asyncio.Event()
            events: list[dict[str, Any]] = []

            def on_emit(ev: dict[str, Any]) -> None:
                events.append(ev)
                if ev.get("event") == "listening":
                    listening_evt.set()
                elif ev.get("event") == "paused":
                    paused_evt.set()

            cfg = mc.ListenConfig(
                prompt_file=str(Path(td) / "missing.md"),
                provider="gemini",
                port="/dev/null",
                hfp_bin=str(mock_bin),
                transcript_dir=str(Path(td) / "transcripts"),
                control_dir=str(control_dir),
                as_json=True,
                api_key="fake-gemini-key",
            )
            daemon = mc.IncomingCallListenerDaemon(cfg, emit_fn=on_emit, log_fn=lambda _: None)
            task = asyncio.create_task(daemon.run(watch_stdin=False))
            try:
                await asyncio.wait_for(listening_evt.wait(), timeout=3.0)
                self.assertIsNotNone(daemon.hfp)
                self.assertTrue((control_dir / "listener.active").is_file())

                # Pause -> closes HFP daemon and releases active marker for outbound phone_call
                daemon.request_pause()
                await asyncio.wait_for(paused_evt.wait(), timeout=3.0)
                self.assertIsNone(daemon.hfp)
                self.assertFalse((control_dir / "listener.active").exists())

                # Resume -> restarts HFP daemon and restores listening state
                listening_evt.clear()
                daemon.request_resume()
                await asyncio.wait_for(listening_evt.wait(), timeout=3.0)
                self.assertIsNotNone(daemon.hfp)
                self.assertTrue((control_dir / "listener.active").is_file())

                daemon.request_stop()
                rc = await asyncio.wait_for(task, timeout=3.0)
                self.assertEqual(rc, 0)
            finally:
                if not task.done():
                    daemon.request_stop()
                    await asyncio.wait_for(task, timeout=3.0)

            self.assertFalse((control_dir / "listener.active").exists())
            self.assertFalse((control_dir / "listener.pid").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
