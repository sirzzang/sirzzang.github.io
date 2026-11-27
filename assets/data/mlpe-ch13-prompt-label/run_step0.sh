#!/bin/bash
# step0: 기준값(캐시를 끈 조회, 새 프로세스)과 trace 수집 확인. 앱 파드에는 요청을 보내지 않는다(실험 1의 캐시 데우기 순서 때문)
# 전제: setup.sh langfuse, app, serving 완료
set -euo pipefail
cd "$(dirname "$0")"
K="kubectl --context ${KCTX:-kind-ml-study}"
P="$K -n prompt-label-demo exec probe --"
CH="docker exec mlpe-langfuse-clickhouse-1 clickhouse-client --user clickhouse --password clickhouse -q"
step() { echo; echo "## $*"; }
cached() {  # 새 프로세스에서 기본 캐시(60초)로 조회. 새 프로세스라 캐시가 비어 있어 서버에서 받는다
  $P python -c "from langfuse import Langfuse; print('  새 프로세스 기본 TTL: production=v%s' % Langfuse().get_prompt('label-demo', label='production').version)"
}

step "production 이동과 캐시를 끈 조회, 새 프로세스 조회 (관찰용 파드)"
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
$P python prompts.py labels
$P python prompts.py current; cached
$P python prompts.py move 2; $P python prompts.py current; cached
$P python prompts.py move 1; $P python prompts.py current; cached

step "label을 옮기는 동안의 langfuse-web 로그(공개 키는 치환)"
docker logs --since "$T0" mlpe-langfuse-langfuse-web-1 2>&1 | grep -E "Updating prompt|Setting labels|Triggering webhook|Audit log" \
  | sed -E 's/pk-lf-[0-9a-f]+/pk-lf-<redacted>/g' | sed 's/^/  /'

step "trace 수집: 관찰용 파드에서 prompt=를 넘긴 generation 하나를 보내고 events_full에 들어오기까지"
SENT=$($P python -c "
import time
from langfuse import Langfuse
lf = Langfuse(); p = lf.get_prompt('label-demo', label='production', cache_ttl_seconds=0)
with lf.start_as_current_generation(name='step0-ingest', prompt=p, metadata={'pod': 'probe'}) as g:
    g.update(output=p.compile())
t = time.time(); lf.flush(); print(f'{t:.3f}')")
echo "  보낸 시각(flush 시작) epoch=$SENT"
for i in $(seq 1 60); do
  row=$($CH "select prompt_name, prompt_version, metadata_values[indexOf(metadata_names,'pod')], toUnixTimestamp64Milli(created_at)/1000
             from events_full where project_id='mlpe-prompt-label' and name='step0-ingest' and is_deleted=0 format TSV")
  [ -n "$row" ] && break; sleep 1
done
echo "  events_full: $row"
python3 -c "import sys; s,c=float(sys.argv[1]),float(sys.argv[2].split()[-1]); print(f'  보낸 뒤 events_full created_at까지 {c-s:.1f}초 (폴링 1초 간격, 1회 관측)')" "$SENT" "$row"
echo "  SDK 분류(서버 로그의 upgrade_required 언급):"
docker logs --since "$T0" mlpe-langfuse-langfuse-worker-1 2>&1 | grep -i -m3 "upgrade_required\|sdk version" | sed 's/^/    /' || echo "    (언급 없음)"

step "실험 3 예상용 소스 확인: 정지 중 trace 내보내기 실패 처리 (이미지에 설치된 버전)"
$P sh -c "grep -E '^(langfuse|opentelemetry-sdk|opentelemetry-exporter-otlp-proto-http)==' /app/pip-freeze.txt" | sed 's/^/  /'
$P sh -c 'S=/usr/local/lib/python3.11/site-packages
grep -n "LANGFUSE_TIMEOUT, 5" $S/langfuse/_client/client.py
grep -n "_MAX_RETRIES: Final\|_DEFAULT_JITTER: Final\|return 2\*\*retry\|backoff > (deadline" $S/opentelemetry/exporter/otlp/common/http.py
grep -n "self._exporter.export(batch)" $S/opentelemetry/sdk/_shared_internal/__init__.py' | sed 's/^/  /'
