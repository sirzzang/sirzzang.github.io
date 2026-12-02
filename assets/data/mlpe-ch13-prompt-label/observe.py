"""관찰기(호스트, 표준 라이브러리만). 이벤트마다 production label 위치, Git, Argo CD, 파드 상태를 한 줄로 남긴다.

    python observe.py start <결과 파일>                    # 기준 시각(t0)을 머리말에 쓴다
    python observe.py snap <결과 파일> "<이벤트>" [ask]      # 한 줄 기록. ask를 주면 파드마다 한 번, Service로 20번 묻는다
    python observe.py wait [<파드 이름 뒤 5자>]              # 파드 3개가 준비될 때까지(지정 파드는 재시작까지) 기다린다
    python observe.py targets                              # loadgen.py에 넘길 <파드 뒤 5자>=<IP> 목록

줄 형식:
    [t0 기준 mm:ss] 이벤트 | production=v<N> git=<브랜치 HEAD> argocd=<sync>@<revision>/<health>
      | <파드>(<컨테이너 시작 시각>,r<재시작 횟수>)=<응답> ... | svc×20: <응답>×<횟수> ...
파드에 묻는 것 자체가 요청이라 캐시 갱신을 일으킨다. 그래서 ask는 일부러 묻는 때에만 쓴다.
응답 표기: v<N>, fallback이면 [F], 만료된 캐시에서 나간 응답이면 [S]
"""
import json
import os
import subprocess
import sys
import time
from collections import Counter
from datetime import datetime, timezone

K = ["kubectl", "--context", os.environ.get("KCTX", "kind-ml-study")]
# Kubeflow가 설치한 applications.app.k8s.io CRD가 있어 짧은 이름 application은 Argo CD를 가리키지 않는다
NS = APP = BRANCH = "prompt-label-demo"
REPLICAS = 3
REPO = os.environ.get("GITEA_REPO", "http://localhost:30000/mlops/gitea-ci-example.git")
EXEC = K + ["-n", NS, "exec", "probe", "--"]

# 관찰용 파드 안에서 돌린다. 파드 IP마다 한 번, Service로 20번 묻는다
PROBE = r'''
import json, sys, urllib.request
from collections import Counter
def ask(host):
    try:
        r = json.load(urllib.request.urlopen(f"http://{host}:8080/", timeout=20))
        return f"v{r['version']}" + ("[F]" if r["is_fallback"] else "") + ("[S]" if r["stale"] else "")
    except Exception:
        return "ERR"
print(json.dumps({"pods": {ip: ask(ip) for ip in sys.argv[1:]},
                  "svc": Counter(ask("prompt-label-demo") for _ in range(20))}))
'''


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def epoch(iso):
    return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()


def rel(t, t0):
    s = int(round(t - t0))
    return f"{'-' if s < 0 else '+'}{abs(s) // 60:02d}:{abs(s) % 60:02d}"


def production():
    # 관찰용 파드에서 캐시를 끄고 조회한다(앱 파드의 캐시와 무관)
    out = sh(EXEC + ["python", "prompts.py", "current"]).stdout.strip()
    return out.split("=")[1] if out.startswith("production=") else "?"


def git_head():
    out = sh(["git", "ls-remote", REPO, f"refs/heads/{BRANCH}"]).stdout.split()
    return out[0][:7] if out else "-"


def argocd():
    r = sh(K + ["-n", "argocd", "get", "applications.argoproj.io", APP, "-o", "json"])
    if r.returncode:
        return "-"
    s = json.loads(r.stdout).get("status", {})
    sync = s.get("sync", {})
    return f'{sync.get("status", "?")}@{sync.get("revision", "")[:7]}/{s.get("health", {}).get("status", "?")}'


def pods():
    r = sh(K + ["-n", NS, "get", "pods", "-l", f"app={APP}", "-o", "json"])
    out = []
    for p in json.loads(r.stdout)["items"] if r.returncode == 0 else []:
        cs = (p["status"].get("containerStatuses") or [{}])[0]
        out.append({
            "name": p["metadata"]["name"][-5:],
            "ip": p["status"].get("podIP"),
            "started": cs.get("state", {}).get("running", {}).get("startedAt"),
            "restarts": cs.get("restartCount", 0),
            "ready": cs.get("ready", False),
            "terminating": "deletionTimestamp" in p["metadata"],
        })
    return sorted(out, key=lambda x: x["name"])


def state(t0, ask):
    ps = pods()
    resp = {"pods": {}, "svc": {}}
    if ask:
        ips = [p["ip"] for p in ps if p["ready"] and not p["terminating"]]
        r = sh(EXEC + ["python", "-c", PROBE, *ips])
        resp = json.loads(r.stdout) if r.returncode == 0 else resp
    cells = []
    for p in ps:
        val = "종료중" if p["terminating"] else "미준비" if not p["ready"] else resp["pods"].get(p["ip"], "-")
        started = rel(epoch(p["started"]), t0) if p["started"] else "-"
        cells.append(f'{p["name"]}({started},r{p["restarts"]})={val}')
    line = f"production={production()} git={git_head()} argocd={argocd()} | {' '.join(cells)}"
    if ask:
        line += " | svc×20: " + " ".join(f"{k}×{v}" for k, v in sorted(resp["svc"].items()))
    return line


def read_t0(path):
    with open(path) as f:
        return float(f.readline().split("epoch=")[1].split()[0])


def write(path, line):
    print(line)
    with open(path, "a") as f:
        f.write(line + "\n")


def start(path):
    t0 = time.time()
    iso = datetime.fromtimestamp(t0, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(path, "w") as f:
        f.write(f"# t0={iso} epoch={t0:.0f}  (각 줄의 [mm:ss]와 파드 시작 시각은 t0 기준)\n")
    print(f"t0={iso}")


def snap(path, event, ask=""):
    t0 = read_t0(path)
    write(path, f"[{rel(time.time(), t0)}] {event} | {state(t0, ask == 'ask')}")


def wait(restarted=None, timeout=240):
    end = time.time() + timeout
    while time.time() < end:
        live = [p for p in pods() if not p["terminating"]]
        ok = len(live) == REPLICAS and all(p["ready"] for p in live)
        if restarted:
            ok = ok and any(p["name"] == restarted and p["restarts"] > 0 for p in live)
        if ok:
            return
        time.sleep(1)
    sys.exit("파드 준비 대기 시간 초과")


def targets():
    print(" ".join(f'{p["name"]}={p["ip"]}' for p in pods() if not p["terminating"]))


if __name__ == "__main__":
    cmd, *args = sys.argv[1:]
    {"start": start, "snap": snap, "wait": wait, "targets": targets}[cmd](*args)
