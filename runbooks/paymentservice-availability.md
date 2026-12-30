# Runbook: Paymentservice Availability SLO

## 概要

このRunbookは、`paymentservice` の Availability SLO に対する
Error Budget Burn Rate Alert が発生した際の調査・復旧手順です。

一次調査はDatadogを使用し、Metrics・Traces・Logsを相関させて原因を切り分けます。

---

## 対象アラート

- Alert: `Online Boutique - Paymentservice Availability Fast Burn` / `Slow Burn`
- Service: `paymentservice`
- SLO: `availability`
- Protocol: gRPC
- Page通知: PagerDutyには、お客様への影響をまとめた`Online Boutique - Customer Impact`が届く
- Ticket通知: Terraform変数`ticket_notification`の宛先 (Fast Burn、Slow Burn)。Fast Burnは、`Fast Burn Rate`(エラー率)と`Failed Requests`(直近10分の失敗が4件以上)の両方がAlertのときに届く

---

## 想定される影響

`paymentservice` のgRPCリクエスト失敗率が上昇し、
Checkout処理中の決済が失敗する可能性があります。

主な依存関係:

```text
checkoutservice
      ↓
paymentservice
      ↓
redis-payment
```

---

# 調査手順

## 1. SLOを確認

PagerDutyの`Customer Impact`からRunbookを開き、
Slackに届いたFast Burnで、対象が`paymentservice`であることを確かめます。

Datadogの Service Level Objectives で `paymentservice availability SLO` を確認します。

最初に以下を確認します。

- Status (Availability)
- Error Budget Remaining
- Burn Rate

Error Budgetが急速に消費されている場合は、
ユーザー影響が継続している可能性があります。

---

## 2. Requestの状態を確認

**Metrics → Explorer** を開きます。

1. 指標の行の右端にある `</>` を押す
2. 中身を消して次のクエリを貼り付け、Enterを押す
3. 期間を Past 1 Hour、Displayを Bars にする

```text
sum:istio.mesh.request.count{reporter:source,destination_workload:paymentservice,request_protocol:grpc,kube_namespace:microservices-demo} by {grpc_response_status}.as_count()
```

結果コードごとの件数が表示されます。

| `grpc_response_status` | 意味 |
|---|---|
| `0` | 成功 |
| `3` | 入力の誤り (INVALID_ARGUMENT)。カードの拒否など。SLOの失敗には数えない |
| `4` | 時間切れ (DEADLINE_EXCEEDED) |
| `14` | 接続できない (UNAVAILABLE) |
| その他 | Application Errorなど。Logsで内容を確認する |

Latencyは `paymentservice latency SLO` で、500msを超えたRequestの割合を確認します。

### 切り分けの目安

| 状態 | 疑う対象 |
|---|---|
| Error Ratioのみ上昇 | Application Error / Dependency |
| Latencyのみ上昇 | High Load / Dependency / Network |
| Request Rate急増 + Latency上昇 | Overload |
| Error Ratio + Latency上昇 | paymentservice / Dependency |
| Request Rate急減 | Upstream |

---

## 3. Workload Healthを確認

DatadogのKubernetes Explorerで、Namespace `microservices-demo` の `paymentservice` を確認します。

- Podが全てReadyか
- Alert発生時刻付近でRestartしていないか (Crash、OOM、Probe Failure)
- CPU / Memory Usageが急増していないか

異常がある場合は、`paymentservice` 自体の問題を優先して調査します。

---

## 4. Dependency Healthを確認

同じ画面で、依存先の `redis-payment` を確認します。

- PodがReadyか
- Alert発生時刻付近でRestartしていないか

`paymentservice` が正常で `redis-payment` に異常がある場合は、
Dependency障害としてRedis側を優先して調査します。

---

## 5. Traceを確認

**APM → Traces** を開き、次で検索します (Health Checkを除外)。

```text
service:paymentservice -resource_name:*Health*
```

1. Alert発生時刻付近の `Charge hipstershop.PaymentService` の行をクリックする
2. **Waterfall** タブを開く
3. `checkoutservice` の `PaymentService/Charge` (呼び出し側) と、その下の `paymentservice` の `Charge` (受け側) を比べる

| 呼び出し側 | 受け側 | 疑う対象 |
|---|---|---|
| Error | 正常で速い (数ms) | サービス間の通信経路。受け側の開始が遅れていないかも見る |
| Error | Error、または遅い | paymentservice自体、またはRedis |
| Error | Spanがない | 接続できていない。PodとIstioを確認する |

受け側だけを見ると正常に見えることがあります。必ず呼び出し側と比べてください。

呼び出し側のErrorだけを探す場合:

```text
service:checkoutservice status:error
```

---

## 6. Logsを確認

DatadogのLog Explorerで `kube_namespace:microservices-demo` と対象Podに絞って確認します。

- gRPC Error / Timeout
- Redis Connection Error
- Lock Acquisition Failure / Idempotency Error
- Application Exception

Trace IDが分かる場合は、同じTrace IDのLogsを優先して確認します。

---

# Recent Changeの確認

Alert発生直前に変更が行われていないか、
Argo CD / GitHubのDeployment履歴を確認します。

主な確認対象:

- Application Image
- Kubernetes Manifest
- Helm values
- Application Configuration
- Istio Configuration
- Redis Configuration

Alert発生時刻とDeployment時刻に相関がある場合は、
直近変更によるRegressionを疑います。

---

# Mitigation / Recovery

原因が直近のリリースにある場合は、
GitOpsの手順に従って正常なVersionへRollbackします。

GitをSource of Truthとして復旧し、
Desired Stateと実環境の整合性を維持します。

Dependency障害の場合は、
該当Dependencyの復旧手順またはRunbookに従います。

Platform障害が疑われる場合は、
Platform担当へエスカレーションします。

---

# 復旧確認

Mitigation実施後、Datadogの`paymentservice availability SLO`でSLIの回復を確認します。

確認項目:

- gRPC Error Ratioが正常値へ戻った
- Availabilityが回復した
- Latency SLOが正常化した
- Ready Replicasが100%
- Pod Restartが継続していない
- redis-paymentがReady
- Error Budgetの急速な消費が停止した
- Burn Rate Alertが解消した

Workloadが正常に見えるだけではIncidentをCloseしません。

**SLIが回復し、ユーザー影響が解消したことを確認してからIncidentをCloseします。**

---

# エスカレーション条件

以下の場合はエスカレーションします。

- Error Budgetの急速な消費が継続している
- PagerDuty Alertが解消しない
- Rollback後もSLIが回復しない
- redis-paymentが回復しない
- 複数Serviceで同時にSLO違反が発生している
- Istio / EKS / NetworkなどPlatform側の障害が疑われる
- DatadogのMetrics / Traces / Logsだけでは原因を特定できない

---

# Incident後

重大なIncidentの場合はPostmortemを作成します。

記録項目:

- Incident開始時刻
- Incident終了時刻
- 影響Service / SLO
- ユーザー影響
- Error Budget消費量
- Root Cause
- Mitigation
- Permanent Fix
- Follow-up Action
- Owner

---

# Incident Response Flow

```text
PagerDuty
    ↓
Runbook
    ↓
Datadog SLO
    ↓
Metrics / Workload Health / Dependency Health
    ↓
Trace
    ↓
Logs
    ↓
Root Cause
    ↓
GitOps / Rollback / Escalation
    ↓
DatadogでSLI回復確認
    ↓
Incident Close
