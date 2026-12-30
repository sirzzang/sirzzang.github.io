#!/bin/bash
# 1단계: 호출할 때 해석하는 경우의 기준값과, 별칭을 옮길 때 MLflow에 남는 것
# 전제: setup.sh mlflow 완료, 5051 port-forward, 가상환경 활성화
set -euo pipefail
export MLFLOW_DISABLE_AGENT_HINT=1  # MLflow 3.x 안내 로그(로컬 경로 포함)를 끈다
cd "$(dirname "$0")"
K="kubectl --context ${KCTX:-kind-ml-study}"
db() {  # MLflow SQLite에서 별칭 테이블 조회
  $K -n mlflow exec deploy/mlflow -- python -c "
import sqlite3; c = sqlite3.connect('/data/mlflow.db')
print('  registered_model_aliases 열:', [r[1] for r in c.execute('pragma table_info(registered_model_aliases)')])
print('  registered_model_aliases 행:', c.execute('select name, alias, version from registered_model_aliases').fetchall())"
}
step() { echo; echo "## $*"; }

step "테이블 목록(별칭·이력 관련)"
$K -n mlflow exec deploy/mlflow -- python -c "
import sqlite3; c = sqlite3.connect('/data/mlflow.db')
names = [r[0] for r in c.execute(\"select name from sqlite_master where type='table' order by name\")]
print('  전체', len(names), '개:', ', '.join(names))"

step "v1, v2 등록"
python register.py register; db
step "prod → v1 상태에서 호출"
python register.py show; python register.py predict
step "prod → v2"
T0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python register.py alias 2; db
python register.py predict
step "prod → v1 (되돌림)"
python register.py alias 1; db
python register.py predict
step "별칭을 옮기는 동안의 MLflow 서버 로그"
$K -n mlflow logs deploy/mlflow --since-time="$T0" | grep -i -E "alias|registered-models" || echo "  (별칭 관련 로그 없음)"
