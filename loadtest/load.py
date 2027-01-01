"""サイトへの要求を段階的に増やし、段ごとの速さと失敗を表示する。

決めた数の要求を時間どおりに出す。返事が遅くても出す数を減らさないので、混雑を見逃さない。
失敗か遅れが限度を超えたら、残りの段を行わずに止まる。
複数のPodで動かすときは、PODSで等分し、START_ATにそろって始める。段ごとの結果はmerge.pyで合わせる。
"""
import json
import os
import queue
import random
import sys
import threading
import time
import uuid
from multiprocessing import get_context

import requests

# 読み取り専用のPodでも動くよう、一時ファイルを使わない方式で分ける
MP = get_context("fork")
BASE = os.environ.get("BASE", "http://frontend.microservices-demo:80")
STAGES = [int(x) for x in os.environ.get("STAGES", "25,50,100,200,400").split(",")]
PODS = int(os.environ.get("PODS", "1"))
SECONDS = int(os.environ.get("STAGE_SECONDS", "60"))
WARMUP = min(15, SECONDS // 3)  # 増えている途中は集計しない
MAX_FAIL, MAX_P95 = 0.05, 3.0
WORKERS, THREADS = int(os.environ.get("WORKERS", "4")), int(os.environ.get("THREADS", "150"))
PRODUCTS = ["0PUK6V6EV0", "1YMWWN1N4O", "2ZYFJ3GM2N", "66VCHSJNUP", "6E92ZMYYFZ",
            "9SIQT8TOJO", "L9ECAV7KIM", "LS4PSXUNUM", "OLJCESPC7Z"]
CARD = {"email": "loadtest@example.com", "street_address": "1 Test St", "zip_code": "10001",
        "city": "Test", "state": "NY", "country": "US", "credit_card_number": "4432801561520454",
        "credit_card_expiration_month": "1", "credit_card_expiration_year": "2039", "credit_card_cvv": "672"}


def request(s, kind):
    product = random.choice(PRODUCTS)
    if kind == "home":
        return s.get(BASE + "/", timeout=10)
    if kind == "product":
        return s.get(f"{BASE}/product/{product}", timeout=10)
    if kind == "add":
        return s.post(BASE + "/cart", data={"product_id": product, "quantity": 1}, timeout=10, allow_redirects=False)
    if kind == "cart":
        return s.get(BASE + "/cart", timeout=10)
    return s.post(BASE + "/cart/checkout", data={**CARD, "idempotency_key": str(uuid.uuid4())}, timeout=10)


def visitor(jobs, out):
    while True:
        s = requests.Session()  # 新しいお客様。接続も作り直すので、増えたPodにも届く
        added = False
        for _ in range(20):
            due = jobs.get()
            if due is None:
                return
            kind = random.choices(["home", "product", "add", "cart", "order"], [20, 50, 12, 13, 5])[0]
            if kind == "order" and not added:
                kind = "add"
            try:
                ok = request(s, kind).status_code < 400
            except requests.RequestException:
                ok = False
            added = (added or kind == "add") and kind != "order"
            # 出す予定だった時刻から測る。送る側で待たされた時間も含む
            out.put((due, kind, ok, time.time() - due))


def worker(start, out):
    jobs, local = queue.Queue(), queue.Queue()
    threads = [threading.Thread(target=visitor, args=(jobs, local), daemon=True) for _ in range(THREADS)]
    for t in threads:
        t.start()

    def forward():
        while True:
            time.sleep(0.5)
            batch = []
            while not local.empty():
                batch.append(local.get())
            if batch:
                out.put(batch)
    threading.Thread(target=forward, daemon=True).start()

    at = start
    for rate in STAGES:
        end = at + SECONDS
        while at < end:
            time.sleep(max(0, at - time.time()))
            jobs.put(at)
            at += WORKERS * PODS / rate
    time.sleep(12)


def percentile(values, p):
    return values[min(len(values) - 1, int(len(values) * p))]


def main():
    out, start = MP.Queue(), float(os.environ.get("START_AT") or time.time() + 3)
    if start < time.time():
        sys.exit("開始の時刻を過ぎている")
    workers = [MP.Process(target=worker, args=(start + i * 0.01, out), daemon=True) for i in range(WORKERS)]
    for w in workers:
        w.start()
    rows, stopped = [], False

    def drain(until):
        while time.time() < until:
            try:
                rows.extend(out.get(timeout=0.5))
            except queue.Empty:
                pass

    for i, rate in enumerate(STAGES):
        begin, end = start + i * SECONDS, start + (i + 1) * SECONDS
        while time.time() < end:
            drain(min(end, time.time() + 5))
            recent = [r for r in rows if r[0] > time.time() - 15]
            if len(recent) > 200 and time.time() > begin + WARMUP:
                late = sorted(r[3] for r in recent)
                fail = sum(not r[2] for r in recent) / len(recent)
                if fail > MAX_FAIL or percentile(late, 0.95) > MAX_P95:
                    stopped = True
                    break
        if not stopped:
            drain(time.time() + 3)
        x = [r for r in rows if begin + WARMUP <= r[0] < end]
        if x:
            late = sorted(r[3] for r in x)
            bad = {}
            for r in x:
                if not r[2]:
                    bad[r[1]] = bad.get(r[1], 0) + 1
            span = min(end, time.time()) - begin - WARMUP
            print(f"{time.strftime('%H:%M:%S', time.gmtime(begin + 32400))} 目標{rate:4d}/秒 返事{len(x) / span:6.1f}/秒 "
                  f"失敗{100 * sum(bad.values()) / len(x):5.2f}% 中央{percentile(late, .5):.3f} 95%{percentile(late, .95):.3f} "
                  f"99%{percentile(late, .99):.3f} 注文{sum(r[1] == 'order' for r in x)} 失敗の内訳{bad}", flush=True)
        if x and PODS > 1:
            # 0.01秒ごとの件数。Podをまたいで正しい95%値を出すため
            hist = {}
            for r in x:
                hist[int(r[3] * 100)] = hist.get(int(r[3] * 100), 0) + 1
            print("RESULT " + json.dumps({"stage": i, "rate": rate, "begin": begin, "span": span, "bad": bad, "hist": hist,
                                          "orders": sum(r[1] == "order" for r in x)}), flush=True)
        if stopped:
            print(f"限度を超えたので中止 (失敗{MAX_FAIL:.0%}か、95%値{MAX_P95}秒)", flush=True)
            break
    for w in workers:
        w.terminate()
    sys.exit(0)


main()
