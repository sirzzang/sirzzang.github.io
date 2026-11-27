---
title: "[MLOps] 머신러닝 플랫폼 엔지니어링: LLM 프롬프트 승격 - 13.1.2. 프롬프트 승격의 반영과 기록: 모델 별칭과의 비교"
excerpt: "프롬프트 label을 옮기면 레플리카마다 캐시가 만료된 뒤에 따로 반영되고 그 이동은 DB에 남지 않는다는 실험 결과를 label의 설계 의도와 MLflow 모델 별칭에 비추어 보고, 프롬프트 승격의 반영과 기록을 다루는 방법을 정리해 보자."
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
  - MLflow
  - GitOps
  - Machine-Learning-Platform-Engineering-Study
  - Machine-Learning-Platform-Engineering-Study-Week-6
last_modified_at: 2026-11-27
---
*[서종호(가시다)](https://www.linkedin.com/in/gasida99/)님의 Machine Learning Platform Engineering Study 6주차 학습 내용을 기반으로 합니다.*

<br>

# TL;DR

- 책과 Langfuse 문서는 프롬프트 label을 프롬프트 변경을 코드 배포와 나누는 도구로, SDK 캐시를 그 대가로 생길 지연과 장애를 앱이 겪지 않게 하는 장치로 설명한다. 문서는 바로 반영된다는 말이 서버와 떠 있는 앱 가운데 어느 쪽 이야기인지 특정하지 않는데, 실험에서 바로 바뀐 것은 서버에 직접 묻는 쪽이었고 떠 있는 앱 프로세스는 캐시가 만료된 뒤에 바뀌었다([프롬프트 label의 설계 의도](#프롬프트-label의-설계-의도))
- 프롬프트 label은 재시작 없이 약 1분 안에 바뀌고 어느 요청이 어느 버전으로 답했는지가 trace에 남는다는 점에서, 컨테이너가 시작할 때 MLflow 별칭을 한 번 읽는 상시 서빙과 다르다. label 이동만으로는 반영 시점이 정해지지 않는다는 점과 옮긴 행위가 Git 밖에 남는다는 점은 같고, 요청이 없던 프로세스와 Langfuse 정지 중에는 반영이 더 늦어진 채 응답이 오류 없이 나간다([모델 별칭과의 비교](#모델-별칭과의-비교))
- 모델 별칭처럼 `production` label도 "운영에 써도 된다"는 승인과 "앱이 지금 쓴다"는 배포를 함께 뜻한다. 다만 label이 배포를 맡는 것 자체가 설계 목적이라, 별칭처럼 승인만 남기고 배포를 Git으로 옮기면 label을 쓰는 이유가 줄어든다. 어느 쪽을 고를지는 프롬프트를 바꾸는 빈도와 쓰인 버전을 남겨야 하는 엄격함에 달려 있다([승인과 배포의 구분](#승인과-배포의-구분))
- label을 배포 수단으로 계속 쓴다면 generation의 프롬프트 버전 연결이 지금 쓰이는 버전을, label 이동 이벤트의 보관이 누가 언제 옮겼는지를, 승격 경로의 제한이 왜 옮겼는지를 맡는다. 프롬프트 버전 고정은 기록을 Git 커밋과 Argo CD 동기화 이력에 남기지만 label의 목적과 맞지 않는다. 실험한 것은 generation의 버전 연결뿐이다([프롬프트 승격의 반영과 기록 방법](#프롬프트-승격의-반영과-기록-방법))
- 주행 영상 프레임을 VLM으로 태깅하는 서비스의 프롬프트 관리 설계를 도우며 같은 질문을 만났다. 출력이 다시 학습 데이터가 되는 서비스가 프롬프트 label로 승격한다면, 작업 하나가 실행되는 동안 label이 옮겨질 때 같은 작업의 태깅 결과에 프롬프트 버전이 섞인다([실무에서 본 프롬프트 버전 관리](#실무에서-본-프롬프트-버전-관리))

<br>

# 들어가며

[10.7.2편]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %})에서는 컨테이너가 시작할 때 MLflow 별칭을 한 번 읽는 상시 서빙이 별칭을 옮겨도 다음 재시작까지 바뀌지 않고 그 변화가 Git과 Argo CD에 남지 않는 한계를, 별칭 하나가 "이 버전을 써도 된다"는 승인과 "이 버전이 지금 떠 있다"는 배포 상태를 함께 뜻하는 데서 찾았다. [13.1.1편]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %})에서 LLM 앱의 trace와 프롬프트를 관리하는 오픈소스 도구 Langfuse의 프롬프트 label을 옮겨 보니, 앱은 재시작 없이 바뀌었지만 레플리카마다 캐시가 만료된 뒤에 따로 바뀌었다. label 이동은 OSS 셀프호스트의 DB에 남지 않은 대신 어느 요청이 어느 버전으로 답했는지는 trace에 요청마다 남았다.

그렇다면 프롬프트 label도 별칭과 같은 한계를 가질까, 무엇이 다를까. label을 쓰는 목적은 프롬프트를 코드 배포 없이 바꾸는 데 있는데, 그 목적을 지키면서 반영과 기록을 다루려면 무엇을 더해야 할까.

<br>

# 프롬프트 label의 설계 의도

label이 무엇을 하려는 도구인지는 책과 Langfuse 문서가 든 이유에서 드러난다. 둘이 겨냥하는 것은 프롬프트 변경을 코드 배포와 나누는 것이고, SDK 캐시는 그렇게 나눴을 때 생길 지연과 장애를 앱이 겪지 않게 하는 장치다.

## 코드 배포와 프롬프트 갱신의 분리

책 13.1절의 Langfuse 프롬프트 관리 부분은 하드코딩한 문자열 대신 실행 중에 프롬프트를 받아 오도록 앱을 바꾸면 세 가지가 가능해진다고 설명한다. 코드 배포 없이 프롬프트를 갱신하는 것, 프롬프트 버전 사이의 A/B 테스트, 어떤 프롬프트 버전이 어떤 응답을 만들었는지의 추적이다. 같은 부분은 label만 다시 지정하면 코드를 바꾸거나 애플리케이션을 다시 시작하지 않고 승격할 수 있다는 점, 도메인 전문가가 웹 화면에서 프롬프트를 다듬는 동안 엔지니어는 RAG 파이프라인에 집중할 수 있다는 점, production과 staging 같은 label로 검증된 버전과 새 변형을 함께 운영할 수 있다는 점도 든다. Langfuse 개요 문서도 앱이 최신 버전을 자동으로 받아서 프롬프트를 고치면 엔지니어가 관여하거나 배포를 일으키지 않아도 바로 반영된다고 설명한다([Prompt Management](https://langfuse.com/docs/prompt-management/overview)).

개요 문서는 바로 반영된다는 말이 서버의 응답을 가리키는지 떠 있는 앱의 응답을 가리키는지 특정하지 않는다. [13.1.1편의 실험 1]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#실험-1-프롬프트-label-이동-뒤-응답-버전의-변경-시점)에서 label을 옮긴 직후 새 버전을 받은 것은 서버에 직접 묻는 쪽(캐시를 끈 조회와 새 프로세스)이었고, 떠 있는 앱 프로세스는 캐시가 만료된 뒤에 바뀌었다. 캐싱 문서는 TTL 60초가 지나면 SDK가 백그라운드에서 다시 받는다고 적지만, label을 옮긴 뒤 각 프로세스가 몇 초 뒤에 또는 몇 번째 요청부터 새 버전을 쓰는지는 개요 문서와 캐싱 문서, 가용성 문서 어디에도 없다. 책이 꼽은 세 번째 항목인 응답별 버전 추적은 [기록 위치](#기록-위치)에서 실험 결과와 함께 본다.

## 만료 뒤 옛 값을 반환하는 캐시

label을 요청마다 서버에서 받으면 요청마다 조회 지연이 붙고, Langfuse가 멈추면 프롬프트를 받는 요청도 실패한다. [13.1.1편]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#프롬프트-label과-sdk-캐시)에서 본 대로 Python SDK는 받은 프롬프트를 프로세스 메모리에 60초 동안 두고, 그 유효 시간이 끝나는 시각(13.1.1편에서는 만료 경계라고 불렀다)이 지난 뒤 첫 요청에는 옛 값을 주며 백그라운드 갱신을 건다. fallback은 서버에서 프롬프트를 받지 못할 때 쓰라고 앱이 `get_prompt`에 넘기는 기본 문구다.

Langfuse 캐싱 문서는 SDK가 프롬프트를 클라이언트 쪽에 캐시하므로 처음 쓴 뒤에는 지연 영향도 가용성 위험도 없다고 설명하고, 캐시가 만료돼도 옛 프롬프트를 바로 반환하고 백그라운드에서 다시 받아 애플리케이션을 막지 않는다고 한다([Caching](https://langfuse.com/docs/prompt-management/features/caching)). fallback은 로컬 캐시가 비어 있고 API도 응답하지 않을 때 100% 가용성을 지키려는 장치이고, 짧은 서비스 중단이라면 SDK 캐시가 있어 앱은 보통 영향을 받지 않는다고 같은 문서가 덧붙인다. 책도 백그라운드 갱신으로 항상 최신 버전에 접근하고 fallback과 사전 조회로 네트워크 문제 중에도 가용성을 지킨다는 점을 장점으로 든다.

[정지 실험]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#실험-3-langfuse-정지-중의-반영과-기록)에서 가용성 쪽 설명은 그대로 맞았다. langfuse-web에 접속하지 못한 130초 동안 HTTP 응답 오류는 없었다. 같은 동작을 반영 쪽에서 보면 무엇이 달라지는지는 [모델 별칭과의 비교](#모델-별칭과의-비교)에서 본다.

<br>

# 모델 별칭과의 비교

MLflow 별칭과 비교할 기준은 넷이다. 반영 시점을 무엇이 정하는가, 버전이 섞이는 구간은 얼마인가, 쓰인 버전이 남는가, 옮긴 행위가 남는가. 이 기준으로 보면 프롬프트 label은 반영이 빠르고 쓰인 버전이 요청마다 남는다는 점에서 상시 서빙이 읽는 별칭과 다르다. 그래도 **label 이동만으로는 반영 시점이 정해지지 않는다는 점과 옮긴 행위가 Git 밖에 남는다는 점은 같다.**

아래 표의 행은 [10.7.2편의 정리 표]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#정리)에 있는 소비 방식 넷에 프롬프트 label을 더한 것이다. 별칭 이동은 소비 방식과 관계없이 같은 MLflow API 호출이라 별칭을 읽는 세 행의 "옮긴 행위" 칸은 [10.7.1편의 기록 위치 실험]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %}#실험-2-별칭-이동의-기록-위치) 결과이고, 버전 고정 행은 같은 편의 [버전 고정 실험]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %}#실험-3-매니페스트-버전-고정과-커밋-승격) 결과다.

| 소비 방식 | 반영 시점을 정하는 것 | 버전이 섞이는 구간 | 쓰인 버전이 남는 곳 | 옮긴 행위가 남는 곳 |
|---|---|---|---|---|
| 배치 추론, 평가(별칭을 실행할 때 해석) | 다음 실행의 시작 | 실행마다 한 버전 | 실행 기록(해석한 버전을 남길 때) | MLflow 서버 접근 로그(시각, 출발지 주소) |
| 상시 서빙(`@prod`를 컨테이너 시작 때 해석) | 다음 컨테이너 시작(장애, 스케일링, 재시작) | 모든 컨테이너가 다시 시작할 때까지 | MLflow 서버 접근 로그(파드 IP별) | MLflow 서버 접근 로그(시각, 출발지 주소) |
| 상시 서빙(매니페스트 버전 고정) | 커밋과 동기화 | 롤아웃 동안 | Git 커밋, Argo CD 동기화 이력 | Git 커밋 |
| 이미지에 모델을 넣는 컴포넌트(빌드 때 해석) | 다음 빌드와 그 이미지의 실행 | 이미지 단위 | 이미지 label(해석한 버전을 남길 때), 빌드 기록 | MLflow 서버 접근 로그(시각, 출발지 주소) |
| 프롬프트 label(SDK 캐시) | 프로세스마다 캐시 만료 경계 뒤의 첫 요청 | 꾸준한 요청에서 길어야 캐시 유효 시간 하나(약 61초)에 요청 간격을 더한 만큼(실험은 약 40초). 요청이 없던 프로세스는 다음 요청까지 | trace(앱이 generation에 프롬프트를 넘길 때, 요청마다) | langfuse-web 표준 출력(OSS, API 키 단위) |

## 반영 시점과 버전 혼재

[13.1.1편의 실험 1]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#실험-1-프롬프트-label-이동-뒤-응답-버전의-변경-시점)에서 반영을 정한 것은 이동 뒤 흐른 시간이 아니라 만료 경계 뒤에 들어온 요청이었다. 꾸준히 요청을 받는 레플리카는 이동 8~54초 뒤 각자 바뀌었으니, 상시 서빙의 별칭과 달리 다음 재시작을 기다리지 않았고 버전이 섞이는 구간도 재시작이 다 끝날 때까지가 아니라 캐시 유효 시간 하나 안으로 줄었다.

그래도 label 이동만으로는 반영 시점이 정해지지 않는다. 별칭에서는 장애와 스케일링이 언제 어느 파드가 새 버전을 받을지를 정했고, label에서는 프로세스마다 캐시를 채운 시각과 요청이 오는 박자가 정한다. [정지 실험]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#실험-3-langfuse-정지-중의-반영과-기록)을 시작할 때는 약 1분 동안 요청이 없다가 부하를 다시 받은 세 파드가 같은 초에 캐시를 채워 만료 경계가 모두 같아졌는데, 레플리카가 함께 바뀔지 따로 바뀔지도 이렇게 트래픽이 정한다. 운영하는 쪽이 반영을 앞당기는 방법으로는 컨테이너를 다시 띄우거나 캐시 유효 시간을 줄이는 것이 있다.

같은 동작을 반영 쪽에서 보면 만료 뒤 옛 값을 주는 것도, 갱신에 실패하면 캐시를 그대로 두는 것도 새 버전보다 응답을 먼저 챙기는 선택이다. 책이 장점으로 든 항상 최신 버전을 쓴다는 점은 이 실험에서 만료 경계 뒤 첫 요청이 건 갱신이 끝난 다음 요청부터 최신 버전을 쓴다는 뜻이었고, 이 선택에서 별칭에는 없던 경우가 둘 나온다. 요청이 없던 파드는 5분이 지나도 첫 요청에 옛 프롬프트로 답했고, Langfuse가 멈춘 동안에는 label을 옮겨도 반영되지 않은 채 캐시의 옛 버전과 코드 안 fallback이 함께 나갔다. 두 경우 모두 응답은 오류 없이 나가서 응답만 보면 정상이다.

이것을 운영상 문제로 볼지 가용성을 위해 받아들일 동작으로 둘지는 앱이 프롬프트 버전을 얼마나 엄격하게 맞춰야 하느냐에 달려 있다. 롤백이 위험한 답변을 막으려는 것이라면 유휴 파드의 첫 응답 하나도 옛 프롬프트로 나가면 롤백이 덜 끝난 것이고, 말투를 다듬는 변경이라면 1분 안팎의 혼재가 문제 되지 않는다.

## 기록 위치

[13.1.1편의 기록 위치 실험]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#실험-2-프롬프트-label-이동의-기록-위치)에서 label을 옮긴 행위는 web 표준 출력에 API 키로만 남았고 그 결과는 trace에 요청마다 남았다. 결과 쪽 기록에서는 차이가 크다. generation, 곧 Langfuse가 보통 LLM 호출 한 번을 기록하는 관측 단위에 앱이 받은 프롬프트를 넘기면 요청 하나하나에 프롬프트 이름과 버전이 붙는다. 별칭의 경우 서빙 파드가 받은 버전은 MLflow 서버 접근 로그에 컨테이너 시작마다 파드 IP로만 찍혔는데, Langfuse에서는 쓰인 버전이 컨테이너 시작 단위가 아니라 요청 단위로 남는다. 책이 꼽은 세 번째 항목, 어떤 프롬프트 버전이 어떤 응답을 만들었는지의 추적이 이것이고, Langfuse가 프롬프트 저장소이면서 trace 저장소이기도 해서 생기는 차이다.

옮긴 행위 쪽은 별칭과 같은 자리에 있다. 둘 다 Git과 Argo CD 밖에서 일어났고, MLflow는 서버 접근 로그에 시각과 출발지 주소를, Langfuse OSS는 web 표준 출력에 시각과 공개 키를 남겼다. 어디서 어디로 옮겼는지는 Langfuse 쪽 로그 줄을 이어 보면 알 수 있다는 점이 다르지만, 둘 다 서버 컨테이너의 표준 출력이라 로그를 따로 모으지 않으면 컨테이너가 다시 만들어질 때 사라진다. 그리고 Langfuse가 멈춘 동안에는 결과 쪽 기록인 trace도 남지 않아서, 그 구간에 무엇이 나갔는지는 앱 자신의 로그에만 있었다.

## 승인과 배포의 구분

[10.7.2편의 승인과 배포의 구분]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#승인과-배포의-구분)은 별칭 하나가 승인과 배포를 함께 뜻해서 상시 서버에서는 그 사이에 컨테이너 시작이라는 간격이 생긴다고 정리했다. `production` label도 "이 프롬프트를 운영에 써도 된다"는 승인과 "앱이 지금 이 프롬프트를 쓴다"는 배포를 함께 뜻한다. 간격은 컨테이너 시작에서 캐시 만료 하나로 줄었지만 없어지지 않았고, 요청이 없던 프로세스와 Langfuse 정지 중에는 다시 길어졌다.

다른 점은 label이 배포를 맡는 것이 설계 목적이라는 데 있다. 모델 별칭에서는 별칭을 승인으로만 남기고 배포 상태를 Git과 Argo CD에 맡기는 쪽으로 정리할 수 있었는데, 프롬프트 label을 같은 식으로 나누면 프롬프트를 코드 배포 없이 바꾼다는 이유가 줄어든다. 책 안에도 두 방향이 함께 있다. 책 12장은 프롬프트 관리에 Git 워크플로와 연동되는 버전 관리, 프롬프트를 코드 아티팩트로 다루는 배포 파이프라인, 성능이 떨어졌을 때의 롤백 장치가 필요하다고 하고, 13.1절은 label을 옮기는 것으로 승격을 끝내는 방법을 보인다. 어느 쪽이 맞는지는 프롬프트를 누가 얼마나 자주 바꾸는지, 반영이 몇 초 안에 끝나야 하는지, 어느 요청이 어느 버전으로 답했는지를 얼마나 엄격하게 남겨야 하는지에 따라 갈리고, 그 선택에 따라 [아래 방법](#프롬프트-승격의-반영과-기록-방법) 가운데 쓸 것이 달라진다.

<br>

# 프롬프트 승격의 반영과 기록 방법

방법을 비교하는 기준은 [10.7.2편의 서빙 이력 기록 방법]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#서빙-이력의-기록-방법)과 같은 넷, 곧 누가 언제 바꿨는지, 지금 무엇이 쓰이는지, 왜 바꿨는지, 이 기록을 남기느라 반영이 얼마나 느려지는지다. [모델 별칭과의 비교](#모델-별칭과의-비교)의 기준이 도구가 원래 갖는 성질을 본 것이라면, 여기서는 운영하는 쪽이 더할 수 있는 방법을 보기 때문에 기준이 다르다. 이 기준으로 보면 **label을 배포 수단으로 계속 쓰는 한 넷 가운데 셋은 세 방법이 하나씩 나눠 맡는다.** generation의 프롬프트 버전 연결이 지금 쓰이는 버전을, label 이동 이벤트의 보관이 누가 언제 옮겼는지를, 승격 경로의 제한이 왜 옮겼는지를 남긴다. 반영 속도를 바꾸는 것은 캐시 TTL 조정과 버전 고정뿐이다. 세 방법 가운데 실험한 것은 generation의 버전 연결뿐이고 나머지 둘은 소스로 동작을 확인했다.

아래 표의 칸은 각 기준을 어디서 확인할 수 있는지이고 "남지 않음"은 그 방법만으로는 남지 않는다는 뜻이다.

| 방법 | 누가, 언제 | 지금 쓰이는 버전 | 왜 | 반영 속도 | 실험 |
|---|---|---|---|---|---|
| generation의 프롬프트 버전 연결 | 남지 않음 | trace(요청마다 버전, 파드) | 남지 않음 | 그대로(캐시 만료 뒤) | 실험함 |
| 캐시 TTL 조정 | 남지 않음 | 남지 않음 | 남지 않음 | 빨라짐(대신 조회 지연, 정지 영향) | 시험하지 않음 |
| 프롬프트 label 이동 이벤트의 보관 | 이벤트 수신 기록(공개 API로 옮기면 사람은 없음) | 남지 않음 | 남지 않음 | 그대로 | 시험하지 않음 |
| 승격 경로의 제한 | 승격 스크립트의 실행 기록 | 남지 않음 | 평가 결과 | 그대로 | 시험하지 않음 |
| 버전 고정과 Git 승격 | Git 커밋 | 매니페스트, Argo CD 동기화 이력 | 커밋 메시지 | 커밋, 동기화, 롤아웃 | 시험하지 않음 |

## generation의 프롬프트 버전 연결

[10.7.2편]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#서빙-버전의-노출)이 시험하지 않은 방법으로 남긴 서빙 버전의 노출, 곧 서빙이 지금 쓰는 버전을 응답이나 메트릭에 드러내는 방법을 Langfuse는 도구 기능으로 갖고 있다. 앱이 generation을 기록할 때 받은 프롬프트 객체를 넘기면 trace에 프롬프트 이름과 버전이 붙고, 실험에서처럼 파드 이름을 메타데이터로 더하면 버전이 섞인 구간을 파드별로 다시 구할 수 있었다.

빈틈은 두 곳에서 생겼다. 연결은 앱 코드가 프롬프트를 넘길 때만 생기고 fallback 응답에는 생기지 않으며, Langfuse가 멈춘 동안의 trace는 SDK가 내보내기에 실패한 배치를 버려서 남지 않았다. 그래서 정지 구간까지 무엇이 나갔는지 보려면 trace와 별개로 앱이 자기 로그에 프롬프트 버전과 fallback 여부를 남겨야 하고, 실험에서는 요청마다 남긴 앱 로그가 그 역할을 했다. 누가 왜 옮겼는지는 이 방법으로 남지 않는다.

## 캐시 TTL 조정

반영을 앞당기는 가장 직접적인 방법은 캐시 유효 시간을 줄이는 것이다. `get_prompt(..., cache_ttl_seconds=N)`으로 호출마다 정할 수 있고, SDK 3.3.4부터는(이 실험의 3.1.3에는 없다) 환경 변수 `LANGFUSE_PROMPT_CACHE_DEFAULT_TTL_SECONDS`로 기본값도 바꿀 수 있다([5.2.0 prompt_cache.py#L16-L18](https://github.com/langfuse/langfuse-python/blob/v5.2.0/langfuse/_utils/prompt_cache.py#L16-L18)). 이 환경 변수는 Langfuse 문서 사이트에서는 찾지 못했고 SDK 소스의 docstring에만 있다. 0으로 두면 매번 서버에 물으니 실험의 기준값처럼 이동 직후 바뀌지만 요청마다 조회 지연이 붙고, Langfuse가 멈추면 캐시에 옛 값이 있어도 쓰지 않고 fallback으로 답한다([client.py#L1994-L2035](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_client/client.py#L1994-L2035)). 캐싱 문서는 캐시를 끄는 설정을 프롬프트가 늘 최신이어야 하는 운영 밖 용도에 권한다([Caching](https://langfuse.com/docs/prompt-management/features/caching)).

0이 아닌 짧은 값으로 줄이면 섞이는 구간은 그만큼 줄지만, 요청이 없던 프로세스의 첫 응답이 옛 버전인 것은 그대로다. 만료 뒤 첫 요청이 갱신을 거는 구조가 바뀌지 않기 때문이다. TTL을 바꾸는 방법은 시험하지 않았다.

## 프롬프트 label 이동 이벤트의 보관

label 이동이 web 표준 출력의 행위자 한 줄로만 남는 OSS에서 이동을 따로 남기는 방법으로는 Langfuse가 내보내는 이벤트를 받아 쌓는 것이 있다. v4.76.0의 Automations는 프롬프트 버전이 생기거나 바뀌거나 지워질 때 등록한 URL로 POST를 보내고 Slack과 GitHub `repository_dispatch`도 받는 곳으로 고를 수 있다. label을 한 번 옮기면 label을 받은 버전과 잃은 버전마다 `updated` 이벤트가 하나씩 나간다([updatePrompts.ts#L150-L160](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/prompts/server/actions/updatePrompts.ts#L150-L160)). payload에는 이벤트 시각과 프롬프트 이름, 버전, 지금 붙은 label 목록, 본문이 담기고, 옮긴 사람을 담는 칸도 있지만([webhooks.ts#L22-L55](https://github.com/langfuse/langfuse/blob/v4.76.0/packages/shared/src/domain/webhooks.ts#L22-L55)) 공개 API로 옮기면 서버가 사람을 넘기지 않아 들어가지 않는다([prompt-api-service.ts#L142-L147](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/prompts/server/prompt-api-service.ts#L142-L147)).

이벤트를 받는 쪽이 이동을 DB나 저장소에 쌓으면 web 컨테이너가 다시 만들어져도 언제 어느 버전에서 어느 버전으로 옮겼는지가 남는다. GitHub 대상을 쓰면 [10.7.2편의 별칭 승인과 Git 배포의 분리]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#별칭-승인과-git-배포의-분리)에서 MLflow 웹훅으로 그린 것처럼 이동마다 기록 커밋이나 PR을 만들 수도 있다. 셀프호스트에서는 제약이 둘 있다. Automations는 공개 API가 없어 웹 화면에서만 등록한다. 또 웹훅 주소는 SSRF(서버가 내부 주소로 요청을 보내게 만드는 공격)를 막으려고 포트를 80과 443으로 제한하고 localhost와 `host.docker.internal`, 사설 IP로 풀리는 이름을 거부한다([validation.ts#L14-L79](https://github.com/langfuse/langfuse/blob/v4.76.0/packages/shared/src/server/webhooks/validation.ts#L14-L79), [ipBlocking.ts#L115-L136](https://github.com/langfuse/langfuse/blob/v4.76.0/packages/shared/src/server/webhooks/ipBlocking.ts#L115-L136)). 그래서 받는 쪽 이름을 허용 목록 환경 변수 `LANGFUSE_WEBHOOK_ALLOWED_HOSTS`에 넣어야 한다. 이 방법은 시험하지 않았다.

## 승격 경로의 제한

누가 왜 옮겼는지를 남기려면 label을 사람이 화면이나 API로 직접 옮기지 않고 정해진 경로만 옮기게 해야 한다. [10.7.2편의 승격 작업의 기록]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#승격-작업의-기록)과 같은 생각인데, 스터디 자료의 13장 실습이 만든 회귀 게이트 스크립트가 그런 경로의 예다. 평가 문항에서 기존 버전보다 나빠진 것이 없는 후보만 `--promote`로 `production`에 옮기니, 이 스크립트만 label을 옮긴다면 그 실행의 평가 결과가 승격의 이유가 된다. 그 결과는 스크립트 출력이나 CI 실행 로그처럼 따로 남겨 두어야 한다.

막는 쪽은 OSS에서 정할 수 있는 것이 적다. 특정 label을 권한 있는 사람만 옮기게 하는 보호 label(protected labels)은 셀프호스트에서 Enterprise 권한이고([entitlements.ts#L36-L45](https://github.com/langfuse/langfuse/blob/v4.76.0/web/src/features/entitlements/constants/entitlements.ts#L36-L45)), 실험에서는 앱이 프롬프트를 받는 데 쓴 프로젝트 API 키로 label도 옮겼다. 승격에 쓰는 키를 앱과 나누면 web 출력의 행위자 줄에서 어느 키가 옮겼는지는 구분할 수 있다. 앱 키로는 label을 옮기지 못하게 막을 수 있는지는 확인하지 않았고, 키를 나누는 설정도 시험하지 않았다.

## 버전 고정과 Git 승격

반대쪽 끝은 매니페스트나 설정에 프롬프트 버전 번호를 적고 `get_prompt("label-demo", version=2)`로 받는 것이다. SDK 캐시 키가 버전별이라 캐시가 만료돼도 같은 내용이 나오고([prompt_cache.py#L165-L181](https://github.com/langfuse/langfuse-python/blob/v3.1.3/langfuse/_utils/prompt_cache.py#L165-L181)), 승격은 커밋, 동기화, 롤아웃이 된다. [10.7.1편의 버전 고정 실험]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %}#실험-3-매니페스트-버전-고정과-커밋-승격)에서 모델 버전을 고정했을 때와 같은 구조라, 기록이 Git 커밋과 Argo CD 동기화 이력에 남고 버전이 섞이는 구간은 롤아웃 동안으로 줄어든다. 프롬프트 버전 고정은 시험하지 않았고, 캐시 키가 버전별이라는 것은 SDK 소스로 확인했다.

대신 프롬프트를 코드 배포 없이 바꾼다는 label의 목적과 맞지 않는다. 도메인 전문가가 화면에서 다듬은 프롬프트도 커밋을 거쳐야 운영에 나가고, 반영은 Argo CD 동기화와 롤아웃만큼 느려진다. 중간 지점은 label 이동 이벤트가 버전 번호를 매니페스트에 쓰는 PR을 만들게 하는 것이다. 그러면 label은 승인, 병합은 배포로 뜻이 나뉘어 [10.7.2편]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#별칭-승인과-git-배포의-분리)에서 별칭 이벤트로 그린 구조와 같아진다.

<br>

# 실무에서 본 프롬프트 버전 관리

업무에서 같은 질문을 만난 적이 있다. 직접 운영하는 서비스는 아니었고, 주행 영상 프레임을 VLM으로 태깅하는 서비스의 프롬프트 관리 설계를 도우며 시스템 프롬프트와 사용자 프롬프트를 나눠 각각 버전을 매기는 구성을 봤다.

태깅처럼 출력이 다시 학습 데이터가 되는 서비스라면 프롬프트 버전은 운영 이력보다 데이터 계보(data lineage)에 속한다. [10.7.2편의 자동 라벨링 출력과 데이터 계보]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-02-Alias-Promotion-Record %}#자동-라벨링-출력과-데이터-계보)에서 정리한 것처럼 어느 버전이 그 출력을 만들었는지가 계보의 일부가 되기 때문이다. 이런 서비스가 프롬프트 label로 승격한다면 작업 하나가 실행되는 동안 label이 옮겨질 때 [13.1.1편의 실험 1]({% post_url 2026-11-27-MLOps-ML-Platform-Engineering-13-01-01-Prompt-Label-Response-Version %}#실험-1-프롬프트-label-이동-뒤-응답-버전의-변경-시점)의 혼재 구간만큼 프레임마다 다른 프롬프트 버전으로 태깅되고, 그 태깅 결과로 학습한 모델이 어느 프롬프트의 판단 위에서 학습했는지 알기 어려워진다. 프롬프트를 둘로 나눠 버전을 따로 매기면 결과 하나에 붙는 버전도 둘이 된다.

<br>

# 정리

책 13.1절의 Langfuse 프롬프트 관리 부분을 따라가다, label만 옮기면 재시작 없이 승격된다는 설명이 [10.7.1편]({% post_url 2026-11-20-MLOps-ML-Platform-Engineering-10-07-01-Alias-Serving-Version %})에서 실험한 MLflow 별칭과 어디서 갈리는지 궁금해졌다. 재시작이 필요 없어진 대신 반영 시점은 label 이동이 아니라 캐시 만료와 요청 도착이 정했고, 승인과 배포를 한 이름이 함께 맡는 구조도 그대로였다. 다만 label은 배포를 맡는 것이 설계 목적이라, 모델 별칭처럼 승인만 남기고 배포를 Git으로 옮기면 프롬프트를 코드 배포 없이 바꾼다는 목적과 부딪힌다. 어느 쪽을 고를지는 프롬프트를 누가 얼마나 자주 바꾸고 쓰인 버전을 얼마나 엄격하게 남겨야 하는지에 달려 있다.

프롬프트 label을 배포 수단으로 계속 쓴다면 앱이 generation에 프롬프트를 넘겨 쓰인 버전을 남기고, label 이동 이벤트를 표준 출력 밖에 쌓고, 승격을 정해진 경로로만 하게 해야 label을 옮기는 일이 기록 없는 배포로 끝나지 않는다. 버전을 엄격하게 맞춰야 하는 서비스라면 그 기록만으로는 부족하고, 작업이나 요청마다 버전을 고정하는 쪽을 따로 따져 봐야 한다.

<br>

# 참고 링크

- [Langfuse Prompt Management Overview](https://langfuse.com/docs/prompt-management/overview)
- [Langfuse Prompt Management: Caching](https://langfuse.com/docs/prompt-management/features/caching)
- [Langfuse Prompt Management: Guaranteed Availability](https://langfuse.com/docs/prompt-management/features/guaranteed-availability)
- [Langfuse Audit Logs](https://langfuse.com/docs/administration/audit-logs)
- [Langfuse v4.76.0 웹훅 payload 정의](https://github.com/langfuse/langfuse/blob/v4.76.0/packages/shared/src/domain/webhooks.ts)
- [실험 코드와 결과](https://github.com/sirzzang/sirzzang.github.io/tree/master/assets/data/mlpe-ch13-prompt-label)

<br>
