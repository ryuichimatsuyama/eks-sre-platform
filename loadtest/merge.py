"""複数のPodの結果 (RESULTの行) を標準入力から読み、段ごとに合わせて表示する。"""
import json
import sys
import time

stages = {}
for line in sys.stdin:
    if "RESULT {" in line:
        r = json.loads(line[line.index("{"):])
        stages.setdefault(r["stage"], []).append(r)

for _, pods in sorted(stages.items()):
    hist, bad = {}, {}
    for p in pods:
        for k, v in p["hist"].items():
            hist[int(k)] = hist.get(int(k), 0) + v
        for k, v in p["bad"].items():
            bad[k] = bad.get(k, 0) + v
    total = sum(hist.values())

    def percentile(q):
        seen = 0
        for k in sorted(hist):
            seen += hist[k]
            if seen > total * q:
                return k / 100
        return max(hist) / 100

    print(f"{time.strftime('%H:%M:%S', time.gmtime(pods[0]['begin'] + 32400))} 目標{pods[0]['rate']:5d}/秒 "
          f"返事{sum(sum(p['hist'].values()) / p['span'] for p in pods):7.1f}/秒 失敗{100 * sum(bad.values()) / total:5.2f}% "
          f"中央{percentile(.5):.2f} 95%{percentile(.95):.2f} 99%{percentile(.99):.2f} "
          f"注文{sum(p['orders'] for p in pods)} Pod{len(pods)} 失敗の内訳{bad}")
