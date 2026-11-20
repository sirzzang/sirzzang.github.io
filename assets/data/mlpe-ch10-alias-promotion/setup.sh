#!/bin/bash
# 실험 준비. 실행한 순서대로 두 부분으로 나눴다
#   bash setup.sh mlflow             이미지 빌드·kind load, 클러스터 안 MLflow와 관찰용 파드
#   CLONE=<클론> bash setup.sh serving  서빙 매니페스트를 Gitea 브랜치에 올리고 Argo CD Application 적용
# 전제: kind 클러스터에 Argo CD와 Gitea가 떠 있다(3.4.1·3.4.4편 환경)
#       CLONE = Gitea 저장소 mlops/gitea-ci-example 의 클론 경로(push 가능)
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${KIND_CLUSTER:-ml-study}
K="kubectl --context ${KCTX:-kind-$CLUSTER}"
IMAGE=alias-demo/mlflow:3.17.1
BRANCH=alias-demo F=alias-demo/serving/serving.yaml

mlflow_up() {
  # MLflow 서버와 서빙 파드가 같이 쓰는 이미지. 레지스트리를 거치지 않고 노드에 바로 올린다(imagePullPolicy: Never)
  docker build -t "$IMAGE" .
  kind load docker-image "$IMAGE" --name "$CLUSTER"
  # 클러스터 안 MLflow(SQLite + 아티팩트 프록시)와 파드 IP로 직접 묻는 관찰용 파드
  $K apply -f mlflow.yaml
  $K -n mlflow rollout status deploy/mlflow --timeout=180s
  $K -n alias-probe wait pod/probe --for=condition=Ready --timeout=120s
}

serving_up() {
  : "${CLONE:?Gitea 저장소 클론 경로}"
  # 서빙 매니페스트는 고아 브랜치에 둔다. 이 저장소의 CI는 main push에만 걸려 있어 이 브랜치에서는 돌지 않는다
  if git -C "$CLONE" ls-remote --exit-code --heads origin "$BRANCH" >/dev/null; then
    echo "원격에 $BRANCH 브랜치가 이미 있어 건너뜀"
  else
    git -C "$CLONE" switch -q --orphan "$BRANCH"   # 추적하던 파일을 모두 비운 새 브랜치
    mkdir -p "$CLONE/$(dirname "$F")"
    cp manifests/alias/serving.yaml "$CLONE/$F"
    git -C "$CLONE" add "$F"
    git -C "$CLONE" commit -q -m "serving: alias-demo 서빙 (models:/alias-demo@prod)"
    git -C "$CLONE" push -q -u origin "$BRANCH"
  fi
  # 브랜치를 자동 동기화하는 Application. 서빙 파드는 시작할 때 prod 별칭을 해석하므로 run_step1.sh로 등록한 뒤에 적용한다
  $K apply -f manifests/application.yaml
}

case "${1:-}" in
  mlflow) mlflow_up ;;
  serving) serving_up ;;
  *) echo "사용법: bash setup.sh mlflow | CLONE=<클론> bash setup.sh serving" >&2; exit 2 ;;
esac
