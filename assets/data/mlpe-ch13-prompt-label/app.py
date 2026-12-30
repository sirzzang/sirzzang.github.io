"""프롬프트 label-demo의 production 버전과 SDK 캐시 상태를 돌려주는 실험용 앱.

LLM은 부르지 않는다. 관측 대상은 앱이 받은 프롬프트 버전이고, LLM 호출은 그 뒤의 일이라
반영 시점에 영향을 주지 않는다. 프로세스 하나(ThreadingHTTPServer)라 파드마다 캐시가 하나다.

    GET /         get_prompt(label="production") 결과와 호출 전후 캐시 상태(JSON), generation 하나 기록
    GET /healthz  Langfuse를 부르지 않는다(readiness probe용)
"""
import json
import logging
import signal
import socket
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from langfuse import Langfuse

# SDK 경고에도 시각이 찍히게 한다
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("app")

POD = socket.gethostname()
NAME, LABEL = "label-demo", "production"
FALLBACK = "label-demo fallback: 코드 안 기본 프롬프트"
KEY = f"{NAME}-label:{LABEL}"  # SDK 캐시 키 형식(prompt_cache.py generate_cache_key)
lf = Langfuse()  # LANGFUSE_PUBLIC_KEY, LANGFUSE_SECRET_KEY, LANGFUSE_HOST 환경 변수


def cache_item():
    # 실험용 계측: SDK 비공개 속성(3.1.3)으로 캐시 항목을 읽는다. 운영 코드에서 쓰지 않는다
    return lf._resources.prompt_cache.get(KEY)


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):  # 기본 접근 로그 대신 요청마다 JSON 한 줄을 남긴다
        pass

    def reply(self, code, body):
        data = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/healthz":
            return self.reply(200, {"ok": True})
        t = time.time()
        item = cache_item()
        exp_before = item._expiry if item else None
        stale = item.is_expired() if item else None  # 참고값. 판정은 exp_after가 바뀐 시점으로 한다
        p = lf.get_prompt(NAME, label=LABEL, fallback=FALLBACK)
        latency_ms = round((time.time() - t) * 1000)
        item = cache_item()
        body = {"pod": POD, "version": p.version, "is_fallback": p.is_fallback, "stale": stale,
                "exp_before": exp_before, "exp_after": item._expiry if item else None,
                "t": round(t, 3), "latency_ms": latency_ms}
        # 프롬프트를 연결한 generation. fallback이면 SDK가 연결을 만들지 않는다
        with lf.start_as_current_generation(name="answer", prompt=p, metadata={"pod": POD}) as g:
            g.update(output=p.compile())
        log.info("req %s", json.dumps(body))
        self.reply(200, body)


def on_term(*_):
    # 아직 보내지 않은 스팬을 내보내고 끝낸다. server.shutdown()은 serve_forever와 같은 스레드라 부르지 않는다
    log.info("SIGTERM: flush")
    lf.flush()
    sys.exit(0)


signal.signal(signal.SIGTERM, on_term)
log.info("listen :8080 pod=%s", POD)
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
