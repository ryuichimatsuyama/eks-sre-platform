variable "services" {
  type = map(object({
    availability_target = number
    timeframe           = string
    burn_rate_threshold = number
    metric_name         = string
    error_filter        = string
  }))
}

variable "mesh_services" {
  description = "Istio sidecarのMetricsでSLOを定義するサービス"
  type = map(object({
    reporter                 = optional(string, "source")
    protocol                 = optional(string, "grpc")
    availability_enabled     = optional(bool, true)
    availability_objective   = optional(number, 99.9)
    availability_runbook_url = optional(string, "")
    latency_objective        = optional(number, 99)
    # Istioのbucket境界と一致する値。Datadogのタグ表記に合わせて小数点を付ける
    latency_threshold_ms = optional(string, "500.0")
  }))

  default = {
    # 可用性SLOはvar.servicesで定義済み
    frontend = {
      reporter             = "destination"
      protocol             = "http"
      availability_enabled = false
    }
    adservice       = {}
    cartservice     = {}
    checkoutservice = {}
    currencyservice = {}
    emailservice    = {}
    paymentservice = {
      availability_runbook_url = "https://github.com/ryuichimatsuyama/eks-sre-platform/blob/datadog/runbooks/paymentservice-availability.md"
    }
    productcatalogservice = {}
    recommendationservice = {}
    shippingservice       = {}
  }
}

variable "app_namespace" {
  description = "SLOの対象namespace。PR環境を除外する"
  type        = string
  default     = "microservices-demo"
}

variable "mesh_timeframe" {
  type    = string
  default = "7d"
}

# 7日間のSLOで、1時間に予算の10%を消費する速度
variable "fast_burn_threshold" {
  type    = number
  default = 16.8
}

# 1人の注文の失敗は、frontendの送り直しを含めて最大3件になる。それだけでは緊急通知しない
variable "min_bad_events" {
  description = "緊急通知に必要な、直近10分の失敗の件数"
  type        = number
  default     = 4
}

# 7日間のSLOで、6時間に予算の20%を消費する速度
variable "slow_burn_threshold" {
  type    = number
  default = 5.6
}

variable "external_check_name" {
  description = "http_checkのinstanceタグの値。Agentが、設定のnameのハイフンをアンダースコアに変えて送る"
  type        = string
  default     = "online_boutique_external"
}

variable "external_objective" {
  type    = number
  default = 99.9
}

variable "page_notification" {
  description = "緊急通知の宛先"
  type        = string
  default     = "@pagerduty-online-boutique"
}

variable "slack_webhook_url" {
  description = "Slow Burnの通知先のSlack Incoming Webhook URL。HCP Terraformのワークスペースの変数に、Sensitiveで登録する"
  type        = string
  sensitive   = true
}

variable "ticket_notification" {
  description = "非緊急通知の宛先。空なら、slack_webhook_urlのチャンネルに届ける"
  type        = string
  default     = ""
}
