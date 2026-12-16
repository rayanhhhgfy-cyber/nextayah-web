// Only the reviewed upstream Natlu model release is proxied. The browser
// independently verifies its pinned SHA-256 before caching or loading it.
const MODEL = 'zipformer_p_arabic_v3.int8.onnx';
const SOURCE = 'https://github.com/Recite-Quran/Natlu/releases/download/models-latest/' + MODEL;

export async function onRequest({ request }) {
  const headers = new Headers({
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Methods': 'GET, HEAD, OPTIONS',
    'Access-Control-Allow-Headers': 'Range',
    'Access-Control-Expose-Headers': 'Content-Length, Content-Range, Accept-Ranges',
    'Cross-Origin-Resource-Policy': 'cross-origin',
    'Cache-Control': 'no-store',
  });
  if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers });
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    return new Response('Method not allowed', { status: 405, headers });
  }
  const model = new URL(request.url).searchParams.get('model') || MODEL;
  if (model !== MODEL) return new Response('Unknown model', { status: 400, headers });

  try {
    const upstreamHeaders = new Headers();
    const range = request.headers.get('Range');
    if (range) upstreamHeaders.set('Range', range);
    const upstream = await fetch(SOURCE, {
      method: request.method,
      headers: upstreamHeaders,
      redirect: 'follow',
    });
    for (const name of ['content-type', 'content-length', 'content-range', 'accept-ranges']) {
      const value = upstream.headers.get(name);
      if (value) headers.set(name, value);
    }
    return new Response(request.method === 'HEAD' ? null : upstream.body, {
      status: upstream.status,
      headers,
    });
  } catch (_) {
    return new Response('Model source unavailable', { status: 502, headers });
  }
}
