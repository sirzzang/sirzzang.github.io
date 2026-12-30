"""alias-demo 모델 등록과 별칭 조작.

v1은 1.0, v2는 2.0을 반환하는 상수 모델이라 응답값이 곧 버전 표시다.

    python register.py register        # v1, v2 등록, prod → v1
    python register.py alias <버전>     # prod를 해당 버전으로 옮긴다
    python register.py show            # prod가 가리키는 버전
    python register.py predict         # models:/alias-demo@prod 를 불러와 예측 (호출할 때 해석)
"""
import os
import sys

import mlflow
import numpy as np
from mlflow import MlflowClient
from sklearn.dummy import DummyRegressor

NAME = "alias-demo"
ALIAS = "prod"
mlflow.set_tracking_uri(os.environ.get("MLFLOW_TRACKING_URI", "http://127.0.0.1:5051"))
client = MlflowClient()


def register():
    if client.search_model_versions(f"name='{NAME}'"):
        print(f"{NAME} 이미 등록됨, 건너뜀")
        return
    mlflow.set_experiment(NAME)
    for value in (1.0, 2.0):
        model = DummyRegressor(strategy="constant", constant=value).fit([[0.0]], [value])
        with mlflow.start_run(run_name=f"constant-{value}"):
            info = mlflow.sklearn.log_model(
                model, name="model", registered_model_name=NAME,
                input_example=np.array([[0.0]]),
            )
        print(f"등록: {NAME} v{info.registered_model_version} → 응답 {value}")
    alias("1")


def alias(version):
    client.set_registered_model_alias(NAME, ALIAS, version)
    print(f"별칭 {ALIAS} → v{version}")


def show():
    mv = client.get_model_version_by_alias(NAME, ALIAS)
    print(f"{ALIAS}=v{mv.version}")


def predict():
    model = mlflow.pyfunc.load_model(f"models:/{NAME}@{ALIAS}")
    print(f"load_model(models:/{NAME}@{ALIAS}).predict → {model.predict(np.array([[0.0]]))[0]}")


if __name__ == "__main__":
    cmd, *args = sys.argv[1:]
    {"register": register, "alias": alias, "show": show, "predict": predict}[cmd](*args)
