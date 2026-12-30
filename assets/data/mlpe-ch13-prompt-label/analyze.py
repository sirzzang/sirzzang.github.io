"""앱 로그로 label 이동마다 파드별 전환을 판정한다(호스트, 표준 라이브러리만).

    python analyze.py <앱 로그> <결과 파일>

결과 파일의 "move production→vN start=.. end=.." 줄을 이동 시각 M(end)으로 쓴다. 앱 로그의 요청 줄(JSON)에는
호출 전 캐시 만료 경계(exp_before), 만료 여부(stale), 호출 뒤 만료 경계(exp_after)가 있다. 파드마다
  - M 뒤에 만료로 판정되어 갱신을 건 첫 요청(trigger)
  - 그 갱신이 캐시에 쓰인 뒤(exp_after가 바뀐 뒤) 첫 요청(first_new)
  - M 뒤 마지막 옛 버전 응답(last_old)
을 찾아, 규칙 "trigger 전까지와 trigger 자신은 옛 버전, 갱신이 쓰인 뒤부터 새 버전"을 확인한다.
캐시가 빈 컨테이너(exp_before=None)의 첫 요청은 동기 조회라 바로 새 버전이어야 한다.
fallback 응답(Langfuse에 닿지 못해 코드 안 문구로 답한 것)은 판정에서 빼고 건수만 센다.
"""
import json
import re
import sys
from collections import defaultdict

log_path, res_path = sys.argv[1:3]
reqs = defaultdict(list)
for line in open(log_path):
    if " req {" in line:
        r = json.loads(line.split(" req ", 1)[1])
        reqs[r["pod"][-5:]].append(r)
for v in reqs.values():
    v.sort(key=lambda r: r["t"])
res = open(res_path).read()
t0 = float(res.split("epoch=")[1].split()[0])
moves = [(float(m.group(2)), int(m.group(1))) for m in re.finditer(r"move production→v(\d+) start=[\d.]+ end=([\d.]+)", res)]


def f(t):
    return f"{t - t0:+.1f}"


for i, (M, new) in enumerate(moves):
    end = moves[i + 1][0] if i + 1 < len(moves) else float("inf")
    print(f"\n## 이동 {i + 1}: production→v{new}, M=t0{f(M)}")
    switch = []
    for pod, rs in sorted(reqs.items()):
        allwin = [r for r in rs if M < r["t"] < end]
        win = [r for r in allwin if not r["is_fallback"]]  # fallback(version 0)은 옛 버전도 새 버전도 아니라 따로 센다
        if not allwin:
            print(f"  {pod}: 이동 뒤 요청 없음")
            continue
        old = [r for r in win if r["version"] != new]
        trig = next((r for r in win if r["stale"] or r["exp_before"] is None), None)
        first_new = next((r for r in win if r["version"] == new), None)
        last_old = old[-1] if old else None
        ok = True
        if first_new:
            ok &= all(r["version"] == new for r in win if r["t"] >= first_new["t"])  # 한 번 바뀌면 되돌아가지 않는다
            if trig and trig["exp_before"] is not None:
                ok &= trig["version"] != new and first_new["t"] > trig["t"]  # 갱신을 건 요청은 옛 값을 받는다
            elif trig:
                ok &= first_new is trig  # 캐시가 빈 컨테이너는 첫 요청이 바로 새 버전
        parts = [f"요청 {len(allwin)}건"]
        if trig:
            kind = "캐시 없음(동기 조회)" if trig["exp_before"] is None else f"만료 판정(경계 E={trig['exp_before']}, 요청-E={trig['t'] - trig['exp_before']:.1f}s)"
            parts.append(f"trigger t0{f(trig['t'])} v{trig['version']} {kind}")
        if last_old:
            parts.append(f"마지막 옛 버전 M{last_old['t'] - M:+.1f}s")
        if first_new:
            parts.append(f"첫 새 버전 M{first_new['t'] - M:+.1f}s (exp_after={first_new['exp_after']})")
            switch.append(first_new["t"] - M)
        fb = sum(1 for r in allwin if r["is_fallback"])
        if fb:
            parts.append(f"fallback {fb}건")
        parts.append("규칙 일치" if ok else "규칙 위반")
        print(f"  {pod}: " + ", ".join(parts))
    if switch:
        print(f"  파드별 전환(이동 뒤 첫 새 버전): {', '.join(f'{s:.1f}s' for s in switch)}; "
              f"버전이 섞인 구간 약 {max(switch) - min(switch):.1f}초(가장 이른 전환 ~ 가장 늦은 전환)")
