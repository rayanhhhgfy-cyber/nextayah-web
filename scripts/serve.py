#!/usr/bin/env python3
"""Local web preview with a same-origin proxy to Natlu's published model.

Build first, then run: python3 web/scripts/serve.py --directory build/web
The browser verifies the model SHA-256; the server does not cache model bytes.
"""
import argparse
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlsplit
from urllib.request import Request, urlopen

MODEL = 'zipformer_p_arabic_v3.int8.onnx'
SOURCE = 'https://github.com/Recite-Quran/Natlu/releases/download/models-latest/' + MODEL

class Handler(SimpleHTTPRequestHandler):
    def do_GET(self):
        if urlsplit(self.path).path == '/download-model':
            self.proxy_model(False)
        else:
            super().do_GET()

    def do_HEAD(self):
        if urlsplit(self.path).path == '/download-model':
            self.proxy_model(True)
        else:
            super().do_HEAD()

    def proxy_model(self, head):
        query = parse_qs(urlsplit(self.path).query)
        if query.get('model', [MODEL]) != [MODEL]:
            self.send_error(400, 'Unknown model')
            return
        headers = {'User-Agent': 'Natlu-web-local-preview'}
        if self.headers.get('Range'):
            headers['Range'] = self.headers['Range']
        try:
            request = Request(SOURCE, headers=headers, method='HEAD' if head else 'GET')
            with urlopen(request, timeout=60) as response:
                self.send_response(response.status)
                for key in ('Content-Type', 'Content-Length', 'Content-Range', 'Accept-Ranges'):
                    if response.headers.get(key):
                        self.send_header(key, response.headers[key])
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                if not head:
                    while chunk := response.read(256 * 1024):
                        self.wfile.write(chunk)
        except (HTTPError, URLError, TimeoutError) as error:
            self.send_error(502, 'Model source unavailable')
            print('Model proxy error:', error)
        except (BrokenPipeError, ConnectionResetError):
            pass

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--directory', default='build/web')
    parser.add_argument('--port', type=int, default=8080)
    parser.add_argument('--host', default='127.0.0.1')
    args = parser.parse_args()
    from functools import partial
    ThreadingHTTPServer((args.host, args.port), partial(Handler, directory=args.directory)).serve_forever()
