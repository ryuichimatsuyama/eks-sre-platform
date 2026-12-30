output "fast_burn_condition" {
  description = "他の複合モニターに組み込む条件。複合モニターは、複合モニターを参照できない"
  value       = "(${datadog_monitor.fast_burn.id} && ${datadog_monitor.bad_events.id})"
}
