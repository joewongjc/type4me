"""Tests for the single-model /ws/stream endpoint with a fake model.

Run from Sources/qwen3-asr-server with a venv that has fastapi, httpx,
numpy and pytest (MLX is not needed):

    python -m pytest tests -q
"""

import sys
import threading
import time
import types
from pathlib import Path

import numpy as np
import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import server  # noqa: E402

SR = server.SAMPLE_RATE


def pcm(seconds: float, amplitude: int = 3000) -> bytes:
    n = int(seconds * SR)
    t = np.arange(n)
    wave = (amplitude * np.sin(2 * np.pi * 440 * t / SR)).astype("<i2")
    return wave.tobytes()


def silence(seconds: float) -> bytes:
    return b"\x00\x00" * int(seconds * SR)


class FakeResult:
    def __init__(self, text):
        self.text = text


class FakeSession:
    """Offline transcribe: reports how many seconds of audio it saw."""

    def __init__(self, delay: float = 0.0):
        self.model = object()
        self.calls = []
        self.delay = delay
        self.lock = threading.Lock()

    def transcribe(self, audio, context=""):
        with self.lock:
            self.calls.append((len(audio), context))
        if self.delay:
            time.sleep(self.delay)
        return FakeResult(f"final {len(audio) / SR:.1f}s")


def install_fake_streaming(monkeypatch, decode_delay: float = 0.0):
    """Replace mlx_qwen3_asr.streaming with a fake windowed decoder.

    feed_audio mirrors mlx-qwen3-asr 0.4.4: samples go into state.buffer and
    `while len(buffer) >= chunk_size_samples` pops one chunk and re-decodes
    the window (one decode per iteration). Only decoded samples show up in
    the text, so the preview reflects real decode progress.
    """
    calls = {"init": [], "feed": [], "decodes": [], "window_max": 0}

    class State:
        def __init__(self, context, chunk_samples, max_context_samples):
            self.context = context
            self.chunk_size_samples = chunk_samples
            self.max_context_samples = max_context_samples
            self.buffer = np.array([], dtype=np.float32)
            self.audio_accum = np.array([], dtype=np.float32)
            self.decoded = 0
            self.text = ""

    def init_streaming(model, context="", chunk_size_sec=2.0, max_context_sec=30.0, **_):
        calls["init"].append({"model": model, "context": context,
                              "chunk": chunk_size_sec, "max_context": max_context_sec})
        return State(context, int(chunk_size_sec * SR), int(max_context_sec * SR))

    def feed_audio(pcm_chunk, state, model=None):
        calls["feed"].append(len(pcm_chunk))
        state.buffer = np.concatenate([state.buffer, pcm_chunk])
        while len(state.buffer) >= state.chunk_size_samples:
            chunk = state.buffer[:state.chunk_size_samples]
            state.buffer = state.buffer[state.chunk_size_samples:]
            # _extend_window: commit (start a new window) when it would overflow.
            if len(state.audio_accum) + len(chunk) > state.max_context_samples:
                state.audio_accum = np.array([], dtype=np.float32)
            state.audio_accum = np.concatenate([state.audio_accum, chunk])
            calls["window_max"] = max(calls["window_max"], len(state.audio_accum))
            if decode_delay:
                time.sleep(decode_delay)  # one _decode_and_update per iteration
            state.decoded += len(chunk)
            calls["decodes"].append(len(chunk))
            # Real Qwen3 echoes the hotword context on silent audio.
            if server._too_short_or_silent(state.audio_accum):
                state.text = state.context
            else:
                state.text = f"live {state.decoded / SR:.1f}s"
        return state

    streaming = types.ModuleType("mlx_qwen3_asr.streaming")
    streaming._WindowPrefixCache = object
    streaming.init_streaming = init_streaming
    streaming.feed_audio = feed_audio
    package = types.ModuleType("mlx_qwen3_asr")
    package.streaming = streaming
    monkeypatch.setitem(sys.modules, "mlx_qwen3_asr", package)
    monkeypatch.setitem(sys.modules, "mlx_qwen3_asr.streaming", streaming)
    return calls


@pytest.fixture
def fake_server(monkeypatch):
    sess = FakeSession()
    monkeypatch.setattr(server, "_session", sess)
    monkeypatch.setattr(server, "_model_path", "/models/Qwen3-ASR-1.7B")
    monkeypatch.setattr(server, "_hotword_context", "Type4Me Claude")
    monkeypatch.setattr(server, "STREAM_CHUNK_SEC", 1.0)
    return sess


def receive_until_completed(ws, limit=50):
    messages = []
    for _ in range(limit):
        msg = ws.receive_json()
        messages.append(msg)
        if msg["type"] in ("completed", "error"):
            break
    return messages


def test_health_reports_loaded_model_path(fake_server, monkeypatch):
    install_fake_streaming(monkeypatch)
    body = TestClient(server.app).get("/health").json()
    assert body["status"] == "ok"
    assert body["model_path"] == "/models/Qwen3-ASR-1.7B"
    assert body["live_streaming"] is True


def test_live_partials_while_recording_then_whole_recording_final(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        for _ in range(3):
            ws.send_bytes(pcm(1.0))
        first = ws.receive_json()
        assert first == {"type": "transcript", "text": "live 1.0s", "is_final": False}
        ws.send_bytes(pcm(0.5))  # tail shorter than a chunk
        ws.send_bytes(b"")
        messages = [first] + receive_until_completed(ws)

    partials = [m["text"] for m in messages if m["type"] == "transcript" and not m["is_final"]]
    finals = [m for m in messages if m["type"] == "transcript" and m["is_final"]]
    assert partials and partials == sorted(set(partials), key=partials.index)
    assert len(finals) == 1
    # Final is one offline pass over the whole 3.5 s recording.
    assert finals[0]["text"] == "final 3.5s"
    assert messages[-1] == {"type": "completed"}
    assert messages.index(finals[0]) == len(messages) - 2, "nothing after final except completed"
    assert calls["init"][0]["context"] == "Type4Me Claude"
    assert calls["init"][0]["model"] == "/models/Qwen3-ASR-1.7B"
    assert all(n % SR == 0 for n in calls["feed"]), "live decoder gets whole chunks only"
    assert fake_server.calls[-1] == (int(3.5 * SR), "Type4Me Claude")


def test_final_is_sent_even_when_empty(fake_server, monkeypatch):
    install_fake_streaming(monkeypatch)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(b"\x00\x00" * int(0.5 * SR))  # silence: guard skips the model
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)
    assert messages[-2] == {"type": "transcript", "text": "", "is_final": True}
    assert messages[-1] == {"type": "completed"}
    assert fake_server.calls == []


def test_stop_does_not_wait_for_live_backlog(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch, decode_delay=0.3)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(6.0))  # six chunks queued at once
        time.sleep(0.05)
        started = time.monotonic()
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)
        elapsed = time.monotonic() - started
    assert messages[-2]["is_final"] is True
    assert messages[-2]["text"] == "final 6.0s"
    assert len(calls["feed"]) < 6, "remaining chunks are skipped once stop arrives"
    assert elapsed < 1.5


def test_slow_decode_coalesces_backlog_into_fewer_decodes(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch, decode_delay=0.4)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        # Audio arrives faster than a decode takes: 8 x 1 s chunks in ~0.4 s.
        for _ in range(8):
            ws.send_bytes(pcm(1.0))
            time.sleep(0.05)
        previews = []
        while True:
            msg = ws.receive_json()
            previews.append(msg["text"])
            if msg["text"] == "live 8.0s":
                break
            assert len(previews) < 8, previews
        decodes_during_recording = len(calls["decodes"])
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)

    # Without coalescing this would be 8 decodes (3.2 s); the backlog is
    # decoded in one pass after the first chunk, so the preview catches up.
    assert decodes_during_recording <= 3, calls["decodes"]
    assert sum(calls["decodes"]) == 8 * SR, "every sample decoded exactly once"
    assert sum(calls["feed"]) == 8 * SR
    assert previews[-1] == "live 8.0s"
    assert messages[-2] == {"type": "transcript", "text": "final 8.0s", "is_final": True}
    assert fake_server.calls[-1][0] == 8 * SR


def test_coalesced_decodes_stay_within_context_window(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch, decode_delay=0.0)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(70.0))  # a large backlog at once
        while ws.receive_json()["text"] != "live 70.0s":
            pass
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)

    limit = int((server.STREAM_MAX_CONTEXT_SEC - server.STREAM_COMMIT_LOOKBACK_SEC) * SR)
    assert max(calls["decodes"]) <= limit
    assert calls["window_max"] <= int(server.STREAM_MAX_CONTEXT_SEC * SR)
    assert sum(calls["decodes"]) == 70 * SR, "no lost or duplicated audio"
    assert len(calls["decodes"]) == 3  # 28 s + 28 s + 14 s instead of 70 passes
    assert messages[-2]["text"] == "final 70.0s"


def test_normal_cadence_decodes_one_chunk_at_a_time(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch, decode_delay=0.0)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        for i in range(1, 4):
            ws.send_bytes(pcm(1.0))
            assert ws.receive_json()["text"] == f"live {i:.1f}s"
        ws.send_bytes(b"")
        receive_until_completed(ws)
    assert calls["decodes"] == [SR, SR, SR]


def test_fallback_without_library_streaming_uses_windowed_transcribe(fake_server, monkeypatch):
    monkeypatch.setattr(server, "_streaming_supported", lambda: False)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(1.0))
        first = ws.receive_json()
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)
    assert first == {"type": "transcript", "text": "final 1.0s", "is_final": False}
    assert messages[-2] == {"type": "transcript", "text": "final 1.0s", "is_final": True}


def test_disconnect_mid_recording_is_clean(fake_server, monkeypatch):
    install_fake_streaming(monkeypatch)
    client = TestClient(server.app)
    with client.websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(1.5))
    # The server keeps working for the next connection.
    with client.websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(1.0))
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)
    assert messages[-1] == {"type": "completed"}
    assert messages[-2]["text"] == "final 1.0s"


def test_disconnect_during_pending_final_cancels_queued_decode(fake_server, monkeypatch):
    """A disconnect while the final is waiting for the lock skips that decode.

    sess.transcribe cannot be interrupted mid-decode; this covers a final that
    is still queued. A following /transcribe must not wait on the skipped work.
    """
    install_fake_streaming(monkeypatch)
    held = threading.Event()
    release = threading.Event()

    def hold_lock():
        with server._inference_lock:
            held.set()
            release.wait(timeout=5)

    client = TestClient(server.app)
    with client.websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(1.0))
        assert ws.receive_json()["is_final"] is False
        holder = threading.Thread(target=hold_lock)
        holder.start()
        assert held.wait(timeout=2)
        ws.send_bytes(b"")
        time.sleep(0.15)  # final is queued behind the held lock
        ws.close()

    time.sleep(0.15)  # server notices the disconnect and cancels the token
    release.set()
    holder.join(timeout=2)

    started = time.monotonic()
    response = client.post("/transcribe", content=pcm(1.0))
    elapsed = time.monotonic() - started
    assert response.status_code == 200
    assert response.json()["text"] == "final 1.0s"
    assert elapsed < 1.0, "skipped final must not keep the next decode waiting"
    # The cancelled final never entered sess.transcribe; only the HTTP call did.
    assert fake_server.calls == [(int(1.0 * SR), "Type4Me Claude")]


def test_leading_silence_never_decodes_or_sends_hotword_text(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(silence(2.0))
        time.sleep(0.15)
        assert calls["feed"] == []
        assert calls["decodes"] == []
        ws.send_bytes(pcm(1.0))
        first = ws.receive_json()
        ws.send_bytes(b"")
        messages = [first] + receive_until_completed(ws)

    partials = [m["text"] for m in messages if m["type"] == "transcript" and not m["is_final"]]
    assert first == {"type": "transcript", "text": "live 1.0s", "is_final": False}
    assert "Type4Me Claude" not in partials
    assert all(text for text in partials)
    assert calls["feed"] == [SR]
    assert calls["decodes"] == [SR]
    # Final pass still covers the leading silence plus the speech.
    assert fake_server.calls[-1] == (int(3.0 * SR), "Type4Me Claude")
    assert messages[-2]["text"] == "final 3.0s"


def test_sub_chunk_and_short_audio_skip_library_decode(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch)
    live = server._LiveStream(fake_server, chunk_sec=1.0)
    token = server.CancelToken()
    short = server._bytes_to_audio(pcm(0.2))
    silent = server._bytes_to_audio(silence(1.0))

    assert live.feed(short, token) == ""
    assert live.feed(silent, token) == ""
    assert calls["feed"] == []
    assert calls["decodes"] == []
    assert live.state is None

    spoken = live.feed(server._bytes_to_audio(pcm(1.0)), token)
    assert spoken == "live 1.0s"
    assert calls["decodes"] == [SR]


def test_speech_after_leading_silence_decodes(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(silence(1.0))
        ws.send_bytes(pcm(1.0))
        first = ws.receive_json()
        ws.send_bytes(b"")
        messages = [first] + receive_until_completed(ws)

    assert first["text"] == "live 1.0s"
    assert first["text"] != "Type4Me Claude"
    assert calls["decodes"] == [SR]
    assert messages[-2]["text"] == "final 2.0s"


def test_quiet_chunk_after_speech_still_decodes(fake_server, monkeypatch):
    calls = install_fake_streaming(monkeypatch)
    with TestClient(server.app).websocket_connect("/ws/stream") as ws:
        ws.send_bytes(pcm(1.0))
        first = ws.receive_json()
        assert first["text"] == "live 1.0s"
        ws.send_bytes(silence(1.0))
        second = ws.receive_json()
        ws.send_bytes(b"")
        messages = [first, second] + receive_until_completed(ws)

    assert second == {"type": "transcript", "text": "live 2.0s", "is_final": False}
    assert calls["decodes"] == [SR, SR]
    assert "Type4Me Claude" not in [m.get("text") for m in messages]
    assert messages[-2]["text"] == "final 2.0s"


def test_legacy_ws_endpoint_is_unchanged(fake_server, monkeypatch):
    install_fake_streaming(monkeypatch)
    with TestClient(server.app).websocket_connect("/ws") as ws:
        ws.send_bytes(pcm(1.0))
        ws.send_bytes(b"")
        messages = receive_until_completed(ws)
    assert messages == [
        {"type": "transcript", "text": "final 1.0s", "is_final": True},
        {"type": "completed"},
    ]
