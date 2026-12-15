output "storage_account_names" {
  description = "Isolated StorageV2 account names for stpaginghub, stpagingack, and stpagingops."
  value = {
    hub = azurerm_storage_account.hub.name
    ack = azurerm_storage_account.ack.name
    ops = azurerm_storage_account.ops.name
  }
}

output "storage_account_ids" {
  description = "Resource IDs of the three isolated paging Storage accounts."
  value = {
    hub = azurerm_storage_account.hub.id
    ack = azurerm_storage_account.ack.id
    ops = azurerm_storage_account.ops.id
  }
}

output "key_vault_id" {
  description = "Resource ID of the paging Key Vault."
  value       = azurerm_key_vault.paging.id
}

output "key_vault_uri" {
  description = "Vault URI of the paging Key Vault."
  value       = azurerm_key_vault.paging.vault_uri
}

output "function_app_names" {
  description = "Names of the three Flex Consumption Function Apps."
  value = {
    intake = azurerm_function_app_flex_consumption.intake.name
    ack    = azurerm_function_app_flex_consumption.ack.name
    guard  = azurerm_function_app_flex_consumption.guard.name
  }
}

output "function_app_hostnames" {
  description = "Default hostnames of the three Flex Consumption Function Apps."
  value = {
    intake = "${local.intake_app_name}.azurewebsites.net"
    ack    = "${local.ack_app_name}.azurewebsites.net"
    guard  = "${local.guard_app_name}.azurewebsites.net"
  }
}

output "function_app_principal_ids" {
  description = "System-assigned managed identity principal IDs of the three Function Apps."
  value = {
    intake = azurerm_function_app_flex_consumption.intake.identity[0].principal_id
    ack    = azurerm_function_app_flex_consumption.ack.identity[0].principal_id
    guard  = azurerm_function_app_flex_consumption.guard.identity[0].principal_id
  }
}

output "action_group_ids" {
  description = "Resource IDs of the paging and budget Action Groups."
  value = {
    webhook       = azurerm_monitor_action_group.webhook.id
    fallback_free = azurerm_monitor_action_group.fallback_free.id
    fallback_pstn = try(azurerm_monitor_action_group.fallback_pstn[0].id, null)
    canary        = azurerm_monitor_action_group.canary.id
    budget_warn   = azurerm_monitor_action_group.budget_warn.id
    budget_stop   = azurerm_monitor_action_group.budget_stop.id
  }
}

output "alert_processing_rule_ids" {
  description = "Resource IDs of pre-provisioned budget-halt Alert Processing Rules."
  value = {
    budget_halt          = azurerm_monitor_alert_processing_rule_suppression.budget_halt.id
    budget_halt_fallback = azurerm_monitor_alert_processing_rule_action_group.budget_halt_fallback.id
  }
}

output "canary_alert_rule_id" {
  description = "Resource ID of the dedicated paging-canary Metric Alert rule."
  value       = azurerm_monitor_metric_alert.canary.id
}

output "staging_app_insights_id" {
  description = "Resource ID of the optional temporary staging Application Insights component, or null."
  value       = try(azurerm_application_insights.staging[0].id, null)
}
