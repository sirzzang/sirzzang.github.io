---
title: "[Kubernetes] vLLM 서빙의 readiness - 1. GPU가 죽었는데도 vLLM 파드가 Ready였던 이유"
excerpt: "GPU가 버스에서 떨어진 뒤에도 vLLM 서빙 파드가 Ready로 남아 요청을 받은 장애 두 건을 따라가며, readiness probe와 컨테이너의 GPU 주입 경로, vLLM의 /health가 각각 무엇을 보는지 알아 보자."
permalink: /dev/Dev-vLLM-Serving-Readiness-Dead-GPU-Still-Ready/
categories:
  - k8s-workload
  - mlops-gpu
  - troubleshooting
toc: true
header:
  teaser: /assets/images/blog-Dev.jpg
tags:
  - Kubernetes
  - vLLM
  - GPU
  - readinessProbe
  - livenessProbe
  - CDI
  - NVML
  - Xid
last_modified_at: 2026-12-02
---

<br>

# TL;DR

- GPU 8장 서버에 뜬 vLLM 서빙 파드는 GPU 한 장이 고장 난 뒤에도 54분 동안 Ready였다. 그동안 상태 확인 주소 `/health`는 435번 모두 200을 돌려줬고 다음 추론 요청이 고장 난 GPU에 전달되자 그 순간 파드에서 처리 중이던 요청 10건이 HTTP 500을 받았다
- vLLM v0.22.1의 `/health`는 추론 엔진이 죽었다는 표시만 보고 GPU에는 아무것도 묻지 않는다. 요청이 없어 놀고 있는 엔진은 GPU를 쓰지 않으니 고장 난 GPU를 처음 쓰는 요청이 오기 전에는 표시가 생기지 않는다. Kubernetes의 readiness probe는 이 200을 그대로 Ready로 옮겼다
- 장애는 GPU 오류 알림으로 곧바로 알 수 있었고, 운영용으로 둔 GPU 노드 자동 격리 작업이 12분 뒤 그 노드에 새 파드가 오지 않게 막았다. 그러나 이미 그 노드에서 고장 난 GPU를 받아 돌던 서빙 파드를 요청 경로에서 빼는 장치는 없었다
- 실패하면 컨테이너를 다시 띄우는 liveness probe도 같은 `/health`를 본다. 그래서 GPU가 고장 나도 엔진이 죽기 전에는 실패하지 않는다. 엔진이 죽은 뒤 컨테이너를 다시 띄워도 파드는 같은 노드에 남아 고장 난 GPU를 다시 받는다
- 그래서 readiness probe를 컨테이너 안에서 명령을 실행하는 exec 방식으로 바꿔, NVIDIA 드라이버의 관리 라이브러리(NVML)에 GPU 상태를 묻는 검사를 더하기로 했다. 검사에는 컨테이너가 이미 받은 GPU 장치를 쓴다. 구현은 2편에서 다룬다

<br>

# 들어가며

GPU 8장 서버 세 대에 vLLM 서빙을 띄워 두었다. 이 서빙으로는 배치 작업의 추론 요청이 한꺼번에 들어온다. 서버마다 서빙 파드 하나가 GPU 8장을 모두 받아 모델 사본 8개를 GPU마다 하나씩 올린다. 모델 사본 하나와 이를 돌리는 프로세스 묶음을 엔진이라고 부른다. 게이트웨이가 요청을 세 파드로 나누고 파드 안에서는 vLLM이 요청을 엔진 8개 중 하나로 보낸다.

11월 20일 17시 3분, 서버 한 대에서 GPU 하나가 PCIe 버스에서 떨어졌다. NVIDIA 드라이버는 GPU 오류를 Xid라는 번호로 커널 로그에 남기는데 이 장애는 Xid 79였다. 이 클러스터에는 GPU 장애 노드를 격리하려고 운영 중인 CronJob(이하 가드)이 있다. 가드는 5분마다 GPU 지표를 조회해 하드웨어 Xid가 나고 GPU 수가 줄어든 노드를 cordon하는데, 판정 방식은 [노드 생애주기 글의 격리 절]({% post_url 2026-10-18-MLOps-GPU-Node-Lifecycle-Auto-Isolation %}#격리-조건부-자동-cordon)에서 다뤘다. 이번에도 가드가 12분 뒤 노드를 cordon했다. cordon은 노드에 새 파드가 오지 않게 표시하는 것이라, 이미 떠 있던 서빙 파드는 Ready로 남았다. 배치 작업은 GPU가 떨어진 지 2초 뒤에 마지막 요청을 끝냈고 다음 요청은 54분 뒤에 왔다. 장애 서버의 서빙 파드 로그는 이랬다.

```text
# 11월 20일 서빙 파드 로그 (앞 시각은 KST, 줄 안 시각은 UTC. 주소는 익명화, traceback 생략)
17:57:17 (ApiServer_2 pid=527) INFO:     <node-ip>:40842 - "GET /health HTTP/1.1" 200 OK
17:57:27 (Worker pid=2713) ERROR 11-20 08:57:27 [multiproc_executor.py:962] torch.AcceleratorError: CUDA error: unspecified launch failure
17:57:27 (EngineCore_DP4 pid=521) ERROR 11-20 08:57:27 [core.py:1167] EngineCore encountered a fatal error.
17:57:27 (ApiServer_1 pid=526) ERROR 11-20 08:57:27 [async_llm.py:704] vllm.v1.engine.exceptions.EngineDeadError: EngineCore encountered an issue. See stack trace (above) for the root cause.
17:57:27 (ApiServer_1 pid=526) INFO:     <gateway-ip>:38346 - "POST /v1/chat/completions HTTP/1.1" 500 Internal Server Error
17:57:27 (ApiServer_2 pid=527) INFO:     Shutting down
```

첫 줄은 kubelet이 노드 주소에서 보낸 `/health` 확인이고 10초 전까지도 200이었다. 10초 뒤 요청이 들어오자 그중 하나를 맡은 엔진(`EngineCore_DP4`, 순번 4번 GPU를 쓰는 엔진)에서 GPU 계산을 맡은 워커 프로세스가 `CUDA error`를 받았다. 엔진은 치명 오류로 끝났고 HTTP를 받는 API 서버 프로세스들은 엔진이 죽었다는 `EngineDeadError`를 받아 처리 중이던 요청에 500을 돌려준 뒤 스스로 내려갔다. GPU는 54분 전에 이미 고장 나 있었는데 GPU에 실제로 계산을 시킨 이 요청에서야 고장이 드러났다.

**vLLM의 `/health`는 GPU를 보지 않는다.** 54분 동안 `/health`는 435번 불렸고 모두 200이었다.

10월 30일에 같은 서버의 다른 GPU에서 난 장애에도 같은 구간이 있었다. GPU 안의 펌웨어 프로세서(GSP)가 드라이버에 응답하지 않아 Xid 119가 찍힌 뒤 약 4분 동안 `/health`는 200이었다. 두 장애의 Xid가 무엇을 뜻하는지는 [Xid 에러 글]({% post_url 2026-11-13-MLOps-GPU-Xid-Errors %})에서 다뤘다.

<br>

# 사례 환경

두 장애 당시의 값이다.

| 항목 | 값 |
| --- | --- |
| Kubernetes | RKE2 v1.34.3, containerd 2.1.5 |
| GPU 노드 | RTX 5090 8장 서버 세 대(서빙 전용). 장애 서버의 드라이버는 580.173.02(Open Kernel Module, 호스트 설치) |
| GPU 스택 | GPU Operator v25.10.1(device plugin v0.18.1, Container Toolkit v1.18.1), CDI 켬 |
| 서빙 | `vllm/vllm-openai:v0.22.1`(base `nvidia/cuda:13.0.2-base-ubuntu22.04`), 4B 비전 언어 모델, `--data-parallel-size=8` |
| 배포 | Deployment, 노드당 파드 1개, 파드당 GPU 8장, `maxSurge: 0`, `maxUnavailable: 1` |
| startupProbe | `httpGet /health`, 10초 간격, 최대 180회 |
| readinessProbe | `httpGet /health`, 10초 간격, 시간 초과 1초, 3회 연속 실패 |
| livenessProbe | `httpGet /health`, 30초 간격, 시간 초과 10초, 3회 연속 실패. 10월 30일 장애 뒤에 더해 11월 20일에만 있었다 |
| 게이트웨이 | NGINX Gateway Fabric 2.3.0 |

<br>

# 배경 지식

## probe와 Ready

kubelet은 노드에서 파드를 띄우고 관리하는 에이전트다. kubelet은 컨테이너마다 세 가지 검사(probe)를 주기적으로 돌리고, 셋은 실패가 확정됐을 때 하는 일이 다르다.

| probe | 묻는 것 | 실패가 확정되면 | 하지 않는 것 |
| --- | --- | --- | --- |
| startup | 기동이 끝났는가 | 컨테이너를 죽이고 다시 띄운다 | 성공하기 전에는 나머지 두 probe를 돌리지 않는다 |
| readiness | 지금 요청을 받아도 되는가 | 파드의 `Ready`를 `False`로 바꾼다 | 컨테이너를 재시작하지 않는다 |
| liveness | 계속 둘 가치가 있는가 | 컨테이너를 죽이고 다시 띄운다 | 요청 경로는 건드리지 않는다 |

값을 따로 주지 않으면 probe는 10초마다 돌고(`periodSeconds`), 1초 안에 답이 없으면 실패이며(`timeoutSeconds`), 세 번 연속 실패해야 판정이 바뀐다(`failureThreshold`). 검사 방식은 HTTP 요청(`httpGet`), TCP 연결(`tcpSocket`), gRPC, 컨테이너 안 명령 실행(`exec`) 중 하나다. `httpGet`은 200 이상 400 미만이면 성공이고, `exec`는 명령의 종료 코드가 0이면 성공이다.

readiness가 실패하면 파드의 `Ready`가 `False`가 된다. Service에 딸린 엔드포인트 목록(EndpointSlice)에서 파드는 `conditions.ready: false`로 바뀌고 Service와 게이트웨이는 ready인 엔드포인트로만 요청을 보낸다. 이 클러스터의 게이트웨이인 NGINX Gateway Fabric도 [EndpointSlice에서 ready가 아닌 엔드포인트를 upstream에서 뺀다](https://github.com/nginx/nginx-gateway-fabric/blob/v2.3.0/internal/controller/state/resolver/resolver.go). readinessProbe를 아예 두지 않으면 컨테이너가 뜨는 순간 Ready가 된다는 점은 [vLLM 배포 글]({% post_url 2026-09-11-Kubernetes-LLM-Serving-Optimization-08-03-01-vLLM-Deployment %})에서 다룬 적이 있다.

**Ready는 "readiness probe가 통과했다"는 뜻이고, 그 probe가 무엇을 확인하는지는 probe를 정의한 쪽이 정한다.** 서빙 파드의 세 probe는 모두 vLLM의 `/health`를 불렀다. 그래서 *세 probe가 같은 `/health`를 보는데 괜찮은가?* 하는 질문은 `/health`가 무엇을 보느냐에 달렸다.

## 컨테이너가 GPU를 받는 경로

GPU 같은 장치를 Kubernetes에 노출하는 것은 device plugin이다. device plugin은 노드의 GPU 수를 kubelet에 알리고 파드가 GPU를 요청하면 어떤 GPU를 줄지 정해 kubelet에 알려 준다. 파드가 `nvidia.com/gpu: 8`을 요청하면 다음 순서로 GPU가 컨테이너에 들어간다.

```mermaid
flowchart LR
    P["파드 spec<br/>nvidia.com/gpu: 8"] --> S["스케줄러<br/>노드 allocatable 숫자만 본다"]
    S --> K["kubelet"]
    K -- "Allocate" --> D["device plugin"]
    D -- "CDI 장치 이름 8개" --> K
    K -- "CRI 요청<br/>CDI_devices" --> C["containerd"]
    C -- "/var/run/cdi 명세로<br/>OCI 명세 수정" --> R["runc<br/>컨테이너 생성"]
```

1. 스케줄러는 노드가 광고한 배정 가능한 GPU 수(allocatable)만 보고 노드를 고른다.
2. 그 노드의 kubelet이 device plugin에 GPU 8장을 배정해 달라고 한다(`Allocate`).
3. 이 클러스터의 device plugin은 배정한 GPU를 CDI(Container Device Interface) 장치 이름으로 돌려준다(`DEVICE_LIST_STRATEGY=cdi-annotations,cdi-cri`). CDI는 장치를 컨테이너에 넣을 때 무엇을 더할지 파일로 적어 두는 규약이다.
4. kubelet은 컨테이너 런타임과 CRI(Container Runtime Interface)로 대화한다. CDI 장치 이름을 CRI 요청에 실어 containerd에 넘기면 containerd가 노드의 `/var/run/cdi/` 아래 명세 파일에서 그 이름을 찾아 컨테이너의 실행 명세(OCI 런타임 명세)를 고친다. 장치 파일을 더하고, 호스트의 드라이버 라이브러리와 도구를 읽기 전용으로 마운트하고, 훅과 환경 변수를 붙인다.
5. 고친 명세로 기본 런타임인 runc가 컨테이너를 만든다. 서빙 파드에는 `runtimeClassName`이 없고 containerd의 기본 런타임은 runc라서 NVIDIA 전용 런타임은 끼지 않는다.

CDI 명세의 구조(`kind`, `devices`, `containerEdits`)와 `nvidia-ctk cdi generate`로 명세를 만드는 방법은 [CDI 글]({% post_url 2026-02-02-CS-Container-Device-Injection %})에서 다뤘다. 실제로 떠 있는 서빙 컨테이너를 노드에서 `crictl inspect`로 보면 위 과정의 결과가 남아 있다.

```text
# 서빙 컨테이너의 crictl inspect 결과에서 필드만 골라 정리 (GPU UUID는 익명화, 마운트는 일부)
runtimeType: io.containerd.runc.v2
CDI_devices: k8s.device-plugin.nvidia.com/gpu=GPU-xxxxxxxx-... (8개)
linux.devices: /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools /dev/nvidia-modeset /dev/nvidia0 ... /dev/nvidia7 /dev/dri/card* /dev/dri/renderD*
mounts: /usr/lib/x86_64-linux-gnu/libcuda.so.580.173.02 <- 같은 호스트 경로 (ro)
        /usr/lib/x86_64-linux-gnu/libnvidia-ml.so.580.173.02 <- 같은 호스트 경로 (ro)
        /usr/bin/nvidia-smi <- 같은 호스트 경로 (ro)
env: NVIDIA_VISIBLE_DEVICES=all (이미지), NVIDIA_DRIVER_CAPABILITIES=compute,utility (이미지), NVIDIA_VISIBLE_DEVICES=void (CDI 명세)
```

명세가 붙이는 마운트는 49개이고 여기에 CUDA 라이브러리(`libcuda`), NVML 라이브러리(`libnvidia-ml`), `nvidia-smi`가 포함돼 있다.

> **참고**: `NVIDIA_VISIBLE_DEVICES=void`와 그래픽 라이브러리
>
> 컨테이너 안에서 `NVIDIA_VISIBLE_DEVICES`를 찍으면 `void`가 나온다. CDI 명세가 일부러 넣은 값이다. CUDA base 이미지는 `NVIDIA_VISIBLE_DEVICES=all`을 두는데 NVIDIA 런타임의 예전 방식은 이 환경 변수를 읽어 넣을 GPU를 고른다. 그 방식이 `all`을 읽으면 노드의 GPU 전부를 넣을 수 있어서 CDI 명세는 `void`를 덧붙여 예전 방식이 아무것도 넣지 않게 한다. 마운트에 EGL, GLX, Vulkan 같은 그래픽 라이브러리까지 포함돼 있는 것은 다른 이유다. 예전 방식은 `NVIDIA_DRIVER_CAPABILITIES`(여기서는 `compute,utility`)에 맞춰 라이브러리를 골랐지만, 이 클러스터의 CDI 명세는 드라이버 라이브러리를 기능 구분 없이 함께 마운트한다.

장치가 들어온 뒤 커널은 컨테이너가 장치 파일을 열 수 있게 허용할 뿐이다. 장치 파일이 어떻게 드라이버로 연결되는지는 [디바이스 드라이버 글]({% post_url 2026-02-01-CS-Linux-Device-Driver %})에서 다뤘다. *그러면 들어온 GPU가 지금 쓸 만한지는 누가 보나?*

device plugin도 장치 상태를 본다. GPU에 하드웨어 오류가 나면 그 GPU를 unhealthy로 kubelet에 보고하고, kubelet은 노드의 allocatable을 줄인다. 그런데 [Kubernetes 문서](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/#device-plugin-and-unhealthy-devices)가 적듯 이 보고는 다음 배정을 위한 것이다. 이미 그 GPU를 받은 파드는 GPU를 계속 점유한 채 남는다. cordon도 떠 있는 파드는 그대로 둔다.

> **참고**: device plugin의 장치 상태 판정
>
> 11월 20일의 Xid 79는 device plugin이 unhealthy로 보고해 allocatable이 8에서 7로 줄었지만, 10월 30일의 Xid 119는 보고되지 않아 8 그대로였다. device plugin이 어떤 Xid를 어떤 경로로 받는지, 왜 어떤 장애는 놓치는지는 따로 다룬다.

## NVML과 CUDA

컨테이너 안의 프로세스가 GPU로 가는 길은 CUDA와 NVML 둘이다. 둘 다 같은 장치 파일(`/dev/nvidia*`)로 같은 커널 드라이버에 요청을 보내지만 하는 일이 다르다.

- CUDA(`libcuda`)는 GPU에 실행 환경(컨텍스트)을 만들고 메모리를 잡아 계산을 실행한다. vLLM의 워커가 모델을 돌릴 때 쓰는 길이다.
- NVML(`libnvidia-ml`)은 드라이버에 GPU 상태를 묻는 관리 라이브러리다. `nvidia-smi`가 이 라이브러리로 온도, 사용률, 오류 상태를 읽는다.

vLLM도 기동할 때 NVML로 GPU를 확인한다. 실행 환경이 CUDA 플랫폼인지 판정하려고 NVML로 GPU 수를 읽고([`platforms/__init__.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/platforms/__init__.py#L60-L92)), 기동 경고를 찍을 때 GPU마다 이름을 읽는다([`cuda.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/platforms/cuda.py#L863-L877)). 그 뒤 요청을 처리하는 동안에는 CUDA만 쓰고 NVML로 GPU 상태를 다시 묻지 않는다.

## vLLM 서빙의 프로세스 구조

`vllm serve --data-parallel-size=8`로 띄운 컨테이너 안에서 vLLM이 띄우는 프로세스는 26개다. 여기에 Python이 띄우는 보조 프로세스가 더 있다.

```mermaid
flowchart TB
    L["런처 (PID 1, vllm serve)<br/>리슨 소켓을 열고 나머지를 띄워 감시"]
    L --> A["API 서버 ×8<br/>HTTP, /health, 응답"]
    L --> CO["DP coordinator ×1"]
    L --> E["EngineCore ×8<br/>스케줄러, KV 캐시"]
    E --> W["Worker ×8<br/>엔진마다 하나, GPU 연산"]
    A -. "요청 하나 → 엔진 하나" .-> E
    E -. "엔진 사망 → API 서버 8개 모두" .-> A
```

| 프로세스 | 수 | 하는 일 |
| --- | --- | --- |
| 런처(`vllm serve`) | 1 | 컨테이너의 PID 1. 포트 8000 리슨 소켓을 먼저 만들어 API 서버들에 넘기고, 자식이 하나라도 비정상 종료하면 나머지를 내리고 자신도 끝난다 |
| API 서버 | 8 | HTTP 요청 처리, 토크나이즈, `/health`, 응답 스트리밍. `--api-server-count`를 주지 않으면 데이터 병렬 크기와 같은 수가 뜬다 |
| DP coordinator | 1 | 엔진 8개의 부하를 모아 API 서버의 요청 분배를 돕는다 |
| EngineCore | 8 | GPU마다 하나. 다음 계산 단계에 넣을 요청을 고르고, 생성 중인 요청의 중간 결과를 담는 GPU 메모리(KV 캐시)를 관리한다 |
| Worker | 8 | EngineCore마다 하나. 모델을 실행하고 CUDA로 GPU에 계산을 시킨다 |

요청 하나는 API 서버 하나를 거쳐 엔진 하나에만 간다. 반대로 엔진 하나가 죽은 사실은 API 서버 8개 모두에 전달된다. API 서버 8개가 모든 엔진과 연결돼 요청을 나눠 보내기 때문이다.

<br>

# 장애 경과

## 11월 20일: PCIe 링크 단절

| 시각(KST) | 일 |
| --- | --- |
| 17:03:04 | 순번 4번 GPU가 버스에서 떨어짐(Xid 79). 같은 초에 노드의 GPU 8장 모두 Xid 154 "Node Reboot Required" |
| 17:03:06 | 그 서빙 파드의 마지막 요청 처리(배치 작업 종료) |
| 17:03:30 | device plugin 보고로 노드 allocatable 8 → 7 |
| 17:04 | GPU 오류 알림 |
| 17:09 | 운영 담당이 인프라 팀에 전원 사이클을 요청 |
| 17:15:09 | 가드가 노드를 cordon(Xid 뒤 12분). 서빙 파드는 그대로 |
| 17:03~17:57 | 그 파드로 요청 0건, `/health` 435번 모두 200, 파드 Ready |
| 17:57:27 | 요청이 순번 4번 GPU의 엔진에 도착함 → `CUDA error` → 엔진 치명 오류 → API 서버 8개 `EngineDeadError` → 처리 중이던 요청 10건 HTTP 500 → API 서버 종료 |
| 17:57:34 | 런처가 자식 종료를 보고 예외로 끝남 → 컨테이너 종료 |
| 17:57:41 | 다시 뜬 컨테이너의 vLLM이 기동 단계 NVML 조회에서 `NVMLError_Unknown: Unknown Error`로 실패 |
| 17:58 이후 | 재시작 반복(CrashLoopBackOff), 서빙 세 대 중 두 대 |

Xid 154는 드라이버가 GPU에 필요한 복구 조치를 알리는 번호이고 노드 전체에 찍힌 까닭은 [Xid 글의 154 절]({% post_url 2026-11-13-MLOps-GPU-Xid-Errors %}#지시-xid-154와-복구-조치-코드)에 있다. 그 뒤 11월 24일 오전까지 약 3일 17시간 동안 500은 이 10건뿐이었다. 파드가 재시작을 반복하는 동안에는 Ready가 아니어서 요청을 받지 않았다. 500을 받은 요청을 누가 다시 보냈는지는 확인하지 않았다. 다시 뜬 컨테이너가 실패한 줄은 이렇다.

```text
# 17:57:41 다시 뜬 컨테이너의 vLLM 기동 실패 (traceback 발췌)
  File ".../vllm/platforms/cuda.py", line 682, in _get_physical_device_name
    handle = pynvml.nvmlDeviceGetHandleByIndex(device_id)
  File ".../vllm/third_party/pynvml.py", line 1047, in _nvmlCheckReturn
    raise NVMLError(ret)
vllm.third_party.pynvml.NVMLError_Unknown: Unknown Error
```

컨테이너를 다시 띄워도 같은 파드라서 같은 노드의 같은 GPU 8장을 다시 받았고, 그중 떨어진 GPU는 NVML 조회부터 실패했다. 나흘 뒤 호스트에서 돌린 `nvidia-smi`도 4번 GPU에 같은 `Unknown Error`를 냈다. 노드는 다른 작업으로 서빙 파드가 지워진 다음 전원을 껐다 켜고 부하 검증을 통과한 뒤 풀에 돌아왔다.

## 10월 30일: GSP 무응답

| 시각(KST) | 일 |
| --- | --- |
| 23:22:46 무렵 | GPU 한 장의 GSP가 드라이버 요청에 응답을 멈춤(첫 시간 초과에서 45초 역산) |
| 23:23:31~23:25:01 | Xid 119(GSP 응답 시간 초과) 세 번 → 23:25:02 Xid 154 "GPU Reset Required" |
| 23:27:51 | 마지막 `/health` 200 |
| 23:27:52 | 그 GPU의 엔진이 워커 응답을 약 5분 기다리다 `RPC call to sample_tokens timed out`으로 치명 오류 → API 서버 8개 `EngineDeadError` → 처리 중이던 요청 28건 HTTP 500 → API 서버 종료 |
| 23:27:53 이후 | 런처만 포트를 연 채 남음. readiness가 시간 초과로 실패해 파드 Running 0/1, 재시작 0 |
| 약 25시간 뒤 | 사람이 노드를 cordon하고 파드를 지움. vLLM 스레드 22개가 커널 안에서 D 상태로 남음 |

이 장애는 부하가 걸린 중에 났다. 멈춘 GPU의 엔진은 그 순간부터 응답을 기다렸고 파드 로그의 응답 수로 보면 다른 엔진들은 그 사이에도 요청을 처리했다. `/health`는 엔진이 실제로 죽었다고 표시될 때까지 200이었다. device plugin은 이 GPU를 unhealthy로 보고하지 않았다. 가드는 노드의 GPU 수가 줄어야 격리하는데 allocatable이 8 그대로라 조치 대상이 없다고 판정했다. D 상태는 프로세스가 커널 안에서 끊을 수 없게 기다리는 상태로, 22개 중 6개는 그날 밤부터 이미 D 상태였다. Xid 119와 GSP는 [Xid 글의 GSP 절]({% post_url 2026-11-13-MLOps-GPU-Xid-Errors %}#gpu-펌웨어-xid-119-120-143)에서 다뤘다.

## 두 장애의 공통 구간

| 장애 | GPU 정지 | `/health` 200이 이어진 구간 | 드러난 계기 |
| --- | --- | --- | --- |
| 10월 30일 | 23:22:46 무렵 | 약 4~5분 | 처리 중이던 요청의 실행 대기가 약 5분 만에 시간 초과 |
| 11월 20일 | 17:03:04 | 약 54분 | 배치 작업이 끝난 뒤 들어온 다음 요청 |

두 장애 모두 GPU가 고장 난 뒤에도 `/health`는 200이었고 엔진이 GPU를 실제로 쓰다 실패한 뒤에야 바뀌었다. 10월 30일에는 엔진이 이미 GPU를 쓰는 중이라 그 구간이 실행 대기 시간만큼이었다. 엔진이 놀고 있던 11월 20일에는 다음 요청이 올 때까지 이어졌다. 그 뒤 10월 30일에는 런처가 멈춰 컨테이너가 내려가지 않았고 11월 20일에는 컨테이너가 내려갔지만 같은 GPU로 다시 떠서 실패를 반복했다.

<br>

# 원인: `/health`의 판정 기준

## 요약

vLLM v0.22.1의 `/health`는 엔진 클라이언트의 `check_health()` 하나를 부르고, 이 함수는 `errored` 표시만 본다. `errored`가 참이 되는 경로는 세 가지다.

- 엔진 프로세스가 치명 오류로 끝나며 "엔진이 죽었다"는 메시지를 API 서버에 보낸다
- API 서버에서 엔진 출력을 받는 루프가 예외로 끝난다
- API 서버가 엔진을 직접 띄운 구성에서, 엔진 프로세스가 끝난 것을 감시 스레드가 본다

세 경로 모두 엔진 쪽에서 실패가 일어나야 생긴다. 놀고 있는 엔진은 GPU를 쓰지 않으므로 GPU가 버스에서 떨어져도 `errored`는 거짓으로 남고 `/health`는 200을 돌려준다. 엔진 하나가 죽으면 API 서버 8개가 모두 처리 중인 요청 전부에 오류를 넘긴다. `VLLM_KEEP_ALIVE_ON_ENGINE_DEATH`가 기본값(꺼짐)이면 API 서버가 5초마다 엔진 상태를 보다가 서버 종료를 시작하고, 그 사이 `/health`는 503이다. 이 환경 변수는 엔진이 죽은 뒤의 동작만 바꾸므로 엔진이 죽기 전의 54분과는 관계가 없다. 여기서 본 것은 v0.22.1이고 이후 버전의 `/health`는 따로 확인하지 않았다.

## 소스로 따라가기

<details markdown="1">
<summary><b>vLLM v0.22.1 소스로 따라가기</b></summary>

AI의 도움을 받아 v0.22.1 태그의 소스를 따라갔다.

[`health.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/entrypoints/serve/instrumentator/health.py#L18-L33)의 `/health`는 `check_health()`가 예외를 던지지 않으면 200, `EngineDeadError`를 던지면 503이다.

```python
# vllm/entrypoints/serve/instrumentator/health.py (v0.22.1, 발췌)
@router.get("/health", response_class=Response)
async def health(raw_request: Request) -> Response:
    """Health check."""
    client = engine_client(raw_request)
    if client is None:
        # Render-only servers have no engine; they are always healthy.
        return Response(status_code=200)
    try:
        await client.check_health()
        return Response(status_code=200)
    except EngineDeadError:
        return Response(status_code=503)
```

[`async_llm.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/v1/engine/async_llm.py#L900-L903)의 `check_health()`는 `errored`만 본다. [`errored`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/v1/engine/async_llm.py#L1044-L1059)는 엔진이 죽었다는 표시이거나 출력 처리 루프가 끝난 상태다. 어디에도 GPU를 부르는 코드가 없다.

```python
# vllm/v1/engine/async_llm.py (v0.22.1, 발췌)
    async def check_health(self) -> None:
        logger.debug("Called check_health.")
        if self.errored:
            raise self.dead_error

    @property
    def errored(self) -> bool:
        return self.engine_core.resources.engine_dead or not self.is_running
```

엔진이 죽으면 [`output_processor.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/v1/engine/output_processor.py#L443-L448)가 그 API 서버에서 처리 중인 모든 요청에 오류를 넘긴다. 엔진 하나의 사망이 API 서버 8개에 모두 전달되므로, 파드 전체에서 처리 중이던 요청이 실패한다.

```python
# vllm/v1/engine/output_processor.py (v0.22.1, 발췌)
    def propagate_error(self, e: Exception):
        """Propagate error to all generate() tasks."""

        for _, state in self.request_states.items():
            assert state.queue is not None
            state.queue.put(e)
```

API 서버는 5초마다 엔진 상태를 보고, [`VLLM_KEEP_ALIVE_ON_ENGINE_DEATH`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/envs.py#L997-L1001)가 기본값 `0`이면 서버 종료를 시작한다([`launcher.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/entrypoints/launcher.py#L144-L166)).

```python
# vllm/entrypoints/launcher.py (v0.22.1, 발췌)
def terminate_if_errored(server: uvicorn.Server, engine: EngineClient):
    engine_errored = engine.errored and not engine.is_running
    if not envs.VLLM_KEEP_ALIVE_ON_ENGINE_DEATH and engine_errored:
        server.should_exit = True
```

API 서버 수의 기본값은 [`serve.py`](https://github.com/vllm-project/vllm/blob/v0.22.1/vllm/entrypoints/cli/serve.py#L99-L148)에 있다. `--api-server-count`를 주지 않으면 데이터 병렬 크기와 같아진다.

```python
# vllm/entrypoints/cli/serve.py (v0.22.1, 발췌)
            else:
                args.api_server_count = args.data_parallel_size
```

</details>

<br>

# liveness probe의 범위

## 런처만 남은 파드

설계대로라면 엔진이 죽은 뒤 컨테이너는 스스로 내려가야 한다. API 서버가 엔진 사망을 보고 종료하면, 런처가 자식 종료를 보고 나머지를 내린 뒤 끝나고, PID 1이 끝났으니 컨테이너가 종료되어 kubelet이 다시 띄운다. 11월 20일에는 실제로 이 순서대로 엔진 사망 7초 뒤 컨테이너가 내려갔다.

10월 30일에는 런처가 종료 경로에 들어간 뒤 끝나지 않았다. API 서버 8개는 내려갔지만 런처는 살아 있었고, 런처가 만든 포트 8000 리슨 소켓도 열린 채 남았다. 그러자 readiness 검사는 연결은 되는데 응답이 오지 않는 상태가 됐다.

```text
Readiness probe failed: Get "http://<pod-ip>:8000/health": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
```

`awaiting headers`는 연결이 성립하고 요청까지 보냈는데 응답 헤더가 오지 않았다는 뜻이다. 소켓을 가진 프로세스가 연결을 꺼내 가지(`accept()`) 않아도 OS 커널이 연결을 받아 대기열에 쌓기 때문이다. 파드는 요청 경로에서는 빠졌지만 재시작되지 않고 약 25시간 Running 0/1로 남았다. 런처가 어디서 멈췄는지는 증거가 남지 않았다.

이 일 뒤에 livenessProbe를 더했다. 엔진이 죽어 `/health`가 503이 되거나, 런처만 남아 응답이 없으면 컨테이너를 재시작한다.

## liveness가 고치지 못하는 것

| 상황 | readiness | liveness | 결과 |
| --- | --- | --- | --- |
| GPU는 정상인데 엔진만 죽음 | 요청 경로에서 뺌 | 재시작 | 복구 |
| GPU는 정상인데 런처가 종료 경로에서 멈춤 | 요청 경로에서 뺌 | 재시작 | 복구 |
| GPU가 고장 났고 엔진은 놀고 있음(11월 20일) | 200이라 Ready | 200이라 통과 | 첫 요청에서 500 |
| GPU 리셋이 필요하고 프로세스가 D 상태(10월 30일) | 요청 경로에서 뺌 | 죽이지 못하거나, 다시 떠도 같은 GPU에서 실패 | 노드 조치 전까지 그대로 |

세 번째 줄이 11월 20일이다. 세 probe가 모두 같은 `/health`를 봤기 때문에 `/health`가 보지 못하는 것은 세 probe 모두 보지 못했다.

네 번째 줄은 10월 30일의 GPU 상태다. 10월 30일에는 런처도 멈췄지만 GPU가 리셋을 기다리는 상태라 둘째 줄처럼 복구되지는 않는다. 파드를 지우자 vLLM 스레드들이 GPU 메모리 관리 드라이버(nvidia-uvm)의 락을 기다리며 D 상태로 남았고, D 상태 프로세스는 SIGKILL로도 끝나지 않는다([Xid 글의 D 상태 절]({% post_url 2026-11-13-MLOps-GPU-Xid-Errors %}#레지스터-읽기-오류와-d-상태-프로세스)). liveness가 그때 있었다면 재시작을 시도했겠지만, GPU를 리셋하기 전에는 같은 자리에서 멈추거나 실패했을 것이다. 컨테이너 재시작은 같은 파드 안에서 일어나 파드가 다른 노드로 옮겨 가지 않는다. 그래서 컨테이너가 내려간 11월 20일에도 다시 뜬 컨테이너는 같은 GPU에서 NVML 조회부터 실패했다.

## 장애 신호와 Ready

*죽은 GPU를 쥔 채 남은 파드는 누가 알아채야 했나?* 11월 20일에는 장애 신호가 여러 곳에서 나왔지만, 어느 신호도 서빙 파드의 Ready를 바꾸지 않았다. 표의 행은 신호를 낸 곳, 열은 그날 한 일과 서빙 파드에 미친 영향이다.

| 신호를 낸 곳 | 11월 20일에 한 일 | 서빙 파드에 미친 영향 |
| --- | --- | --- |
| GPU 오류 알림 | 17:04에 Xid를 알렸고, 운영 담당이 17:09에 인프라 팀에 전원 사이클을 요청했다 | 없음 |
| device plugin | 17:03:30에 고장 난 GPU를 unhealthy로 보고해 노드의 배정 가능한 GPU 수가 8에서 7로 줄었다 | 새 파드 배정만 막는다 |
| 가드 | 17:15:09에 노드를 cordon했다 | 새 파드 배정만 막는다 |
| readiness probe(`/health`) | 엔진이 죽었다는 표시가 없어 200이었다 | Ready 유지 |

장애는 알림으로 곧바로 알았고 노드도 격리됐다. **그러나 이미 고장 난 GPU를 받아 돌던 서빙 파드를 요청 경로에서 빼는 장치는 없었다.** 요청 경로를 바꾸는 것은 readiness probe인데, 그 probe가 본 `/health`는 200이었다. Kubernetes에도 device plugin이 보고한 장치 상태를 파드 상태(`allocatedResourcesStatus`)에 싣는 기능(`ResourceHealthStatus`)이 있다. 그러나 이 클러스터 버전(1.34~1.35)에서는 알파라 기본으로 꺼져 있고, 켜더라도 상태를 보여 줄 뿐 Ready를 바꾸지 않는다. 요청 경로는 readiness probe가 바로 바꾼다.

<br>

# readiness 방안

*GPU를 고치거나 서버를 늘리는 것 말고, vLLM이나 Kubernetes 쪽에서 할 수 있는 일은 무엇인가?* 서빙 파드가 GPU가 고장 난 동안 요청을 받지 않게 하는 방안을 셋 놓고 견줬다.

## 세 방안

- A(파드 안 NVML 검사): readinessProbe를 exec로 바꿔 지금의 `/health` 확인에 NVML로 파드가 받은 GPU 8장의 상태를 묻는 검사를 더한다.
- B(가드가 서빙 파드를 뺌): 가드가 노드를 cordon할 때 그 노드의 서빙 파드도 요청 경로에서 뺀다(라벨 변경, readinessGates, 파드 삭제 중 하나). readinessGates는 외부가 조건을 세워 줘야 파드가 Ready가 되게 하는 기능이다.
- C(시험 추론 요청): 짧은 추론 요청을 주기적으로 보내 엔진이 GPU를 실제로 쓰게 하고, 실패하면 Ready에서 뺀다.

## 비교

행은 방안, 열은 무엇으로 GPU 장애를 잡는지, 11월 20일에 적용했다면 어땠을지, 새로 필요한 권한, 남는 약점이다. A의 "30초 안팎"은 10초 간격 검사가 세 번 연속 실패하면 빠진다는 설정에서 나온 값이고, 실제 GPU 장애로 잰 값이 아니다.

| 방안 | 무엇으로 잡나 | 11월 20일에 적용했다면 | 새 권한 | 남는 약점 |
| --- | --- | --- | --- | --- |
| A | 드라이버에 GPU 상태를 묻는다 | Xid 뒤 30초 안팎에 Ready에서 빠짐(설정상 추정) | 없음 | 드라이버는 정상이라 답하는데 계산만 깨지는 고장을 못 잡음. NVML 호출이 드라이버 안에서 멈출 수 있음. 부하로 검사가 늦어지면 멀쩡한 파드를 뺄 수 있음 |
| B | 가드의 노드 판정 | cordon 시각(12분 뒤)에 빠짐 | 가드에 서빙 파드 쓰기 권한 | 가드 판정 전 빈틈, 지금 판정식으로는 GPU 수가 줄지 않는 장애(Xid 119)를 판정하지 못함 |
| C | 엔진에 실제 계산을 시킨다 | 시험 요청이 엔진을 죽이며 잡음 | 없음 | 부하 때 시험 요청이 칸을 못 얻어 멀쩡한 파드를 뺄 수 있음, 사용자 요청과 함께 있을 때 잡으면 그 요청들이 함께 끊김. 대신 계산만 깨지는 고장도 잡음 |

## 고르지 않은 방안

B를 고르지 않은 이유는 구조와 지금 가드의 판정 방식에 있다. 구조상 가드는 노드를 cordon하는 권한만 가지고 돈다. 서빙 파드를 빼려면 서빙 네임스페이스의 파드를 고칠 권한과 그 동작을 허용하는 승인 정책까지 넓혀야 한다. readinessGates를 쓰면 가드가 고장 났을 때 서빙 파드가 아예 Ready가 되지 못한다. 지금 판정 방식에서는 가드가 5분마다 돌며 GPU 수 감소가 10분 내내 이어져야 판정하므로 11월 20일에도 12분이 비었고 GPU 수가 줄지 않은 10월 30일은 조치 대상으로 판정하지 않았다. 판정식은 고칠 수 있지만 서빙 파드의 요청 경로를 노드 격리 도구에 맡기는 구조는 남는다.

C는 시험 요청을 언제 실패로 볼지가 문제였다. 요청 하나는 엔진 하나에만 가지만 vLLM이 받는 `X-data-parallel-rank` 헤더로 엔진마다 요청을 보내면 8개 엔진을 모두 볼 수 있다. 11월 20일처럼 요청이 없을 때라면 시험 요청이 엔진을 죽여도 사용자 요청은 다치지 않고, 오히려 그 파드가 일찍 빠진다. 부하가 걸리면 사정이 다르다. 서버 한 대가 빠진 뒤 남은 파드에서 엔진마다 동시에 처리할 수 있는 칸(`--max-num-seqs`)이 차면, 시험 요청은 우선순위를 높여도 빈 칸이 날 때까지 기다린다. vLLM 스케줄러는 실행 칸이 찬 동안 새 요청을 넣지 않고, 실행 중인 요청을 밀어내는 일은 실행 중인 요청끼리 KV 캐시가 모자랄 때만 한다. 그러면 시험 요청이 시간 초과로 실패해 멀쩡한 파드까지 Ready에서 빠지고, 남은 파드에 요청이 더 몰린다. 반대로 시간 제한을 넉넉히 두면 고장을 늦게 잡는다. 사용자 요청이 도는 중에 고장 난 GPU를 시험 요청이 먼저 건드리면, 같은 파드에서 처리 중이던 요청도 함께 끊긴다.

## 고른 방안

A를 골랐다. **엔진을 건드리지 않고 드라이버에 GPU 상태만 묻는 검사를 readiness에 더한다.**

- 새 권한이 필요 없다. 컨테이너는 device plugin이 배정한 GPU 장치 파일을 이미 받아 vLLM이 쓰고 있고, NVML 라이브러리도 CDI 마운트로 이미 들어와 있다. 호스트의 장치 파일 권한(드라이버 기본값 0666)에 따라 컨테이너 안 일반 사용자도 장치 파일을 열 수 있다. privileged, 추가 capability, 호스트 PID 네임스페이스가 필요 없고 보이는 GPU도 파드 몫 8장뿐이다.
- 엔진을 건드리지 않는다. NVML 조회는 GPU에 계산을 시키지 않고 드라이버에 상태만 묻는다.
- 실제 장애에서 신호를 봤다. 11월 20일 다시 뜬 컨테이너에서는 vLLM이 기동할 때 NVML 핸들을 조회했는데 떨어진 GPU에서 이 조회가 실패했다. 이 관측은 GPU가 떨어지고 54분 뒤의 것이고, Xid 직후에도 같은 조회가 실패했을지는 추론이다. 같은 확인을 기동할 때 한 번이 아니라 readiness 주기마다 하면 된다.
- 잃는 것이 거의 없다. 이 서빙은 파드 하나가 GPU 8장을 모두 쓰는 구성이라, GPU 한 장만 고장 나도 검사가 파드 전체를 요청 경로에서 뺀다. 그런데 vLLM도 엔진 하나가 죽으면 파드 전체를 내리므로, 달라지는 것은 파드가 빠지는 시점이다. 검사는 고장 난 GPU를 처음 쓰는 요청이 올 때까지 기다리지 않고 파드를 미리 뺀다.

10월 30일에 A가 있었다면 드라이버가 복구 조치를 건 23시 25분 무렵이나 NVML 호출이 시간 초과에 걸린 때에 새 요청이 다른 서버로 돌아갔을 것이다. 멈춘 GPU의 엔진에 이미 들어가 기다리던 요청은 A로도 구하지 못한다. 드라이버가 정상이라고 답하는데 계산만 깨지는 고장은 A로도 잡지 못하고 지금처럼 첫 요청에서 드러난다. 또 readiness는 요청 경로에서 빼기만 하므로 GPU를 점유한 파드는 Running 0/1로 노드에 남는다.

검사 스크립트를 어떻게 짰는지, exec probe가 시간 초과될 때 생기는 일을 어떻게 다뤘는지, 실제 서빙에 어떻게 반영했는지는 [2편]({% post_url 2026-12-02-Dev-vLLM-Serving-Readiness-NVML-Exec-Probe %})에서 다룬다.

<br>

# 참고 링크

- [Kubernetes: Container probes](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/#container-probes)
- [Kubernetes: EndpointSlice conditions](https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/#conditions)
- [Kubernetes: Device plugin and unhealthy devices](https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/device-plugins/#device-plugin-and-unhealthy-devices)
- [Kubernetes: Manual node administration (cordon)](https://kubernetes.io/docs/concepts/architecture/nodes/#manual-node-administration)
- [NVIDIA Container Toolkit: Specialized configurations](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/docker-specialized.html)
- [vLLM v0.22.1: Data Parallel Deployment](https://docs.vllm.ai/en/v0.22.1/serving/data_parallel_deployment.html)
- [NVIDIA Xid Errors](https://docs.nvidia.com/deploy/xid-errors/latest/analyzing-xid-catalog.html)
