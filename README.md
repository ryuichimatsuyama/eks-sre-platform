# SRE Platform on Amazon EKS
Amazon EKS上に構築した、Production運用を想定したSRE / DevOpsプラットフォームです。

Google Online Boutiqueの[fork](https://github.com/ryuichimatsuyama/microservices-demo)をWorkloadとして利用し、Infrastructure Provisioning、CI/CD、GitOps、Progressive Delivery、Observability、SLO-based Alerting、Incident ResponseまでをEnd-to-Endで実装しています。

---

## Architecture

### CI/CD & GitOps
```mermaid
flowchart TB

    APP_PR["Application PR<br/>Source Validation"]
    CI["GitHub Actions<br/>Build / Test / Trivy / E2E"]
    MAIN["GitHub<br/>main"]
    BUILD["GitHub Actions<br/>Build / Push"]
    GHCR["GHCR<br/>Container Images"]
    RENOVATE["Renovate<br/>Artifact Promotion"]
    RELEASE_PR["Renovate PR<br/>Artifact Validation"]

    APPSET["ApplicationSet<br/>PR Environments"]
    ARGO["Argo CD<br/>GitOps Controller"]

    PREVIEW["PR Environment"]
    STABLE["Stable Environment"]

    APP_PR -->|Trigger| CI
    CI -->|Required Checks| APP_PR
    APP_PR -->|Merge| MAIN

    MAIN --> BUILD
    BUILD -->|Push Image| GHCR
    GHCR --> RENOVATE
    RENOVATE -->|Image Tag Update| RELEASE_PR
    RELEASE_PR -->|Merge| MAIN

    APP_PR -->|PR Desired State| APPSET
    RELEASE_PR -->|Release Desired State| APPSET
    APPSET -->|Generate| PREVIEW

    MAIN -->|Stable Desired State| ARGO
    ARGO -->|Reconcile| STABLE
```

### Infrastructure & Runtime
```mermaid
flowchart TB

    USER["Users"]
    CF["Cloudflare<br/>WAF / Rate Limiting"]

    subgraph IAC["Infrastructure as Code"]
        TF["Terraform"]
        AWS_IAC["AWS<br/>VPC / EKS / IAM"]
        PLATFORM["Platform Services<br/>GitHub / Cloudflare / PagerDuty"]

        TF --> AWS_IAC
        TF --> PLATFORM
    end

    subgraph AWS["AWS — ap-northeast-1"]
        subgraph VPC["VPC — 10.0.0.0/16"]
            SUBNETS["Private Subnets<br/>3 Availability Zones"]

            subgraph EKS["Amazon EKS"]
                ARGO["Argo CD"]
                TUNNEL["cloudflared"]
                ISTIO["Istio"]
                ROLLOUTS["Argo Rollouts"]
                APP["Online Boutique<br/>11 Microservices"]

                ARGO --> APP
                ROLLOUTS -->|Canary| APP
                ISTIO -->|Traffic Split| APP
            end
        end
    end

    TF --> AWS_IAC
    AWS_IAC -.->|Provision| SUBNETS
    AWS_IAC -.->|Bootstrap| ARGO

    USER -->|HTTPS| CF
    TUNNEL -->|Outbound Tunnel| CF
    CF -.->|Request| TUNNEL
    TUNNEL -->|Origin Traffic| APP
```

### Observability & Reliability
```mermaid
flowchart TB

    APP["Online Boutique<br/>11 Microservices"]

    OTEL["OpenTelemetry Collector<br/>Traces / App Metrics"]
    AGENT["Datadog Agent<br/>Istio Metrics / Logs / HTTP Check"]
    DD["Datadog<br/>SLO / Burn Rate / APM / Logs"]
    PD["PagerDuty<br/>Incident Management"]

    APP -->|OTLP| OTEL
    APP -->|Istio Metrics / Logs| AGENT

    OTEL --> DD
    AGENT --> DD

    DD -->|Customer Impact / Endpoint Down| PD
```

---

## Components

| Component | Role | Implementation |
|---|---|---|
| **Amazon EKS** | Kubernetes Platform | Online BoutiqueとSRE Platform Componentsを実行。VPC内の3 Availability Zonesに配置したPrivate Subnetを利用 |
| **Terraform** | Infrastructure & Configuration as Code | AWS / GitHub / Cloudflare / PagerDutyをCodeとして管理し、Argo CDを初期Bootstrap |
| **GitHub** | Source of Truth | Application Code / Kubernetes Desired State / Pull Requestを管理 |
| **GitHub Actions** | CI / Change Validation | Build・Test・Trivy Scan・Manifest Validationを実行し、PR Environment上でHealth Check / E2Eを実施 |
| **GHCR** | Container Registry | PR ImageおよびRelease Imageを保存 |
| **Renovate** | Artifact Promotion | 新しいRelease Imageを検出し、各Microserviceを同一Release Tagへ更新するPromotion PRを作成 |
| **Argo CD** | GitOps | GitをSource of TruthとしてKubernetes Desired Stateを継続的にReconcileし、Configuration Driftを検出・修正 |
| **ApplicationSet** | PR Environments | Application PR / Renovate PRごとにPR Environmentを生成し、各PRのrevisionをデプロイ |
| **Argo Rollouts** | Progressive Delivery | Canaryを`20% → 50% → 100%`で段階的にRelease。DatadogのMetricsをAnalysisRunで評価し、基準未達時にRolloutをAbort。待機中も失敗を監視し、2件で元のVersionに戻す |
| **Istio** | Service Mesh | カナリアリリースのトラフィック分割 / メトリクス収集 |
| **Datadog Agent** | Metrics / Logs | Istio sidecarのRequest MetricsとContainer Logsを収集。公開URLをHTTP Checkで監視し、1分ごとに実際の購入も試す |
| **Datadog SLO / Monitor** | SLO | Terraform(`terraform/datadog`)でAvailability `99.9%` / Latency `99% < 500ms`のSLOとMulti-window Burn Rate Alertを定義 |
| **OpenTelemetry Collector** | Telemetry | Application TelemetryをDatadogへ転送 |
| **PagerDuty** | Incident Management | お客様への影響(`Customer Impact`)、外形監視、公開サイトでの購入の失敗(`Purchase Failing`)をインシデント化し、オンコール担当者へ通知 |
| **Falco** | Runtime Security | Container内の不審な動作(Shellの起動、機密Fileの読み取りなど)を検知し、FalcosidekickでSlackへ通知 |
| **Trivy** | Security | CIでContainer Imageの脆弱性Scanを実行 |
| **Cloudflare Tunnel** | External Access | EKS内の`cloudflared`からCloudflareへOutbound Tunnelを確立し、Applicationを公開 |
| **Cloudflare WAF / Rate Limiting** | Edge Security | External RequestをEdgeで検査し、不正Requestや過剰Requestを制御 |


---

## Datadogのセットアップ

1. `terraform/`もHCP Terraformで適用する(ワークスペース`eks-platform`)。AWSへは、`terraform/bootstrap`で作ったロールにOIDCで入る。変数`datadog_api_key`と`datadog_app_key`に、DatadogのAPI KeyとApplication KeyをSensitiveで登録する。Agent、Collector、Canary分析用のSecretが作成される
2. DatadogでPagerDuty Integrationを一度だけInstallする。通知先`@pagerduty-online-boutique`とキーは`terraform/`が登録する。手動で登録した同名のServiceがある場合は、適用前に削除する
3. `terraform/datadog/`はHCP Terraformで適用する。ワークスペース`datadog`に、環境変数`DD_API_KEY`と`DD_APP_KEY`、Terraform変数`slack_webhook_url`をSensitiveで登録する。`datadog`ブランチへのpushでplanが動き、画面で承認するとapplyされる
4. PagerDutyには、`frontend`か`checkoutservice`のFast Burnをまとめた`Customer Impact`、外形監視のアラート、公開サイトでの購入が5回続けて失敗したときの`Purchase Failing`が届く。サービスごとのFast BurnとSlow Burn、10分たっても完了も返金もできない注文(`Stuck Orders`)、記録できなかった決済(二重請求の疑い、`Unrecorded Charge`)はSlackに届く。Fast Burnは、エラー率に加えて直近10分の失敗が4件(`min_bad_events`)以上のときだけ発火する。Slackの宛先を変える場合は`ticket_notification`を設定する
