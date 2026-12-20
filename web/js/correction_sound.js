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
})();
