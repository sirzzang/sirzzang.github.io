#!/bin/bash
# step2(실험 2): 실험 1의 label 이동과 그 결과(파드 사이 버전 혼재)가 어디에 남는가. 읽기 전용 조회
#   bash run_step2.sh            Postgres, langfuse-web 로그, trace(ClickHouse), Git, Argo CD
#   bash run_step2.sh webhook    웹훅(Automations) 등록 뒤 부하 없이 이동 두 번, 수신기와 실행 기록 확인
# 전제: run_step1.sh 완료(results/step1.txt)
set -euo pipefail
cd "$(dirname "$0")"
NS=prompt-label-demo
K="kubectl --context ${KCTX:-kind-ml-study}"
PG="docker exec mlpe-langfuse-postgres-1 psql -U postgres -d postgres -P pager=off"
CH="docker exec mlpe-langfuse-clickhouse-1 clickhouse-client --user clickhouse --password clickhouse -q"
HOOK=${HOOK_OUT:-$HOME/.cache/mlpe-ch13/webhook/out/webhook.jsonl}
step() { echo; echo "## $*"; }
redact() { sed -E 's/pk-lf-[0-9a-f]+/pk-lf-<redacted>/g'; }
T0=$(head -1 results/step1.txt | sed -E 's/.*epoch=([0-9]+).*/\1/')
T0ISO=$(python3 -c "import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))" "$T0")

records() {
  step "Postgres: 이름에 history, audit, log, event가 들어간 테이블"
  $PG -Atc "select table_name from information_schema.tables where table_schema='public' and (table_name ilike '%history%' or table_name ilike '%audit%' or table_name ilike '%log%' or table_name ilike '%event%') order by 1" | sed 's/^/  /'
  step "Postgres prompts: label-demo 버전별 현재 labels와 수정 시각"
  $PG -c "select version, labels, created_at, updated_at, created_by from prompts where name='label-demo' and project_id='mlpe-prompt-label' order by version"
  step "Postgres audit_logs, audit_log_staging 행 수"
  $PG -Atc "select 'audit_logs', count(*) from audit_logs union all select 'audit_log_staging', count(*) from audit_log_staging" | sed 's/^/  /'

  step "langfuse-web 표준 출력: 실험 1 구간의 label 이동 줄 (전문은 step2_langfuse_web_log.txt)"
  docker logs --since "$T0ISO" mlpe-langfuse-langfuse-web-1 2>&1 | grep -E "Updating prompt|Setting labels|Triggering webhook|Audit log" | redact > results/step2_langfuse_web_log.txt
  awk '{print "  " $1, $3, $4, $5, $6, $7, $8, $9, $10}' results/step2_langfuse_web_log.txt | cut -c1-150
  echo "  이동 줄 수: Setting labels $(grep -c 'Setting labels' results/step2_langfuse_web_log.txt), Audit log $(grep -c 'Audit log' results/step2_langfuse_web_log.txt)"

  step "trace(ClickHouse events_full): 실험 1 구간 generation answer의 파드별, 버전별 행 수"
  $CH "select metadata_values[indexOf(metadata_names,'pod')] pod, prompt_name, prompt_version, uniqExact(span_id) n,
         min(start_time) first, max(start_time) last
       from events_full where project_id='mlpe-prompt-label' and name='answer' and is_deleted=0
         and start_time >= toDateTime64($T0, 6)
       group by pod, prompt_name, prompt_version order by pod, first format PrettyCompactMonoBlock"
  echo "  trace 행 합계: $($CH "select uniqExact(span_id) from events_full where project_id='mlpe-prompt-label' and name='answer' and is_deleted=0 and start_time >= toDateTime64($T0, 6)")"
  echo "  앱 로그 요청 줄 합계: $(grep -c ' req {' results/step1_app_log.txt)"
  echo "  fallback 응답의 trace(prompt_name 비어 있음): $($CH "select uniqExact(span_id) from events_full where project_id='mlpe-prompt-label' and name='answer' and is_deleted=0 and prompt_name='' and start_time >= toDateTime64($T0, 6)")"

  step "trace만으로 다시 그린 이동 1(production→v2)의 파드별 전환: 이동 뒤 마지막 v1과 첫 v2"
  local m1; m1=$(grep -o 'move production→v2 start=[0-9.]* end=[0-9.]*' results/step1.txt | head -1 | sed 's/.*end=//')
  $CH "select metadata_values[indexOf(metadata_names,'pod')] pod,
         maxIf(start_time, prompt_version=1 and start_time < toDateTime64($m1 + 120, 3)) last_v1,
         minIf(start_time, prompt_version=2) first_v2,
         round(dateDiff('millisecond', toDateTime64($m1, 3), minIf(start_time, prompt_version=2))/1000, 1) first_v2_after_move_s
       from events_full where project_id='mlpe-prompt-label' and name='answer' and is_deleted=0
         and start_time > toDateTime64($m1, 3) and start_time < toDateTime64($m1 + 120, 3)
       group by pod order by first_v2 format PrettyCompactMonoBlock"

  step "Git: prompt-label-demo 브랜치 커밋"
  git ls-remote "${GITEA_REPO:-http://localhost:30000/mlops/gitea-ci-example.git}" refs/heads/prompt-label-demo | sed 's/^/  /'
  if [ -n "${CLONE:-}" ]; then git -C "$CLONE" fetch -q origin prompt-label-demo; git -C "$CLONE" log --format='  %h %ad %s' --date=iso origin/prompt-label-demo --; fi
  step "Argo CD: sync, health, history"
  $K -n argocd get applications.argoproj.io prompt-label-demo -o jsonpath='  sync={.status.sync.status}@{.status.sync.revision} health={.status.health.status} history={range .status.history[*]}[id={.id} {.revision} {.deployedAt}]{end}{"\n"}'
}

webhook() {
  step "등록된 Automations"
  $PG -Atc 'select a.name, t."eventSource", t."eventActions", t.status, ac.type, ac.config->>'"'"'url'"'"' from automations a join triggers t on t.id=a.trigger_id join actions ac on ac.id=a.action_id' | sed 's/^/  /'
  local before; before=$(wc -l < "$HOOK" | tr -d ' ')
  step "부하 없이 production v1 → v2 → v1 (관찰용 파드, 공개 API)"
  $K -n $NS exec probe -- python prompts.py move 2 | sed 's/^/  /'; sleep 10
  $K -n $NS exec probe -- python prompts.py move 1 | sed 's/^/  /'; sleep 20
  step "수신기가 받은 요청(이번 이동분)"
  tail -n +"$((before + 1))" "$HOOK" | python3 -c "
import json, sys
for l in sys.stdin:
    r = json.loads(l); b = json.loads(r['body']); p = b.get('prompt', {})
    h = {k.lower(): v for k, v in r['headers'].items()}
    print(f\"  recv={r['recv_at']} type={b.get('type')} action={b.get('action')} prompt={p.get('name')} v{p.get('version')} labels={p.get('labels')} user={b.get('user')} ts={b.get('timestamp')} sig={'x-langfuse-signature' in h} ua={h.get('user-agent')}\")"
  step "본문 예시 한 건(프롬프트 본문 포함, 키 치환)"
  tail -n 1 "$HOOK" | python3 -c "import json,sys; r=json.loads(sys.stdin.read()); print(json.dumps(json.loads(r['body']), ensure_ascii=False, indent=2))" | redact | sed 's/^/  /'
  step "automation_executions(Langfuse가 남긴 전송 기록)"
  $PG -c "select source_id, status, started_at, finished_at, left(output::text, 80) output, error from automation_executions order by started_at"
}

case "${1:-records}" in
  records) records ;;
  webhook) webhook ;;
esac
