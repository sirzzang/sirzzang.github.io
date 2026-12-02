---
title: "[Kubernetes] vLLM 서빙의 readiness - 2. exec probe로 GPU 상태 확인하기"
excerpt: "vLLM 서빙 파드의 readiness probe에 NVML로 GPU 상태를 묻는 검사를 더하며, exec probe의 시간 초과와 롤아웃까지 어떻게 다뤘는지 정리해 보자."
permalink: /dev/Dev-vLLM-Serving-Readiness-NVML-Exec-Probe/
categories:
  - k8s-workload
  - mlops-gpu
  - dev-log
toc: true
header:
  teaser: /assets/images/blog-Dev.jpg
tags:
  - Kubernetes
  - vLLM
  - GPU
  - readinessProbe
  - exec-probe
  - NVML
  - ConfigMap
last_modified_at: 2026-12-02
---


<br>

# TL;DR

- vLLM 서빙 파드의 readiness probe를 HTTP 확인(`httpGet /health`)에서 컨테이너 안 명령 실행(exec)으로 바꿨다. 명령은 지금까지처럼 `/health`를 확인한 뒤 NVIDIA 드라이버의 관리 라이브러리(NVML)로 파드가 받은 GPU마다 접근할 수 있는지, 드라이버가 리셋이나 재부팅을 요구하고 있지 않은지 본다. 하나라도 어긋나면 사유 한 줄을 남기고 실패해 파드를 요청 경로에서 뺀다
- NVML 오류는 특정 코드를 기다리지 않고 "성공이 아니면 실패"로 본다. 실제 장애에서 버스에서 떨어진 GPU의 조회는 문서상 예상한 `GPU_IS_LOST` 대신 `Unknown Error`를 돌려줬다
- exec 검사가 시간 초과되면 kubelet은 실패로 세지만 커널 안에서 멈춘 검사 프로세스는 끝나지 않을 수 있다. 검사가 시작할 때 파일 잠금을 잡게 해서, 멈춘 검사가 쌓이지 않고 다음 검사는 바로 실패하게 했다
- 검사 스크립트를 담은 ConfigMap은 내용을 바꿀 수 없게(immutable) 두고 이름에 내용 해시를 넣었다. 새 파드가 2분 동안 Ready를 유지해야 다음 파드를 교체하게 했다. 스크립트가 잘못되면 첫 교체 파드에서 롤아웃이 멈추고 나머지 서빙은 그대로 남는다
- 운영 서빙 컨테이너 안에서 특권 없이 검사가 0.16~0.29초에 끝나는 것을 확인했다. 요청이 없을 때 잰 값이다. 서빙 세 대는 한 대씩 약 20분에 걸쳐 바꿨다. 실제 GPU 상실과 NVML이 멈추는 경우는 일부러 낼 수 없어 시험하지 않았다

<br>

# 들어가며

[1편]({% post_url 2026-12-02-Dev-vLLM-Serving-Readiness-Dead-GPU-Still-Ready %})에서 GPU가 버스에서 떨어진 뒤에도 vLLM 서빙 파드가 54분 동안 Ready였던 이유를 따라갔다. vLLM의 `/health`는 엔진이 죽었다는 표시만 보고 GPU에는 묻지 않으며, readiness·liveness·startup probe가 모두 그 `/health`를 봤다. 장애는 GPU 오류 알림으로 곧바로 알았고 노드도 자동으로 격리됐다. 그러나 이미 고장 난 GPU를 받아 돌던 서빙 파드를 요청 경로에서 빼는 장치는 없었다.

그래서 세 방안 가운데 [파드 안에서 NVML로 GPU 상태를 묻는 방안]({% post_url 2026-12-02-Dev-vLLM-Serving-Readiness-Dead-GPU-Still-Ready %}#고른-방안)을 골랐다. 컨테이너는 GPU 장치 파일과 NVML 라이브러리를 이미 받아 쓰고 있어 새 권한이 필요 없고 NVML 조회는 엔진의 계산을 건드리지 않는다. 남은 일은 이 검사를 readiness probe로 옮기는 것인데, exec probe로 GPU를 묻는 순간 생기는 문제가 몇 가지 있었다. 검사가 멈추면 어떻게 되는지, 검사 스크립트가 잘못되면 서빙 전체가 빠지지 않는지, 실제 장애 없이 판정을 어떻게 시험하는지다.

반영한 환경은 RKE2 v1.35.10, containerd 2.2.10이고 서빙 노드 세 대의 드라이버는 580.173.02 두 대와 595.71.05 한 대다. 서빙과 GPU 스택은 [1편의 사례 환경]({% post_url 2026-12-02-Dev-vLLM-Serving-Readiness-Dead-GPU-Still-Ready %}#사례-환경)과 같다.

<br>

# 설계

## 검사를 두는 자리

검사는 vLLM 컨테이너 안에서 돌아야 한다. GPU는 컨테이너 단위로 배정되어 vLLM 컨테이너만 GPU 장치 파일을 받는다([1편의 GPU 주입 경로]({% post_url 2026-12-02-Dev-vLLM-Serving-Readiness-Dead-GPU-Still-Ready %}#컨테이너가-gpu를-받는-경로)). 같은 파드에 검사용 사이드카 컨테이너를 두면 그 컨테이너는 GPU를 받지 못하고, GPU를 따로 요청하면 서빙이 쓸 GPU를 나눠 가져가야 한다. vLLM 컨테이너 안에 상시 검사 프로세스를 띄우려면 이미지나 시작 명령을 바꿔야 한다. 그래서 kubelet이 vLLM 컨테이너 안에서 명령을 실행하는 exec probe를 택했다. 이미지는 그대로 두고 검사 스크립트만 ConfigMap으로 마운트한다.

## 운영에서 보이는 순서

검사를 넣은 뒤 GPU가 고장 나면 다음 순서로 보인다.

1. GPU 하나가 버스에서 떨어지거나, 드라이버가 GPU 리셋이나 노드 재부팅을 요구한다.
2. 10초 안에 돌아오는 다음 readiness 검사가 NVML로 그 GPU를 확인하다 실패한다. 세 번 연속 실패하면(설정상 30초 안팎) kubelet이 파드를 `Ready=False`로 바꾸고, 게이트웨이는 그 파드로 새 요청을 보내지 않는다.
3. 그 파드에서 처리 중이던 요청은 엔진이 살아 있으면 끝나고, 엔진이 죽으면 지금처럼 모두 실패한다. readiness는 새 요청만 다른 서버로 돌린다.
4. 파드는 Running 0/1로 남고 이벤트에 검사가 남긴 사유가 찍힌다. 서빙 가용 수 알림은 15분 뒤 울린다.

```text
# 11월 20일 장애를 검사에 대입해 만든 예시 (실제 이벤트가 아님)
Readiness probe failed: GPU 검사 실패: 드라이버 복구 조치 NODE_REBOOT(Xid 154 지시) 0,1,2,3,5,6,7번; 핸들 조회 UNKNOWN 4번 (번호 = 컨테이너 안 GPU 순번. 노드 Xid 알림과 GPU 장애 runbook 을 본다)
```

떨어진 GPU는 조회부터 실패하고 나머지 일곱 장은 드라이버가 노드 재부팅을 요구한 상태로 잡힌다. 메시지만 보고도 어느 runbook으로 가야 할지 알 수 있게 사유를 사람이 읽는 말로 남겼다.

## 상황별 결과

행은 상황, 열은 검사가 보는 것과 결과다. 결과는 설정과 소스로 따라간 예상이고 실제 GPU 장애로 시험한 값이 아니다.

| 상황 | 검사가 보는 것 | 결과 |
| --- | --- | --- |
| GPU 버스 이탈, 요청 없음(11월 20일 모양) | 조회 실패, 나머지 GPU 복구 조치 NODE_REBOOT | 30초 안팎에 Ready에서 빠진다. 감지 전에 들어온 요청은 실패할 수 있다 |
| GSP 무응답(10월 30일 모양) | NVML 호출이 오래 걸리면 5초 시간 초과, 응답이 오면 복구 조치 GPU_RESET | 둘 중 먼저 오는 쪽으로 실패가 쌓여 빠진다 |
| NVML 호출이 커널 안에서 멈춤 | 첫 검사가 멈추고 이후 검사는 잠금으로 바로 실패 | 최대 약 2분 반 뒤에 빠진다([exec probe의 시간 초과](#exec-probe의-시간-초과)) |
| 엔진만 죽음(GPU 정상) | `/health` 503 또는 시간 초과 | 지금과 같다 |
| 드라이버는 정상이라 답하는데 계산만 깨짐 | 잡지 못함 | 지금처럼 첫 요청에서 드러난다 |

<br>

# 검사 스크립트

## 검사 순서

검사는 인자 둘(`/health` URL, 이 파드가 받은 GPU 장수)을 받아 다음 순서로 확인하고, 하나라도 어긋나면 종료 코드 1과 사유 한 줄을 남긴다. kubelet은 이 출력을 이벤트 메시지에 싣는다.

1. 끄기 표시: 컨테이너에 `/tmp/gpu-ready.off`가 있으면 `/health`만 본다. 검사가 서빙을 잘못 뺄 때 롤아웃 없이 바로 끄는 비상 수단이다. 컨테이너가 다시 뜨면 사라진다.
2. 잠금: `/tmp/gpu-ready.lock`에 파일 잠금(`flock`)을 건다. 앞 검사가 아직 잠금을 잡고 있으면 NVML을 부르지 않고 바로 실패한다.
3. `/health`: 200이면 통과다. 연결과 응답 읽기에 각각 1초 제한을 둔다. 실패하면 NVML은 부르지 않는다.
4. NVML: 초기화하고, 보이는 GPU 수가 인자와 같은지 보고 GPU마다 핸들을 조회한 뒤 복구 조치 값을 읽는다. 핸들은 NVML이 GPU 하나를 가리키는 값이고 대부분의 조회는 핸들을 받은 뒤에 한다.

## 판정 규칙

- 핸들 조회가 성공이 아니면 실패다. 오류 코드로 장애 종류를 고르지 않는다. 11월 20일 다시 뜬 컨테이너에서는 버스에서 떨어진 GPU의 핸들 조회가 `NVML_ERROR_UNKNOWN`이었다. [NVML 문서](https://docs.nvidia.com/deploy/nvml-api/latest/api/group__nvmlDeviceQueries.html)는 이런 경우 `NVML_ERROR_GPU_IS_LOST`를 돌려준다고 적었다. 특정 코드만 기다렸다면 그 장애를 놓쳤다.
- 복구 조치(recovery action)는 드라이버가 그 GPU에 필요하다고 판단한 조치다. 값은 NONE(0), GPU 리셋(1), 노드 재부팅(2) 등이고 드라이버가 Xid 154로 알리는 값과 같다([Xid 글의 154 절]({% post_url 2026-11-13-MLOps-GPU-Xid-Errors %}#지시-xid-154와-복구-조치-코드), 그 글의 표기로는 None, GPU Reset Required, Node Reboot Required). 검사는 필드 값 조회(`nvmlDeviceGetFieldValues`)로 `NVML_FI_DEV_GET_GPU_RECOVERY_ACTION`을 읽고 0이 아니면 실패로 본다. 버전이 올라가며 값이 늘어 왔으므로 특정 값을 고르지 않는다.
- 필드를 지원하지 않는다는 응답도 실패다. 리셋이 필요한지 확인할 수 없는 GPU를 정상으로 볼 수 없기 때문이다. 드라이버를 바꾸면 그 노드에서 먼저 확인한다.
- 필드 값은 값 타입의 폭만 본다. 결과 구조체의 값 자리는 8바이트 공용체라 32비트 값이면 나머지 바이트를 무시해야 쓰레기 값으로 실패하지 않는다.
- NVML 라이브러리를 불러오지 못하면 실패다. 검사가 조용히 꺼진 채 통과하지 않게 한다.

## 실행 방식

검사는 Python 표준 라이브러리만 쓴다. NVML은 `ctypes`로 `libnvidia-ml.so.1`을 직접 불러 부르고 `/health`는 `urllib`로 읽는다. 이미지에 포함된 Python 패키지(vLLM이 동봉한 NVML 바인딩 포함)에 기대지 않아 vLLM 버전을 올려도 검사가 같이 바뀌지 않는다. 실행은 `python3 -I -S`로 한다. `-I`는 `PYTHON`으로 시작하는 환경 변수와 사용자 site 디렉터리를 무시하고, `-S`는 `site` 모듈을 불러오지 않아 설치된 패키지 경로를 붙이지 않는다. 검사가 이미지의 Python 환경에 영향을 받지 않고 기동도 짧아진다. `/health`를 읽을 때는 프록시를 쓰지 않는 opener를 써서 컨테이너에 `http_proxy`가 들어와도 `127.0.0.1`로 바로 간다.

```python
# GPU readiness 검사 (간략화. 오류 이름 표, 같은 사유 묶기, 일부 메시지 생략)
FI_RECOVERY_ACTION = 230  # NVML_FI_DEV_GET_GPU_RECOVERY_ACTION
VALUE_BITS = {1: 32, 5: 32, 6: 16}  # 값 타입별 폭. 그 밖은 8바이트 전체

class FieldValue(ctypes.Structure):  # nvmlFieldValue_t
    _fields_ = [("fieldId", ctypes.c_uint32), ("scopeId", ctypes.c_uint32), ("timestamp", ctypes.c_int64),
                ("latencyUsec", ctypes.c_int64), ("valueType", ctypes.c_uint), ("nvmlReturn", ctypes.c_uint),
                ("value", ctypes.c_ulonglong)]

def load_nvml():
    lib = ctypes.CDLL("libnvidia-ml.so.1")
    # 포인터 인자를 선언해 두어야 아래 호출에서 결과를 채울 자리가 넘어간다
    lib.nvmlDeviceGetCount_v2.argtypes = [ctypes.POINTER(ctypes.c_uint)]
    lib.nvmlDeviceGetHandleByIndex_v2.argtypes = [ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p)]
    lib.nvmlDeviceGetFieldValues.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(FieldValue)]
    return lib

def gpu_problems(nvml, expected):
    if nvml.nvmlInit_v2():
        return ["NVML 초기화 실패"]
    try:
        n = ctypes.c_uint()
        if nvml.nvmlDeviceGetCount_v2(n):
            return ["GPU 수 조회 실패"]
        out = [] if n.value == expected else ["GPU %d장 보임(이 파드 몫 %d장)" % (n.value, expected)]
        for i in range(n.value):
            h = ctypes.c_void_p()
            rc = nvml.nvmlDeviceGetHandleByIndex_v2(i, h)
            if rc:                                     # 성공이 아니면 실패. 코드로 고르지 않는다
                out.append("핸들 조회 %s %d번" % (name(rc), i))
                continue
            fv = FieldValue(fieldId=FI_RECOVERY_ACTION)
            rc = nvml.nvmlDeviceGetFieldValues(h, 1, fv) or fv.nvmlReturn
            if rc:                                     # 필드 미지원(NOT_SUPPORTED)도 실패
                out.append("복구 조치 조회 %s %d번" % (name(rc), i))
                continue
            val = fv.value & ((1 << VALUE_BITS.get(fv.valueType, 64)) - 1)
            if val:                                    # 0(NONE)이 아니면 드라이버가 리셋이나 재부팅을 요구
                out.append("드라이버 복구 조치 %s %d번" % (ACTIONS.get(val, hex(val)), i))
        return out
    finally:
        nvml.nvmlShutdown()

def main(argv):
    url, expected = argv[1], int(argv[2])
    if os.path.exists("/tmp/gpu-ready.off"):          # 비상 끄기: /health만 본다
        return 0 if health_ok(url) else 1
    fd = os.open("/tmp/gpu-ready.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # 앞 검사가 멈춰 있으면 바로 실패
    except BlockingIOError:
        print("앞 검사가 아직 끝나지 않음(NVML 응답 없음, 드라이버 멈춤 의심)")
        return 1
    if not health_ok(url):                             # 200만 통과, 1초 제한, 프록시 무시
        print("vLLM /health 실패")
        return 1
    problems = gpu_problems(load_nvml(), expected)
    if problems:
        print("GPU 검사 실패: " + "; ".join(problems))
        return 1
    return 0
```

실제 스크립트는 같은 사유의 GPU를 한 줄로 묶어 이벤트가 길어지지 않게 하고, 잠금 파일을 열지 못하거나 NVML 라이브러리가 없을 때도 사유를 남긴다. 잠금은 프로세스가 끝나면 커널이 풀어 준다.

<br>

# exec probe의 시간 초과

## kubelet과 containerd가 하는 일

exec probe는 kubelet이 CRI로 컨테이너 안에서 명령을 실행하게 하고 종료 코드를 받는 방식이다. Kubernetes 1.20부터 exec probe도 `timeoutSeconds`를 넘기면 실패로 처리하고([KEP-1972](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/1972-kubelet-exec-probe-timeouts/README.md)), 반영한 클러스터 버전인 1.35에서는 이 동작(`ExecProbeTimeout`)을 끌 수 없다([`kube_features.go`](https://github.com/kubernetes/kubernetes/blob/release-1.35/pkg/features/kube_features.go)). 시간이 넘으면 containerd가 실행 중인 검사 프로세스에 SIGKILL을 보낸다([containerd `container_execsync.go`, main 브랜치](https://github.com/containerd/containerd/blob/main/internal/cri/server/container_execsync.go)).

여기에 함정이 둘 있다.

- 검사 프로세스가 띄운 자식은 SIGKILL을 받지 않고 컨테이너의 PID 1 아래로 옮겨져 계속 돌 수 있다([containerd #9568](https://github.com/containerd/containerd/issues/9568)). KEP도 이 정리를 목표에서 뺐다. 그래서 검사는 `nvidia-smi`를 호출하는 쉬운 방법을 쓰지 않고 자식 프로세스 없이 NVML과 HTTP를 모두 한 프로세스 안에서 부른다.
- 검사 프로세스가 커널 안에서 끊을 수 없게 기다리는 D 상태면 SIGKILL로도 바로 끝나지 않는다. containerd는 프로세스가 끝나기를 기다리고, kubelet은 CRI 호출에 둔 기한(probe 시간 초과에 2분을 더한 값)이 지나야 그 검사를 실패로 처리한다. 그동안 그 컨테이너의 readiness 검사는 다음 회차를 돌리지 못한다. GPU가 멈춘 노드에서 `nvidia-smi`가 D 상태로 쌓인 일은 [Xid 글의 D 상태 절]({% post_url 2026-11-13-MLOps-GPU-Xid-Errors %}#레지스터-읽기-오류와-d-상태-프로세스)에서 다룬 적이 있다.

## 멈춘 검사와 잠금

NVML 호출이 커널 안에서 멈추면 첫 검사는 kubelet의 기한인 2분 남짓 붙잡힌 뒤 실패로 처리된다. 멈춘 프로세스는 그 뒤에도 남는다. 잠금이 없다면 다음 검사가 다시 NVML을 불러 같은 자리에서 멈추고, 실패 세 번이 쌓일 때까지 6분 넘게 걸리며 멈춘 프로세스가 검사마다 하나씩 남는다.

NVML 호출이 멈추는 경우에 대비해 검사가 시작할 때 잠금을 잡게 했다. 멈춘 첫 검사가 잠금을 잡은 채 남아 있으면 다음 검사들은 NVML을 부르지 않고 바로 실패하므로, 멈춘 프로세스는 컨테이너당 하나를 넘지 않는다. kubelet이 첫 검사를 실패로 처리한 뒤 다음 검사가 10초 간격으로 두 번 더 실패해 파드가 Ready에서 빠진다. 이 경로에서 Ready에서 빠지기까지는 최대 약 2분 반이다. 이 장애를 겪기 전의 `/health`가 엔진 사망까지 4~5분 동안 200이었던 것보다 늦지 않다. 멈춘 프로세스가 끝나면 잠금이 풀리고 검사는 다시 NVML을 부른다.

이 경로는 kubelet과 containerd 소스로 따라간 동작이고, NVML이 실제로 멈추는 장애로 시험하지는 않았다. 10월 30일 GSP가 응답하지 않는 동안에는 드라이버 호출이 45초씩 기다린 뒤 시간 초과로 돌아왔다. 첫 Xid 119를 남긴 호출도 GPU 지표를 모으는 DCGM exporter 스레드의 호출이었다. 그다음 날 호스트에서 돌린 `nvidia-smi`도 멈추지 않고 오류를 돌려줬다. 끝없이 멈춘 NVML 호출은 관측하지 않았고 잠금은 그 경로에 대한 대비다. 45초씩 기다리는 호출은 검사의 5초 시간 초과에 걸려 실패로 세어진다.

## 남는 경로

kubelet은 exec 자체를 만들거나 시작하지 못한 경우(CRI 호출 오류) 그 결과를 실패로 세지 않고 버린다. 그 오류가 계속되면 파드는 마지막 판정인 Ready로 남는다. 위의 "최대 약 2분 반"은 첫 검사가 잠금을 잡고 뒤의 exec가 정상으로 실행될 때의 시간이다. 이 경로는 `Readiness probe errored` Warning 이벤트로만 보이고 probe 지표에는 잡히지 않는다. 지금은 이 이벤트에 걸린 알림이 없다. 이 경로는 exec로 바꾸면서 판정이 컨테이너 런타임의 exec 처리에 기대게 되어 생겼다.

<br>

# 매니페스트

## 검사 스크립트 ConfigMap

검사 스크립트는 Deployment 밖의 ConfigMap에 두고 마운트한다. 같은 네임스페이스의 다른 GPU 서빙도 같은 ConfigMap을 마운트하고 자기 `/health` URL과 GPU 장수만 인자로 넘기면 된다. 다만 지금 확인한 것은 파드 하나가 노드의 GPU 8장을 모두 받는 구성뿐이다.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: gpu-ready-<해시 10자>   # gpu_ready.py 내용의 sha256 앞 10자
immutable: true
data:
  gpu_ready.py: |
    # (검사 스크립트)
```

스크립트를 바꿀 때 파드가 한 대씩 바뀌도록 이름에 스크립트의 내용 해시를 넣고 `immutable: true`로 뒀다.

- ConfigMap이 가변이면 같은 이름으로 내용만 고쳤을 때 kubelet이 노드마다 다음 동기화 때 마운트된 파일을 바꾼다. 롤링 업데이트를 거치지 않으므로, 잘못된 스크립트가 서빙 세 대를 짧은 간격으로 함께 Ready에서 뺄 수 있다.
- immutable이면 같은 이름으로 내용을 고칠 수 없다. 스크립트를 고치면 이름도 바뀌어야 하고, 이름이 바뀌면 Deployment의 파드 템플릿이 바뀌어 롤링 업데이트가 한 대씩 진행된다.
- 사람이 이름 바꾸기를 잊으면 GitOps 동기화가 immutable 오류로 막힌다. 그 전에 CI의 정합 시험이 "이름 = 내용 해시"를 확인해 머지 전에 걸러 낸다.

## readinessProbe와 롤아웃 설정

```yaml
spec:
  minReadySeconds: 120
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxSurge: 0          # 노드당 파드 하나가 GPU 8장을 모두 쓴다. 더 띄울 자리가 없다
      maxUnavailable: 1
  template:
    spec:
      containers:
        - name: vllm
          readinessProbe:
            exec:
              command: ["python3", "-I", "-S", "/opt/gpu-ready/gpu_ready.py", "http://127.0.0.1:8000/health", "8"]
            periodSeconds: 10
            timeoutSeconds: 5    # 실측 최대 0.29초의 약 17배
            failureThreshold: 3
          volumeMounts:
            - name: gpu-ready
              mountPath: /opt/gpu-ready
              readOnly: true
      volumes:
        - name: gpu-ready
          configMap:
            name: gpu-ready-<해시 10자>
```

- `timeoutSeconds`는 기본값 1초 대신 5초로 뒀다. `/health` 확인은 검사 안에서 따로 1초 제한을 두므로 지금과 같은 조건이고 5초는 Python 기동과 NVML 호출을 위한 여유다.
- `minReadySeconds: 120`은 새 파드가 Ready로 120초를 버텨야 사용 가능한 파드로 셈하게 한다. 이 값이 없으면 새 파드가 readiness를 한 번만 통과해도 다음 교체로 넘어간다. 새 검사가 통과한 뒤 계속 실패하는 경우, 교체가 진행될수록 서빙이 한 대까지 줄어들 수 있다. 120초는 readiness가 실패로 확정되는 30초의 네 배다.
- startupProbe와 livenessProbe는 `/health` 그대로 뒀다. 기동 중에는 readiness가 돌지 않고 liveness는 엔진이 죽었을 때 재시작하는 몫이다.

## 정합 시험과 CI

매니페스트와 스크립트가 서로 맞는지는 사람이 기억하기 어려워서 CI가 다음을 확인한다.

- ConfigMap 이름이 스크립트 내용 해시와 같고 `immutable: true`인가
- 이 스크립트를 쓰는 Deployment마다 볼륨, 마운트, probe 명령 경로가 연결되어 있는가
- probe의 GPU 장수 인자가 컨테이너의 `nvidia.com/gpu` limit과 같은가
- probe의 `/health` URL 포트가 컨테이너의 `http` 포트와 같은가
- `timeoutSeconds`가 3초 이상인가

시험 파일은 GitOps가 동기화하는 디렉터리 밖에 뒀다. 동기화가 디렉터리를 재귀로 읽어 그 아래 yaml과 json을 모두 클러스터에 적용하므로 시험용 fixture가 운영에 들어가지 않게 하기 위해서다.

<br>

# 시험

실제 GPU 상실은 일부러 낼 수 없어서 판정은 가짜 NVML로 시험했다.

- 가짜 NVML은 실물과 같은 반환 코드와 인자 계약을 따른다. 핸들 조회와 필드 조회는 포인터 인자로 결과를 채우고 필드 결과 구조체는 실물과 같은 40바이트 배치다. 11월 20일 로그의 반환 코드(`UNKNOWN`)와 10월 30일 모양(한 장만 GPU 리셋 요구)을 재현한 경우가 포함된다.
- `/health`는 로컬 HTTP 서버로 200, 204, 503, 연결 거부를 만든다.
- 잠금은 다른 프로세스가 잡고 있는 경우, 잠금 파일을 열 수 없는 경우, 잠금 경로가 심볼릭 링크인 경우를 본다.
- 판정 시험, 정합 시험, `python3 -I -S` 실행 경로 시험을 합쳐 37개다.

시험이 판정을 제대로 지키는지는 변이 검사로 확인했다. 스크립트를 일부러 틀리게 바꿨을 때(예: 값 마스크 제거, 복구 조치 무시, 장수 비교 끄기, 잠금 끄기, 프록시 따르기, 필드 번호 바꾸기) 시험이 실패하는지 본 것이다. 판정에 영향을 주는 변이는 판정 쪽 20건과 정합 쪽 13건 모두 시험 실패로 잡혔다. `/health` 시간 제한 값이나 메시지 문구를 바꾼 변이처럼 판정을 바꾸지 않는 것은 시험 대상에서 뺐다.

<br>

# 실측과 반영

## 운영 컨테이너 안 실측

반영 전에 운영 서빙 파드 컨테이너의 `/tmp`에 검사 스크립트 사본을 풀어 돌린 뒤 지웠다. 서빙 설정은 바꾸지 않았고, 운영 검사와 잠금이 겹치지 않게 잠금 경로를 바꾼 사본을 썼다. 서빙 노드 세 대 중 두 대는 드라이버 580.173.02, 한 대는 595.71.05다.

| 드라이버 | 결과 | 검사 한 번(`/health` 포함) |
| --- | --- | --- |
| 580.173.02 | 특권 없이 NVML 초기화, 8장 핸들 조회 성공, 복구 조치 필드 지원(값 0) | 0.16~0.18초 |
| 595.71.05 | 같음 | 0.26~0.29초 |

두 드라이버 모두 복구 조치 필드를 지원했고 값의 상위 바이트까지 0이었다. 첫 교체 파드가 검사 때문에 Ready가 되지 못할 일은 보이지 않았다. 다만 이 실측은 서빙에 요청이 없을 때 한 것이고, 부하가 걸린 상태의 검사 시간은 아직 재지 않았다([남은 과제](#남은-과제)).

## 롤아웃

머지하면 GitOps가 곧바로 동기화하고 Deployment가 한 대씩 교체한다. 한 대마다 모델 로드와 GPU 초기화에 4~6분, `minReadySeconds` 2분이 들어 서빙 세 대를 바꾸는 데 약 20분이 걸렸고, 그동안 가용 서빙은 두 대 아래로 내려가지 않았다. 교체되는 파드의 처리 중 요청은 끊길 수 있다. 종료 전에 요청을 비우는 preStop이 없고 vLLM이 SIGTERM을 받았을 때 처리 중인 요청을 마치는지 확인하지 않았기 때문이다. 그래서 배치 작업이 없는 시간에 반영했다.

반영 뒤에는 새 파드 세 개의 readinessProbe가 exec 검사인 것, ConfigMap이 immutable인 것, 새 파드에서 readiness 실패 이벤트가 없는 것을 확인했다.



<br>

# 남은 과제

- 부하 중 검사 시간: 실측은 요청이 없을 때만 했다. 부하로 세 파드의 검사가 함께 5초를 세 번 넘기면 서빙 전체가 요청 경로에서 빠진다. `/health` 응답이 느려 빠지는 경로는 전에도 있었고, Python 기동과 NVML 조회가 느려져 빠지는 경로가 새로 생겼다. 반영 뒤 첫 대량 작업을 사람이 지켜보고, 잘못 빠지면 끄기 표시로 바로 끈다.
- 계산만 깨지는 고장: 드라이버가 정상이라고 답하는데 계산이 깨지는 고장은 이 검사가 잡지 못한다. 지금처럼 첫 요청에서 드러난다.
- 남는 파드: readiness는 요청 경로에서 빼기만 한다. GPU를 점유한 파드는 Running 0/1로 노드에 남고 ReplicaSet은 파드 수만 맞추므로 Ready가 아닌 파드를 대체하지 않는다. GPU 장애 노드를 격리하는 CronJob(가드)은 [부하 검증 뒤 노드를 자동으로 풀에 돌려놓는데]({% post_url 2026-10-18-MLOps-GPU-Node-Lifecycle-Auto-Isolation %}#적합성-검사와-풀-복귀-부하-검증-뒤-자동-uncordon), 이 자동 복구는 GPU를 점유한 파드가 없어야 진행하므로 이 상태를 사람에게 알리는 알림이 따로 필요하다.
- exec 오류: CRI exec 자체가 계속 실패하면 Ready가 남는다. `Readiness probe errored` 이벤트에 걸린 알림이 아직 없다.
- 클라이언트가 볼 신호: 서빙이 한 대 빠져도 요청을 보내는 쪽은 처리 용량이 줄었다는 것을 직접 알지 못한다. 지금은 운영자가 알린다.
- 실제 장애로 시험하지 않은 경로: 실제 GPU 상실과 NVML이 멈추는 경우는 가짜 NVML 시험과 실제 장애 로그의 반환 코드로만 확인했다.

<br>

# 참고 링크

- [Kubernetes: Configure Liveness, Readiness and Startup Probes](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/)
- [KEP-1972: kubelet exec probe timeouts](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/1972-kubelet-exec-probe-timeouts/README.md)
- [containerd #9568](https://github.com/containerd/containerd/issues/9568)
- [NVML API: Device Queries](https://docs.nvidia.com/deploy/nvml-api/latest/api/group__nvmlDeviceQueries.html)
- [NVML API: Field Value Enums](https://docs.nvidia.com/deploy/nvml-api/latest/api/group__nvmlFieldValueEnums.html)
- [Kubernetes: Immutable ConfigMaps](https://kubernetes.io/docs/concepts/configuration/configmap/#configmap-immutable)
- [Kubernetes: Deployment minReadySeconds](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/#min-ready-seconds)
