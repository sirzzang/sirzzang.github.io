#!/bin/bash
# step1(실험 1): 떠 있는 레플리카 3개가 프롬프트 label 이동을 각각 언제 반영하는가
#   꾸준한 부하 중 이동과 롤백 → 부하를 멈추고 5분 유휴 뒤 질의 → 부하 중 이동 직후 컨테이너 하나 재시작
# 전제: setup.sh 완료, 배포 뒤 앱 파드에 / 요청 0건(캐시 데우기 순서를 지키려고), production=v1
set -euo pipefail
cd "$(dirname "$0")"
NS=prompt-label-demo NODE=${KIND_NODE:-ml-study-control-plane}
K="kubectl --context ${KCTX:-kind-ml-study}"
P="$K -n $NS exec probe --"
R=results/step1.txt LG=/tmp/step1_loadgen.txt
snap() { python3 observe.py snap "$R" "$@"; }
note() { echo "  $*" | tee -a "$R"; }
move() { $P python prompts.py move "$1" | sed 's/^/  /' | tee -a "$R"; }
ask() {  # 파드 하나에 / 를 한 번 묻는다(관찰용 파드에서)
  $P python -c "import json,sys,urllib.request; r=json.load(urllib.request.urlopen('http://$1:8080/',timeout=20)); print(sys.argv[1], 'v%s stale=%s exp_before=%s exp_after=%s t=%s' % (r['version'], r['stale'], r['exp_before'], r['exp_after'], r['t']))" "$2"
}
loadgen_start() { $P sh -c "nohup python loadgen.py $LG $TARGETS >/tmp/loadgen.log 2>&1 &"; }
loadgen_stop() { $P touch /tmp/loadgen.stop; sleep 3; }
reqs_since() {  # 시각 이후 앱 로그의 요청 줄 수(파드별)
  for p in $($K -n $NS get pods -l app=$NS -o name); do
    printf '%s=%s ' "${p: -5}" "$($K -n $NS logs "$p" --since-time="$1" | grep -c ' req ' || true)"
  done
}
restart() {  # 파드 하나의 앱 컨테이너만 SIGTERM 뒤 10초 유예로 멈춘다(기본값 -t 0은 바로 SIGKILL). kubelet이 같은 파드에 새 컨테이너를 띄운다
  local pod pid cid
  pod=$($K -n $NS get pods -l app=$NS -o name | grep "$1\$" | cut -d/ -f2)
  pid=$(docker exec "$NODE" crictl pods --name "$pod" -q)
  cid=$(docker exec "$NODE" crictl ps --pod "$pid" --name app -q)
  note "restart $1 crictl stop -t 10 at=$(python3 -c "import time; print(f\"{time.time():.3f}\")")"
  docker exec "$NODE" crictl stop -t 10 "$cid" >/dev/null
}
just_refreshed() {  # 부하 로그에서 방금(2.5초 안) exp_after가 바뀐 파드 하나
  $P python -c "
import time
while True:
    last, changed = {}, {}
    for l in open('$LG').read().splitlines()[-60:]:
        f = l.split()
        if len(f) < 8: continue
        if f[1] in last and f[6] != last[f[1]]: changed[f[1]] = float(f[0])
        last[f[1]] = f[6]
    c = [p for p, t in changed.items() if time.time() - t < 2.5]
    if c: print(c[0]); break
    time.sleep(0.5)"
}

python3 observe.py start "$R"
TARGETS=$(python3 observe.py targets)
note "targets $TARGETS"
snap "배포 뒤, / 요청 0건"
note "배포 뒤 앱 로그 요청 수: $(reqs_since 2026-01-01T00:00:00Z)"

# 1. 캐시 위상 벌리기: 파드마다 약 20초 간격으로 한 번씩 질의
for t in $TARGETS; do note "warm $(ask "${t#*=}" "${t%=*}")"; sleep 20; done
loadgen_start
sleep 10; snap "부하 시작 뒤"

# 2. 꾸준한 부하 중 이동과 롤백. 가장 늦은 파드도 만료 경계 + 요청 간격 두 개 안에 바뀌도록 150초씩 본다
move 2; sleep 30; snap "이동 30초 뒤 (Service 20회 포함)" ask; sleep 120; snap "이동 150초 뒤"
move 1; sleep 150; snap "롤백 150초 뒤"

# 3. 부하를 멈추고 이동, 5분 유휴. 유휴 동안은 앱 파드에 묻지 않는다
loadgen_stop
IDLE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
move 2; snap "부하 중지 뒤 이동"
sleep 300
note "유휴 5분 동안 앱 로그 요청 수: $(reqs_since "$IDLE")"
for t in $TARGETS; do  # 위상을 다시 벌리려고 파드 사이에 20초를 둔다
  note "idle-q1 $(ask "${t#*=}" "${t%=*}")"; sleep 1; note "idle-q2 $(ask "${t#*=}" "${t%=*}")"; sleep 20
done
snap "유휴 뒤 질의 끝"

# 4. 부하 재개, 방금 갱신한 파드 하나를 고르고 label을 옮긴 직후 그 파드의 컨테이너만 재시작
loadgen_start; sleep 70
POD=$(just_refreshed); note "방금 갱신한 파드: $POD"
move 1; restart "$POD"
python3 observe.py wait "$POD"; snap "재시작한 파드 준비"
sleep 90; snap "이동 90초 뒤"
loadgen_stop

# 결과 수집
$K -n $NS cp probe:$LG results/step1_loadgen.txt >/dev/null
: > results/step1_app_log.txt
for p in $($K -n $NS get pods -l app=$NS -o name); do
  if [ "${p: -5}" = "$POD" ]; then
    echo "### ${p: -5} (재시작 전 컨테이너, --previous)" >> results/step1_app_log.txt
    $K -n $NS logs "$p" --previous --timestamps >> results/step1_app_log.txt
  fi
  echo "### ${p: -5}" >> results/step1_app_log.txt
  $K -n $NS logs "$p" --timestamps >> results/step1_app_log.txt
done
echo "done"
