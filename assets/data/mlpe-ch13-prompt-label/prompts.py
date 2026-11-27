"""프롬프트 label-demo 등록과 production label 이동. 호스트 가상환경이나 관찰용 파드에서 돌린다.

    python prompts.py register    v1(production), v2, v3 등록(이미 있으면 건너뜀)
    python prompts.py current     캐시를 끄고 production이 가리키는 버전을 조회
    python prompts.py move <N>    production을 vN으로 옮기고 이동 시각(epoch)을 찍는다
    python prompts.py labels      버전별 label

앱 파드 안에서는 move를 돌리지 않는다. update_prompt는 호출한 프로세스의 캐시를 지운다.
"""
import sys
import time

from langfuse import Langfuse

NAME = "label-demo"
lf = Langfuse()


def register():
    try:
        lf.get_prompt(NAME, version=3, cache_ttl_seconds=0)
        print("이미 v1~v3가 있어 건너뜀")
        return
    except Exception:
        pass
    for n in (1, 2, 3):
        p = lf.create_prompt(name=NAME, type="text", prompt=f"label-demo v{n}: 버전 {n} 프롬프트",
                             labels=["production"] if n == 1 else [])
        print(f"등록 v{p.version}")


def current():
    print(f"production=v{lf.get_prompt(NAME, label='production', cache_ttl_seconds=0).version}")


def move(n):
    m0 = time.time()
    lf.update_prompt(name=NAME, version=int(n), new_labels=["production"])
    print(f"move production→v{n} start={m0:.3f} end={time.time():.3f}")


def labels():
    for n in (1, 2, 3):
        p = lf.get_prompt(NAME, version=n, cache_ttl_seconds=0)
        print(f"v{n} labels={p.labels}")


if __name__ == "__main__":
    cmd, *args = sys.argv[1:]
    {"register": register, "current": current, "move": move, "labels": labels}[cmd](*args)
