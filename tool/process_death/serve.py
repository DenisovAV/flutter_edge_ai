#!/usr/bin/env python3
"""Host server for the install process-death device test.

Every model path is a file of fixed, deterministic bytes: 4 KiB for a name
ending in .json, .model or .txt, else 2 MiB + 123 (over core's 1 MB floor
for model files). The first path segment says how it is served:

  /ok/<name>          whole
  /stall/<name>       half its bytes, then held (while holding is on)
  /stall-tts/<name>   whole, except matcha_decoder_fp16.tflite, held

Holding is on at start. Control endpoints (GET, JSON answers):

  /__control                          the app's phase, point and variant
  /__control?phase=&point=&variant=   sets them (the driver)
  /__stalled                          names held now
  /__served                           {name: times served whole}
  /__requested                        {name: requests received}
  /__release                          held responses send the rest; new
                                      ones are served whole until /__hold
  /__hold                             holding on again
  /__reset                            held responses close short; holding on
  /__refuse                           held responses close short; every
                                      request of a held name answers 404
                                      (a final failure, never retried)
                                      until /__hold or /__release

Python standard library only. Usage: serve.py [--host H] [--port 18765]
"""

import argparse
import hashlib
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

SMALL = (".json", ".model", ".txt")
TTS_STALLED = {"matcha_decoder_fp16.tflite"}

_lock = threading.Condition()
_stalled = {}  # name -> held responses
_served = {}  # name -> responses sent whole
_requested = {}  # name -> requests received
_holding = True
_generation = 0  # raised by /__release and /__reset
_closing = False  # set with a /__reset or /__refuse generation
_refusing = False  # held names answer 404
_control = {"phase": "", "point": "", "variant": ""}


def body_of(name):
    size = 4096 if name.endswith(SMALL) else 2 * 1024 * 1024 + 123
    seed = hashlib.sha256(name.encode()).digest()
    return (seed * (size // len(seed) + 1))[:size]


def stalls(mode, name):
    return mode == "stall" or (mode == "stall-tts" and name in TTS_STALLED)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        print("[serve] " + fmt % args, flush=True)

    def _parts(self):
        url = urlparse(self.path)
        path = url.path.strip("/").split("/")
        return path[0], path[-1], parse_qs(url.query)

    def _json(self, value):
        data = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_HEAD(self):
        mode, name, _ = self._parts()
        self.send_response(200)
        if mode.startswith("__"):
            self.send_header("Content-Length", "0")
        else:
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(body_of(name))))
        self.end_headers()

    def do_GET(self):
        global _holding, _generation, _closing, _refusing
        mode, name, query = self._parts()
        if mode == "__control":
            with _lock:
                for key in ("phase", "point", "variant"):
                    if key in query:
                        _control[key] = query[key][0]
                self._json(dict(_control))
            return
        if mode == "__stalled":
            with _lock:
                self._json(sorted(n for n, c in _stalled.items() if c > 0))
            return
        if mode == "__served":
            with _lock:
                self._json(dict(_served))
            return
        if mode == "__requested":
            with _lock:
                self._json(dict(_requested))
            return
        if mode in ("__release", "__reset", "__hold", "__refuse"):
            with _lock:
                if mode != "__hold":
                    _generation += 1
                    _closing = mode in ("__reset", "__refuse")
                    _lock.notify_all()
                _holding = mode != "__release"
                _refusing = mode == "__refuse"
            self._json({mode[2:]: True})
            return
        if mode not in ("ok", "stall", "stall-tts"):
            self.send_error(404)
            return
        with _lock:
            _requested[name] = _requested.get(name, 0) + 1
            refused = _refusing and stalls(mode, name)
        if refused:
            self.send_error(404)
            return
        body = body_of(name)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        with _lock:
            hold = _holding and stalls(mode, name)
        if not hold:
            self.wfile.write(body)
            with _lock:
                _served[name] = _served.get(name, 0) + 1
            return
        self.wfile.write(body[: len(body) // 2])
        self.wfile.flush()
        with _lock:
            _stalled[name] = _stalled.get(name, 0) + 1
            held_at = _generation
            try:
                while _generation == held_at:
                    _lock.wait(1.0)
            finally:
                _stalled[name] -= 1
            close = _closing
        if close:
            # The connection closes short: the downloader sees a failure.
            self.close_connection = True
            return
        self.wfile.write(body[len(body) // 2 :])
        with _lock:
            _served[name] = _served.get(name, 0) + 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=18765)
    parser.add_argument("--host", default="127.0.0.1")
    args = parser.parse_args()
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.daemon_threads = True
    print(f"[serve] listening on {args.host}:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
