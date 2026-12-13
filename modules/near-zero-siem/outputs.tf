output "log_analytics_workspace_id" {
  description = "Resource ID of the capped Log Analytics workspace."
  value       = azurerm_log_analytics_workspace.siem.id
}

output "log_analytics_workspace_name" {
  description = "Name of the capped Log Analytics workspace."
  value       = azurerm_log_analytics_workspace.siem.name
}

output "cold_lake_storage_account_id" {
  description = "Resource ID of the cold-lake Blob storage account, or null when disabled."
  value       = try(azurerm_storage_account.cold_lake[0].id, null)
}

output "cold_lake_storage_account_name" {
  description = "Name of the cold-lake Blob storage account, or null when disabled."
  value       = try(azurerm_storage_account.cold_lake[0].name, null)
}

output "raw_logs_container_name" {
  description = "Name of the optional raw-logs staging container when enabled, else null."
  value       = try(azurerm_storage_container.raw_logs[0].name, null)
}

output "compacted_container_name" {
  description = "Name of the compacted-parquet container when enabled, else null."
  value       = try(azurerm_storage_container.compacted_parquet[0].name, null)
}

output "c33_near_zero_siem_outputs" {
  description = "Redacted C33 avd-security-outputs/v1 nearZeroSiem posture block."
  value = {
    dailyQuotaGb                    = var.daily_quota_gb
    retentionDays                   = var.retention_in_days
    coldLakeEnabled                 = var.enable_cold_lake
    coldLakeSharedKeysDisabled      = var.enable_cold_lake ? !azurerm_storage_account.cold_lake[0].shared_access_key_enabled : false
    coldLakeNetworkDefaultAction    = "Deny"
    coldLakeContainers              = var.enable_cold_lake ? concat(["insights-activity-logs"], var.enable_raw_logs_container ? ["raw-logs"] : [], var.enable_compacted_parquet_container ? ["compacted-parquet"] : []) : []
    compactionEnabled               = var.enable_compacted_parquet_container
    auxTablesEnabled                = var.aux_tables_enabled
    activityLogAlertRulePreflightOk = (var.existing_activity_log_alert_count + length(local.alert_ops)) <= var.activity_log_alert_ceiling
    defenderPortalLinked            = var.attest_defender_portal_state ? var.defender_portal_linked : null
    sentinelDataLakeAttached        = var.attest_defender_portal_state ? var.sentinel_data_lake_attached : null
    unsupportedInCloud              = local.unsupported_in_cloud
  }
}
