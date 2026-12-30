#!/bin/bash
# 2단계: 별칭을 읽는 서버(프로세스가 뜰 때 해석)
# 전제: 1단계 완료, setup.sh serving 완료(alias-demo 브랜치에 manifests/alias/serving.yaml, Application 적용)
set -euo pipefail
export MLFLOW_DISABLE_AGENT_HINT=1
cd "$(dirname "$0")"
K="kubectl --context ${KCTX:-kind-ml-study}"
NODE=${KIND_NODE:-ml-study-control-plane}
OUT=results/step2.txt NS=alias-demo
oldest() { $K -n $NS get pod -l app=alias-demo --sort-by=.status.startTime -o jsonpath='{.items[0].metadata.name}'; }
snap() { python observe.py snap $OUT "$1"; }

python register.py alias 1 >/dev/null
python observe.py start $OUT
python observe.py wait; snap "배포 상태 (prod=v1)"

python register.py alias 2 >/dev/null; sleep 5; snap "prod → v2"

P=$(oldest); $K -n $NS delete pod "$P" --wait=false >/dev/null
python observe.py wait; snap "파드 삭제 (${P: -5})"

# 파드는 그대로 두고 컨테이너만 멈춘다. kubelet이 같은 파드 안에서 컨테이너를 다시 띄운다(OOMKilled 뒤와 같은 경로. liveness 실패도 같은 파드 안에서 다시 띄운다)
P=$(oldest); CID=$($K -n $NS get pod "$P" -o jsonpath='{.status.containerStatuses[0].containerID}')
docker exec "$NODE" crictl stop "${CID#containerd://}" >/dev/null
python observe.py wait "${P: -5}"; snap "컨테이너 재시작 (${P: -5})"

$K -n $NS rollout restart deploy/alias-demo >/dev/null
$K -n $NS rollout status deploy/alias-demo --timeout=240s >/dev/null; python observe.py wait; snap "rollout restart"
sleep 30; snap "rollout restart 30초 뒤"

python register.py alias 1 >/dev/null; sleep 5; snap "prod → v1 (롤백)"

P=$(oldest); $K -n $NS delete pod "$P" --wait=false >/dev/null
python observe.py wait; snap "파드 삭제 (${P: -5})"
