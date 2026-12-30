#!/bin/bash
# step3(실험 3): Langfuse(web 컨테이너)가 멈춘 동안 label 이동의 반영과 기록
#   부하 중, 방금 갱신한 파드 직후 label 이동 → 바로 langfuse-web 정지 → 정지 중 파드 하나 컨테이너 재시작 → web 재시작
# 범위: web만 멈춰 연결이 바로 거절되는 경우(worker, DB는 그대로)
# 전제: run_step1.sh 완료, production=v1. LF_DIR = Langfuse compose 폴더
set -euo pipefail
cd "$(dirname "$0")"
NS=prompt-label-demo NODE=${KIND_NODE:-ml-study-control-plane}
LF=${LF_DIR:-$HOME/.cache/mlpe-ch13/langfuse}
K="kubectl --context ${KCTX:-kind-ml-study}"
P="$K -n $NS exec probe --"
DC="docker compose -p mlpe-langfuse --project-directory $LF"
R=results/step3.txt LG=/tmp/step3_loadgen.txt HL=/tmp/step3_health.txt
now() { python3 -c "import time; print(f'{time.time():.3f}')"; }
snap() { python3 observe.py snap "$R" "$@"; }
note() { echo "  $*" | tee -a "$R"; }
move() { $P python prompts.py move "$1" | sed 's/^/  /' | tee -a "$R"; }
loadgen_start() { $P sh -c "nohup python loadgen.py $LG $TARGETS >/tmp/loadgen.log 2>&1 &"; }
loadgen_stop() { $P touch /tmp/loadgen.stop; sleep 3; }
restart() {  # run_step1.sh와 같다(SIGTERM 뒤 10초 유예)
  local pod pid cid
  pod=$($K -n $NS get pods -l app=$NS -o name | grep "$1\$" | cut -d/ -f2)
  pid=$(docker exec "$NODE" crictl pods --name "$pod" -q)
  cid=$(docker exec "$NODE" crictl ps --pod "$pid" --name app -q)
  note "restart $1 crictl stop -t 10 at=$(now)"
  docker exec "$NODE" crictl stop -t 10 "$cid" >/dev/null
}
# 관찰용 파드에서 0.2초마다 health를 불러 상태가 바뀐 시각만 남긴다(정지가 끝난 시각 = 처음 실패한 시각)
health_watch() { $P sh -c "nohup python -c \"
import time, urllib.request
prev = None
while True:
    try:
        urllib.request.urlopen('http://host.docker.internal:3000/api/public/health', timeout=1); s = 'up'
    except Exception:
        s = 'down'
    if s != prev:
        print(f'{time.time():.3f} health {s}', flush=True); prev = s
    time.sleep(0.2)
\" > $HL 2>&1 &"; }
# 부하 로그에서 파드마다 마지막 exp_after를 읽어, 방금 갱신한 파드가 있고 마감(가장 이른 경계+1)까지 15초 이상 남은 순간을 기다린다
wait_window() { $P python -c "
import time
while True:
    last, changed = {}, {}
    for l in open('$LG').read().splitlines()[-90:]:
        f = l.split()
        if len(f) < 8 or f[6] == 'None': continue
        if f[1] in last and f[6] != last[f[1]]: changed[f[1]] = float(f[0])
        last[f[1]] = f[6]
    now = time.time()
    if len(last) == 3 and any(now - t < 2.5 for t in changed.values()):
        deadline = min(int(v) for v in last.values()) + 1
        if deadline - now >= 15:
            print(' '.join(f'{p}:E={v}' for p, v in sorted(last.items())), f'deadline={deadline}', f'now={now:.3f}'); break
    time.sleep(0.5)"; }

traces() {  # 정지 구간 = 관찰용 파드의 health가 처음 실패한 시각부터 다시 성공한 시각까지
  local down up CH="docker exec mlpe-langfuse-clickhouse-1 clickhouse-client --user clickhouse --password clickhouse -q"
  local stop; stop=$(grep -o 'web stop start=[0-9.]*' "$R" | cut -d= -f2)
  down=$(awk -v s="$stop" '/health down/ && $1 > s {print $1; exit}' "$R")
  up=$(awk -v d="$down" '/health up/ && $1 > d {print $1; exit}' "$R")
  echo "## 정지 구간 [$down, $up] ($(python3 -c "print(round($up-$down,1))")초)"
  for w in "정지 전 60초:$(python3 -c "print($down-60)"):$down" "정지 중:$down:$up" "재기동 뒤 60초:$up:$(python3 -c "print($up+60)")"; do
    IFS=: read -r name a b <<< "$w"
    app=$(python3 -c "
import json, sys
n = 0
for l in open('results/step3_app_log.txt'):
    if ' req {' in l and $a <= json.loads(l.split(' req ', 1)[1])['t'] < $b: n += 1
print(n)")
    tr=$($CH "select uniqExact(span_id) from events_full where project_id='mlpe-prompt-label' and name='answer' and is_deleted=0 and start_time >= toDateTime64($a, 3) and start_time < toDateTime64($b, 3)")
    fb=$($CH "select uniqExact(span_id) from events_full where project_id='mlpe-prompt-label' and name='answer' and is_deleted=0 and prompt_name='' and start_time >= toDateTime64($a, 3) and start_time < toDateTime64($b, 3)")
    echo "  ${name}: 앱 로그 요청 ${app}건, trace ${tr}건(그중 프롬프트 연결 없음 ${fb}건)"
  done
  echo "## 앱 로그의 SDK 경고, 오류 줄 수(정지 구간 전후 포함)"
  grep -o 'WARNING [a-z.]*\|ERROR [a-z.]*' results/step3_app_log.txt | sort | uniq -c | sed 's/^/  /'
}
[ "${1:-}" = traces ] && { traces; exit 0; }

python3 observe.py start "$R"
TARGETS=$(python3 observe.py targets)
STEP1_POD=$(grep -o '방금 갱신한 파드: [a-z0-9]*' results/step1.txt | awk '{print $NF}')
RPOD=$(for t in $TARGETS; do echo "${t%=*}"; done | grep -v "^$STEP1_POD\$" | head -1)  # 실험 1에서 재시작하지 않은 파드
note "targets $TARGETS restart-target=$RPOD"
$P rm -f "$LG" "$HL"; loadgen_start; health_watch
sleep 70; snap "부하 70초 뒤(세 파드가 한 번씩 갱신)"

note "window $(wait_window)"
move 2
note "web stop start=$(now)"; $DC stop langfuse-web 2>&1 | tail -1; note "web stop end=$(now)"
snap "web 정지 직후"
sleep 40; snap "정지 40초"
restart "$RPOD"
python3 observe.py wait "$RPOD"; snap "정지 중 재시작한 파드 준비"
sleep 60; snap "정지 약 110초"
note "web start start=$(now)"; $DC start langfuse-web 2>&1 | tail -1; note "web start end=$(now)"
until $P python -c "import urllib.request; urllib.request.urlopen('http://host.docker.internal:3000/api/public/health', timeout=2)" 2>/dev/null; do sleep 1; done
snap "web 준비"
sleep 90; snap "web 준비 90초 뒤"
loadgen_stop
sleep 15  # 마지막 배치가 수집되기를 기다린다

# 결과 수집
$K -n $NS cp probe:$LG results/step3_loadgen.txt >/dev/null
$P cat "$HL" | sed 's/^/  /' | tee -a "$R"
: > results/step3_app_log.txt
for p in $($K -n $NS get pods -l app=$NS -o name); do
  if [ "${p: -5}" = "$RPOD" ]; then
    echo "### ${p: -5} (재시작 전 컨테이너, --previous)" >> results/step3_app_log.txt
    $K -n $NS logs "$p" --previous --timestamps >> results/step3_app_log.txt
  fi
  echo "### ${p: -5}" >> results/step3_app_log.txt
  $K -n $NS logs "$p" --timestamps --since-time="$(head -1 "$R" | sed -E 's/.*t0=([^ ]+).*/\1/')" >> results/step3_app_log.txt
done
echo "done"

# bash run_step3.sh traces : 실행 뒤 정지 구간의 trace 행 수를 앱 로그 요청 수와 비교한다(위 실행과 따로 돌린다)
