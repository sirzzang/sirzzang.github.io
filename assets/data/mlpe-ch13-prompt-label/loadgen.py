"""관찰용 파드에서 파드 IP로 직접 묻는 부하기. 파드마다 스레드 하나, 2초 간격, 요청 timeout 20초.

    python loadgen.py <출력 파일> <파드이름=IP> ...     /tmp/loadgen.stop 파일이 생기면 끝낸다

한 줄: epoch pod version is_fallback stale exp_before exp_after latency_ms  (연결 실패는 ERR 줄)
"""
import json
import os
import sys
import threading
import time
import urllib.request

OUT, TARGETS, STOP = sys.argv[1], [a.split("=") for a in sys.argv[2:]], "/tmp/loadgen.stop"
lock = threading.Lock()


def write(line):
    with lock, open(OUT, "a") as f:
        f.write(line + "\n")


def run(name, ip):
    while not os.path.exists(STOP):
        t = time.time()
        try:
            r = json.load(urllib.request.urlopen(f"http://{ip}:8080/", timeout=20))
            write(f"{t:.3f} {name} v{r['version']} {r['is_fallback']} {r['stale']} "
                  f"{r['exp_before']} {r['exp_after']} {r['latency_ms']}")
        except Exception as e:
            write(f"{t:.3f} {name} ERR {type(e).__name__}")
        time.sleep(max(0.0, 2 - (time.time() - t)))


if os.path.exists(STOP):
    os.remove(STOP)
threads = [threading.Thread(target=run, args=(n, ip)) for n, ip in TARGETS]
for th in threads:
    th.start()
for th in threads:
    th.join()
