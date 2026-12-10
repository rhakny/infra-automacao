# Converte o áudio PCM do Gemini TTS (24 kHz, 16 bits, mono) em OGG/Opus, o formato de mensagem de voz do WhatsApp.
# POST /  corpo JSON: {"pcm_b64": "...", "rate": 24000}  ->  resposta: audio/ogg
import base64, json, subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        try:
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            pcm = base64.b64decode(body["pcm_b64"])
            rate = str(int(body.get("rate", 24000)))
        except Exception as e:
            return self._send(400, f"pedido invalido: {e}".encode(), "text/plain")
        p = subprocess.run(
            ["ffmpeg", "-loglevel", "error", "-f", "s16le", "-ar", rate, "-ac", "1", "-i", "pipe:0",
             "-c:a", "libopus", "-b:a", "32k", "-application", "voip", "-f", "ogg", "pipe:1"],
            input=pcm, capture_output=True)
        if p.returncode != 0:
            return self._send(500, p.stderr, "text/plain")
        self._send(200, p.stdout, "audio/ogg")

    def _send(self, code, data, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

ThreadingHTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
