# Langfuse 웹훅 수신기: POST마다 받은 시각, 헤더, 본문을 JSONL 한 줄로 남긴다.
import http.server, json, datetime
OUT = "/out/webhook.jsonl"
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        rec = {"recv_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="milliseconds"),
               "path": self.path, "headers": dict(self.headers), "body": body.decode("utf-8", "replace")}
        with open(OUT, "a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
http.server.ThreadingHTTPServer(("0.0.0.0", 80), H).serve_forever()
