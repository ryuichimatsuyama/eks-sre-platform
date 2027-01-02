# Unrecorded Charge

paymentserviceが決済したのに、その結果をDynamoDBに残せなかったときに通知する。同じ注文がもう一度決済され、**お客様に二重に請求した疑い**がある。1件でも通知する。

このデモの決済は模擬で、実際の請求は起きない。本物の決済サービスにつなぐときは、`idempotency_key` を決済サービスにも渡し、相手側でも重複を防ぐ。

## 1. 対象を調べる

Datadogのログで `"Charge is not recorded"` を検索する。1行が1件の決済。

```
Charge is not recorded: <idempotency_key> transaction_id=<記録されなかった決済>
```

## 2. 二重請求かを確かめる

```bash
aws dynamodb get-item --table-name ex-terraform-orders --consistent-read \
  --key '{"pk":{"S":"payment#<idempotency_key>"}}' --query 'Item.charge_result.S'
```

| 結果 | 意味 | 対応 |
|---|---|---|
| 別の `transaction_id` | 二重に請求した | ログの `transaction_id` を、決済サービスで返金する |
| ログと同じ `transaction_id` | 書き込みの返事だけが失われた。記録はある | 不要 |
| `null` | 請求したが、注文は決済済みになっていない | 注文が後で完了しないかを10分待ち、変わらなければ返金する |

`PaymentService.Refund` は使わない。注文ごとに1回の返金しか記録できず、正しい方の決済を返金したことになる。

## 3. 原因を調べる

- 1件だけ: 決済中にPodが止まったか、CPU不足で5秒のロックの期限が切れた。同じ時刻のノードのCPUと、Podの入れ替えを見る
- 続けて出る: DynamoDBに書き込めていない。`paymentservice` のログと、表の書き込みの上限 (`ThrottledRequests`) を見る

## 見つけられないもの

決済した直後に、ログも出せずにPodが強制終了した場合は、通知されない。
