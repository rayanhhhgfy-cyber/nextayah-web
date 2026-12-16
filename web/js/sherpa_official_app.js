// Bridge between Sherpa-ONNX WebAssembly and Flutter Dart application
// Handles VFS initialization, audio chunk feeding, and IndexedDB model caching.

var Module = window.Module = window.Module || {};

Module.locateFile = function(path, scriptDirectory = '') {
  if (path.endsWith('.wasm')) {
    return 'wasm/' + path.replace(/^wasm\//, '');
  }
  return scriptDirectory ? (scriptDirectory + path) : path;
};

let recognizer = null;
let recognizerStream = null;
let isRecognizerReady = false;
let isWasmLoaded = false;
let initializationError = '';
let lastResult = '';
const SAMPLE_RATE = 16000;

Module.printErr = function(text) {
  console.error('[Sherpa WASM Error]', text);
};

Module.onAbort = function(what) {
  console.error('[Sherpa WASM Aborted]', what);
};

Module.onRuntimeInitialized = function() {
  console.log('[Sherpa] WASM runtime initialized.');
  isWasmLoaded = true;
};

window.isWasmModuleLoaded = () => isWasmLoaded;
window.getOfficialSherpaError = () => initializationError;
window.isOfficialSherpaReady = () => isRecognizerReady;

let isWasmScriptInjected = false;
window.loadSherpaWasmRuntime = function() {
  if (isWasmScriptInjected || isWasmLoaded) return;
  isWasmScriptInjected = true;
  const s = document.createElement('script');
  s.src = 'js/sherpa-onnx-wasm-main-asr.js';
  s.async = true;
  document.head.appendChild(s);
};

// Write asset bytes directly into Emscripten Virtual File System (VFS)
window.writeSherpaAssetToVFS = function(filename, bytes) {
  try {
    const cleanName = filename.replace(/^(\.\/|\/)/, '');
    const fullPath = '/' + cleanName;

    // 1. Emscripten Module.FS API
    if (Module.FS && Module.FS.writeFile) {
      try {
        if (Module.FS.analyzePath && Module.FS.analyzePath(fullPath).exists) {
          Module.FS.unlink(fullPath);
        }
      } catch (_) {}
      Module.FS.writeFile(fullPath, bytes);
      return true;
    }

    // 2. Emscripten FS_createDataFile / FS_unlink API
    if (Module.FS_createDataFile) {
      if (Module.FS_unlink) {
        try { Module.FS_unlink(fullPath); } catch (_) {}
      }
      Module.FS_createDataFile('/', cleanName, bytes, true, true, true);
      return true;
    }

    console.error('[Sherpa] No VFS API available on Module!');
    return false;
  } catch (e) {
    console.error(`[Sherpa] Failed to write ${filename} to VFS:`, e);
    return false;
  }
};

// Initialize the Sherpa OnlineRecognizer
window.initSherpaRecognizer = function(modelFilename, tokensFilename) {
  window.loadSherpaWasmRuntime();
  const cleanM = (modelFilename || 'zipformer_p_arabic_v3.int8.onnx').replace(/^(\.\/|\/)/, '');
  const cleanT = (tokensFilename || 'quran_tokens.txt').replace(/^(\.\/|\/)/, '');

  const fullM = '/' + cleanM;
  const fullT = '/' + cleanT;

  function cleanupVFS() {
    if (Module.FS && Module.FS.unlink) {
      try {
        if (Module.FS.analyzePath && Module.FS.analyzePath(fullM).exists) Module.FS.unlink(fullM);
      } catch (_) {}
    } else if (Module.FS_unlink) {
      try { Module.FS_unlink(fullM); } catch (_) {}
    }
  }

  try {
    Module.modelPath = fullM;
    Module.tokensPath = fullT;

    recognizer = createOnlineRecognizer(Module);
    if (!recognizer || !recognizer.handle) {
      throw new Error('OnlineRecognizer handle is invalid');
    }
    isRecognizerReady = true;
    console.log('[Sherpa] Recognizer created successfully.');

    // Release 72MB VFS memory immediately after C++ engine loads weights into memory
    cleanupVFS();
    return true;
  } catch (e) {
    console.error('[Sherpa] Failed to create recognizer:', e);
    cleanupVFS();
    return false;
  }
};

function primeRecognizer() {
  if (recognizer && recognizerStream) {
    const priming = new Float32Array(4800); // 300ms silence
    recognizerStream.acceptWaveform(SAMPLE_RATE, priming);
    while (recognizer.isReady(recognizerStream)) {
      recognizer.decode(recognizerStream);
    }
  }
}

// Feed audio samples from Dart AudioProcessor into the Sherpa recognizer
window.feedSherpaAudioChunk = function(chunk, isFinal) {
  if (!chunk) return;
  let samples = chunk;
  if (!(samples instanceof Float32Array)) {
    if (samples && samples.buffer) {
      samples = new Float32Array(samples.buffer, samples.byteOffset || 0, samples.length);
    } else {
      samples = new Float32Array(chunk);
    }
  }
  if (!samples || samples.length === 0) return;

  if (!isRecognizerReady || !recognizer) return;

  if (!recognizerStream) {
    recognizerStream = recognizer.createStream();
    primeRecognizer();
  }

  recognizerStream.acceptWaveform(SAMPLE_RATE, samples);

  if (isFinal) {
    try {
      recognizerStream.inputFinished();
    } catch (_) {}
  }

  while (recognizer.isReady(recognizerStream)) {
    recognizer.decode(recognizerStream);
  }

  const isEndpoint = recognizer.isEndpoint(recognizerStream);
  const fullResult = recognizer.getResult(recognizerStream);
  const resultText = (fullResult && fullResult.text) ? fullResult.text : '';

  if (resultText && resultText !== lastResult) {
    lastResult = resultText;
    if (window.dartSherpaOnResult) {
      window.dartSherpaOnResult(JSON.stringify(fullResult), false);
    }
  }

  if ((isEndpoint || isFinal) && window.dartSherpaOnResult) {
    window.dartSherpaOnResult(JSON.stringify(fullResult), true);
  }
};
globalThis.feedSherpaAudioChunk = window.feedSherpaAudioChunk;

window.resetOfficialSherpaBuffer = function() {
  if (recognizer && recognizerStream) {
    recognizer.reset(recognizerStream);
    primeRecognizer();
  }
  lastResult = '';
};

// --- IndexedDB Caching ---
var DB_NAME = window.SHERPA_DB_NAME || 'SherpaModelDB';
var STORE_NAME = 'models';
window.sherpaModelStorageStatus = 'unknown';

function openDB() {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = (e) => {
      const db = e.target.result;
      if (!db.objectStoreNames.contains(STORE_NAME)) db.createObjectStore(STORE_NAME);
    };
    req.onsuccess = (e) => resolve(e.target.result);
    req.onerror = (e) => reject(e.target.error);
  });
}

async function getCachedModel(url) {
  try {
    const db = await openDB();
    return await new Promise((resolve) => {
      const tx = db.transaction(STORE_NAME, 'readonly');
      const req = tx.objectStore(STORE_NAME).get(url);
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => resolve(null);
      tx.oncomplete = () => db.close();
      tx.onabort = () => db.close();
    });
  } catch (_) {
    return null;
  }
}

// Published by Natlu in its models-latest GitHub release metadata.
// Pinning the content digest prevents an untrusted mirror or an HTML error page
// from being accepted as an ONNX model. A new version requires a reviewed pin.
const MODEL_SIZE = 72705392;
const MODEL_SHA256 = '6a5ddafa9c5e5c01260d30264031b341785bdc152e9ef1d569b41c8c278508eb';
const MODEL_URL = '/download-model?model=zipformer_p_arabic_v3.int8.onnx';
async function verifiedModel(buffer) {
  if (!(buffer instanceof ArrayBuffer) || buffer.byteLength !== MODEL_SIZE ||
      !globalThis.crypto || !crypto.subtle) return false;
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', buffer));
  return Array.from(hash, byte => byte.toString(16).padStart(2, '0')).join('') === MODEL_SHA256;
}
async function cacheModel(url, buffer) {
  const db = await openDB();
  try {
    await new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_NAME, 'readwrite');
      tx.objectStore(STORE_NAME).put(buffer, url);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error || new Error('Model storage failed'));
      tx.onabort = () => reject(tx.error || new Error('Model storage aborted'));
    });
    if (navigator.storage && navigator.storage.persist) {
      await navigator.storage.persist().catch(() => false);
    }
  } finally { db.close(); }
}

window.isSherpaModelCached = async function() {
  try { return await verifiedModel(await getCachedModel(MODEL_URL)); }
  catch (_) { return false; }
};

// --- Progress Reporting to Flutter ---
function reportSherpaModelProgress(loaded, total) {
  const currentTotal = (total && total > 0) ? total : 72705392;
  const fraction = Math.min(1.0, Math.max(0.0, loaded / currentTotal));
  if (typeof window.dartOnModelDownloadProgress === 'function') {
    try {
      window.dartOnModelDownloadProgress(loaded, currentTotal, fraction);
    } catch (_) {}
  }
}
window.reportSherpaModelProgress = reportSherpaModelProgress;

// --- Multi-Chunk Downloader with Live Progress Tracking ---
let activeModelDownloadPromise = null;

window.fetchSherpaModel = async function(url) {
  window.loadSherpaWasmRuntime();
  if (activeModelDownloadPromise) return activeModelDownloadPromise;

  activeModelDownloadPromise = (async () => {
    try {
      // Only the same-origin proxy for the reviewed publisher release is allowed.
      const targetUrl = MODEL_URL;

      const cached = await getCachedModel(targetUrl);
      if (await verifiedModel(cached)) {
        window.sherpaModelStorageStatus = 'saved';
        reportSherpaModelProgress(cached.byteLength, cached.byteLength);
        return new Uint8Array(cached);
      }

      // Initial progress report (0%)
      reportSherpaModelProgress(0, 72705392);

      // Probe only our pinned publisher proxy. No unreviewed mirror fallback.
      let totalSize = MODEL_SIZE;
      let supportsRanges = false;
      const activeUrl = targetUrl;
      try {
        const headRes = await fetch(activeUrl, { method: 'HEAD' });
        if (headRes.ok) {
          const length = Number(headRes.headers.get('content-length'));
          if (length && length !== MODEL_SIZE) throw new Error('Unexpected model size');
          supportsRanges = headRes.headers.get('accept-ranges') === 'bytes';
        }
      } catch (e) { console.warn('[Sherpa] Model probe failed:', e); }

      let arrayBuffer = null;
      if (supportsRanges && totalSize > 10000000) {
        try {
          // 4-way parallel chunk download
          const numChunks = 4;
          const chunkSize = Math.ceil(totalSize / numChunks);
          const chunkLoaded = new Array(numChunks).fill(0);

          const updateProgress = () => {
            const sum = chunkLoaded.reduce((a, b) => a + b, 0);
            reportSherpaModelProgress(sum, totalSize);
          };

          const chunkPromises = Array.from({ length: numChunks }, (_, i) => {
            const start = i * chunkSize;
            const end = Math.min(start + chunkSize - 1, totalSize - 1);
            const expectedSize = end - start + 1;

            return new Promise((resolve, reject) => {
              const xhr = new XMLHttpRequest();
              xhr.open('GET', activeUrl, true);
              xhr.responseType = 'arraybuffer';
              xhr.setRequestHeader('Range', `bytes=${start}-${end}`);

              xhr.onprogress = (e) => {
                chunkLoaded[i] = Math.min(e.loaded, expectedSize);
                updateProgress();
              };

              xhr.onload = () => {
                if (xhr.status === 206 && xhr.response.byteLength === expectedSize &&
                    xhr.getResponseHeader('Content-Range') === `bytes ${start}-${end}/${totalSize}`) {
                  chunkLoaded[i] = xhr.response.byteLength;
                  updateProgress();
                  resolve({ index: i, buffer: xhr.response });
                } else if (xhr.status === 200 && xhr.response.byteLength > 50000000) {
                  // Upstream server returned entire file in this request
                  chunkLoaded[i] = xhr.response.byteLength;
                  updateProgress();
                  resolve({ index: 0, fullBuffer: xhr.response });
                } else {
                  reject(new Error(`Chunk ${i} HTTP ${xhr.status}`));
                }
              };
              xhr.onerror = () => reject(new Error(`Chunk ${i} failed`));
              xhr.send();
            });
          });

          const results = await Promise.all(chunkPromises);
          const fullRes = results.find((r) => r && r.fullBuffer);
          if (fullRes) {
            arrayBuffer = fullRes.fullBuffer;
          } else {
            results.sort((a, b) => a.index - b.index);
            const assembled = new Uint8Array(totalSize);
            let offset = 0;
            for (const r of results) {
              assembled.set(new Uint8Array(r.buffer), offset);
              offset += r.buffer.byteLength;
            }
            arrayBuffer = assembled.buffer;
          }
        } catch (chunkErr) {
          console.warn('[Sherpa] Multi-chunk download failed, gracefully falling back to single stream:', chunkErr);
          arrayBuffer = null;
        }
      }

      if (!arrayBuffer) {
        // Single-stream fallback with live progress
        arrayBuffer = await new Promise((resolve, reject) => {
          const xhr = new XMLHttpRequest();
          xhr.open('GET', activeUrl, true);
          xhr.responseType = 'arraybuffer';
          xhr.onprogress = (e) => {
            reportSherpaModelProgress(e.loaded, e.total || totalSize);
          };
          xhr.onload = () => {
            if (xhr.status >= 200 && xhr.status < 300 && xhr.response.byteLength > 1000000) {
              reportSherpaModelProgress(xhr.response.byteLength, xhr.response.byteLength);
              resolve(xhr.response);
            } else {
              reject(new Error(`HTTP ${xhr.status}`));
            }
          };
          xhr.onerror = () => reject(new Error('Network error'));
          xhr.send();
        });
      }

      if (!(await verifiedModel(arrayBuffer))) {
        throw new Error('Model integrity verification failed');
      }
      // Do not replace any existing cached model until verification succeeds.
      try {
        await cacheModel(targetUrl, arrayBuffer);
        window.sherpaModelStorageStatus = 'saved';
      } catch (storageError) {
        window.sherpaModelStorageStatus = 'failed';
        console.warn('[Sherpa] Model verified but could not be saved for offline use:', storageError);
      }
      reportSherpaModelProgress(totalSize, totalSize);
      return new Uint8Array(arrayBuffer);
    } catch (err) {
      console.error('[Sherpa] Model download failed:', err);
      activeModelDownloadPromise = null;
      return null;
    }
  })();

  return activeModelDownloadPromise;
};
