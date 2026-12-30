# 프롬프트 label 승격 실험 자료

Langfuse에서 프롬프트 label(`production`)을 옮겼을 때 떠 있는 레플리카가 각각 언제 새 프롬프트로 답하는지, 그 일이 Langfuse, Git, Argo CD 가운데 어디에 남는지, Langfuse(web)가 멈춘 동안에는 어떻게 되는지 확인한 코드와 결과다. 머신러닝 플랫폼 엔지니어링 스터디 6주차(책 13.1절의 Langfuse 프롬프트 관리 부분)에서 출발했다.

| 글의 실험 | 질문 | 실행 | 결과 |
|---|---|---|---|
| 기준값 | 캐시를 끈 조회와 새 프로세스는 이동 직후 바뀌나, trace가 수집되나 | `run_step0.sh` | `results/step0.txt`(label 이동, web 로그, 수집 시간, OTel 내보내기 재시도 소스 줄) |
| 실험 1 | label을 옮기면 레플리카마다 언제 바뀌나(꾸준한 부하, 롤백, 5분 유휴, 컨테이너 재시작) | `run_step1.sh` | `results/step1.txt`, `results/step1_loadgen.txt`, `results/step1_app_log.txt`, `results/step1_transitions.txt`(`analyze.py` 판정) |
| 실험 2 | label 이동과 그 결과는 어디에 남나 | `run_step2.sh` | `results/step2.txt`(Postgres, trace, Git, Argo CD), `results/step2_langfuse_web_log.txt`(label 이동 줄) |
| 실험 3 | Langfuse web이 멈춘 동안 반영과 기록은 | `run_step3.sh`, `run_step3.sh traces` | `results/step3.txt`, `results/step3_loadgen.txt`, `results/step3_app_log.txt`, `results/step3_traces.txt` |

## 결과 읽는 법

```text
[+01:52] 이동 30초 뒤 (Service 20회 포함) | production=v2 git=a59a242 argocd=Synced@a59a242/Healthy | fn8m2(-03:07,r0)=v1 jkzsd(-03:07,r0)=v2 wrrd8(-03:07,r0)=v2 | svc×20: v1×4 v2×16
1795738417.097 jkzsd v1 False True 1795738416 1795738416 0
```

- 프롬프트 `label-demo`의 v1~v3 본문에 버전 번호가 들어 있고, 앱은 LLM을 부르지 않고 받은 프롬프트의 버전을 반환한다. 응답값이 곧 버전이다.
- `[+mm:ss]`는 결과 파일 첫 줄 `t0` 기준 경과 시각이다. `production=`은 관찰용 파드에서 캐시를 끄고 조회한 label 위치(`?`는 Langfuse에 접속하지 못함), `git=`은 Gitea `prompt-label-demo` 브랜치 HEAD, `argocd=`는 `<sync>@<revision>/<health>`다.
- 파드 칸은 `<파드 이름 끝 5자>(<컨테이너 시작 시각>,r<재시작 횟수>)=<응답>`이다. 파드에 묻는 것 자체가 캐시 갱신을 일으키므로 관찰 스크립트는 정한 때에만 묻고(`ask`) 나머지는 `-`로 둔다. 응답의 `[S]`는 만료된 캐시에서 나간 응답, `[F]`는 fallback이다. `svc×20`은 Service로 20번 물은 분포다.
- 부하 로그(`*_loadgen.txt`) 한 줄은 `<요청 시각 epoch> <파드> <버전> <fallback 여부> <stale> <exp_before> <exp_after> <지연 ms>`다. `exp_*`는 SDK 캐시 항목의 만료 경계(초)이고, `exp_after`가 바뀐 줄이 백그라운드 갱신이 캐시에 쓰인 뒤의 첫 응답이다. 버전 0은 fallback, `ERR`은 연결 실패다. 줄은 응답을 받은 순서로 쓰여서 오래 걸린 요청은 뒤에 나온다.
- 앱 로그(`*_app_log.txt`)는 요청마다 같은 내용을 JSON으로 남긴다. 관찰 스크립트가 물은 요청도 들어 있어 판정은 앱 로그로 한다(`python3 analyze.py results/step1_app_log.txt results/step1.txt`).
- 각 실험은 한 번씩 돌렸다. 시간 값은 1회 관측이다. 실험 1은 세 파드의 캐시를 채운 시각을 20초 간격으로 일부러 벌린 상태에서 시작했다.

## 구성

| 경로 | 내용 |
|---|---|
| `requirements.txt` | 앱 이미지의 SDK(`langfuse==3.1.3`, 스터디 자료의 실습 환경과 같은 버전) |
| `Dockerfile` | 앱과 관찰용 파드가 같이 쓰는 이미지(`python:3.11.14-slim`). 설치된 패키지는 이미지 안 `/app/pip-freeze.txt`와 `results/env.txt` |
| `app.py` | `GET /`: `get_prompt("label-demo", label="production", fallback=...)` 결과와 호출 전후 캐시 상태를 JSON으로 반환하고 generation 하나를 기록. `GET /healthz`: readiness용. SIGTERM에 `flush()` |
| `prompts.py` | 프롬프트 등록, 캐시를 끈 조회, label 이동(관찰용 파드에서 실행) |
| `loadgen.py` | 관찰용 파드에서 파드 IP마다 스레드 하나로 2초 간격 요청 |
| `observe.py` | 이벤트마다 label 위치, Git, Argo CD, 파드 상태를 한 줄로 기록(호스트) |
| `analyze.py` | 앱 로그로 이동마다 파드별 전환을 판정 |
| `webhook_recv.py` | 웹훅 수신기(POST를 JSONL로 저장). Automations를 등록하지 않아 이번 결과에는 웹훅 출력이 없다(`run_step2.sh webhook`으로 따로 확인) |
| `setup.sh` | `langfuse`: compose 파일(커밋 고정)과 `.env` 생성, web/worker 기동, 웹훅 수신기. `app`: 이미지 빌드·kind load, 키 Secret, 관찰용 파드, 프롬프트 등록. `serving`: Gitea 브랜치와 Argo CD Application |
| `run_step0.sh` ~ `run_step3.sh` | 기준값, 실험 1~3 |
| `manifests/app.yaml` | 앱 Deployment(레플리카 3, readiness `/healthz`)와 Service. Gitea 브랜치에 올라가는 매니페스트 |
| `manifests/probe.yaml` | 관찰용 파드 |
| `manifests/application.yaml` | `prompt-label-demo` 브랜치를 자동 동기화(`selfHeal: true`)하는 Argo CD Application |
| `results/` | 실행 출력. `env.txt`에 버전, pip freeze, 호스트와 노드의 시각 차, docker stats |

## 환경

| 항목 | 버전 |
|---|---|
| 호스트 | Apple Silicon Mac, Docker Desktop(엔진 27.4.0) |
| Kubernetes | kind 단일 노드, v1.29.14, containerd 2.0.2, crictl 1.32.0 |
| Argo CD, Gitea | v2.6.7, 1.27.0 |
| Langfuse | 4.76.0(web, worker), Postgres 17, ClickHouse 26.3.62.3, Redis 7, MinIO. compose 파일은 langfuse 저장소 커밋 `b9529a93` |
| SDK | langfuse-python 3.1.3, opentelemetry-sdk 1.45.2, Python 3.11.14 |

## 다시 돌리기

```bash
# 1. Langfuse(호스트 Docker). compose 파일과 비밀 값이 든 .env는 폴더 밖(~/.cache/mlpe-ch13/langfuse)에 만든다
bash setup.sh langfuse

# 2. 앱 이미지, 키 Secret, 관찰용 파드, 프롬프트 등록
bash setup.sh app

# 3. 앱 매니페스트를 Gitea 브랜치에 올리고 Application 적용. 이 뒤로 앱 파드에 / 요청을 보내지 않는다(실험 1의 캐시 데우기 순서)
CLONE=<gitea-ci-example 클론 경로> bash setup.sh serving

# 4. 기준값, 실험 1~3
bash run_step0.sh > results/step0.txt
bash run_step1.sh
CLONE=<같은 클론 경로> bash run_step2.sh > results/step2.txt
bash run_step3.sh && bash run_step3.sh traces > results/step3_traces.txt

# 5. (선택) Langfuse 화면의 Automations에 웹훅(URL http://webhook-recv/hook, Prompt의 created/updated/deleted)을 등록한 뒤
bash run_step2.sh webhook
```

다른 클러스터나 저장소를 쓰면 `KIND_CLUSTER`, `KCTX`, `KIND_NODE`, `GITEA_REPO`, `LF_DIR`로 바꾼다. 실행하며 알게 된 점:

- kind 파드에서 `host.docker.internal`은 Docker Desktop의 호스트 주소(192.168.65.254)로 풀려 호스트의 Langfuse(3000)에 접속됐다.
- label 이동은 관찰용 파드에서 한다. `update_prompt`는 호출한 프로세스의 캐시를 지우므로 앱 파드에서 옮기면 그 파드만 바로 바뀐다.
- `crictl stop`의 기본 timeout은 0이라 바로 SIGKILL이다. `-t 10`으로 SIGTERM을 먼저 보내고, 앱은 SIGTERM에 `flush()`로 남은 trace를 보낸다.
- 실험 1이 끝나고 약 1분 동안 요청이 없자 세 파드의 캐시가 모두 만료됐고, 실험 3에서 부하를 다시 걸자 세 파드가 같은 초에 갱신해 만료 경계가 같아졌다.
- 웹훅 수신기는 compose 네트워크 안 컨테이너(`webhook-recv`, 포트 80)로 띄우고 `LANGFUSE_WEBHOOK_ALLOWED_HOSTS=webhook-recv`를 web과 worker에 준다(이유는 아래 확인한 소스).
- `LANGFUSE_FLUSH_INTERVAL`은 환경 변수로 준다. 3.1.3은 환경 변수가 없으면 생성자 인자도 무시한다.

## 확인한 소스

langfuse-python 3.1.3(`https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/`):

- 캐시가 없으면 동기 조회(실패 시 fallback, 없으면 예외), 만료됐으면 백그라운드 갱신을 걸고 옛 값을 반환: `_client/client.py#L1992-L2066`
- 기본 TTL 60초, 만료 경계는 `int(now) + ttl`이고 `int(now) > 경계`일 때 만료: `_utils/prompt_cache.py#L12-L27`
- 동기 조회 재시도(`backoff.constant`, 3회): `_client/client.py#L2083-L2085`
- fallback 프롬프트면 generation에 프롬프트 이름과 버전을 넣지 않음: `_client/attributes.py#L134-L139`
- `update_prompt`는 호출한 프로세스의 캐시를 지움: `_client/client.py#L2254-L2261`

Langfuse v4.76.0(`https://github.com/langfuse/langfuse/blob/v4.76.0/`):

- label 이동(이전 버전에서 제거, 서버 캐시 무효화, 건드린 버전마다 웹훅 이벤트): `web/src/features/prompts/server/actions/updatePrompts.ts#L101-L160`
- 감사 로그는 셀프호스트 Enterprise 계열 플랜만 DB에 저장하고, 행위자 로그 줄은 조건 없이 찍음: `web/src/features/audit-logs/isAuditLogEnabled.ts`, `web/src/features/audit-logs/auditLog.ts#L150-L177`
- 웹훅 URL 검사: 포트는 80, 443만 허용(`packages/shared/src/server/webhooks/validation.ts#L14-L79`), `localhost`, `*.internal`, `host.docker.internal` 이름 차단(`packages/shared/src/server/webhooks/ipBlocking.ts#L115-L136`), 사설 IP로 풀리는 이름 차단과 허용 목록(`packages/shared/src/server/outbound-url/validation.ts`)

OpenTelemetry 1.45.2(`https://github.com/open-telemetry/opentelemetry-python/blob/v1.45.2/`):

- OTLP HTTP 내보내기의 HTTP 클라이언트는 연결 오류를 재시도하되 내보내기 시간 제한을 넘기면 포기한다: `exporter/opentelemetry-exporter-otlp-common/src/opentelemetry/exporter/otlp/common/http.py#L178-L240`(패키지 opentelemetry-exporter-otlp-common 0.66b2). 시간 제한은 Langfuse SDK가 기본 5초로 준다(langfuse-python 3.1.3 `_client/client.py#L176`)
- 배치 처리기는 실패한 배치를 큐에 다시 넣지 않는다: `opentelemetry-sdk/src/opentelemetry/sdk/_shared_internal/__init__.py#L171-L189`
- `results/step0.txt`의 소스 줄 번호는 위 두 파일과 langfuse `client.py`의 것이다
