# Optional temporary staging Log Analytics + Application Insights (disabled in $0 idle lab).

locals {
  staging_rg_name  = coalesce(var.staging_resource_group_name, var.resource_group_name)
  staging_rg_scope = "${var.subscription_id}/resourceGroups/${local.staging_rg_name}"
}

resource "azurerm_log_analytics_workspace" "staging" {
  count                        = var.enable_app_insights ? 1 : 0
  name                         = "log-${var.prefix}-paging-stg-${local.suffix}"
  location                     = var.location
  resource_group_name          = local.staging_rg_name
  sku                          = "PerGB2018"
  retention_in_days            = var.staging_log_analytics_retention_days
  daily_quota_gb               = var.staging_log_analytics_daily_quota_gb
  local_authentication_enabled = false
  tags                         = merge(local.common_tags, { "avd-paging-tier" = "staging-temp" })

  lifecycle {
    precondition {
      condition     = var.enable_staging_budget && var.staging_resource_group_name != null && var.staging_resource_group_name != var.resource_group_name
      error_message = "enable_app_insights = true requires enable_staging_budget = true and an isolated staging_resource_group_name distinct from resource_group_name."
    }
  }
}

resource "azurerm_application_insights" "staging" {
  count                = var.enable_app_insights ? 1 : 0
  name                 = "appi-${var.prefix}-paging-stg-${local.suffix}"
  location             = var.location
  resource_group_name  = local.staging_rg_name
  workspace_id         = azurerm_log_analytics_workspace.staging[0].id
  application_type     = "web"
  daily_data_cap_in_gb = var.staging_log_analytics_daily_quota_gb
  tags                 = merge(local.common_tags, { "avd-paging-tier" = "staging-temp" })
}

# ---------------------------------------------------------------------------------------------
# Azure Monitor Action Groups

resource "azurerm_monitor_action_group" "webhook" {
  name                = "ag-paging-webhook"
  resource_group_name = var.resource_group_name
  short_name          = "pgwebhook"
  tags                = local.common_tags

  webhook_receiver {
    name                    = "intake-webhook"
    service_uri             = "https://${local.intake_app_name}.azurewebsites.net/api/alerts"
    use_common_alert_schema = true

    aad_auth {
      identifier_uri = var.intake_entra_audience
      object_id      = local.intake_sp_object_id
      tenant_id      = local.tenant_id
    }
  }
}

resource "azurerm_monitor_action_group" "fallback_free" {
  name                = "ag-paging-fallback-free"
  resource_group_name = var.resource_group_name
  short_name          = "pgfallback"
  tags                = local.common_tags

  dynamic "email_receiver" {
    for_each = toset(var.fallback_email_addresses)
    content {
      name                    = "fb-email-${substr(sha1(email_receiver.value), 0, 6)}"
      email_address           = email_receiver.value
      use_common_alert_schema = true
    }
  }

  dynamic "azure_app_push_receiver" {
    for_each = toset(var.fallback_push_emails)
    content {
      name          = "fb-push-${substr(sha1(azure_app_push_receiver.value), 0, 6)}"
      email_address = azure_app_push_receiver.value
    }
  }
}

resource "azurerm_monitor_action_group" "fallback_pstn" {
  count               = var.enable_pstn_fallback ? 1 : 0
  name                = "ag-paging-fallback-pstn"
  resource_group_name = var.resource_group_name
  short_name          = "pgpstn"
  tags                = local.common_tags

  dynamic "sms_receiver" {
    for_each = var.pstn_sms_receivers
    content {
      name         = sms_receiver.value.name
      country_code = sms_receiver.value.country_code
      phone_number = sms_receiver.value.phone_number
    }
  }

  dynamic "voice_receiver" {
    for_each = var.pstn_voice_receivers
    content {
      name         = voice_receiver.value.name
      country_code = voice_receiver.value.country_code
      phone_number = voice_receiver.value.phone_number
    }
  }

  lifecycle {
    precondition {
      condition     = (length(var.pstn_sms_receivers) + length(var.pstn_voice_receivers)) > 0
      error_message = "enable_pstn_fallback = true requires at least one US-only sms_receiver or voice_receiver."
    }
  }
}

resource "azurerm_monitor_action_group" "canary" {
  name                = "ag-paging-canary"
  resource_group_name = var.resource_group_name
  short_name          = "pgcanary"
  tags                = local.common_tags

  webhook_receiver {
    name                    = "canary-webhook"
    service_uri             = "https://${local.intake_app_name}.azurewebsites.net/api/alerts"
    use_common_alert_schema = true

    aad_auth {
      identifier_uri = var.intake_entra_audience
      object_id      = local.intake_sp_object_id
      tenant_id      = local.tenant_id
    }
  }
}

resource "azurerm_monitor_action_group" "budget_warn" {
  name                = "ag-paging-budget-warn"
  resource_group_name = var.resource_group_name
  short_name          = "pgbgtwarn"
  tags                = local.common_tags

  dynamic "email_receiver" {
    for_each = toset(local.budget_emails)
    content {
      name                    = "bw-email-${substr(sha1(email_receiver.value), 0, 6)}"
      email_address           = email_receiver.value
      use_common_alert_schema = true
    }
  }

  dynamic "azure_app_push_receiver" {
    for_each = toset(local.budget_pushes)
    content {
      name          = "bw-push-${substr(sha1(azure_app_push_receiver.value), 0, 6)}"
      email_address = azure_app_push_receiver.value
    }
  }
}

resource "azurerm_monitor_action_group" "budget_stop" {
  name                = "ag-paging-budget-stop"
  resource_group_name = var.resource_group_name
  short_name          = "pgbgtstop"
  tags                = local.common_tags

  dynamic "email_receiver" {
    for_each = toset(local.budget_emails)
    content {
      name                    = "bs-email-${substr(sha1(email_receiver.value), 0, 6)}"
      email_address           = email_receiver.value
      use_common_alert_schema = true
    }
  }

  dynamic "azure_app_push_receiver" {
    for_each = toset(local.budget_pushes)
    content {
      name          = "bs-push-${substr(sha1(azure_app_push_receiver.value), 0, 6)}"
      email_address = azure_app_push_receiver.value
    }
  }

  webhook_receiver {
    name                    = "guard-budget-stop"
    service_uri             = "https://${local.guard_app_name}.azurewebsites.net/api/budget-stop"
    use_common_alert_schema = true

    aad_auth {
      identifier_uri = var.guard_entra_audience
      object_id      = local.guard_sp_object_id
      tenant_id      = local.tenant_id
    }
  }
}

# ---------------------------------------------------------------------------------------------
# Alert Processing Rules (budget halt + fallback split, PSTN Fired-only routing, maintenance)

resource "azurerm_monitor_alert_processing_rule_suppression" "budget_halt" {
  name                = "apr-budget-halt"
  resource_group_name = var.resource_group_name
  scopes              = distinct(concat([local.rg_scope], var.workload_resource_group_scopes))
  enabled             = false
  description         = "Pre-provisioned $2.00/mo budget halt: removes ag-paging-webhook and ag-paging-fallback-pstn when enabled by func-paging-guard (excludes Guard-job-failure)."
  tags                = local.common_tags

  condition {
    alert_rule_name {
      operator = "NotEquals"
      values   = [local.guard_health_alert_name]
    }
  }
}

resource "azurerm_monitor_alert_processing_rule_action_group" "budget_halt_fallback" {
  name                 = "apr-budget-halt-fallback"
  resource_group_name  = var.resource_group_name
  scopes               = distinct(concat([local.rg_scope], var.workload_resource_group_scopes))
  add_action_group_ids = [azurerm_monitor_action_group.fallback_free.id]
  enabled              = false
  description          = "Paired with apr-budget-halt on $2.00/mo breach to preserve ag-paging-fallback-free Email/Push delivery."
  tags                 = local.common_tags

  condition {
    alert_rule_name {
      operator = "NotEquals"
      values   = [local.guard_health_alert_name]
    }
  }
}

# Attach optional US-only PSTN fallback strictly on Fired Sev0/Sev1 notifications so Resolved never dials Voice.
resource "azurerm_monitor_alert_processing_rule_action_group" "pstn_fired_only" {
  count                = var.enable_pstn_fallback ? 1 : 0
  name                 = "apr-paging-pstn-fired-only"
  resource_group_name  = var.resource_group_name
  scopes               = distinct(concat([local.rg_scope], var.workload_resource_group_scopes))
  add_action_group_ids = [azurerm_monitor_action_group.fallback_pstn[0].id]
  enabled              = true
  description          = "Routes Fired Sev0/Sev1 alerts to optional US-only ag-paging-fallback-pstn while suppressing Resolved on Voice."
  tags                 = local.common_tags

  condition {
    monitor_condition {
      operator = "Equals"
      values   = ["Fired"]
    }
    severity {
      operator = "Equals"
      values   = ["Sev0", "Sev1"]
    }
    alert_rule_name {
      operator = "NotEquals"
      values   = [local.canary_alert_rule_name, local.guard_health_alert_name]
    }
  }
}

resource "azurerm_monitor_alert_processing_rule_suppression" "maintenance" {
  for_each            = var.maintenance_suppression_schedules
  name                = "apr-maint-${each.key}"
  resource_group_name = var.resource_group_name
  scopes              = each.value.scopes
  enabled             = true
  description         = "Suppresses planned AVD maintenance alerts while keeping paging-health alerts active."
  tags                = local.common_tags

  condition {
    alert_rule_name {
      operator = "NotEquals"
      values   = local.paging_health_rule_names
    }
  }

  schedule {
    effective_from  = each.value.effective_from
    effective_until = each.value.effective_until
    time_zone       = each.value.time_zone
  }
}

# ---------------------------------------------------------------------------------------------
# Platform Paging-Health Alerts (4 static Metric Alert time-series + Activity/Service/Resource Health)

resource "azurerm_monitor_metric_alert" "intake_http5xx" {
  name                = "alert-${var.prefix}-intake-http5xx"
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_function_app_flex_consumption.intake.id]
  description         = "Dead-man switch: func-paging-intake Http5xx > 0 in 5m."
  severity            = 1
  frequency           = "PT1M"
  window_size         = "PT5M"
  auto_mitigate       = true
  tags                = local.common_tags

  criteria {
    metric_namespace = "Microsoft.Web/sites"
    metric_name      = "Http5xx"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 0
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

resource "azurerm_monitor_metric_alert" "ack_http5xx" {
  name                = "alert-${var.prefix}-ack-http5xx"
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_function_app_flex_consumption.ack.id]
  description         = "Dead-man switch: func-paging-ack Http5xx > 0 in 5m."
  severity            = 1
  frequency           = "PT1M"
  window_size         = "PT5M"
  auto_mitigate       = true
  tags                = local.common_tags

  criteria {
    metric_namespace = "Microsoft.Web/sites"
    metric_name      = "Http5xx"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 0
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

resource "azurerm_monitor_metric_alert" "guard_job_failure" {
  name                = local.guard_health_alert_name
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_function_app_flex_consumption.guard.id]
  description         = "Guard-job-failure: func-paging-guard Http5xx > 0 in 5m routed strictly to Email/Push."
  severity            = 1
  frequency           = "PT1M"
  window_size         = "PT5M"
  auto_mitigate       = true
  tags                = local.common_tags

  criteria {
    metric_namespace = "Microsoft.Web/sites"
    metric_name      = "Http5xx"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 0
  }

  action {
    action_group_id = azurerm_monitor_action_group.budget_warn.id
  }
}

resource "azurerm_monitor_metric_alert" "intake_http401" {
  name                = "alert-${var.prefix}-intake-http401"
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_function_app_flex_consumption.intake.id]
  description         = "Detects UseAadAuth / Entra token misconfiguration on func-paging-intake (Http401 > 5 in 5m)."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"
  auto_mitigate       = true
  tags                = local.common_tags

  criteria {
    metric_namespace = "Microsoft.Web/sites"
    metric_name      = "Http401"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 5
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

resource "azurerm_monitor_metric_alert" "canary" {
  name                = local.canary_alert_rule_name
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_function_app_flex_consumption.intake.id]
  description         = "Dedicated on-demand canary Metric Alert targeting webhook-only ag-paging-canary (disabled in $0 idle lab)."
  enabled             = var.enable_canary_alert_rule
  severity            = 4
  frequency           = "PT5M"
  window_size         = "PT5M"
  auto_mitigate       = true
  tags                = local.common_tags

  criteria {
    metric_namespace = "Microsoft.Web/sites"
    metric_name      = "Requests"
    aggregation      = "Total"
    operator         = "GreaterThanOrEqual"
    threshold        = 0
  }

  action {
    action_group_id = azurerm_monitor_action_group.canary.id
  }
}

resource "azurerm_monitor_activity_log_alert" "paging_stop_action" {
  name                = "alert-${var.prefix}-paging-stop-action"
  location            = "global"
  resource_group_name = var.resource_group_name
  scopes              = [local.rg_scope]
  description         = "Free Activity Log Alert when any paging Function App is stopped."
  enabled             = true
  tags                = local.common_tags

  criteria {
    category       = "Administrative"
    operation_name = "Microsoft.Web/sites/stop/action"
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

resource "azurerm_monitor_activity_log_alert" "paging_delete_action" {
  name                = "alert-${var.prefix}-paging-delete-action"
  location            = "global"
  resource_group_name = var.resource_group_name
  scopes              = [local.rg_scope]
  description         = "Free Activity Log Alert when any paging Function App is deleted."
  enabled             = true
  tags                = local.common_tags

  criteria {
    category       = "Administrative"
    operation_name = "Microsoft.Web/sites/delete/action"
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

resource "azurerm_monitor_activity_log_alert" "service_health" {
  name                = "alert-${var.prefix}-paging-service-health"
  location            = "global"
  resource_group_name = var.resource_group_name
  scopes              = [var.subscription_id]
  description         = "Free Service Health alert for the paging subscription."
  enabled             = true
  tags                = local.common_tags

  criteria {
    category = "ServiceHealth"
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

resource "azurerm_monitor_activity_log_alert" "resource_health" {
  name                = "alert-${var.prefix}-paging-resource-health"
  location            = "global"
  resource_group_name = var.resource_group_name
  scopes              = [local.rg_scope]
  description         = "Free Resource Health alert for paging Function Apps and Storage accounts."
  enabled             = true
  tags                = local.common_tags

  criteria {
    category = "ResourceHealth"
  }

  action {
    action_group_id = azurerm_monitor_action_group.fallback_free.id
  }
}

# ---------------------------------------------------------------------------------------------
# Azure Consumption Budgets ($1.50/mo warn, $2.00/mo stop, optional $10.00 staging, optional workload subs)

resource "azurerm_consumption_budget_resource_group" "paging_warn" {
  name              = "budget-${var.prefix}-paging-warn"
  resource_group_id = local.rg_scope
  amount            = var.budget_warn_amount
  time_grain        = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = local.budget_emails
    contact_groups = [azurerm_monitor_action_group.budget_warn.id]
  }
}

resource "azurerm_consumption_budget_resource_group" "paging_stop" {
  name              = "budget-${var.prefix}-paging-stop"
  resource_group_id = local.rg_scope
  amount            = var.budget_stop_amount
  time_grain        = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = local.budget_emails
    contact_groups = [azurerm_monitor_action_group.budget_stop.id]
  }
}

resource "azurerm_consumption_budget_resource_group" "paging_staging" {
  count             = var.enable_staging_budget ? 1 : 0
  name              = "budget-${var.prefix}-paging-staging"
  resource_group_id = local.staging_rg_scope
  amount            = var.staging_budget_amount
  time_grain        = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 80
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = local.budget_emails
    contact_groups = [azurerm_monitor_action_group.budget_warn.id]
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = local.budget_emails
    contact_groups = [azurerm_monitor_action_group.budget_stop.id]
  }
}

resource "azurerm_consumption_budget_subscription" "workload" {
  for_each        = var.workload_subscription_budgets
  name            = "budget-${var.prefix}-wl-${each.key}"
  subscription_id = each.value.subscription_id
  amount          = each.value.amount
  time_grain      = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 75
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = local.budget_emails
    contact_groups = [azurerm_monitor_action_group.budget_warn.id]
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = local.budget_emails
    contact_groups = [azurerm_monitor_action_group.budget_stop.id]
  }
}
