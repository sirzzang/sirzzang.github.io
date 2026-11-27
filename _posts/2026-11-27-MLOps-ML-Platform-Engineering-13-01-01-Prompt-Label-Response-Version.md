---
title: "[Langfuse] 머신러닝 플랫폼 엔지니어링: LLM 프롬프트 승격 - 13.1.1. 프롬프트 label 승격과 응답 버전의 변경 시점"
excerpt: "Langfuse에서 프롬프트 label을 옮겼을 때 떠 있는 레플리카가 각각 언제 새 프롬프트로 답하는지, 그 일이 Langfuse와 Git, Argo CD 가운데 어디에 남는지, Langfuse가 멈춘 동안에는 어떻게 되는지 로컬 클러스터에서 확인해 보자."
categories:
  - mlops-serving
  - mlops-experiment
  - study
toc: true
header:
  teaser: /assets/images/blog-Dev.jpg
tags:
  - MLOps
  - LLMOps
  - Langfuse
  - Prompt-Management
  - GitOps
  - Argo-CD
  - Machine-Learning-Platform-Engineering-Study
  - Machine-Learning-Platform-Engineering-Study-Week-6
last_modified_at: 2026-11-27
---
*[서종호(가시다)](https://www.linkedin.com/in/gasida99/)님의 Machine Learning Platform Engineering Study 6주차 학습 내용을 기반으로 합니다.*

<br>

# TL;DR

- Langfuse의 프롬프트 label은 프롬프트 버전 하나를 가리키는 이름이고, label을 옮기면 서버는 바로 새 버전을 반환한다. 앱 프로세스의 Python SDK는 프롬프트를 60초 동안 캐시하고 만료된 항목을 읽은 요청에는 옛 프롬프트를 주면서 백그라운드 갱신을 건다. 그래서 새 프롬프트는 그 갱신이 끝난 다음 요청부터 나간다([프롬프트 label과 SDK 캐시](#프롬프트-label과-sdk-캐시))
- 캐시를 채운 시각을 20초씩 벌려 둔 레플리카 3개에 2초 간격으로 요청을 보내며 label을 옮기자 파드마다 이동 8~54초 뒤 각자 다른 시각에 바뀌었고, 그사이 약 40초 동안 Service 응답에 두 버전이 섞였다. 5분 동안 요청이 없던 파드는 첫 요청에 옛 프롬프트로 답했고, 다시 띄운 컨테이너는 첫 요청부터 새 프롬프트였다([실험 1](#실험-1-프롬프트-label-이동-뒤-응답-버전의-변경-시점))
- 오픈소스(OSS) 셀프호스트 Langfuse 4.76.0에서 label 이동은 DB에 이력으로 남지 않았다. Postgres에는 버전별 현재 label과 수정 시각만 있었고 감사 로그 테이블은 비어 있었으며, 행위자는 langfuse-web 표준 출력에 API 키 한 줄로만 찍혔고 Git과 Argo CD도 그대로였다. 반면 어느 요청이 어느 버전으로 답했는지는 trace에 요청마다 남아, 파드별 전환 시각을 trace만으로 다시 구할 수 있었다([실험 2](#실험-2-프롬프트-label-이동의-기록-위치))
- langfuse-web에 접속하지 못한 130초 동안 HTTP 응답은 오류 없이 나갔지만, 정지 직전에 옮긴 label은 web이 돌아올 때까지 반영되지 않았다. 캐시가 있던 파드는 옛 프롬프트로, 정지 중 다시 뜬 컨테이너는 코드 안 fallback으로 답했고, 그 구간의 요청 192건 가운데 trace가 남은 것은 web 컨테이너를 다시 시작한 뒤의 10건뿐이었다([실험 3](#실험-3-langfuse-정지-중의-반영과-기록))

<br>

# 들어가며

LLM 앱의 trace와 프롬프트를 관리하는 오픈소스 도구 Langfuse에서 프롬프트 버전을 가리키는 label을 옮기면, 떠 있는 앱 서버는 언제 새 프롬프트로 답할까. 책 13.1절의 Langfuse 프롬프트 관리 부분은 label만 다시 지정하면 코드를 바꾸거나 애플리케이션을 다시 시작하지 않고 새 프롬프트를 승격할 수 있다고 설명하고, SDK가 프롬프트를 캐시하면서 백그라운드에서 새로 받아 항상 최신 버전을 쓴다는 점을 장점으로 든다. 스터디 자료의 13장 실습도 회귀 게이트를 통과한 버전으로 `production` label을 옮긴 뒤 새 프로세스로 물어 바뀐 버전을 확인하고, 이미 떠 있는 서버는 SDK 캐시의 TTL(60초)이 지난 뒤에 바뀐다고 설명한다.

운영하는 앱은 보통 레플리카 여러 개로 떠 있고 그중에는 한동안 요청을 받지 않은 프로세스도 섞인다. 그러면 label을 옮긴 뒤 레플리카마다 언제 새 프롬프트로 바뀌고 그동안 어떤 응답이 나가는지, 그 일이 어디에 남는지, Langfuse가 잠깐 멈추면 무엇이 달라지는지가 궁금해졌다. [10.7.1편]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %})에서 MLflow 별칭으로 같은 질문을 했을 때는 컨테이너가 시작할 때 별칭을 읽는 서빙이 다음 컨테이너 시작에야 바뀌었고 그 변화는 Git과 Argo CD에 남지 않았다. 프롬프트 label은 앱이 요청을 처리할 때마다 SDK에서 받으니 반영 시점부터 다를 것이라고 예상했다.

그래서 같은 kind 클러스터에 프롬프트 버전으로 답하는 앱을 레플리카 3개로 띄우고, 호스트에 띄운 Langfuse에서 label을 옮기며 파드마다 어느 버전으로 답하는지 기록했다. 코드와 결과는 [실험 폴더](https://github.com/sirzzang/sirzzang.github.io/tree/master/assets/data/mlpe-ch13-prompt-label)에 있다.

<br>

# 프롬프트 label과 SDK 캐시

label을 옮긴 뒤 앱이 언제 바뀌는지 따지려면 앱이 프롬프트를 어디서 받는지부터 봐야 한다. Langfuse는 프롬프트 이름 하나에 버전을 1, 2, 3으로 쌓는데, **프롬프트 label**은 그중 한 버전을 가리키는 이름이다. `production`, `staging`처럼 팀이 정한 이름을 붙이고 `latest`는 Langfuse가 가장 최근 버전에 자동으로 붙인다. 앱은 `get_prompt("label-demo", label="production")`처럼 이름과 label로 프롬프트를 받고, 승격은 다른 버전에 `production`을 붙이는 API 호출 하나다. 앱은 서버에서 프롬프트를 받지 못할 때 대신 쓸 문구(fallback)를 `get_prompt`에 함께 넘길 수 있다. label 이동이 앱의 응답에 반영되는 경로는 Langfuse 서버와 앱 프로세스 안의 SDK 두 층이다.

서버는 label을 옮기면 한 트랜잭션 안에서 이전 버전에서 label을 제거하고 새 버전에 붙인 뒤, 서버 쪽 프롬프트 캐시(Redis)를 프로젝트 단위로 무효화한다(Langfuse v4.76.0 [updatePrompts.ts#L101-L137](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/prompts/server/actions/updatePrompts.ts#L101-L137)). 그래서 서버에 바로 묻는 클라이언트는 이동 직후부터 새 버전을 받는다.

앱 쪽 Python SDK는 받은 프롬프트를 프로세스 메모리의 dict에 `label-demo-label:production` 같은 키로 넣어 두고([prompt_cache.py#L131-L181](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_utils/prompt_cache.py#L131-L181)) 60초 동안 쓴다([#L12-L27](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_utils/prompt_cache.py#L12-L27)). 캐시 항목의 만료 경계는 받은 시각의 초 단위 정수에 60을 더한 값이고, 현재 초가 그 경계를 넘어야 만료로 보므로 실제 유효 시간은 60초보다 길고 61초 이하다. 만료된 뒤의 동작은 `get_prompt`의 분기에 있다([client.py#L1992-L2066](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L1992-L2066)).

```python
# langfuse/_client/client.py (langfuse-python 3.1.3), get_prompt의 캐시 분기 발췌
cached_prompt = self._resources.prompt_cache.get(cache_key)

if cached_prompt is None or cache_ttl_seconds == 0:
    # 캐시에 없으면 서버에서 받아 캐시에 넣는다. 받지 못하면 fallback을 반환하고 fallback이 없으면 예외를 던진다
    return self._fetch_prompt_and_update_cache(...)

if cached_prompt.is_expired():
    # 만료됐으면 백그라운드 갱신 작업을 걸고 옛 값을 바로 반환한다
    self._resources.prompt_cache.add_refresh_prompt_task(cache_key, lambda: self._fetch_prompt_and_update_cache(...))
    return cached_prompt.value

return cached_prompt.value
```

만료된 항목을 읽은 요청은 옛 프롬프트를 받고, 그 요청이 건 갱신이 끝나야 캐시가 새 버전으로 바뀐다. 이 글에서는 이 동작을 **만료 뒤 갱신**이라고 부른다. 소스대로라면 label을 옮긴 뒤 레플리카는 각자 캐시가 만료된 뒤 첫 요청에서 옛 프롬프트로 답하며 갱신을 걸고, 갱신이 끝난 다음 요청부터 새 프롬프트로 답한다. 만료를 기다렸다가 스스로 갱신하는 타이머는 없어서 요청이 없는 프로세스는 갱신도 걸지 않는다. MLflow 별칭을 버전 번호로 바꾸는 순간을 호출할 때, 컨테이너가 시작할 때, 배포할 때로 나눈 [10.7.1편의 별칭 해석 시점]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %}#별칭-해석-시점)으로 보면, 호출할 때 해석하는 경우에 프로세스 캐시가 더해진 셈이다. 호출할 때 label을 해석하지만 서버에 다시 묻는 것은 캐시가 만료된 뒤의 호출뿐이다.

SDK는 스터디 자료의 실습 환경이 설치하는 3.1.3을 썼다. 그 뒤 버전에서 달라진 것이 둘 있는데, 3.3.4부터 기본 TTL을 환경 변수 `LANGFUSE_PROMPT_CACHE_DEFAULT_TTL_SECONDS`로 바꿀 수 있고, 2026년 11월 기준 최신인 5.2.0에는 이미 새로 받은 항목은 다시 갱신하지 않는 처리가 더해졌다([5.2.0 prompt_cache.py#L16-L18](https://github.com/langfuse/langfuse-python/blob/v5.2.0/langfuse/_utils/prompt_cache.py#L16-L18), [#L194-L213](https://github.com/langfuse/langfuse-python/blob/v5.2.0/langfuse/_utils/prompt_cache.py#L194-L213)). 만료 뒤 옛 값을 반환하고 백그라운드로 갱신하는 분기는 5.2.0에서도 같다.

<br>

# 실험

## 실험 환경

레플리카마다 언제 새 프롬프트로 바뀌는지 보려면 응답만으로 버전을 알 수 있어야 하고, 판정하려면 그 순간 캐시가 어떤 상태였는지도 알아야 했다. 그래서 [3.4.4편]({% post_url 2026-10-25-MLOps-ML-Platform-Engineering-03-04-04-Argo-CD %})에서 Argo CD와 Gitea를 올려 둔 kind 클러스터(Kubernetes v1.29.14, Argo CD v2.6.7)에 프롬프트 버전과 캐시 상태를 반환하는 앱을 띄웠다.

| 구성 | 내용 |
|---|---|
| Langfuse | 4.76.0. 호스트 Docker에 스터디 자료와 같은 compose 파일(커밋 `b9529a93`)로 web, worker와 Postgres, ClickHouse, Redis, MinIO를 띄웠다. 파드는 `host.docker.internal:3000`으로 접속한다 |
| 프롬프트 | `label-demo`(text). v1, v2, v3 본문에 버전 번호를 넣었고 `production`은 v1에서 시작한다 |
| 앱 | Python 표준 라이브러리 HTTP 서버 한 프로세스와 langfuse 3.1.3. `GET /`가 `get_prompt("label-demo", label="production", fallback=...)`로 받은 버전과 캐시 상태를 JSON으로 반환하고 generation(아래 문단) 하나를 기록한다 |
| 배포 | Deployment(레플리카 3)와 Service. readiness probe는 Langfuse를 부르지 않는 `/healthz`다. Gitea 저장소의 `prompt-label-demo` 브랜치를 Argo CD Application이 자동 동기화한다 |
| 관찰 | 클러스터 안의 관찰용 파드가 파드 IP마다 스레드 하나로 2초 간격 요청을 보낸다(부하 스크립트). label 이동도 이 파드에서 한다 |

앱은 LLM을 부르지 않는다. 관측 대상은 앱이 받은 프롬프트 버전이고 LLM 호출은 프롬프트를 받은 다음의 일이라 반영 시점에 영향을 주지 않으니, [10.7.1편의 상수 모델]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %}#실험-환경)처럼 응답값이 곧 버전이 되게 했다. 대신 요청마다 generation을 남긴다. generation은 Langfuse의 관측 유형 가운데 보통 LLM 호출 한 번을 기록하는 것이고, 기록할 때 받은 프롬프트 객체를 넘기면(`prompt=p`) 그 프롬프트의 이름과 버전이 함께 연결된다. 이 앱은 LLM 출력 대신 컴파일한 프롬프트 문자열을 출력으로 남긴다.

판정에 필요한 캐시 상태는 앱이 직접 응답에 싣는다. `get_prompt`를 부르기 전에 캐시 항목의 만료 경계(`exp_before`)와 만료 여부(`stale`)를, 부른 뒤에 다시 만료 경계(`exp_after`)를 SDK의 비공개 속성에서 읽는 실험용 계측이다. 갱신이 끝나 캐시가 새 항목으로 바뀌면 `exp_after`가 새 경계로 바뀌므로, 갱신이 캐시에 쓰인 시점을 파드 시계를 맞추지 않고도 응답 순서로 알 수 있다. 파드마다 프로세스가 하나라 캐시도 파드마다 하나인데, gunicorn이나 uvicorn 워커를 여럿 띄우는 앱이라면 파드 안에도 캐시가 워커 수만큼 생긴다.

레플리카가 같은 순간에 캐시를 채우면 함께 바뀌어 파드마다 따로 반영되는지 볼 수 없어서, 배포 뒤 앱 파드에 요청을 한 번도 보내지 않은 채로 둔 다음 세 파드를 20초 간격으로 한 번씩 불러 캐시를 채운 시각을 벌렸다. label 이동을 관찰용 파드에서 한 것은 부하 로그와 같은 시계로 이동 시각을 남기려는 것이고, 앱 파드에서 옮기면 `update_prompt`가 그 프로세스의 캐시를 지우기 때문이기도 하다([client.py#L2254-L2261](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L2254-L2261)). 컨테이너 재시작은 kind 노드 안에서 `crictl stop -t 10`으로 했다. 기본값(`-t 0`)은 바로 SIGKILL이라 아직 보내지 않은 trace가 사라지므로, 앱은 SIGTERM을 받으면 SDK의 `flush()`로 남은 trace를 보내고 끝나게 했다.

관찰 스크립트(`observe.py`)는 이벤트마다 상태를 한 줄로 남기고 부하 스크립트(`loadgen.py`)는 요청마다 한 줄을 남긴다. 실험 스크립트를 짜고 Langfuse 소스를 따라가는 데는 AI의 도움을 받았다.

> **로그 표기**: `[+mm:ss]`는 결과 파일의 기준 시각 `t0`부터 지난 시간이다. `production=`은 관찰용 파드에서 캐시를 끄고 조회한 label 위치, `git=`은 `prompt-label-demo` 브랜치의 HEAD, `argocd=`는 `<동기화 상태>@<마지막으로 비교한 커밋>/<health 상태>`다. 파드 칸은 `<파드 이름 끝 5자>(<컨테이너 시작 시각>,r<재시작 횟수>)=<응답>`인데, 파드에 묻는 것 자체가 요청이라 캐시 갱신을 일으키므로 관찰 스크립트는 정한 때에만 묻고 나머지 줄은 `-`로 둔다. 응답의 `[S]`는 만료된 캐시에서 나간 응답, `[F]`는 fallback이다. 부하 로그 한 줄은 `<시각(epoch)> <파드> <버전> <fallback 여부> <stale> <exp_before> <exp_after> <지연 ms>`이고 연결에 실패하면 `ERR`이다. 결과 파일 이름은 실험 번호를 따른다(`step0` 기준값, `step1`~`step3` 실험 1~3). 시간 값은 모두 1회 관측이다.

## 실험 1: 프롬프트 label 이동 뒤 응답 버전의 변경 시점

첫 질문은 label을 옮긴 뒤 떠 있는 레플리카가 각각 언제 새 프롬프트로 답하는가다. 기준값부터 보면, 관찰용 파드에서 캐시를 끄고(`cache_ttl_seconds=0`) 조회하거나 새 프로세스로 조회했을 때는 label을 v2로 옮긴 직후와 v1로 되돌린 직후 모두 바로 새 위치가 나왔다(`results/step0.txt`). 서버 쪽에는 지연이 없으니 차이가 생긴다면 앱 프로세스의 캐시에서 생긴다.

[만료 뒤 갱신](#프롬프트-label과-sdk-캐시)대로라면 반영은 레플리카마다 따로 일어난다. 그래서 가설은 파드마다 만료 경계를 지나 처음 들어온 요청이 옛 버전을 받으며 갱신을 걸고, 이동 뒤에 걸린 갱신이 끝난 다음 요청부터 새 버전이라는 것이었다. 가설이 맞다면 네 경우에서 이렇게 보여야 한다.

- 꾸준한 부하: 파드마다 이동 뒤 첫 만료 경계에서 바뀐다. 경계가 파드마다 다르니 전환 시각도 다르고, 그동안 Service 응답에 두 버전이 섞인다. 늦어도 이동 뒤 약 65초(유효 시간 61초에 요청 간격 2초 둘을 더한 값) 안에 모두 바뀐다
- 롤백: label을 되돌려도 같은 규칙을 따른다
- 유휴: 요청이 없던 파드는 5분이 지나도 첫 요청에는 옛 버전으로 답하고, 그 요청이 건 갱신이 끝난 뒤의 요청부터 새 버전으로 답한다
- 컨테이너 재시작: 캐시가 빈 새 컨테이너는 첫 요청에서 서버에 물으니 바로 새 버전이고, 나머지 파드는 각자 만료 경계까지 옛 버전이다

가설이 틀렸다면 갱신이 끝난 뒤에도 옛 버전이 나오거나, 만료 경계를 넘은 첫 요청부터 새 버전이 나오거나(만료 때 동기로 다시 받는다는 뜻), 만료 경계 전에 새 버전이 나오거나(서버가 앱에 바뀐 것을 알리는 경로가 있다는 뜻), 유휴 파드의 첫 요청이 새 버전이어야 한다(시간이 되면 스스로 갱신하는 타이머가 있다는 뜻).

이 순서대로 꾸준한 부하 중 v1 → v2 이동과 v2 → v1 롤백, 부하를 멈춘 뒤 v1 → v2 이동과 5분 대기, 부하를 다시 건 뒤 v2 → v1 이동과 컨테이너 하나 재시작을 일으켰다.

```text
# results/step1.txt 발췌, 캐시를 채운 시각을 벌린 뒤 꾸준한 부하 중 이동
[+00:00] 배포 뒤, / 요청 0건 | production=v1 git=a59a242 argocd=Synced@a59a242/Healthy | fn8m2(-03:07,r0)=- jkzsd(-03:07,r0)=- wrrd8(-03:07,r0)=-
  warm fn8m2 v1 stale=None exp_before=None exp_after=1795738396 t=1795738336.183
  warm jkzsd v1 stale=None exp_before=None exp_after=1795738416 t=1795738356.51
  warm wrrd8 v1 stale=None exp_before=None exp_after=1795738436 t=1795738376.795
  move production→v2 start=1795738411.107 end=1795738411.137
[+01:52] 이동 30초 뒤 (Service 20회 포함) | production=v2 git=a59a242 argocd=Synced@a59a242/Healthy | fn8m2(-03:07,r0)=v1 jkzsd(-03:07,r0)=v2 wrrd8(-03:07,r0)=v2 | svc×20: v1×4 v2×16
```

세 파드의 만료 경계는 20초씩 벌어졌다. 첫 파드 `fn8m2`는 이동 전에 한 번 만료돼 v1으로 다시 채워졌으니(경계 …457), 이동 뒤 만료 경계는 `jkzsd`(…416), `wrrd8`(…436), `fn8m2`(…457) 순서로 온다. 이동 30초 뒤에는 앞의 두 파드가 v2, `fn8m2`가 v1이었고 Service로 20번 물으면 4번이 v1이었다. `jkzsd`의 부하 로그를 보면 전환이 어떻게 일어났는지 보인다.

```text
# results/step1_loadgen.txt 발췌, jkzsd의 이동 1 전후(이동 끝 1795738411.137)
1795738415.097 jkzsd v1 False False 1795738416 1795738416 0
1795738417.097 jkzsd v1 False True 1795738416 1795738416 0    # 경계(…416)를 넘은 첫 요청: 옛 v1을 받고 갱신을 건다
1795738419.103 jkzsd v2 False False 1795738477 1795738477 0    # 갱신이 끝나 새 항목(경계 …477)에서 v2
```

경계를 넘은 첫 요청은 `stale=True`로 v1을 받았고, 그 요청이 끝난 직후에도 `exp_after`는 옛 경계 그대로였다. 갱신이 백그라운드 스레드에서 실행되기 때문이다. 2초 뒤 다음 요청은 새 항목(경계 …477)에서 v2를 받았다. 네 번의 이동을 파드마다 같은 방식으로 판정한 결과가 아래 표다. 칸은 이동이 끝난 시각부터 그 파드가 처음 새 버전으로 답한 요청까지의 시간이고, 마지막 열은 가장 이른 전환부터 가장 늦은 전환까지다.

| 이동 | `fn8m2` | `jkzsd` | `wrrd8` | 버전이 섞인 구간 |
|---|---|---|---|---|
| 1. v1 → v2, 꾸준한 부하 | 50.0초 | 8.0초 | 28.0초 | 약 42초 |
| 2. v2 → v1, 롤백 | 13.9초 | 33.9초 | 53.9초 | 약 40초 |
| 3. v1 → v2, 부하를 멈추고 5분 대기 | 306.4초 | 327.8초 | 349.2초 | 해당 없음(질의한 순서대로 전환) |
| 4. v2 → v1, `jkzsd` 컨테이너 재시작 | 45.4초 | 7.4초(재시작) | 19.4초 | 약 38초 |

네 번 모두 파드마다 규칙과 맞았다(`results/step1_transitions.txt`). 꾸준한 부하에서 경계를 넘은 첫 요청은 경계 1.1~2.2초 뒤에 들어왔고 그 요청은 언제나 옛 버전이었으며, 2초 뒤 다음 요청부터 새 버전이었다. 가장 늦은 전환은 53.9초로 가설의 65초 안이었다.

유휴 구간에서는 부하를 멈추고 label을 v2로 옮긴 뒤 5분 동안 세 파드의 앱 로그에 요청이 한 건도 없었다. 5분 뒤 파드마다 1초 간격으로 두 번 물었더니 세 파드 모두 첫 요청은 v1(`stale=True`), 두 번째 요청은 v2였다.

```text
# results/step1.txt 발췌, 5분 유휴 뒤 파드마다 두 번 질의(파드 사이 20초)
  유휴 5분 동안 앱 로그 요청 수: fn8m2=0 jkzsd=0 wrrd8=0
  idle-q1 fn8m2 v1 stale=True exp_before=1795738767 exp_after=1795738767 t=1795739034.967
  idle-q2 fn8m2 v2 stale=False exp_before=1795739095 exp_after=1795739095 t=1795739036.165
```

캐시 항목은 4~5분 전에 이미 만료돼 있었는데도 그동안 아무도 갱신하지 않았고, 첫 요청이 갱신을 걸 때까지 v1을 담고 있었다. 이 파드에 트래픽이 다시 몰려 오면 첫 요청은 5분 전에 내린 프롬프트로 답한다.

컨테이너 재시작에서는 `jkzsd`가 방금 갱신한 직후 label을 v1으로 옮기고 2.3초 뒤 그 파드의 앱 컨테이너만 멈췄다. 옛 컨테이너는 SIGTERM을 받기 직전까지 v2로 답했고, 연결 실패 두 번(약 4초) 뒤 새 컨테이너는 캐시가 빈 채로 첫 요청을 받아 서버에서 v1을 받았다(동기 조회, 지연 7ms). 나머지 두 파드는 19.4초, 45.4초 뒤에야 바뀌었다.

가설이 틀렸다면 보였을 네 가지는 나타나지 않았다. **반영을 정한 것은 이동 뒤 흐른 시간이 아니라 만료 경계 뒤에 들어온 요청이었다.** 다만 파드마다 캐시를 채운 시각은 실험에서 일부러 벌린 것이라, 같은 시각에 캐시를 채우고 같은 박자로 요청을 받는 레플리카는 함께 바뀐다. [실험 3](#실험-3-langfuse-정지-중의-반영과-기록)을 시작할 때 세 파드가 실제로 그렇게 같은 경계를 가졌다. 그렇다면 레플리카 사이에 버전이 섞인 이 구간은 어디에 남았을까.

## 실험 2: 프롬프트 label 이동의 기록 위치

실험 1에서 label은 네 번 옮겨졌고, 부하가 걸린 세 번은 40초 안팎 동안 레플리카 사이에 버전이 섞였다. 나중에 이 구간을 되짚으려면 누가 언제 어느 버전에서 어느 버전으로 옮겼는지와 어느 요청이 어느 버전으로 답했는지가 어딘가에 남아 있어야 한다. 책은 누가 언제 무엇을 바꿨는지 보여 주는 감사 기록을 Langfuse 프롬프트 관리의 장점으로 든다. label 이동은 Langfuse API 호출 하나이고, 프롬프트 이름과 label은 앱 코드에 들어 있어 매니페스트가 바뀌지 않으니 Git과 Argo CD는 이 일을 알 수 없다.

가설은 소스에서 확인한 저장 위치에서 출발했다. Langfuse v4.76.0은 OSS 셀프호스트에서 감사 로그를 DB에 저장하지 않고, 대신 web 컨테이너의 표준 출력에 행위자 한 줄을 남긴다([auditLog.ts#L150-L177](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/audit-logs/auditLog.ts#L150-L177)). 그래서 label 이동의 행위는 Postgres, Git, Argo CD에 이전 값과 함께 남지 않고 langfuse-web 표준 출력에 API 키 단위로만 남으며, 어느 요청이 어느 버전으로 답했는지는 generation에 연결된 프롬프트 버전으로 trace에 요청마다 남는다는 것이 가설이었다.

가설이 맞다면 Postgres `prompts` 테이블에는 버전별 현재 label과 수정 시각만 있고 `audit_logs`는 비어 있으며, web 출력에는 이동마다 행위자 줄이 있고, trace 행 수는 앱 로그의 요청 수와 같아야 한다. 가설이 틀렸다면 이전 label을 담는 열이나 이력 테이블, `audit_logs` 행이 있거나, trace의 버전 연결이 일부 요청에만 있거나, Git과 Argo CD에 변화가 보여야 한다. 실험 1을 마친 뒤 읽기 전용으로 조회했다.

Postgres에서 이름에 history, audit, log, event가 들어간 테이블은 `audit_logs`, `audit_log_staging`, `in_app_agent_events` 셋이었고 앞의 둘은 0행이었다. `prompts` 테이블에는 버전마다 지금 붙은 `labels`와 `updated_at`만 있었다. 마지막 이동(v2 → v1)이 건드린 v1과 v2 두 행의 `updated_at`이 같은 시각으로 바뀌어 있어 마지막으로 건드린 때는 알 수 있지만, 그 전의 세 이동과 어디서 어디로 옮겼는지는 남지 않았다.

```text
# results/step2.txt 발췌, Postgres prompts 테이블과 감사 로그 테이블
 version |    labels    |       created_at        |       updated_at        | created_by
---------+--------------+-------------------------+-------------------------+------------
       1 | {production} | 2026-11-27 00:08:46.034 | 2026-11-27 00:26:22.647 | API
       2 | {}           | 2026-11-27 00:08:46.072 | 2026-11-27 00:26:22.647 | API
       3 | {latest}     | 2026-11-27 00:08:46.103 | 2026-11-27 00:08:46.103 | API
  audit_logs|0
  audit_log_staging|0
```

label 이동이 남은 곳은 langfuse-web의 표준 출력이었다. 이동마다 네 줄이 찍혔고 그중 마지막 줄에 행위자가 API 키 유형과 공개 키로 남았다. "Setting labels" 줄에는 대상 버전과 label이, "Triggering webhook" 줄에는 이동이 건드린 두 버전의 id가 있어 어디서 어디로 옮겼는지도 이 줄들을 이으면 알 수 있다. 공개 API로 옮겼으니 사람은 남지 않았다.

```text
# results/step2_langfuse_web_log.txt 발췌, 실험 1의 첫 이동(trace_id 등 뒤쪽 필드는 생략)
2026-11-27T00:13:31.119Z info  Updating prompt label-demo in project mlpe-prompt-label version 2 with labels production
2026-11-27T00:13:31.122Z info  Setting labels for prompt: 547257a1-…, label-demo, 2, ["production"]
2026-11-27T00:13:31.128Z info  Triggering webhook for 2 prompts of project mlpe-prompt-label, touchedPromptIds: ["547257a1-…","770d532a-…"]
2026-11-27T00:13:31.134Z info  Audit log: prompt.update 547257a1-… by API_KEY "pk-lf-<redacted>"
```

책이 장점으로 드는 감사 기록과 비추어 보면, Langfuse 문서에서 셀프호스트의 감사 로그는 Enterprise Edition 기능이고([Audit Logs](https://langfuse.com/docs/administration/audit-logs)) v4.76.0 소스도 셀프호스트에서는 `audit-logs` 권한이 있는 Enterprise 계열 플랜만 감사 로그를 저장하게 한다([isAuditLogEnabled.ts](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/audit-logs/isAuditLogEnabled.ts#L5-L35)). 책 문장이 Cloud, Enterprise, OSS 가운데 무엇을 전제하는지는 특정되지 않는다. 이 실험의 OSS 4.76.0에서 같은 이동은 DB에는 없고, 컨테이너를 다시 만들면 사라지는 표준 출력의 행위자 한 줄로만 남았다.

반대로 어느 요청이 어느 버전으로 답했는지는 빠짐없이 남았다. ClickHouse의 trace 테이블(`events_full`, v4의 기본 쓰기 대상)에서 실험 1 구간의 generation은 798건으로 앱 로그의 요청 줄 798건과 같았고, 재시작한 컨테이너가 SIGTERM 직전에 답한 요청도 남아 있었다. 행마다 프롬프트 이름과 버전, 앱이 넣은 `pod` 메타데이터가 있어서 trace만으로 이동 1의 파드별 전환 시각을 구해 보니 실험 1의 표와 같은 8초, 28초, 50초가 나왔다.

```text
# results/step2.txt 발췌, trace만으로 구한 이동 1의 파드별 전환
pod                                  last_v1                     first_v2                    first_v2_after_move_s
prompt-label-demo-764b6ffd85-jkzsd   2026-11-27 00:13:37.098000  2026-11-27 00:13:39.104000  8
prompt-label-demo-764b6ffd85-wrrd8   2026-11-27 00:13:57.110000  2026-11-27 00:13:59.113000  28
prompt-label-demo-764b6ffd85-fn8m2   2026-11-27 00:14:19.122000  2026-11-27 00:14:21.124000  50
```

Git과 Argo CD는 실험 1 내내 `git=a59a242`, `argocd=Synced@a59a242/Healthy`였고, Argo CD 동기화 이력(`status.history`)도 첫 배포 한 줄에서 늘지 않았다.

가설이 틀렸다면 보였을 이력 테이블, 감사 로그 행, trace 누락, Git과 Argo CD의 변화는 나타나지 않았다. **label을 옮긴 행위는 web 표준 출력에 API 키로만 남았고, 그 결과는 trace에 요청마다 남았다.** 앱이 generation에 프롬프트를 넘겼으므로 요청 하나하나가 버전과 파드를 달고 남은 것이다. 그렇다면 Langfuse 자체가 멈추면 반영과 기록은 어떻게 될까.

## 실험 3: Langfuse 정지 중의 반영과 기록

Langfuse가 멈추면 앱이 무엇으로 답하는지는 [SDK의 캐시 분기](#프롬프트-label과-sdk-캐시)가 정한다. 캐시가 만료된 뒤 갱신에 실패하면 SDK는 캐시에 새 값을 쓰지 않으므로 옛 값을 계속 반환하고([client.py#L2068-L2114](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L2068-L2114), [prompt_cache.py#L42-L57](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_utils/prompt_cache.py#L42-L57)), 캐시가 비어 있을 때 서버에 접속하지 못하면 앱이 넘긴 fallback 문구를 반환한다. 스터디 자료도 langfuse-web을 멈춘 상태에서 새 프로세스가 fallback으로 답하는 것을 확인하고, 오래 도는 서버는 Langfuse가 잠깐 죽어도 캐시된 버전으로 계속 답한다고 설명한다.

trace는 같은 서버로 보내므로 정지 동안의 기록은 SDK가 실패한 내보내기를 어떻게 처리하느냐에 달려 있다. 앱 이미지에 설치된 OpenTelemetry 1.45.2에서 OTLP HTTP 내보내기의 HTTP 클라이언트는 연결 오류를 재시도하지만([http.py#L178-L240](https://github.com/open-telemetry/opentelemetry-python/blob/v1.45.2/exporter/opentelemetry-exporter-otlp-common/src/opentelemetry/exporter/otlp/common/http.py#L178-L240)), Langfuse SDK가 내보내기 시간 제한을 5초로 주기 때문에([client.py#L176](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L176)) 1초와 2초 간격으로 다시 보낸 뒤 포기한다. 배치 처리기는 실패한 배치를 큐에 다시 넣지 않으므로 그 배치는 버려진다([\_shared\_internal/\_\_init\_\_.py#L171-L189](https://github.com/open-telemetry/opentelemetry-python/blob/v1.45.2/opentelemetry-sdk/src/opentelemetry/sdk/_shared_internal/__init__.py#L171-L189)).

그래서 가설은 정지 동안에도 요청은 모두 성공하지만 label 이동은 반영되지 않고, 정지 중 다시 뜬 컨테이너는 fallback으로 답하며, 정지 구간의 trace는 남지 않는다는 것이었다. 가설이 맞다면 정지 전에 캐시를 채운 파드는 정지 내내 v1로 답하고 앱 로그에는 갱신 실패가 쌓이며, 재시작한 컨테이너는 요청마다 서버에 세 번 묻다가 실패해 fallback(버전 0)으로 답하느라 응답이 수 초씩 느려진다. 정지가 61초를 넘으면 캐시 항목은 이미 만료된 상태라 web이 다시 뜬 뒤 첫 요청이 갱신을 걸고 다음 요청부터 v2가 나와야 한다. 가설이 틀렸다면 정지 중 요청이 실패하거나, 정지 중에 v2가 나오거나, 재시작한 컨테이너가 오류로 답하거나, 정지 구간의 trace가 요청 수만큼 남아야 한다(SDK가 실패한 배치를 다시 보낸다는 뜻).

범위는 web 컨테이너만 멈춰 연결이 바로 실패하는 경우다(worker와 DB는 그대로 둔다). 부하를 다시 건 뒤 label을 v2로 옮기고 3초 뒤 web 컨테이너를 멈췄고, 정지 47초 뒤 `fn8m2`의 앱 컨테이너를 다시 띄운 다음 정지 약 120초 뒤 web을 다시 시작했다. 정지 구간은 관찰용 파드가 0.2초마다 health를 불러 처음 실패한 시각부터 다시 성공한 시각까지로 쟀고, web 컨테이너가 다시 뜨는 시간이 포함된다.

```text
# results/step3.txt 발췌
  window fn8m2:E=1795739523 jkzsd:E=1795739523 wrrd8:E=1795739523 deadline=1795739524 now=1795739465.872
  move production→v2 start=1795739466.305 end=1795739466.352
  web stop start=1795739469.427
  restart fn8m2 crictl stop -t 10 at=1795739516.674
  web start start=1795739588.680
  1795739469.762 health down    # 정지 구간 시작
  1795739600.081 health up      # 정지 구간 끝(130.3초)
```

시작할 때 세 파드의 만료 경계는 모두 같은 초(…523)였다. 실험 1이 끝나고 약 1분 동안 요청이 없어 세 캐시가 모두 만료됐다가, 부하를 다시 걸자 세 파드가 같은 순간에 갱신했기 때문이다. 정지는 그 경계 54초 전에 시작했으니 세 파드 모두 캐시에 v1이 있는 상태로 정지를 맞았다.

```text
# results/step3_loadgen.txt 발췌
1795739523.828 jkzsd v1 False False 1795739523 1795739523 0
1795739525.828 jkzsd v1 False True 1795739523 1795739523 0     # 경계를 넘은 첫 요청: 옛 v1을 받고 갱신을 건다(이 갱신이 실패한다)
1795739521.827 fn8m2 v0 True None None None 1404               # 정지 중 다시 뜬 컨테이너: fallback, 1.4초
1795739591.864 fn8m2 v2 False None None 1795739660 8335        # web이 뜨는 동안 8.3초를 기다렸다가 v2
1795739599.870 jkzsd v1 False True 1795739523 1795739523 0     # health가 돌아오기 직전 요청이 갱신을 건다
1795739601.871 jkzsd v2 False False 1795739660 1795739660 0    # 갱신이 끝나 v2
```

정지 구간 130초 동안 HTTP 응답에는 오류가 없었고, 연결이 실패한 것은 `fn8m2` 컨테이너를 다시 띄우는 동안의 두 번뿐이었다. `jkzsd`와 `wrrd8`은 경계를 넘은 뒤에도 요청마다 `stale=True`로 v1을 반환했고 지연은 0ms 그대로였으며, 앱 로그에는 갱신 실패 경고("cache was not refreshed")가 66번 남았다. 다시 뜬 `fn8m2`는 fallback으로 35번 답했는데, 요청마다 서버에 세 번 묻느라 0.3~1.7초씩 걸렸다. 예상한 수 초보다 짧았던 것은 재시도 사이 대기가 0~1초 사이의 무작위 값이라서다(`backoff.constant`, [client.py#L2083-L2085](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L2083-L2085)). web을 다시 시작하자 컨테이너가 뜬 지 약 11초 뒤 health가 돌아왔고, 세 파드 모두 그로부터 2초 안에 v2로 바뀌었다. 정지 직전에 옮긴 label은 정지가 끝난 뒤에야 반영됐다.

trace는 가설대로 남지 않았다. 정지 전 60초의 요청 90건은 trace도 90건이었지만, 정지 구간 130초 동안의 요청 192건 가운데 trace가 남은 것은 10건이고 모두 web 컨테이너를 다시 시작한 2초 뒤부터의 요청이었다(`results/step3_traces.txt`). 그 전의 요청은 fallback 응답 35건을 포함해 한 건도 남지 않았고, 앱 로그에는 "Failed to export spans batch due to timeout, max retries or shutdown." 오류가 92번 찍혔다. fallback 응답은 trace가 남았더라도 프롬프트 연결이 없다. SDK가 generation을 기록할 때 fallback 프롬프트면 프롬프트 이름과 버전을 넣지 않기 때문이다([attributes.py#L134-L139](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/attributes.py#L134-L139), [Link to traces](https://langfuse.com/docs/prompt-management/features/link-to-traces)).

가설이 틀렸다면 보였을 요청 실패, 정지 중의 v2, 재시작한 컨테이너의 오류 응답, 다시 보낸 trace는 나타나지 않았다. **정지 동안 응답은 오류 없이 나갔지만 label 이동은 반영되지 않았고 그 구간의 trace도 남지 않았다.** 무엇으로 답했는지는 파드마다 갈려서, 캐시가 있던 파드는 정지 전 버전으로, 정지 중 다시 뜬 컨테이너는 코드 안 fallback으로 답했다. fallback을 넘기지 않는 앱이라면 이 컨테이너는 예외를 던진다([client.py#L2035](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L2035), [Guaranteed Availability](https://langfuse.com/docs/prompt-management/features/guaranteed-availability)). 이 경우는 시험하지 않았다.

<br>

# 정리

책과 스터디 자료가 label만 옮기면 재시작 없이 승격된다고 설명하는 데서 출발했는데, 레플리카 여러 개로 실행해 보니 재시작이 필요 없다는 설명은 맞았고 언제 바뀌는지는 레플리카마다 따로 정해졌다. 아래 표의 "남는 곳"은 label 이동과 그 결과를 나중에 찾을 수 있는 곳이다.

| 사건 | 새 프롬프트로 바뀌는 때 | 버전이 섞이는 구간 | 남는 곳 |
|---|---|---|---|
| 꾸준한 부하 중 label 이동 | 파드마다 만료 경계 뒤 첫 요청이 건 갱신이 끝난 뒤(이동 8~54초 뒤) | 가장 이른 파드부터 가장 늦은 파드까지. 길어야 캐시 유효 시간 하나이고, 캐시를 채운 시각을 벌린 이번 실험은 약 40초 | 이동: langfuse-web 표준 출력(API 키). 결과: trace(요청마다 버전과 파드) |
| 요청이 없던 파드 | 다음 요청이 건 갱신이 끝난 뒤(5분 뒤에도 첫 요청은 옛 버전) | 그 파드에 요청이 다시 올 때까지 | 위와 같음 |
| 컨테이너 재시작 | 새 컨테이너의 첫 요청(캐시가 비어 서버에서 받음) | 나머지 파드가 각자 만료될 때까지 | 위와 같음 |
| Langfuse web 정지 | web이 다시 뜬 뒤 첫 요청이 건 갱신이 끝난 뒤 | 정지 내내. 캐시가 있던 파드는 옛 버전, 정지 중 다시 뜬 컨테이너는 fallback | 이동은 정지 전이라 web 표준 출력에 남음. 정지 동안의 응답은 trace에 남지 않고 앱 로그에만 남음 |

프롬프트 label은 재시작을 기다리지 않았고, 대신 반영 시점은 앱 프로세스마다의 캐시 만료와 요청 도착이 정했다. 어느 요청이 어느 버전으로 답했는지는 trace에 빠짐없이 남았지만 누가 label을 옮겼는지는 OSS에서 표준 출력의 행위자 한 줄뿐이었다. 이 결과를 label의 설계 의도와 MLflow 모델 별칭에 비추어 보는 일은 [13.1.2편]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-02-Prompt-Promotion-Record %})에서 정리한다. label을 옮기는 것만으로 승격을 끝낸다면, 모든 레플리카가 몇 초 안에 바뀌어야 하는지와 요청이 끊긴 레플리카를 어떻게 다룰지, label을 옮긴 기록을 표준 출력 밖 어디에 모을지를 앱을 운영하는 쪽에서 따로 정해야 한다.

<br>

# 참고 링크

- [Langfuse Prompt Management: Caching](https://langfuse.com/docs/prompt-management/features/caching)
- [Langfuse Prompt Management: Link prompts to traces](https://langfuse.com/docs/prompt-management/features/link-to-traces)
- [Langfuse Audit Logs](https://langfuse.com/docs/administration/audit-logs)
- [langfuse-python 3.1.3 `get_prompt`](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L1992-L2066)
- [Langfuse v4.76.0 `updatePrompts.ts`](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/prompts/server/actions/updatePrompts.ts)
- [실험 코드와 결과](https://github.com/sirzzang/sirzzang.github.io/tree/master/assets/data/mlpe-ch13-prompt-label)

<br>
