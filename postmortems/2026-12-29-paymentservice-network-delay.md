# Postmortem: PaymentService Network Delay (Datadog移行後の検証)

- 発生日: 2026-12-29 (時刻はすべてJST)
- 対象サービス: paymentservice / checkoutservice / frontend
- 種別: Chaos Engineering ([実験ファイル](../chaos/paymentservice-network-delay.yaml))
- 重大度: Page
- ステータス: Resolved (Action Itemsは未完了)

---

## 1. 概要

`checkoutservice → paymentservice` に1秒の遅延を5分間注入し、Datadogへ移行した監視で
「検知 → PagerDuty → Runbook → 自動回復」の流れが動くことを確認した。

検知は約1分で、想定どおり動いた。一方で、調査中に**1回の注文で決済が2回実行される不具合**を発見した。

---

## 2. タイムライン

| 時刻 | 出来事 |
|---|---|
| 01:30ごろ | 実験開始 (実行者の記録) |
| 01:30:18 | 注文がHTTP 500で失敗したTraceを確認 (`0648772aa6c60b25df08fde9a77086a4`) |
| 01:31 | PaymentserviceとCheckoutserviceのAvailability Fast Burnが発火し、PagerDutyに到達 (#79、#80) |
| 01:35ごろ | 実験終了 (設定値の5分から算出) |
| 01:40〜01:41 | 2件とも自動でResolved |
| 01:44 | 同じ2つのアラートが再発火 (#81、#82) |
| 01:49 | 2件とも自動でResolved |

| 指標 | 値 |
|---|---|
| 検知までの時間 | 約1分 |
| 実験終了から最初の回復まで | 約5〜6分 (Burn Rateの短期Window 5分と整合) |
| エラーバジェット消費量 | 未記録 |

---

## 3. 影響

実験中、確認したTraceでは注文がHTTP 500で失敗した。失敗した注文の件数は未集計。

---

## 4. 調査

Trace `0648772aa6c60b25df08fde9a77086a4` の内容:

| Span | 時間 | 結果 |
|---|---|---|
| frontend POST | 404ms | 500 |
| checkoutservice PlaceOrder (1回目) | 202ms | Error |
| checkoutservice PlaceOrder (2回目) | 207ms | Error |
| checkoutservice → PaymentService/Charge (2回目の中) | 165ms | Error |
| paymentservice Charge (受け側) | 7.06ms | 成功 |

- paymentserviceは約7msで正常に処理していた
- 受け側の処理は、呼び出し側の開始から約1秒後に始まった。注入した遅延と一致する
- そのため、原因はpaymentserviceではなく、サービス間の通信経路と判断できる

---

## 5. 根本原因

注入した1秒の遅延が、Istioの `perTryTimeout: 200ms` を超えた。

`frontend → checkoutservice` の1回目が200msで打ち切られ、再試行も同じ理由で失敗した。

---

## 6. 発見した不具合: 失敗した注文で決済が2回実行される

呼び出し側が諦めた後も、決済リクエストはpaymentserviceに届いて成功していた。
実験中は、同じ大きさのTraceに属するChargeが約0.2秒間隔で2件ずつ並んでいた。

`checkoutservice` は、frontendから受け取った `idempotency_key` を決済に渡していない。
PlaceOrderのたびに新しく作る `orderID` を、決済の `IdempotencyKey` に使っている (`src/checkoutservice/main.go`)。

```text
PlaceOrder 1回目 → orderID A → Charge(key=A) → 成功
PlaceOrder 2回目 → orderID B → Charge(key=B) → 成功 (別の決済として扱われる)
frontend         → 500 (利用者には失敗と表示)
```

paymentserviceの重複防止は、キーが異なるため働かない。
実際のサービスであれば、**注文は失敗したのに2回請求される**。

コードとTraceに基づく判断であり、paymentserviceのログでの取引IDの照合は未実施。

---

## 7. 未解明: 01:44の再発火

実験終了から約9分後に再発火した。原因は特定できていない。考えられるもの:

- リクエストが少なく、少数の失敗でも短期Windowのエラー率がしきい値 (1.68%) を超えた。
  長期Windowには実験中の失敗が残っていたため、短期側だけで再発火する状態だった
- 実験が再度実行された

---

## 8. うまくいったこと

- 約1分で検知し、PagerDutyに到達した
- アラートが自動で解決された
- Traceで、サービス内部の問題と通信経路の問題を切り分けられた

## 9. うまくいかなかったこと

- Runbookの手順2と5は画面の操作方法がなく、調査が止まった → 改訂済み
- 1つの原因で2件のインシデントが作られた
- エラーバジェットの消費量を記録していなかった

---

## 10. Action Items

| 優先度 | Action | Owner | Status |
|---|---|---|---|
| 高 | 決済の `IdempotencyKey` に、frontendから受け取ったキーを使う | 未定 | 修正・単体テスト済み (未デプロイ) |
| 高 | 利用者が注文ボタンを押し直した場合の二重決済を防ぐ (frontendは送信のたびに新しいキーを作る) | 未定 | Open |
| 高 | 決済成功後に注文が失敗した場合の扱い (取消、または注文の再開) を決める | 未定 | Open |
| 中 | 01:44の再発火の原因を調べ、必要ならしきい値や最小リクエスト数を見直す | 未定 | Open |
| 中 | 修正後に同じ実験を行い、決済が1回だけになることを確認する | 未定 | Open |
| 低 | 同じ原因のアラートをPagerDutyで1件にまとめる | 未定 | Open |
| - | Runbookの手順2と5に操作方法と読み方を追加 | - | Completed |
