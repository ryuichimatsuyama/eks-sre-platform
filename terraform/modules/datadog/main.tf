resource "datadog_service_level_objective" "availability" {
  name = var.slo_name
  type = "metric"

  sli_specification {
    count {
      good_events_formula = "query1"
      bad_events_formula  = var.bad_events_formula

      queries {
        metric_query {
          name        = "query1"
          data_source = "metrics"
          query       = var.query1
        }
      }

      queries {
        metric_query {
          name        = "query2"
          data_source = "metrics"
          query       = var.query2
        }
      }
    }
  }

  thresholds {
    timeframe = var.timeframe
    target    = var.objective
  }
}

locals {
  runbook_line = var.runbook_url == "" ? "" : "\nRunbook: ${var.runbook_url}\n"

  # bad_events_formulaの名前を、実際のクエリに置き換える。失敗が1件もないとデータなしになり、これを含む
  # 複合モニターは、ほかの条件を満たしても通知しないので、0件と数える
  bad_events_query = replace(replace(var.bad_events_formula, "query1", "default_zero(${var.query1})"), "query2", "default_zero(${var.query2})")
}

# 短時間で大量に消費している。通知はfast_burn_pageと、呼び出し元の複合モニターが行う
resource "datadog_monitor" "fast_burn" {
  name = "Online Boutique - ${var.alert_name} Fast Burn Rate"
  type = "slo alert"

  query = format(
    "burn_rate(\"%s\").over(\"%s\").long_window(\"1h\").short_window(\"5m\") > %s",
    datadog_service_level_objective.availability.id,
    var.timeframe,
    var.fast_burn_threshold
  )

  monitor_thresholds {
    critical = var.fast_burn_threshold
  }

  require_full_window = false

  message = <<-EOT
    ${var.alert_name} SLO is burning error budget too quickly.

    This monitor does not notify. "${var.alert_name} Fast Burn" notifies when enough requests have failed too.
  EOT
}

# リクエストが少ないと、1件の失敗でもエラー率は高くなる。失敗の件数も条件にする
resource "datadog_monitor" "bad_events" {
  name = "Online Boutique - ${var.alert_name} Failed Requests"
  type = "query alert"

  query = "sum(last_10m):${local.bad_events_query} >= ${var.min_bad_events}"

  monitor_thresholds {
    critical = var.min_bad_events
  }

  require_full_window = false

  message = <<-EOT
    At least ${var.min_bad_events} requests missed the ${var.slo_name} in 10 minutes.

    This monitor does not notify. "${var.alert_name} Fast Burn" notifies when the burn rate is high too.
  EOT
}

# 消費が速く、失敗の件数も多い。原因のサービスを絞り込むための通知。
# お客様への影響は、呼び出し元の複合モニターが1件にまとめてPagerDutyに送る
resource "datadog_monitor" "fast_burn_page" {
  name = "Online Boutique - ${var.alert_name} Fast Burn"
  type = "composite"

  query = "${datadog_monitor.fast_burn.id} && ${datadog_monitor.bad_events.id}"

  message = <<-EOT
    ${var.alert_name} SLO is burning error budget too quickly.

    Service: ${var.service_name}
    SLO: ${var.slo_name}
    ${local.runbook_line}
    ${var.ticket_notification}
  EOT
}

# ゆっくり継続的に消費: 営業時間内に対応(チケット扱い)
resource "datadog_monitor" "slow_burn" {
  name = "Online Boutique - ${var.alert_name} Slow Burn"
  type = "slo alert"

  query = format(
    "burn_rate(\"%s\").over(\"%s\").long_window(\"6h\").short_window(\"30m\") > %s",
    datadog_service_level_objective.availability.id,
    var.timeframe,
    var.slow_burn_threshold
  )

  monitor_thresholds {
    critical = var.slow_burn_threshold
  }

  require_full_window = false

  message = <<-EOT
    ${var.alert_name} SLO is steadily burning error budget.

    Service: ${var.service_name}
    SLO: ${var.slo_name}
    ${local.runbook_line}
    ${var.ticket_notification}
  EOT
}

resource "datadog_deployment_gate" "canary" {
  count = var.create_deployment_gate ? 1 : 0

  service    = var.service_name
  env        = "none"
  identifier = "canary"
  dry_run    = true

  rule {
    name = "Frontend Fast Burn"
    type = "monitor"

    options {
      monitor_ids = [
        {
          id     = datadog_monitor.fast_burn.id
          groups = []
        }
      ]

      duration                = 600
      warmup                  = 0
      fail_on_no_groups_found = true
      fail_on_no_data         = true
    }
  }
}
