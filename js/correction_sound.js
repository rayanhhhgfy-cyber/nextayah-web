(() => {
  let ctx = null;
  const getContext = () => {
    if (!ctx) {
      const AC = window.AudioContext || window.webkitAudioContext;
      if (!AC) return null;
      ctx = new AC();
    }
    if (ctx.state === 'suspended') ctx.resume().catch(() => {});
    return ctx;
  };
  window.natluPrimeCorrectionSound = () => { try { getContext(); } catch (_) {} };
  // Clear "wrong" cue: two descending low buzzes (square + triangle
  // blend), unmistakably an error, short enough not to mask recitation.
  window.natluPlayCorrectionSound = () => {
    try {
      const ac = getContext();
      if (!ac || ac.state !== 'running') return;
      const start = ac.currentTime;
      const buzz = (t0, f0, f1, dur, vol) => {
        const osc = ac.createOscillator();
        const sub = ac.createOscillator();
        const gain = ac.createGain();
        osc.type = 'square';
        sub.type = 'triangle';
        osc.frequency.setValueAtTime(f0, t0);
        osc.frequency.exponentialRampToValueAtTime(f1, t0 + dur);
        sub.frequency.setValueAtTime(f0 / 2, t0);
        sub.frequency.exponentialRampToValueAtTime(f1 / 2, t0 + dur);
        gain.gain.setValueAtTime(0.0001, t0);
        gain.gain.exponentialRampToValueAtTime(vol, t0 + 0.012);
        gain.gain.exponentialRampToValueAtTime(0.0001, t0 + dur);
        osc.connect(gain); sub.connect(gain); gain.connect(ac.destination);
        osc.start(t0); sub.start(t0);
        osc.stop(t0 + dur + 0.02); sub.stop(t0 + dur + 0.02);
      };
      buzz(start, 220, 165, 0.16, 0.12);
      buzz(start + 0.19, 185, 130, 0.22, 0.14);
    } catch (_) {}
  };

  // --- "Your voice" word clip playback (v32) ---
  // just_audio's web backend cannot play StreamAudioSource, so the
  // recorded WAV clip is played through WebAudio instead. This shares
  // the correction-sound AudioContext (iOS caps live contexts).
  // natluPlayWavClip(base64) resolves to the clip duration in seconds
  // once playback has started, or -1 if it could not play.
  // natluStopWavClip() stops the current clip (and cancels a clip
  // that is still decoding).
  let clipSource = null;
  let clipGeneration = 0;
  const stopClipSource = () => {
    if (!clipSource) return;
    const src = clipSource;
    clipSource = null;
    src.onended = null;
    try { src.stop(); } catch (_) {}
    try { src.disconnect(); } catch (_) {}
  };
  window.natluStopWavClip = () => {
    clipGeneration++;
    stopClipSource();
  };
  window.natluPlayWavClip = (base64) => {
    // Everything up to the first await runs synchronously inside the
    // tap gesture: creating/resuming the AudioContext here is what
    // iOS Safari requires before it will output any sound.
    const generation = ++clipGeneration;
    stopClipSource();
    let ac = null;
    try {
      ac = getContext();
      if (ac && ac.state !== 'running') {
        // Unlock iOS audio in-gesture with a silent buffer as well.
        const silent = ac.createBuffer(1, 1, ac.sampleRate);
        const unlock = ac.createBufferSource();
        unlock.buffer = silent;
        unlock.connect(ac.destination);
        unlock.start(0);
        const resumed = ac.resume();
        if (resumed && resumed.catch) resumed.catch(() => {});
      }
    } catch (_) {}
    return (async () => {
      try {
        if (!ac || !base64) return -1;
        if (ac.state !== 'running') {
          // Give resume() a brief chance; if iOS still refuses
          // (e.g. 'interrupted'), report failure instead of hanging.
          await Promise.race([
            ac.resume().catch(() => {}),
            new Promise((r) => setTimeout(r, 600)),
          ]);
          if (generation !== clipGeneration) return -1;
          if (ac.state !== 'running') return -1;
        }
        const binary = atob(base64);
        const bytes = new Uint8Array(binary.length);
        for (let i = 0; i < binary.length; i++) {
          bytes[i] = binary.charCodeAt(i);
        }
        // decodeAudioData: promise form on modern Safari, callback
        // form on older WebKit. Support both.
        const audioBuffer = await new Promise((resolve, reject) => {
          let settled = false;
          const ok = (buf) => { if (!settled) { settled = true; resolve(buf); } };
          const bad = (err) => { if (!settled) { settled = true; reject(err); } };
          try {
            const p = ac.decodeAudioData(bytes.buffer, ok, bad);
            if (p && p.then) p.then(ok, bad);
          } catch (err) { bad(err); }
        });
        if (generation !== clipGeneration) return -1; // stopped meanwhile
        if (ac.state !== 'running') {
          await Promise.race([
            ac.resume().catch(() => {}),
            new Promise((r) => setTimeout(r, 600)),
          ]);
          if (generation !== clipGeneration || ac.state !== 'running') {
            return -1;
          }
        }
        stopClipSource();
        const src = ac.createBufferSource();
        src.buffer = audioBuffer;
        src.connect(ac.destination);
        src.onended = () => {
          if (clipSource === src) clipSource = null;
        };
        clipSource = src;
        src.start(0);
        return audioBuffer.duration;
      } catch (err) {
        console.warn('[Natlu] natluPlayWavClip failed:', err);
        return -1;
      }
    })();
  };
})();
