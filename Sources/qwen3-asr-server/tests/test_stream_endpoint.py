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
    """Replace mlx_qwen3_asr.streaming with a fake windowed decoder."""
    calls = {"init": [], "feed": []}

    class State:
        def __init__(self, context):
            self.context = context
            self.samples = 0
            self.text = ""

    def init_streaming(model, context="", chunk_size_sec=2.0, max_context_sec=30.0, **_):
        calls["init"].append({"model": model, "context": context,
                              "chunk": chunk_size_sec, "max_context": max_context_sec})
        return State(context)

    def feed_audio(pcm_chunk, state, model=None):
        if decode_delay:
            time.sleep(decode_delay)
        state.samples += len(pcm_chunk)
        state.text = f"live {state.samples / SR:.1f}s"
        calls["feed"].append(len(pcm_chunk))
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
    assert all(n == SR for n in calls["feed"]), "live decoder gets one chunk per call"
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
