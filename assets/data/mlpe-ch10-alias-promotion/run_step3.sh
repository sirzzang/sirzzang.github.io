#!/bin/bash
# 3단계: 매니페스트에 버전 번호를 고정하고 승격을 커밋으로 한다
# 전제: 2단계 완료, CLONE = alias-demo 브랜치를 체크아웃한 Gitea 저장소 클론(push 가능)
set -euo pipefail
export MLFLOW_DISABLE_AGENT_HINT=1
cd "$(dirname "$0")"
K="kubectl --context ${KCTX:-kind-ml-study}"
: "${CLONE:?alias-demo 브랜치 클론 경로}"
OUT=results/step3.txt NS=alias-demo F=alias-demo/serving/serving.yaml
oldest() { $K -n $NS get pod -l app=alias-demo --sort-by=.status.startTime -o jsonpath='{.items[0].metadata.name}'; }
snap() { python observe.py snap $OUT "$1"; }
# Argo CD 기본 폴링(약 3분)을 기다리지 않고 바로 저장소를 다시 읽게 한다
refresh() { $K -n argocd annotate applications.argoproj.io alias-demo argocd.argoproj.io/refresh=normal --overwrite >/dev/null; }
commit() {  # $1 = 모델 URI, $2 = 커밋 메시지, $3 = refresh 이면 Argo CD를 바로 다시 읽게 한다
  perl -pi -e "s|--model-uri=.*|--model-uri=$1|" "$CLONE/$F"
  git -C "$CLONE" commit -q -am "$2"; git -C "$CLONE" push -q origin alias-demo
  [ "${3:-}" = refresh ] && refresh || true
}

python observe.py start $OUT
snap "시작 (2단계 끝 상태)"

commit "models:/alias-demo/1" "serving: 모델 URI를 버전 번호로 고정 (alias-demo v1)" refresh
python observe.py watch $OUT "버전 고정 커밋" 90

python register.py alias 2 >/dev/null; sleep 5; snap "prod → v2"
P=$(oldest); $K -n $NS delete pod "$P" --wait=false >/dev/null
python observe.py wait; snap "파드 삭제 (${P: -5})"

commit "models:/alias-demo/2" "promote: alias-demo v1 → v2"
# 승격 커밋은 refresh 없이 Argo CD 기본 폴링(약 3분)으로 반영되는 시간을 잰다
python observe.py watch $OUT "승격 커밋 (1 → 2), 기본 폴링" 300

git -C "$CLONE" revert --no-edit HEAD >/dev/null; git -C "$CLONE" push -q origin alias-demo; refresh
python observe.py watch $OUT "git revert, refresh" 90

# Git 이력과 Argo CD 동기화 이력을 남긴다(클러스터를 지우면 사라지므로)
{
  echo "## alias-demo 브랜치 git log"
  git -C "$CLONE" log --format='%h %ad %an | %s' --date=format:'%Y-%m-%d %H:%M:%S' alias-demo --
  echo; echo "## Argo CD status.history (id, revision, deployedAt)"
  $K -n argocd get applications.argoproj.io alias-demo -o jsonpath='{range .status.history[*]}{.id} {.revision} {.deployedAt}{"\n"}{end}' | awk '{print $1, substr($2,1,7), $3}'
} > results/step3_git_argocd.txt
cat results/step3_git_argocd.txt
