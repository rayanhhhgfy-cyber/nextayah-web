'use strict';
// Exact substring Levenshtein search, mirroring recite_quran's Dart DP path.
// All work runs in this Worker so searching the whole Quran cannot block UI or
// the audio callback. No transcript or reference is sent to a server.
function search(query, text, maxDist) {
  const n = query.length, m = text.length;
  if (!n || !m || maxDist < 0) return [];
  let prev = new Int32Array(n + 1), prevStart = new Int32Array(n + 1);
  let curr = new Int32Array(n + 1), currStart = new Int32Array(n + 1);
  for (let i = 0; i <= n; i++) prev[i] = i;
  const matches = [];
  for (let j = 1; j <= m; j++) {
    curr[0] = 0; currStart[0] = j;
    const char = text.charCodeAt(j - 1);
    for (let i = 1; i <= n; i++) {
      let dist = prev[i - 1] + (query.charCodeAt(i - 1) === char ? 0 : 1);
      let start = prevStart[i - 1];
      let alt = prev[i] + 1, altStart = prevStart[i];
      if (alt < dist || (alt === dist && altStart > start)) { dist = alt; start = altStart; }
      alt = curr[i - 1] + 1; altStart = currStart[i - 1];
      if (alt < dist || (alt === dist && altStart > start)) { dist = alt; start = altStart; }
      curr[i] = dist; currStart[i] = start;
    }
    if (curr[n] <= maxDist) matches.push({start: currStart[n], end: j, dist: curr[n]});
    [prev, curr] = [curr, prev]; [prevStart, currStart] = [currStart, prevStart];
  }
  matches.sort((a, b) => a.start - b.start || a.end - b.end || a.dist - b.dist);
  if (!matches.length) return matches;
  const filtered = [];
  let current = matches[0];
  for (let i = 1; i < matches.length; i++) {
    const next = matches[i];
    if (next.start < current.end) {
      if (next.dist < current.dist || (next.dist === current.dist &&
          next.end - next.start < current.end - current.start)) current = next;
    } else { filtered.push(current); current = next; }
  }
  filtered.push(current);
  return filtered;
}
self.onmessage = event => {
  const {id, query, reference, maxDist} = event.data;
  try { self.postMessage({id, matches: search(query, reference, maxDist)}); }
  catch (error) { self.postMessage({id, error: String(error)}); }
};
