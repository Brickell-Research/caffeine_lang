terraform {
  required_providers {
    datadog = {
      source = "DataDog/datadog"
      version = "~> 3.0"
    }
  }
}

provider "datadog" {
  api_key = var.datadog_api_key
  app_key = var.datadog_app_key
}

variable "datadog_api_key" {
  description = "Datadog API key"
  sensitive = true
  type = string
}

variable "datadog_app_key" {
  description = "Datadog Application key"
  sensitive = true
  type = string
}

# Caffeine: acme.payments.slos.checkout_availability (measurement: api_availability)
resource "datadog_service_level_objective" "acme_payments_slos_checkout_availability" {
  description = "Checkout API must stay available for customers."
  name = "checkout_availability"
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "expectation:checkout_availability",
    "env:production",
    "status:true",
  ]
  type = "metric"

  query {
    denominator = "sum:http.requests{env:production}"
    numerator = "sum:http.requests{env:production AND !status:true}"
  }
  thresholds {
    target = 99.95
    timeframe = "30d"
  }
}

resource "datadog_monitor" "acme_payments_slos_checkout_availability_fast_burn" {
  message = <<-EOT
checkout_availability is burning its error budget at 14.4x the sustainable rate over the last 1h.

Checkout API must stay available for customers.

@slack-payments-oncall @pagerduty-payments
EOT
  name = "checkout_availability fast burn"
  query = "burn_rate(\"${datadog_service_level_objective.acme_payments_slos_checkout_availability.id}\").over(\"30d\").long_window(\"1h\").short_window(\"5m\") > 14.4"
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "expectation:checkout_availability",
    "env:production",
    "status:true",
  ]
  type = "slo alert"

  monitor_thresholds {
    critical = 14.4
  }
}

resource "datadog_monitor" "acme_payments_slos_checkout_availability_slow_burn" {
  message = <<-EOT
checkout_availability is burning its error budget at 6x the sustainable rate over the last 6h.

Checkout API must stay available for customers.

@slack-payments-oncall @pagerduty-payments
EOT
  name = "checkout_availability slow burn"
  query = "burn_rate(\"${datadog_service_level_objective.acme_payments_slos_checkout_availability.id}\").over(\"30d\").long_window(\"6h\").short_window(\"30m\") > 6"
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "expectation:checkout_availability",
    "env:production",
    "status:true",
  ]
  type = "slo alert"

  monitor_thresholds {
    critical = 6.0
  }
}

# Caffeine: acme.payments.slos.refund_availability (measurement: api_availability)
resource "datadog_service_level_objective" "acme_payments_slos_refund_availability" {
  name = "refund_availability"
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "expectation:refund_availability",
    "env:production",
    "status:true",
  ]
  type = "metric"

  query {
    denominator = "sum:http.requests{env:production}"
    numerator = "sum:http.requests{env:production AND !status:true}"
  }
  thresholds {
    target = 99.9
    timeframe = "7d"
  }
}

resource "datadog_monitor" "acme_payments_slos_refund_availability_fast_burn" {
  message = <<-EOT
refund_availability is burning its error budget at 16.8x the sustainable rate over the last 1h.

@slack-payments-oncall
EOT
  name = "refund_availability fast burn"
  query = "burn_rate(\"${datadog_service_level_objective.acme_payments_slos_refund_availability.id}\").over(\"7d\").long_window(\"1h\").short_window(\"5m\") > 16.8"
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "expectation:refund_availability",
    "env:production",
    "status:true",
  ]
  type = "slo alert"

  monitor_thresholds {
    critical = 16.8
  }
}

resource "datadog_monitor" "acme_payments_slos_refund_availability_slow_burn" {
  message = <<-EOT
refund_availability is burning its error budget at 5.6x the sustainable rate over the last 6h.

@slack-payments-oncall
EOT
  name = "refund_availability slow burn"
  query = "burn_rate(\"${datadog_service_level_objective.acme_payments_slos_refund_availability.id}\").over(\"7d\").long_window(\"6h\").short_window(\"30m\") > 5.6"
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "expectation:refund_availability",
    "env:production",
    "status:true",
  ]
  type = "slo alert"

  monitor_thresholds {
    critical = 5.6
  }
}

resource "datadog_monitor" "acme_payments_slos_checkout_availability_no_data_60m" {
  message = <<-EOT
No data for 60m from `sum:http.requests{env:production}`, so checkout_availability, refund_availability cannot measure anything until it recovers.

@slack-payments-oncall @pagerduty-payments
EOT
  name = "checkout_availability, refund_availability no data"
  no_data_timeframe = 60
  notify_no_data = true
  query = "sum(last_5m):sum:http.requests{env:production} < 0"
  require_full_window = false
  tags = [
    "managed_by:caffeine",
    "caffeine_version:{{VERSION}}",
    "org:acme",
    "team:payments",
    "service:slos",
    "measurement:api_availability",
    "env:production",
    "status:true",
  ]
  type = "metric alert"

  monitor_thresholds {
    critical = 0.0
  }
}
