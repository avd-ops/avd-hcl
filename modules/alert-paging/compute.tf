# Three isolated Flex Consumption plans (512 MB, always-ready = 0, maximumInstanceCount 3 / 2 / 1).

resource "azurerm_service_plan" "intake" {
  name                = "asp-${var.prefix}-paging-intake-${local.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = merge(local.common_tags, { "avd-paging-role" = "intake" })
}

resource "azurerm_service_plan" "ack" {
  name                = "asp-${var.prefix}-paging-ack-${local.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = merge(local.common_tags, { "avd-paging-role" = "ack" })
}

resource "azurerm_service_plan" "guard" {
  name                = "asp-${var.prefix}-paging-guard-${local.suffix}"
  location            = var.location
  resource_group_name = var.resource_group_name
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = merge(local.common_tags, { "avd-paging-role" = "guard" })
}

# ---------------------------------------------------------------------------------------------
# func-paging-intake (AzureMonitor IP restriction + UseAadAuth; 4 scaling groups, max 3/group = <= 12)

resource "azurerm_function_app_flex_consumption" "intake" {
  name                                           = local.intake_app_name
  location                                       = var.location
  resource_group_name                            = var.resource_group_name
  service_plan_id                                = azurerm_service_plan.intake.id
  runtime_name                                   = "python"
  runtime_version                                = var.python_runtime_version
  instance_memory_in_mb                          = 512
  maximum_instance_count                         = 3
  https_only                                     = true
  public_network_access_enabled                  = true
  webdeploy_publish_basic_authentication_enabled = false
  storage_container_type                         = "blobContainer"
  storage_container_endpoint                     = "${azurerm_storage_account.hub.primary_blob_endpoint}deploy-intake"
  storage_authentication_type                    = "SystemAssignedIdentity"
  tags                                           = merge(local.common_tags, { "avd-paging-role" = "intake" })

  identity {
    type = "SystemAssigned"
  }

  site_config {
    minimum_tls_version                    = "1.2"
    scm_minimum_tls_version                = "1.2"
    ip_restriction_default_action          = "Deny"
    scm_ip_restriction_default_action      = "Deny"
    application_insights_connection_string = var.enable_app_insights ? azurerm_application_insights.staging[0].connection_string : null

    ip_restriction {
      name        = "allow-azure-monitor"
      priority    = 100
      action      = "Allow"
      service_tag = "AzureMonitor"
    }

    dynamic "scm_ip_restriction" {
      for_each = toset(var.allowed_operator_ip_prefixes)
      content {
        name       = "allow-op-${substr(sha1(scm_ip_restriction.value), 0, 6)}"
        priority   = 100 + index(var.allowed_operator_ip_prefixes, scm_ip_restriction.value)
        action     = "Allow"
        ip_address = scm_ip_restriction.value
      }
    }
  }

  auth_settings_v2 {
    auth_enabled           = true
    require_authentication = true
    unauthenticated_action = "Return401"
    default_provider       = "AzureActiveDirectory"

    active_directory_v2 {
      client_id            = local.intake_client_id
      tenant_auth_endpoint = "https://login.microsoftonline.com/${local.tenant_id}/v2.0"
      allowed_audiences    = [var.intake_entra_audience]
      allowed_applications = var.azure_monitor_allowed_app_ids
    }

    login {
      token_store_enabled = false
    }
  }

  app_settings = {
    "AzureWebJobsStorage__accountName"     = azurerm_storage_account.hub.name
    "AzureWebJobsStorage__blobServiceUri"  = azurerm_storage_account.hub.primary_blob_endpoint
    "AzureWebJobsStorage__queueServiceUri" = azurerm_storage_account.hub.primary_queue_endpoint
    "AzureWebJobsStorage__tableServiceUri" = azurerm_storage_account.hub.primary_table_endpoint
    "DURABLE_TASK_HUB_NAME"                = var.durable_task_hub_name
    "HUB_TABLE_ENDPOINT"                   = azurerm_storage_account.hub.primary_table_endpoint
    "HUB_QUEUE_ENDPOINT"                   = azurerm_storage_account.hub.primary_queue_endpoint
    "ACK_TABLE_ENDPOINT"                   = azurerm_storage_account.ack.primary_table_endpoint
    "OPS_TABLE_ENDPOINT"                   = azurerm_storage_account.ops.primary_table_endpoint
    "KEY_VAULT_URI"                        = azurerm_key_vault.paging.vault_uri
    "ACK_BASE_URL"                         = "https://${local.ack_app_name}.azurewebsites.net"
    "ALLOWED_SUBSCRIPTION_IDS"             = join(",", var.allowed_subscription_ids)
    "CANARY_ALERT_RULE_ID"                 = local.canary_alert_rule_id
    "INTAKE_ENTRA_AUDIENCE"                = var.intake_entra_audience
    "ENTRA_TENANT_ID"                      = local.tenant_id
    "ALLOWED_MONITOR_APP_IDS"              = join(",", var.azure_monitor_allowed_app_ids)
    "CHAT_CHANNEL_TYPE"                    = var.chat_channel_type
    "ACK_HMAC_CURRENT_VERSION"             = var.ack_hmac_current_version
    "ACK_HMAC_ALLOWED_VERSIONS"            = join(",", var.ack_hmac_allowed_versions)
    "WEBHOOK_NTFY_CURRENT_VERSION"         = var.webhook_ntfy_current_version
    "WEBHOOK_CHAT_CURRENT_VERSION"         = var.webhook_chat_current_version
  }

  lifecycle {
    precondition {
      condition     = local.intake_client_id != null && local.intake_sp_object_id != null
      error_message = "intake_entra_client_id and intake_entra_sp_object_id are required when create_entra_apps = false."
    }
  }
}

# ---------------------------------------------------------------------------------------------
# func-paging-ack (public responder Easy Auth RedirectToLoginPage; AppServiceHTTPLogs disabled)

resource "azurerm_function_app_flex_consumption" "ack" {
  name                                           = local.ack_app_name
  location                                       = var.location
  resource_group_name                            = var.resource_group_name
  service_plan_id                                = azurerm_service_plan.ack.id
  runtime_name                                   = "python"
  runtime_version                                = var.python_runtime_version
  instance_memory_in_mb                          = 512
  maximum_instance_count                         = 2
  https_only                                     = true
  public_network_access_enabled                  = true
  webdeploy_publish_basic_authentication_enabled = false
  storage_container_type                         = "blobContainer"
  storage_container_endpoint                     = "${azurerm_storage_account.ack.primary_blob_endpoint}deploy-ack"
  storage_authentication_type                    = "SystemAssignedIdentity"
  tags                                           = merge(local.common_tags, { "avd-paging-role" = "ack" })

  identity {
    type = "SystemAssigned"
  }

  site_config {
    minimum_tls_version               = "1.2"
    scm_minimum_tls_version           = "1.2"
    ip_restriction_default_action     = "Allow"
    scm_ip_restriction_default_action = "Deny"
    # Keep App Insights unset on func-paging-ack so signed ackUrl query strings never enter telemetry (Check 2).
    application_insights_connection_string = null

    dynamic "scm_ip_restriction" {
      for_each = toset(var.allowed_operator_ip_prefixes)
      content {
        name       = "allow-op-${substr(sha1(scm_ip_restriction.value), 0, 6)}"
        priority   = 100 + index(var.allowed_operator_ip_prefixes, scm_ip_restriction.value)
        action     = "Allow"
        ip_address = scm_ip_restriction.value
      }
    }
  }

  auth_settings_v2 {
    auth_enabled           = true
    require_authentication = true
    unauthenticated_action = "RedirectToLoginPage"
    default_provider       = "AzureActiveDirectory"

    active_directory_v2 {
      client_id            = local.ack_client_id
      tenant_auth_endpoint = "https://login.microsoftonline.com/${local.tenant_id}/v2.0"
      allowed_audiences    = [var.ack_entra_audience]
      allowed_groups       = var.ack_allowed_group_ids
      allowed_identities   = var.ack_allowed_identity_ids
    }

    login {
      token_store_enabled = false
    }
  }

  app_settings = {
    "AzureWebJobsStorage__accountName"     = azurerm_storage_account.ack.name
    "AzureWebJobsStorage__blobServiceUri"  = azurerm_storage_account.ack.primary_blob_endpoint
    "AzureWebJobsStorage__queueServiceUri" = azurerm_storage_account.ack.primary_queue_endpoint
    "AzureWebJobsStorage__tableServiceUri" = azurerm_storage_account.ack.primary_table_endpoint
    "HUB_TABLE_ENDPOINT"                   = azurerm_storage_account.hub.primary_table_endpoint
    "HUB_QUEUE_ENDPOINT"                   = azurerm_storage_account.hub.primary_queue_endpoint
    "ACK_TABLE_ENDPOINT"                   = azurerm_storage_account.ack.primary_table_endpoint
    "KEY_VAULT_URI"                        = azurerm_key_vault.paging.vault_uri
    "ENTRA_TENANT_ID"                      = local.tenant_id
    "ACK_ALLOWED_GROUP_IDS"                = join(",", var.ack_allowed_group_ids)
    "ACK_ALLOWED_IDENTITY_IDS"             = join(",", var.ack_allowed_identity_ids)
    "ACK_HMAC_CURRENT_VERSION"             = var.ack_hmac_current_version
    "ACK_HMAC_ALLOWED_VERSIONS"            = join(",", var.ack_hmac_allowed_versions)
    "ACK_CSRF_CURRENT_VERSION"             = var.ack_csrf_current_version
    "ACK_CSRF_ALLOWED_VERSIONS"            = join(",", var.ack_csrf_allowed_versions)
  }

  lifecycle {
    precondition {
      condition     = local.ack_client_id != null
      error_message = "ack_entra_client_id is required when create_entra_apps = false."
    }
  }
}

# ---------------------------------------------------------------------------------------------
# func-paging-guard (HTTP-only $2.00/mo budget-stop circuit breaker, dedicated aud, zero TimerTrigger)

resource "azurerm_function_app_flex_consumption" "guard" {
  name                                           = local.guard_app_name
  location                                       = var.location
  resource_group_name                            = var.resource_group_name
  service_plan_id                                = azurerm_service_plan.guard.id
  runtime_name                                   = "python"
  runtime_version                                = var.python_runtime_version
  instance_memory_in_mb                          = 512
  maximum_instance_count                         = 1
  https_only                                     = true
  public_network_access_enabled                  = true
  webdeploy_publish_basic_authentication_enabled = false
  storage_container_type                         = "blobContainer"
  storage_container_endpoint                     = "${azurerm_storage_account.ops.primary_blob_endpoint}deploy-guard"
  storage_authentication_type                    = "SystemAssignedIdentity"
  tags                                           = merge(local.common_tags, { "avd-paging-role" = "guard" })

  identity {
    type = "SystemAssigned"
  }

  site_config {
    minimum_tls_version                    = "1.2"
    scm_minimum_tls_version                = "1.2"
    ip_restriction_default_action          = "Deny"
    scm_ip_restriction_default_action      = "Deny"
    application_insights_connection_string = var.enable_app_insights ? azurerm_application_insights.staging[0].connection_string : null

    ip_restriction {
      name        = "allow-azure-monitor"
      priority    = 100
      action      = "Allow"
      service_tag = "AzureMonitor"
    }

    dynamic "scm_ip_restriction" {
      for_each = toset(var.allowed_operator_ip_prefixes)
      content {
        name       = "allow-op-${substr(sha1(scm_ip_restriction.value), 0, 6)}"
        priority   = 100 + index(var.allowed_operator_ip_prefixes, scm_ip_restriction.value)
        action     = "Allow"
        ip_address = scm_ip_restriction.value
      }
    }
  }

  auth_settings_v2 {
    auth_enabled           = true
    require_authentication = true
    unauthenticated_action = "Return401"
    default_provider       = "AzureActiveDirectory"

    active_directory_v2 {
      client_id            = local.guard_client_id
      tenant_auth_endpoint = "https://login.microsoftonline.com/${local.tenant_id}/v2.0"
      allowed_audiences    = [var.guard_entra_audience]
      allowed_applications = var.azure_monitor_allowed_app_ids
    }

    login {
      token_store_enabled = false
    }
  }

  app_settings = {
    "AzureWebJobsStorage__accountName"     = azurerm_storage_account.ops.name
    "AzureWebJobsStorage__blobServiceUri"  = azurerm_storage_account.ops.primary_blob_endpoint
    "AzureWebJobsStorage__queueServiceUri" = azurerm_storage_account.ops.primary_queue_endpoint
    "AzureWebJobsStorage__tableServiceUri" = azurerm_storage_account.ops.primary_table_endpoint
    "OPS_TABLE_ENDPOINT"                   = azurerm_storage_account.ops.primary_table_endpoint
    "PAGING_SUBSCRIPTION_ID"               = trimprefix(var.subscription_id, "/subscriptions/")
    "PAGING_RESOURCE_GROUP"                = var.resource_group_name
    "STAGING_RESOURCE_GROUP"               = var.staging_resource_group_name != null ? var.staging_resource_group_name : ""
    "ALLOWED_WORKLOAD_SUBSCRIPTION_IDS"    = join(",", [for _, v in var.workload_subscription_budgets : trimprefix(v.subscription_id, "/subscriptions/")])
    "GUARD_ENTRA_AUDIENCE"                 = var.guard_entra_audience
    "ENTRA_TENANT_ID"                      = local.tenant_id
    "ALLOWED_MONITOR_APP_IDS"              = join(",", var.azure_monitor_allowed_app_ids)
    "INTAKE_SITE_ID"                       = "${local.rg_scope}/providers/Microsoft.Web/sites/${local.intake_app_name}"
    "ACK_SITE_ID"                          = "${local.rg_scope}/providers/Microsoft.Web/sites/${local.ack_app_name}"
    "PAGING_HEALTH_RULE_IDS" = join(",", concat([
      azurerm_monitor_metric_alert.intake_http5xx.id,
      azurerm_monitor_metric_alert.ack_http5xx.id,
      azurerm_monitor_metric_alert.intake_http401.id,
      azurerm_monitor_activity_log_alert.paging_stop_action.id,
      azurerm_monitor_activity_log_alert.paging_delete_action.id,
    ], var.extra_guard_metric_alert_ids))
    "APR_BUDGET_HALT_IDS"          = join(",", concat([azurerm_monitor_alert_processing_rule_suppression.budget_halt.id], var.extra_guard_action_rule_ids))
    "APR_BUDGET_HALT_FALLBACK_IDS" = azurerm_monitor_alert_processing_rule_action_group.budget_halt_fallback.id
  }

  lifecycle {
    precondition {
      condition     = local.guard_client_id != null && local.guard_sp_object_id != null
      error_message = "guard_entra_client_id and guard_entra_sp_object_id are required when create_entra_apps = false."
    }
  }
}

# ---------------------------------------------------------------------------------------------
# Exact Subresource Storage RBAC

# func-paging-intake MI
resource "azurerm_role_assignment" "intake_ops_tables" {
  for_each             = toset(["OnCallSchedule", "OnCallOverrides"])
  scope                = "${azurerm_storage_account.ops.id}/tableServices/default/tables/${azurerm_storage_table.ops[each.key].name}"
  role_definition_name = "Storage Table Data Reader"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "intake_hub_tables" {
  for_each             = azurerm_storage_table.hub
  scope                = "${azurerm_storage_account.hub.id}/tableServices/default/tables/${each.value.name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "intake_ack_nonces" {
  scope                = "${azurerm_storage_account.ack.id}/tableServices/default/tables/${azurerm_storage_table.ack.name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "intake_ack_queues" {
  for_each             = toset(["ack-events", "ack-events-poison"])
  scope                = "${azurerm_storage_account.hub.id}/queueServices/default/queues/${azurerm_storage_queue.hub[each.key].name}"
  role_definition_name = "Storage Queue Data Message Processor"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "intake_durable_queues" {
  for_each             = toset(["control-00", "workitems"])
  scope                = "${azurerm_storage_account.hub.id}/queueServices/default/queues/${azurerm_storage_queue.hub[each.key].name}"
  role_definition_name = "Storage Queue Data Contributor"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "intake_deploy_blob" {
  scope                = "${azurerm_storage_account.hub.id}/blobServices/default/containers/${azurerm_storage_container.hub["deploy-intake"].name}"
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "intake_runtime_blobs" {
  for_each             = toset(["azure-webjobs-hosts", "azure-webjobs-secrets", "${lower(var.durable_task_hub_name)}-leases"])
  scope                = "${azurerm_storage_account.hub.id}/blobServices/default/containers/${azurerm_storage_container.hub[each.key].name}"
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# func-paging-ack MI
resource "azurerm_role_assignment" "ack_incident_locks_read" {
  scope                = "${azurerm_storage_account.hub.id}/tableServices/default/tables/${azurerm_storage_table.hub["IncidentLocks"].name}"
  role_definition_name = "Storage Table Data Reader"
  principal_id         = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "ack_queue_send" {
  scope                = "${azurerm_storage_account.hub.id}/queueServices/default/queues/${azurerm_storage_queue.hub["ack-events"].name}"
  role_definition_name = "Storage Queue Data Sender"
  principal_id         = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "ack_nonces_write" {
  scope                = "${azurerm_storage_account.ack.id}/tableServices/default/tables/${azurerm_storage_table.ack.name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "ack_deploy_blob" {
  scope                = "${azurerm_storage_account.ack.id}/blobServices/default/containers/${azurerm_storage_container.ack["deploy-ack"].name}"
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "ack_runtime_blobs" {
  for_each             = toset(["azure-webjobs-hosts", "azure-webjobs-secrets"])
  scope                = "${azurerm_storage_account.ack.id}/blobServices/default/containers/${azurerm_storage_container.ack[each.key].name}"
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# func-paging-guard MI
resource "azurerm_role_assignment" "guard_circuit_breaker" {
  scope                = "${azurerm_storage_account.ops.id}/tableServices/default/tables/${azurerm_storage_table.ops["CircuitBreakerState"].name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "guard_deploy_blob" {
  scope                = "${azurerm_storage_account.ops.id}/blobServices/default/containers/${azurerm_storage_container.ops["deploy-guard"].name}"
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "guard_runtime_blobs" {
  for_each             = toset(["azure-webjobs-hosts", "azure-webjobs-secrets"])
  scope                = "${azurerm_storage_account.ops.id}/blobServices/default/containers/${azurerm_storage_container.ops[each.key].name}"
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# ---------------------------------------------------------------------------------------------
# Exact Secret-ID Key Vault RBAC (zero secrets/list)

resource "azurerm_role_assignment" "intake_kv_secrets" {
  for_each             = toset(["ack-hmac", "webhook-ntfy", "webhook-chat"])
  scope                = "${azurerm_key_vault.paging.id}/secrets/${each.key}"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "ack_kv_secrets" {
  for_each             = toset(["ack-hmac", "ack-csrf"])
  scope                = "${azurerm_key_vault.paging.id}/secrets/${each.key}"
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# ---------------------------------------------------------------------------------------------
# func-paging-guard Custom Least-Privilege ARM Roles (no sites/write, sites/delete, or Guard-job-failure)

resource "azurerm_role_definition" "guard_compute_stopper" {
  name        = "${var.prefix}-paging-guard-stopper-${local.suffix}"
  scope       = local.rg_scope
  description = "Allows func-paging-guard to stop func-paging-intake and func-paging-ack on $2.00/mo budget breach without write/delete rights."

  permissions {
    actions          = ["Microsoft.Web/sites/read", "Microsoft.Web/sites/stop/action"]
    not_actions      = ["Microsoft.Web/sites/write", "Microsoft.Web/sites/delete", "Microsoft.Web/sites/config/delete"]
    data_actions     = []
    not_data_actions = []
  }

  assignable_scopes = [local.rg_scope]
}

resource "azurerm_role_assignment" "guard_stop_intake" {
  scope              = azurerm_function_app_flex_consumption.intake.id
  role_definition_id = azurerm_role_definition.guard_compute_stopper.role_definition_resource_id
  principal_id       = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type     = "ServicePrincipal"
}

resource "azurerm_role_assignment" "guard_stop_ack" {
  scope              = azurerm_function_app_flex_consumption.ack.id
  role_definition_id = azurerm_role_definition.guard_compute_stopper.role_definition_resource_id
  principal_id       = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type     = "ServicePrincipal"
}

locals {
  guard_extra_scopes = distinct(concat(
    [var.subscription_id],
    [for rid in concat(var.extra_guard_action_rule_ids, var.extra_guard_metric_alert_ids) : regex("^/subscriptions/[0-9a-fA-F-]+", rid)]
  ))
}

resource "azurerm_role_definition" "guard_alert_toggler" {
  for_each    = toset(local.guard_extra_scopes)
  name        = "${var.prefix}-paging-guard-alerts-${substr(sha1(each.value), 0, 6)}"
  scope       = each.value
  description = "Allows func-paging-guard to disable/restore intake and ack paging-health alerts on $2.00/mo breach (excludes Guard-job-failure and actionGroups/write)."

  permissions {
    actions = [
      "Microsoft.Insights/activityLogAlerts/read",
      "Microsoft.Insights/activityLogAlerts/write",
      "Microsoft.Insights/metricAlerts/read",
      "Microsoft.Insights/metricAlerts/write",
      "Microsoft.AlertsManagement/actionRules/read",
      "Microsoft.AlertsManagement/actionRules/write",
    ]
    not_actions      = ["Microsoft.Insights/actionGroups/write"]
    data_actions     = []
    not_data_actions = []
  }

  assignable_scopes = [each.value]
}

resource "azurerm_role_assignment" "guard_toggle_health_alerts" {
  for_each = {
    intake_http5xx = azurerm_monitor_metric_alert.intake_http5xx.id
    ack_http5xx    = azurerm_monitor_metric_alert.ack_http5xx.id
    intake_http401 = azurerm_monitor_metric_alert.intake_http401.id
    stop_action    = azurerm_monitor_activity_log_alert.paging_stop_action.id
    delete_action  = azurerm_monitor_activity_log_alert.paging_delete_action.id
    apr_halt       = azurerm_monitor_alert_processing_rule_suppression.budget_halt.id
    apr_fallback   = azurerm_monitor_alert_processing_rule_action_group.budget_halt_fallback.id
  }
  scope              = each.value
  role_definition_id = azurerm_role_definition.guard_alert_toggler[var.subscription_id].role_definition_resource_id
  principal_id       = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type     = "ServicePrincipal"
}

resource "azurerm_role_assignment" "guard_toggle_extra_rules" {
  for_each           = toset(concat(var.extra_guard_action_rule_ids, var.extra_guard_metric_alert_ids))
  scope              = each.value
  role_definition_id = azurerm_role_definition.guard_alert_toggler[regex("^/subscriptions/[0-9a-fA-F-]+", each.value)].role_definition_resource_id
  principal_id       = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  principal_type     = "ServicePrincipal"
}

# ---------------------------------------------------------------------------------------------
# Schedule & Retention Operator Least-Privilege Storage RBAC

locals {
  schedule_ops_assignments = {
    for pair in setproduct(var.schedule_operator_principal_ids, ["OnCallSchedule", "OnCallOverrides"]) :
    "${pair[0]}/${pair[1]}" => {
      principal_id = pair[0]
      table_name   = pair[1]
    }
  }
  retention_hub_table_assignments = {
    for pair in setproduct(var.retention_operator_principal_ids, keys(azurerm_storage_table.hub)) :
    "${pair[0]}/${pair[1]}" => {
      principal_id = pair[0]
      table_key    = pair[1]
    }
  }
}

resource "azurerm_role_assignment" "schedule_operators" {
  for_each             = local.schedule_ops_assignments
  scope                = "${azurerm_storage_account.ops.id}/tableServices/default/tables/${azurerm_storage_table.ops[each.value.table_name].name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = each.value.principal_id
}

resource "azurerm_role_assignment" "retention_hub_tables" {
  for_each             = local.retention_hub_table_assignments
  scope                = "${azurerm_storage_account.hub.id}/tableServices/default/tables/${azurerm_storage_table.hub[each.value.table_key].name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = each.value.principal_id
}

resource "azurerm_role_assignment" "retention_hub_leases" {
  for_each             = toset(var.retention_operator_principal_ids)
  scope                = "${azurerm_storage_account.hub.id}/blobServices/default/containers/${azurerm_storage_container.hub["${lower(var.durable_task_hub_name)}-leases"].name}"
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = each.value
}

resource "azurerm_role_assignment" "retention_ack_nonces" {
  for_each             = toset(var.retention_operator_principal_ids)
  scope                = "${azurerm_storage_account.ack.id}/tableServices/default/tables/${azurerm_storage_table.ack.name}"
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = each.value
}
