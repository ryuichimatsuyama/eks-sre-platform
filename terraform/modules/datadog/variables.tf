variable "service_name" {
  type = string
}

variable "slo_name" {
  type = string
}

variable "alert_name" {
  description = "Monitor名と通知本文に使う名前"
  type        = string
}

variable "objective" {
  type = number
}

variable "timeframe" {
  type = string
}

variable "query1" {
  description = "goodイベントのクエリ"
  type        = string
}

variable "query2" {
  description = "bad_events_formulaが参照するもう1つのクエリ"
  type        = string
}

variable "bad_events_formula" {
  description = "query2がbadイベントなら\"query2\"、総数なら\"query2 - query1\""
  type        = string
  default     = "query2"
}

variable "fast_burn_threshold" {
  type = number
}

variable "slow_burn_threshold" {
  type = number
}

variable "page_notification" {
  type = string
}

variable "ticket_notification" {
  type = string
}

variable "runbook_url" {
  type    = string
  default = ""
}

variable "create_deployment_gate" {
  type    = bool
  default = false
}
