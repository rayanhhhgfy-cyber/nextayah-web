// Private in-browser worker bridge. No queries leave the device.
(() => {
  let worker, nextId = 0;
  const pending = new Map();
  function reset(error) {
    if (worker) worker.terminate();
    worker = null;
    for (const item of pending.values()) { clearTimeout(item.timer); item.reject(error); }
    pending.clear();
  }
  window.natluPhoneticSearch = (query, reference, maxDist) => new Promise((resolve, reject) => {
    try {
      if (!worker) {
        worker = new Worker(new URL('js/phonetic_search_worker.js', document.baseURI));
        worker.onmessage = event => {
          const {id, matches, error} = event.data;
          const item = pending.get(id);
          if (!item) return;
          clearTimeout(item.timer); pending.delete(id);
          if (error) item.reject(new Error(error)); else item.resolve(JSON.stringify(matches));
        };
        worker.onerror = () => reset(new Error('Phonetic search worker failed'));
      }
      const id = ++nextId;
      const timer = setTimeout(() => reset(new Error('Phonetic search timed out')), 15000);
      pending.set(id, {resolve, reject, timer});
      worker.postMessage({id, query, reference, maxDist});
    } catch (error) { reset(error); reject(error); }
  });
})();
