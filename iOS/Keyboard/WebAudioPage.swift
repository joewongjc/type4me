import Foundation

// Adapted from WebAudioCapture.swift in stephancill/ios-keyboard-dictation
// (https://github.com/stephancill/ios-keyboard-dictation). See
// WebAudioCapture.swift for the MIT license notice.

/// The page `WebAudioCapture` runs.
enum WebAudioPage {
    /// Averages the input down to 16-bit samples at `outputRate` and emits
    /// them `size` at a time. The emitted array is reused: copy it.
    static let resampler = """
    const makeResampler = (inputRate, outputRate, size, emit) => {
      const step = inputRate / outputRate;
      const output = new Int16Array(size);
      let written = 0, position = 0, sum = 0, count = 0;
      return {
        push(input) {
          for (const sample of input) {
            sum += sample; count += 1; position += 1;
            if (position < step) continue;
            const value = Math.max(-1, Math.min(1, sum / count)) * 32767;
            sum = 0; count = 0;
            // More than once only when the input is slower than the output.
            while (position >= step) {
              position -= step;
              output[written++] = value;
              if (written === size) { emit(output); written = 0; }
            }
          }
        },
        flush() {
          if (written > 0) emit(output.subarray(0, written));
          written = 0;
        },
      };
    };
    """

    /// Without a heartbeat from the keyboard for this long, the page closes
    /// the microphone by itself.
    static let heartbeatLimitMS = 2_000

    static let html = """
    <!doctype html><html><body><script>
    \(resampler)
    const post = (type, id, extra) =>
      window.webkit.messageHandlers.capture.postMessage({ type, id, ...extra });
    // Script messages carry no binary types, hence base64.
    const encode = samples =>
      btoa(String.fromCharCode.apply(null, new Uint8Array(samples.buffer, samples.byteOffset, samples.byteLength)));

    let lastHeartbeat = 0;
    let active = null;
    window.captureHeartbeat = () => { lastHeartbeat = performance.now(); };
    window.stopCapture = id => {
      if (active && active.id === id) active.stop();
      post('stopped', id);
    };
    window.startCapture = async id => {
      if (active) active.release();
      let released = false, stream, context, source, processor, sink, resampler;
      const audioSession = navigator.audioSession;
      const release = () => {
        if (released) return;
        released = true;
        clearInterval(watchdog);
        if (processor) { processor.onaudioprocess = null; processor.disconnect(); }
        source?.disconnect();
        sink?.disconnect();
        stream?.getTracks().forEach(track => track.stop());
        context?.close().catch(() => {});
        try { if (audioSession) audioSession.type = 'auto'; } catch (_) {}
        if (active === run) active = null;
      };
      const fail = reason => {
        if (released) return;
        resampler?.flush();
        release();
        post('failed', id, { reason });
      };
      const run = { id, release, stop() { resampler?.flush(); release(); } };
      active = run;
      lastHeartbeat = performance.now();
      const watchdog = setInterval(() => {
        if (performance.now() - lastHeartbeat > \(heartbeatLimitMS)) fail('heartbeat-lost');
      }, 250);
      try {
        try { if (audioSession) audioSession.type = 'play-and-record'; } catch (_) {}
        stream = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
        });
        if (released) { stream.getTracks().forEach(track => track.stop()); return; }
        const track = stream.getAudioTracks()[0];
        track.onended = () => fail('track-ended');
        // A muted track keeps delivering silence, so it counts as lost.
        track.onmute = () => fail('track-muted');
        // Created only now: an AudioContext can take audio focus.
        context = new AudioContext({ latencyHint: 'interactive' });
        await context.resume();
        if (released) { context.close().catch(() => {}); return; }
        context.onstatechange = () => { if (context.state !== 'running') fail('context-' + context.state); };
        if (audioSession) audioSession.onstatechange = () => {
          if (audioSession.state === 'interrupted') fail('audio-session-interrupted');
        };
        resampler = makeResampler(context.sampleRate, \(KeyboardAudio.sampleRate), \(KeyboardAudio.chunkSamples),
          samples => post('audio', id, { data: encode(samples) }));
        processor = context.createScriptProcessor(1024, 1, 1);
        processor.onaudioprocess = event => resampler.push(event.inputBuffer.getChannelData(0));
        // Silent output: the processor only runs while it is connected.
        sink = context.createGain();
        sink.gain.value = 0;
        processor.connect(sink);
        sink.connect(context.destination);
        source = context.createMediaStreamSource(stream);
        source.connect(processor);
        post('started', id, { sampleRate: context.sampleRate });
      } catch (error) {
        fail(error.name + ': ' + error.message);
      }
    };
    post('ready', '');
    </script></body></html>
    """
}
