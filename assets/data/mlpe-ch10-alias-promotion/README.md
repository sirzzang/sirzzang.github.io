# 모델 별칭 승격 실험 자료

MLflow 모델 레지스트리의 별칭(`prod`)을 옮겼을 때 상시 서빙(`mlflow models serve`)의 모델이 언제 바뀌는지, 그 변화가 MLflow, Git, Argo CD 가운데 어디에 남는지, 서빙 매니페스트에 버전 번호를 고정하면 무엇이 달라지는지 확인한 코드와 결과다. 머신러닝 플랫폼 엔지니어링 스터디 5주차(책 10.7절, MLflow만으로 추론 서비스 구성)에서 출발했다.

| 글의 실험 | 질문 | 실행 | 결과 |
|---|---|---|---|
| 실험 1 | 별칭을 옮기면 서빙 모델은 언제 바뀌나 | `run_step1.sh`(호출할 때 해석하는 기준값), `run_step2.sh` | `results/step1.txt`, `results/step2.txt`의 파드 응답 |
| 실험 2 | 별칭 이동은 어디에 남나 | 위와 같은 실행, 3단계 뒤 읽기 전용 조회 | `results/step1.txt`의 별칭 테이블과 서버 로그, `results/step2.txt`의 `git=`, `argocd=`, `results/after_checks.txt`(DB 수정 시각, rollout restart annotation), `results/step2_mlflow_server_log.txt`(서빙 컨테이너가 시작할 때 받은 버전) |
| 실험 3 | 매니페스트에 버전 번호를 고정하고 승격을 커밋으로 하면 | `run_step3.sh` | `results/step3.txt`, `results/step3_git_argocd.txt`, `results/step3_argocd_controller_log.txt`(Git 비교 시각) |

## 결과 읽는 법

```text
[+00:46] 파드 삭제 (56wjb) | prod=v2 git=05e1617 argocd=Synced@05e1617/Healthy | 7lhcp(-03:33,r0)=1.0 wk6jw(-03:33,r0)=1.0 l2gzx(+00:13,r0)=2.0 | svc×20: 1.0×14 2.0×6
```

- 모델 `alias-demo`는 v1이 1.0, v2가 2.0을 돌려주는 상수 모델이라 응답값이 곧 버전이다.
- `[+mm:ss]`는 결과 파일 첫 줄 `t0` 기준 경과 시각이다. 이벤트를 일으킨 뒤 파드가 준비되기를 기다렸다가 찍으므로 이벤트를 일으킨 시각보다 늦다.
- `prod=`는 그 시점에 MLflow 별칭이 가리키는 버전, `git=`은 Gitea `alias-demo` 브랜치의 HEAD, `argocd=`는 Application의 `<sync 상태>@<마지막으로 비교한 revision>/<health 상태>`다.
- 파드 칸은 `<파드 이름 끝 5자>(<컨테이너 시작 시각>,r<재시작 횟수>)=<응답>`이다. 응답은 관찰용 파드(`alias-probe/probe`)에서 파드 IP로 직접 물은 값이다. `미준비`는 Ready 전, `종료중`은 삭제 중인 파드다. 컨테이너만 다시 시작하면 파드 이름은 같고 시작 시각과 `r` 값이 바뀐다.
- `svc×20`은 Service로 20번 물어 받은 응답의 분포다. 값이 둘이면 Service 뒤에서 버전이 섞여 있다는 뜻이다.
- `step3.txt`의 롤아웃 구간은 상태를 읽고 1초 쉬기를 되풀이하며 바뀐 줄만 남겼다. 상태를 읽는 시간이 더해져 줄 사이 간격은 1초에서 9초까지다.
- 각 단계는 한 번씩 돌렸다. 시간 값(커밋에서 Argo CD 반영까지 3분 44초, 롤아웃 약 20초)은 1회 관측이다.

## 구성

| 경로 | 내용 |
|---|---|
| `requirements.txt` | 호스트 가상환경과 이미지 공용(`mlflow==3.17.1`, `scikit-learn==1.9.1`) |
| `Dockerfile` | MLflow 서버와 서빙 파드가 같이 쓰는 이미지 |
| `mlflow.yaml` | 클러스터 안 MLflow(SQLite 백엔드, 아티팩트 프록시)와 관찰용 파드 |
| `setup.sh` | `mlflow`: 이미지 빌드·kind load와 MLflow. `serving`: 서빙 매니페스트를 Gitea 브랜치에 올리고 Argo CD Application 적용 |
| `register.py` | 모델 등록, 별칭 이동, 호출할 때 해석하는 예측(`load_model("models:/alias-demo@prod")`) |
| `observe.py` | 이벤트마다 MLflow 별칭, Git, Argo CD, 파드별 응답을 한 줄로 기록 |
| `run_step1.sh` | 호출할 때 해석하는 기준값, MLflow 별칭 테이블과 서버 로그 |
| `run_step2.sh` | 별칭을 읽는 서빙: 별칭 이동, 파드 삭제, 컨테이너 재시작, rollout restart, 별칭 롤백 |
| `run_step3.sh` | 버전을 고정한 서빙: 고정 커밋, 별칭 이동, 파드 삭제, 승격 커밋(기본 폴링), `git revert`(refresh) |
| `manifests/alias/serving.yaml` | `--model-uri=models:/alias-demo@prod`로 띄우는 서빙 Deployment(레플리카 3)와 Service |
| `manifests/pinned/serving.yaml` | 위와 같고 모델 URI만 `models:/alias-demo/1` |
| `manifests/application.yaml` | `alias-demo` 브랜치를 자동 동기화(`selfHeal: true`)하는 Argo CD Application |
| `results/` | 실행 출력 |

## 환경

| 항목 | 버전 |
|---|---|
| 호스트 | Apple Silicon Mac, Docker Desktop(엔진 27.4.0) |
| Kubernetes | kind 단일 노드, `kindest/node` v1.29.14, containerd 2.0.2 |
| Argo CD | v2.6.7, `timeout.reconciliation` 기본값(180초) |
| Gitea | 1.27.0 |
| MLflow | 3.17.1(서버, 서빙, 호스트 클라이언트 모두) |
| scikit-learn | 1.9.1 |
| Python | 3.11(이미지 3.11.18, 호스트 가상환경 3.11.10) |

## 다시 돌리기

```bash
# 0. 호스트 가상환경(이미지와 같은 버전). 폴더 밖에 만든다
python3.11 -m venv ~/.venvs/alias-demo && . ~/.venvs/alias-demo/bin/activate
pip install -r requirements.txt

# 1. 이미지, 클러스터 안 MLflow, 관찰용 파드
bash setup.sh mlflow
kubectl --context kind-ml-study -n mlflow port-forward svc/mlflow 5051:5000 &

# 2. 모델 등록과 호출할 때 해석하는 기준값
bash run_step1.sh > results/step1.txt

# 3. 서빙 매니페스트를 Gitea 브랜치에 올리고 Application 적용
CLONE=<gitea-ci-example 클론 경로> bash setup.sh serving

# 4. 별칭을 읽는 서빙(2단계), 버전을 고정한 서빙(3단계)
bash run_step2.sh
CLONE=<같은 클론 경로> bash run_step3.sh
```

다른 클러스터나 저장소를 쓰면 `KIND_CLUSTER`, `KCTX`, `KIND_NODE`, `GITEA_REPO`로 바꾼다. 실행하며 알게 된 점:

- MLflow 3.17.1 서버의 `--allowed-hosts` 기본값은 localhost(모든 포트)와 사설 IP 대역만 받아서 서빙 파드가 부르는 서비스 이름(`mlflow.mlflow:5000`)은 거부된다. 값을 주면 기본값을 대체하므로 서비스 이름과 함께 호스트 스크립트가 부르는 port-forward 주소도 적었다.
- 이 클러스터에는 Kubeflow가 설치한 `applications.app.k8s.io` CRD가 있어 `kubectl get application`이 Argo CD Application을 가리키지 않는다. 스크립트는 `applications.argoproj.io`로 적는다.
- 서빙 매니페스트는 1주차 Gitea 저장소의 고아 브랜치 `alias-demo`에 둔다. 이 저장소의 CI는 main push에만 걸려 있어 이 브랜치에서는 돌지 않는다.
- 컨테이너 재시작은 kind 노드 컨테이너 안에서 `crictl stop`으로 일으킨다. 파드는 그대로 두고 kubelet이 같은 파드 안에서 컨테이너를 다시 띄우는 경로라 OOMKilled 뒤의 재시작과 같다. liveness 실패는 kubelet이 컨테이너를 먼저 멈춘다는 점이 다르고 같은 파드 안에서 다시 띄우는 결과는 같다.
- `run_step3.sh`는 승격 커밋만 Argo CD 기본 폴링으로 반영하고, 나머지 커밋은 Application에 `argocd.argoproj.io/refresh=normal` annotation을 달아 바로 다시 읽게 한다.
- MLflow 3.x는 클라이언트 로그에 로컬 경로가 든 안내 문구를 남긴다. 스크립트와 서빙 파드는 `MLFLOW_DISABLE_AGENT_HINT=1`로 끈다.

## 확인한 소스

MLflow 3.17.1(`https://github.com/mlflow/mlflow/blob/v3.17.1/mlflow/`):

- `mlflow models serve`는 시작할 때 모델 URI를 한 번 내려받고 스코어링 서버에는 내려받은 로컬 경로를 넘긴다: `pyfunc/backend.py#L249-L253`(`PyFuncBackend.serve`)
- 별칭 테이블은 (workspace, name, alias, version) 네 열이고 기본키가 (workspace, name, alias)다: `store/model_registry/dbmodels/models.py`의 `SqlRegisteredModelAlias`
