################################################################################
# 非緊急通知 (Slow Burn) の宛先
################################################################################

resource "datadog_webhook" "slack" {
  name      = "online-boutique-slack"
  url       = var.slack_webhook_url
  encode_as = "json"

  # $で始まる名前は、Datadogが送信時に置き換える
  payload = jsonencode({
    text = "*$EVENT_TITLE*\n$TEXT_ONLY_MSG\n$LINK"
  })
}

locals {
  ticket_notification = var.ticket_notification != "" ? var.ticket_notification : "@webhook-${datadog_webhook.slack.name}"
}

module "service_observability" {
  source = "../modules/datadog"

  for_each = var.services

  service_name = each.key
  slo_name     = "${each.key} HTTP availability SLO"
  alert_name   = "${title(each.key)} Availability"
  objective    = each.value.availability_target
  timeframe    = each.value.timeframe

  query1 = format(
    "count:%s{service:%s , ! %s}.as_count()",
    each.value.metric_name, each.key, each.value.error_filter
  )
  query2 = format(
    "count:%s{service:%s , %s}.as_count()",
    each.value.metric_name, each.key, each.value.error_filter
  )

  fast_burn_threshold    = each.value.burn_rate_threshold
  slow_burn_threshold    = var.slow_burn_threshold
  min_bad_events         = var.min_bad_events
  ticket_notification    = local.ticket_notification
  create_deployment_gate = true
}

################################################################################
# Istio sidecarのMetricsによるSLO (旧Slothと同じSLI)
################################################################################

locals {
  mesh_scope = {
    for name, s in var.mesh_services : name => join(",", [
      "reporter:${s.reporter}",
      "destination_workload:${name}",
      "request_protocol:${s.protocol}",
      "kube_namespace:${var.app_namespace}",
    ])
  }

  mesh_availability_slos = {
    for name, s in var.mesh_services : "${name}-availability" => {
      service   = name
      kind      = "Availability"
      objective = s.availability_objective
      # 3 (INVALID_ARGUMENT、カードの拒否など) と5 (NOT_FOUND、存在しない商品) は入力の誤りなので、失敗に数えない
      query1             = "sum:istio.mesh.request.count{${local.mesh_scope[name]},grpc_response_status:0}.as_count()"
      query2             = "sum:istio.mesh.request.count{${local.mesh_scope[name]},!grpc_response_status:0,!grpc_response_status:3,!grpc_response_status:5}.as_count()"
      bad_events_formula = "query2"
      runbook_url        = s.availability_runbook_url
    } if s.availability_enabled
  }

  mesh_latency_slos = {
    for name, s in var.mesh_services : "${name}-latency" => {
      service   = name
      kind      = "Latency"
      objective = s.latency_objective
      # Bucketは累積値なので、upper_boundがしきい値のものがgoodイベントの総数になる
      query1             = "sum:istio.mesh.request.duration.milliseconds.bucket{${local.mesh_scope[name]},upper_bound:${s.latency_threshold_ms}}.as_count()"
      query2             = "sum:istio.mesh.request.duration.milliseconds.count{${local.mesh_scope[name]}}.as_count()"
      bad_events_formula = "query2 - query1"
      runbook_url        = ""
    }
  }
}

module "mesh_observability" {
  source = "../modules/datadog"

  for_each = merge(local.mesh_availability_slos, local.mesh_latency_slos)

  service_name = each.value.service
  slo_name     = "${each.value.service} ${lower(each.value.kind)} SLO"
  alert_name   = "${title(each.value.service)} ${each.value.kind}"
  objective    = each.value.objective
  timeframe    = var.mesh_timeframe

  query1             = each.value.query1
  query2             = each.value.query2
  bad_events_formula = each.value.bad_events_formula

  fast_burn_threshold = var.fast_burn_threshold
  slow_burn_threshold = var.slow_burn_threshold
  min_bad_events      = var.min_bad_events
  ticket_notification = local.ticket_notification
  runbook_url         = each.value.runbook_url
}

################################################################################
# お客様への影響: 即時対応(PagerDuty)
################################################################################

# 決済や配送などの障害は、注文の失敗か遅れとして現れる。サービスごとに緊急通知すると
# 同じ原因で何件も届くため、お客様に近い2つのサービスだけを見て、1件にまとめる
resource "datadog_monitor" "customer_impact" {
  name = "Online Boutique - Customer Impact"
  type = "composite"

  query = join(" || ", [
    module.service_observability["frontend"].fast_burn_condition,
    module.mesh_observability["frontend-latency"].fast_burn_condition,
    module.mesh_observability["checkoutservice-availability"].fast_burn_condition,
    module.mesh_observability["checkoutservice-latency"].fast_burn_condition,
  ])

  message = <<-EOT
    Customers are seeing failed or slow requests on the storefront or at checkout.

    Slack has a "Fast Burn" alert for each affected service. The service deepest in the call chain is usually the cause.

    Runbook (paymentservice): ${var.mesh_services["paymentservice"].availability_runbook_url}

    ${var.page_notification}
  EOT
}

################################################################################
# 監視の元データの欠け: 営業時間内に対応(チケット扱い)
################################################################################

# frontendの送る件数が届かないと、可用性の監視は失敗に気付けず、OKのまま黙る。
# Istioが数えた件数と比べる。クラスタがない間は、分母がないので通知しない
resource "datadog_monitor" "frontend_metrics_missing" {
  name = "Online Boutique - Frontend Metrics Missing"
  type = "query alert"

  query = "sum(last_1h):default_zero(count:${var.services["frontend"].metric_name}{service:frontend}.as_count()) / sum:istio.mesh.request.count{${local.mesh_scope["frontend"]}}.as_count() < 0.5"

  monitor_thresholds {
    critical = 0.5
  }

  require_full_window = false

  message = <<-EOT
    Datadog receives less than half of the requests that frontend handles. The frontend availability alerts may miss an outage.

    Check the metrics pipeline: frontend -> opentelemetrycollector -> Datadog.

    ${local.ticket_notification}
  EOT
}

################################################################################
# 完了も返金もできない注文: 営業時間内に対応(チケット扱い)
################################################################################

# 決済済みの注文は自動で完了か返金に進む。10分たっても進まないと、checkoutserviceが
# 再試行のたびにこのエラーを出す。1件だけの場合は、エラー率のアラートでは気づけない
resource "datadog_monitor" "stuck_orders" {
  name = "Online Boutique - Stuck Orders"
  type = "log alert"

  query = "logs(\"kube_namespace:${var.app_namespace} \\\"order is stuck\\\"\").index(\"*\").rollup(\"count\").last(\"5m\") > 0"

  monitor_thresholds {
    critical = 0
  }

  message = <<-EOT
    An order has been neither completed nor refunded for 10 minutes. The customer may have been charged.

    Search the logs for "order is stuck" and "[recovery]". The warnings after it show which service is failing.
    Recovery retries every minute and finishes the order once that service is back. It does not refund until shippingservice confirms that the order was not shipped.

    ${local.ticket_notification}
  EOT
}

################################################################################
# 記録できなかった決済 (二重請求の疑い): 営業時間内に対応(チケット扱い)
################################################################################

# 決済したのに結果を残せないと、次の試行がもう一度決済する。注文は正常に完了するので、
# エラー率や購入の監視では気づけない。1件でも通知する
resource "datadog_monitor" "unrecorded_charge" {
  name = "Online Boutique - Unrecorded Charge"
  type = "log alert"

  query = "logs(\"kube_namespace:${var.app_namespace} \\\"Charge is not recorded\\\"\").index(\"*\").rollup(\"count\").last(\"5m\") > 0"

  monitor_thresholds {
    critical = 0
  }

  message = <<-EOT
    paymentservice charged a card but could not record the charge. The customer may have been charged twice for one order.

    Search the logs for "Charge is not recorded". Each line has the idempotency key and the transaction ID of the extra charge.

    Runbook: https://github.com/ryuichimatsuyama/eks-sre-platform/blob/datadog/runbooks/unrecorded-charge.md

    ${local.ticket_notification}
  EOT
}

################################################################################
# 接続制限による拒否: 営業時間内に対応(チケット扱い)
################################################################################

# サービス間の正規の通信は、すべてgRPCとして記録される。AuthorizationPolicyに拒否された
# 通信は、gRPCで呼んでも request_protocol:http、応答コード200と記録されるため、403だけを
# 数えると見落とす。frontendは公開サイトで、誰でも開けるので除く
resource "datadog_monitor" "denied_connections" {
  name = "Online Boutique - Denied Connections"
  type = "metric alert"

  query = join("", [
    "sum(last_5m):sum:istio.mesh.request.count{",
    "reporter:destination AND kube_namespace:${var.app_namespace} AND NOT destination_workload:frontend",
    " AND (request_protocol:http OR grpc_response_status:7)",
    "} by {source_workload,destination_workload}.as_count() > 0",
  ])

  monitor_thresholds {
    critical = 0
  }

  require_full_window = false
  # 呼び出し元のPodがなくなると記録も止まるため、1時間で自動的に閉じる
  timeout_h = 1

  message = <<-EOT
    {{source_workload.name}} called {{destination_workload.name}}, and the call was denied or was not gRPC.

    - If a service was recently changed to make this call, add it to the AuthorizationPolicy of {{destination_workload.name}} in the microservices-demo Helm chart.
    - Otherwise, treat {{source_workload.name}} as possibly compromised. "unknown" means the caller is outside the mesh.

    ${local.ticket_notification}
  EOT
}

################################################################################
# 外形監視 (argocd/datadog/datadog-agent.yaml のhttp_check)
################################################################################

resource "datadog_service_level_objective" "external" {
  name = "online-boutique external availability SLO"
  type = "time_slice"

  sli_specification {
    time_slice {
      query {
        formula {
          formula_expression = "query1"
        }
        query {
          metric_query {
            name  = "query1"
            query = "min:network.http.can_connect{instance:${var.external_check_name}}"
          }
        }
      }
      comparator             = ">="
      threshold              = 1
      query_interval_seconds = 60
    }
  }

  thresholds {
    timeframe = var.mesh_timeframe
    target    = var.external_objective
  }
}

# データ欠損でも通知する。AgentやClusterごと止まった場合も、ここで検知できる
resource "datadog_monitor" "external_down" {
  name = "Online Boutique - External Endpoint Down"
  type = "metric alert"

  query = "max(last_5m):max:network.http.can_connect{instance:${var.external_check_name}} < 1"

  monitor_thresholds {
    critical = 1
  }

  notify_no_data    = true
  no_data_timeframe = 10

  message = <<-EOT
    The public endpoint has been unreachable for 5 minutes, or the check stopped reporting for 10 minutes.

    No data means the Datadog Agent or the whole cluster may be down.

    ${var.page_notification}
  EOT
}

################################################################################
# 公開サイトでの購入 (argocd/datadog/datadog-agent.yaml のpurchase_check): 即時対応(PagerDuty)
################################################################################

# エラー率だけでは、次の症状に気づけない。お客様と同じ経路で1分ごとに購入し、続けて失敗したら通知する
# - Cloudflareなど、クラスタの外側の問題で、購入だけができない
# - 正しい注文まで、入力の誤り (INVALID_ARGUMENT、SLOでは失敗に数えない) として断る
# - 応答は成功でも、注文の完了画面になっていない
resource "datadog_monitor" "purchase_failing" {
  name = "Online Boutique - Purchase Failing"
  type = "service check"

  # 1分ごとの結果が5回続けて失敗したら通知し、1回成功したら閉じる
  query = "\"online_boutique.purchase\".over(\"instance:public-site\").by(\"instance\").last(6).count_by_status()"

  monitor_thresholds {
    critical = 5
    warning  = 5
    ok       = 1
  }

  # トップページにつながらない間は記録されない。その緊急通知はexternal_downが行う
  notify_no_data    = true
  no_data_timeframe = 15

  message = <<-EOT
    {{#is_alert}}
    Five test purchases in a row have failed on the public site. Customers probably cannot buy anything, even if every pod is healthy.

    {{check_message}}

    Runbook: https://github.com/ryuichimatsuyama/eks-sre-platform/blob/datadog/runbooks/purchase-failing.md

    ${var.page_notification}
    {{/is_alert}}
    {{#is_alert_recovery}}
    Test purchases are succeeding again.

    ${var.page_notification}
    {{/is_alert_recovery}}
    {{#is_no_data}}
    The purchase check has not reported for 15 minutes. If the site is up, the check itself is broken: run "agent status" on the Datadog Agents and look for "purchase".

    ${local.ticket_notification}
    {{/is_no_data}}
  EOT
}
