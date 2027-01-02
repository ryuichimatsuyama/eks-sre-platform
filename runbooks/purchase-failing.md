# 公開サイトで購入できない (Purchase Failing)

Datadog Agentが1分ごとに公開サイトで1件購入し、5分間1度も成功しないと通知する。
Podやノードが正常でも、お客様は購入できていない可能性が高い。

## 1. 自分で試す

<https://shop.ryuichi-sre.com> で商品をカートに入れ、注文する。

- 購入できた → 手順2で、失敗した段階と理由を見る。確認の処理だけが失敗していることもある
- 購入できない → 画面のエラーを控えて、手順2へ

## 2. 失敗した段階を見る

Datadogの Metrics Explorer で `online_boutique.purchase.can_complete` を `step` ごとに表示する。値が0の `step` が、失敗した段階。

理由は、確認を実行しているAgentの警告に出る。

```bash
for p in $(kubectl get pod -n datadog -o name | grep datadog-agent-); do
  kubectl exec -n datadog "$p" -c agent -- agent status collector | grep -A 15 "^    purchase "
done
```

| step | 見る場所 |
|---|---|
| `product` | frontend、productcatalogservice |
| `add_to_cart`、`cart` | cartservice、ElastiCache |
| `checkout` | checkoutserviceとpaymentserviceのログ。決済は [paymentservice-availability.md](paymentservice-availability.md) |

## 3. 原因を切り分ける

- **「Customer Impact」も鳴っている** → クラスタの中の障害。Slackの「Fast Burn」で、呼び出しの最も奥のサービスを調べる
- **「Customer Impact」は鳴っていない**
  - 応答コードが403や503で、frontendのログに記録がない → Cloudflareで止まっている。Cloudflareの Security Events を見る
  - 応答コードが422 → 正しい注文まで、入力の誤りとして断っている。直前の変更を疑う
  - 応答コードは200で、文字が見つからない → 画面の変更を疑う。意図した変更なら `argocd/datadog/datadog-agent.yaml` の `purchase.py` を直す

直前にリリースしていれば、調べるより先に戻す。

## 4. 復旧を確認する

`online_boutique.purchase.can_complete` が1に戻り、通知が自動で閉じる。
