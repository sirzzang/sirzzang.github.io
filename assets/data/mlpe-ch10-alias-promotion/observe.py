"""2·3단계 관찰기. 이벤트마다 MLflow 별칭, Git, Argo CD, 파드별 응답을 한 줄로 기록한다.

    python observe.py start <결과 파일>              # 기준 시각(t0)을 머리말에 쓴다
    python observe.py snap <결과 파일> "<이벤트>"     # 한 줄 기록
    python observe.py watch <결과 파일> "<이벤트>" <초> # 상태가 바뀔 때마다 기록(롤아웃 관찰)
    python observe.py wait [<파드 이름 뒤 5자>]        # 파드 3개가 준비될 때까지(지정 파드는 재시작까지) 기다린다

줄 형식:
    [t0 기준 mm:ss] 이벤트 | prod=<별칭 버전> git=<브랜치 HEAD> argocd=<sync>@<revision>/<health>
      | <파드>(<컨테이너 시작 시각>,r<재시작 횟수>)=<응답> ... | svc×20: <응답>×<횟수> ...
"""
import json
import os
import subprocess
import sys
import time
from collections import Counter
from datetime import datetime, timezone

from mlflow import MlflowClient

K = ["kubectl", "--context", os.environ.get("KCTX", "kind-ml-study")]
# Kubeflow가 설치한 applications.app.k8s.io CRD가 있어 짧은 이름 application은 Argo CD를 가리키지 않는다
NS, APP, REPLICAS = "alias-demo", "alias-demo", 3
REPO = os.environ.get("GITEA_REPO", "http://localhost:30000/mlops/gitea-ci-example.git")
BRANCH = "alias-demo"
client = MlflowClient(os.environ.get("MLFLOW_TRACKING_URI", "http://127.0.0.1:5051"))

# 관찰용 파드(alias-probe/probe) 안에서 돌린다. 파드 IP마다 한 번, Service로 20번 묻는다
PROBE = r'''
import json, sys, urllib.request
from collections import Counter
def ask(host):
    req = urllib.request.Request(f"http://{host}:8080/invocations", data=b'{"inputs": [[0.0]]}',
                                 headers={"Content-Type": "application/json"})
    try:
        return str(json.load(urllib.request.urlopen(req, timeout=3))["predictions"][0])
    except Exception:
        return "ERR"
print(json.dumps({"pods": {ip: ask(ip) for ip in sys.argv[1:]},
                  "svc": Counter(ask("alias-demo.alias-demo") for _ in range(20))}))
'''


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def epoch(iso):
    return datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()


def rel(t, t0):
    s = int(round(t - t0))
    return f"{'-' if s < 0 else '+'}{abs(s) // 60:02d}:{abs(s) % 60:02d}"


def alias():
    try:
        return "v" + client.get_model_version_by_alias("alias-demo", "prod").version
    except Exception:
        return "?"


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
    return sorted(out, key=lambda x: (x["started"] or "9", x["name"]))


def responses(ps):
    ips = [p["ip"] for p in ps if p["ready"] and not p["terminating"]]
    r = sh(K + ["-n", "alias-probe", "exec", "probe", "--", "python", "-c", PROBE, *ips])
    return json.loads(r.stdout) if r.returncode == 0 else {"pods": {}, "svc": {}}


def state(t0):
    ps = pods()
    resp = responses(ps)
    cells = []
    for p in ps:
        if p["terminating"]:
            val = "종료중"
        elif not p["ready"]:
            val = "미준비"
        else:
            val = resp["pods"].get(p["ip"], "?")
        started = rel(epoch(p["started"]), t0) if p["started"] else "-"
        cells.append(f'{p["name"]}({started},r{p["restarts"]})={val}')
    svc = " ".join(f"{k}×{v}" for k, v in sorted(resp["svc"].items()))
    return f"prod={alias()} git={git_head()} argocd={argocd()} | {' '.join(cells)} | svc×20: {svc}"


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


def snap(path, event):
    t0 = read_t0(path)
    write(path, f"[{rel(time.time(), t0)}] {event} | {state(t0)}")


def watch(path, event, seconds):
    """상태(시각 제외)가 바뀔 때만 한 줄 남긴다. 버전이 섞인 구간의 시작과 끝이 보인다."""
    t0, end, last = read_t0(path), time.time() + float(seconds), None
    while time.time() < end:
        s = state(t0)
        if s != last:
            write(path, f"[{rel(time.time(), t0)}] {event} | {s}")
            last = s
        time.sleep(1)


def wait(restarted=None, timeout=240):
    end = time.time() + timeout
    while time.time() < end:
        ps = pods()
        live = [p for p in ps if not p["terminating"]]
        ok = len(ps) == REPLICAS and all(p["ready"] for p in live) and len(live) == REPLICAS
        if restarted:
            ok = ok and any(p["name"] == restarted and p["restarts"] > 0 for p in live)
        if ok:
            return
        time.sleep(1)
    sys.exit("파드 준비 대기 시간 초과")


if __name__ == "__main__":
    cmd, *args = sys.argv[1:]
    {"start": start, "snap": snap, "watch": watch, "wait": wait}[cmd](*args)
