services = {
  frontend = {
    availability_target = 99.9
    timeframe           = "7d"
    burn_rate_threshold = 16.8
    metric_name         = "http.server.request.duration"
    error_filter        = "http.response.status_code:5*"
  }
}
