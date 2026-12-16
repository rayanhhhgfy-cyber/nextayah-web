// An optional, quiet, non-verbal cue for a possible correction. It does not
// classify mistakes; Natlu's existing tracker supplies the tentative event.
(() => {
  let context;
  function getContext() {
    const AudioContextClass = window.AudioContext || window.webkitAudioContext;
    if (!AudioContextClass) return null;
    if (!context || context.state === 'closed') context = new AudioContextClass();
    return context;
  }
  // Called directly from the setting switch's user gesture to satisfy autoplay
  // policies. Failure is harmless and does not affect the microphone.
  window.natluPrimeCorrectionSound = () => {
    try {
      const ctx = getContext();
      if (ctx && ctx.state === 'suspended') ctx.resume().catch(() => {});
    } catch (_) {}
  };
  window.natluPlayCorrectionSound = () => {
    try {
      const ctx = getContext();
      if (!ctx || ctx.state !== 'running') return;
      const start = ctx.currentTime;
      const tone = ctx.createOscillator();
      const gain = ctx.createGain();
      tone.type = 'sine';
      tone.frequency.value = 660;
      gain.gain.setValueAtTime(0.0001, start);
      gain.gain.exponentialRampToValueAtTime(0.055, start + 0.015);
      gain.gain.exponentialRampToValueAtTime(0.0001, start + 0.16);
      tone.connect(gain).connect(ctx.destination);
      tone.start(start);
      tone.stop(start + 0.17);
      tone.onended = () => { tone.disconnect(); gain.disconnect(); };
    } catch (_) {}
  };
})();
