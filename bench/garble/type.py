#!/usr/bin/env python3 -I
"""The typing test: serves type.html on this Mac only, reads each line live with the decoder, and saves the keys.

  type.py            then open http://127.0.0.1:8473 in any browser (#copy for the thirty lines); build once first with `BUILD_ONLY=1 run.sh`

Keys, their times and what was meant go to ~/halftype-lab-private/garble/<start>.jsonl, never to the repo: how someone types is private.
The model starts with the first key and stops after 10 idle minutes; the page can stay open.
"""
import http.server, json, os, pathlib, subprocess, threading, time

HERE, PORT = pathlib.Path(__file__).resolve().parent, 8473
WORK = pathlib.Path(os.environ.get("GARBLE_WORK", pathlib.Path.home() / "Library/Caches/halftype-garble"))
MODEL = pathlib.Path.home() / "Library/Application Support/Halftype/gemma-4-E2B.Q4_K_M.gguf"
SAVE = pathlib.Path(os.environ.get("GARBLE_SAVE", pathlib.Path.home() / "halftype-lab-private/garble"))
lock, decoder, used = threading.Lock(), None, 0.0


def read(line):
    global decoder, used
    with lock:
        if decoder is None or decoder.poll() is not None:
            decoder = subprocess.Popen([WORK / "garble", MODEL, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                                       env={**os.environ, "GGML_METAL_RESIDENCY_KEEP_ALIVE_S": "15"})
        used = time.time()
        decoder.stdin.write(json.dumps({"context": line["context"], "keys": line["keys"]}) + "\n")
        decoder.stdin.flush()
        return decoder.stdout.readline()


def rest():
    while True:
        time.sleep(30)
        with lock:
            if decoder and decoder.poll() is None and time.time() - used > 600:
                decoder.stdin.close()
                decoder.wait()


class Page(http.server.BaseHTTPRequestHandler):
    def answer(self, body, kind="application/json", code=200):
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer((HERE / "type.html").read_bytes(), "text/html; charset=utf-8") if self.path == "/" else self.answer(b"", code=404)

    def do_POST(self):
        # Only our own page may post: another site open in the browser could otherwise write here.
        if self.headers.get("Origin") != f"http://127.0.0.1:{PORT}":
            return self.answer(b"", code=403)
        line = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/read":
            text = read(line)
            self.answer(text.encode(), code=200 if text else 500)
        elif self.path == "/save":
            SAVE.mkdir(parents=True, exist_ok=True)
            with open(SAVE / f"{int(line.pop('start'))}.jsonl", "a") as f:
                f.write(json.dumps(line) + "\n")
            self.answer(b"{}")
        else:
            self.answer(b"", code=404)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    threading.Thread(target=rest, daemon=True).start()
    http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Page).serve_forever()
