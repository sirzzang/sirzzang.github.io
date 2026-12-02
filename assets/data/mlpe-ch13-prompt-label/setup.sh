#!/bin/bash
# 실험 준비. 실행한 순서대로 세 부분으로 나눴다
#   bash setup.sh langfuse              Langfuse 4.76.0 compose(커밋 고정)를 받아 .env를 만들고 web, worker와 의존 서비스를 띄운다
#   bash setup.sh app                   이미지 빌드·kind load, 키 Secret, 관찰용 파드, 파드에서 Langfuse health 확인, 프롬프트 등록
#   CLONE=<클론> bash setup.sh serving    앱 매니페스트를 Gitea 고아 브랜치에 올리고 Argo CD Application 적용
# 전제: kind 클러스터에 Argo CD와 Gitea가 떠 있다(3.4.1·3.4.4편 환경). Docker Desktop(파드가 host.docker.internal로 호스트에 닿는다)
#       CLONE = Gitea 저장소 mlops/gitea-ci-example 의 클론 경로(push 가능)
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${KIND_CLUSTER:-ml-study}
K="kubectl --context ${KCTX:-kind-$CLUSTER}"
NS=prompt-label-demo IMAGE=prompt-label-demo/app:3.1.3 BRANCH=prompt-label-demo
LF=${LF_DIR:-$HOME/.cache/mlpe-ch13/langfuse}   # compose 파일과 .env(비밀 값)는 이 폴더 밖에 둔다
COMPOSE=https://raw.githubusercontent.com/langfuse/langfuse/b9529a93/docker-compose.yml

langfuse_up() {
  mkdir -p "$LF"
  curl -sfL "$COMPOSE" -o "$LF/docker-compose.yml"
  if [ ! -f "$LF/.env" ]; then
    r() { openssl rand -hex "$1"; }
    umask 077
    cat > "$LF/.env" <<ENV
LANGFUSE_IMAGE_TAG=4.76.0
POSTGRES_VERSION=17-alpine
TELEMETRY_ENABLED=false
NEXTAUTH_SECRET=$(r 32)
SALT=$(r 32)
ENCRYPTION_KEY=$(r 32)
LANGFUSE_INIT_ORG_ID=mlpe-org
LANGFUSE_INIT_ORG_NAME=mlpe
LANGFUSE_INIT_PROJECT_ID=mlpe-prompt-label
LANGFUSE_INIT_PROJECT_NAME=prompt-label-demo
LANGFUSE_INIT_PROJECT_PUBLIC_KEY=pk-lf-$(r 8)
LANGFUSE_INIT_PROJECT_SECRET_KEY=sk-lf-$(r 16)
LANGFUSE_INIT_USER_EMAIL=admin@mlpe.local
LANGFUSE_INIT_USER_NAME=admin
LANGFUSE_INIT_USER_PASSWORD=$(r 12)
LANGFUSE_WEBHOOK_ALLOWED_HOSTS=webhook-recv
ENV
  fi
  # ai-gateway는 올리지 않는다. 지정한 두 서비스가 의존하는 postgres, clickhouse, redis, minio가 함께 뜬다
  docker compose -p mlpe-langfuse --project-directory "$LF" up -d langfuse-web langfuse-worker
  until curl -sf localhost:3000/api/public/health; do sleep 3; done; echo
  # 웹훅 수신기(실험 2). Langfuse는 웹훅 포트를 80, 443으로 제한하고 localhost와 host.docker.internal을 막아서
  # compose 네트워크 안 컨테이너로 띄우고 그 이름만 LANGFUSE_WEBHOOK_ALLOWED_HOSTS에 둔다. 등록은 UI(Automations)에서 한다
  mkdir -p "$LF/../webhook/out"
  docker run -d --name webhook-recv --network mlpe-langfuse_default --restart unless-stopped \
    -v "$PWD/webhook_recv.py:/recv.py:ro" -v "$(cd "$LF/../webhook/out" && pwd):/out" python:3.12-alpine python -u /recv.py
}

app_up() {
  set -a; . "$LF/.env"; set +a
  docker build -t "$IMAGE" .
  kind load docker-image "$IMAGE" --name "$CLUSTER"
  $K create namespace "$NS" --dry-run=client -o yaml | $K apply -f -
  $K -n "$NS" create secret generic langfuse-keys --dry-run=client -o yaml \
    --from-literal=LANGFUSE_PUBLIC_KEY="$LANGFUSE_INIT_PROJECT_PUBLIC_KEY" \
    --from-literal=LANGFUSE_SECRET_KEY="$LANGFUSE_INIT_PROJECT_SECRET_KEY" | $K apply -f -
  $K apply -f manifests/probe.yaml
  $K -n "$NS" wait pod/probe --for=condition=Ready --timeout=120s
  $K -n "$NS" exec probe -- python -c \
    "import urllib.request; print(urllib.request.urlopen('http://host.docker.internal:3000/api/public/health', timeout=5).read().decode())"
  $K -n "$NS" exec probe -- python prompts.py register
}

serving_up() {
  : "${CLONE:?Gitea 저장소 클론 경로}"
  # 앱 매니페스트는 고아 브랜치에 둔다. 이 저장소의 CI는 main push에만 걸려 있어 이 브랜치에서는 돌지 않는다
  if git -C "$CLONE" ls-remote --exit-code --heads origin "$BRANCH" >/dev/null; then
    echo "원격에 $BRANCH 브랜치가 이미 있어 건너뜀"
  else
    git -C "$CLONE" switch -q --orphan "$BRANCH"
    mkdir -p "$CLONE/$BRANCH"
    cp manifests/app.yaml "$CLONE/$BRANCH/app.yaml"
    git -C "$CLONE" add "$BRANCH/app.yaml"
    git -C "$CLONE" commit -q -m "app: prompt-label-demo (프롬프트 label-demo@production)"
    git -C "$CLONE" push -q -u origin "$BRANCH"
  fi
  $K apply -f manifests/application.yaml
}

case "${1:-}" in
  langfuse) langfuse_up ;;
  app) app_up ;;
  serving) serving_up ;;
  *) echo "사용법: bash setup.sh langfuse | app | CLONE=<클론> bash setup.sh serving" >&2; exit 2 ;;
esac
