mock_provider "azurerm" {
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-test-siem"
    }
  }

  mock_resource "azurerm_storage_account" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/sttestsiem"
    }
  }
}

variables {
  prefix              = "test"
  location            = "eastus2"
  resource_group_name = "rg-test"
  subscription_id     = "/subscriptions/00000000-0000-0000-0000-000000000000"
}

run "lab_defaults_and_cold_lake_isolation" {
  command = plan

  assert {
    condition     = azurerm_log_analytics_workspace.siem.daily_quota_gb == 0.05 && azurerm_log_analytics_workspace.siem.retention_in_days == 31
    error_message = "Workspace defaults to 0.05 GB/day cap and 31-day retention."
  }

  assert {
    condition     = !azurerm_log_analytics_workspace.siem.local_authentication_enabled
    error_message = "Workspace uses Entra ID authentication only."
  }

  assert {
    condition     = !azurerm_storage_account.cold_lake[0].shared_access_key_enabled && azurerm_storage_account.cold_lake[0].default_to_oauth_authentication && !azurerm_storage_account.cold_lake[0].allow_nested_items_to_be_public
    error_message = "Cold lake disables shared keys and public access, and defaults to Entra auth."
  }

  assert {
    condition     = one(azurerm_storage_account.cold_lake[0].network_rules).default_action == "Deny" && contains(one(azurerm_storage_account.cold_lake[0].network_rules).bypass, "AzureServices")
    error_message = "Cold lake enforces Deny with AzureServices trusted-services bypass."
  }

  assert {
    condition     = length(azurerm_storage_container.raw_logs) == 0 && length(azurerm_storage_container.compacted_parquet) == 0 && length(azurerm_storage_management_policy.cold_lake) == 0 && length(azurerm_role_definition.compacted_write_once) == 0
    error_message = "Optional raw-logs, compaction container, lifecycle tiering, and write-once role stay off by default."
  }

  assert {
    condition     = length(azurerm_monitor_activity_log_alert.admin_security) == 4 && azurerm_storage_account.cold_lake[0].tags["avd-siem-role"] == "cold-lake"
    error_message = "Baseline deploys all 4 administrative Activity Log Alert operations and tags the cold-lake storage account."
  }

  assert {
    condition     = output.c33_near_zero_siem_outputs.dailyQuotaGb == 0.05 && output.c33_near_zero_siem_outputs.defenderPortalLinked == null && contains(output.c33_near_zero_siem_outputs.coldLakeContainers, "insights-activity-logs") && !contains(output.c33_near_zero_siem_outputs.coldLakeContainers, "raw-logs")
    error_message = "Redacted C33 nearZeroSiem output matches lab posture with nullable unattested Defender/Lake state and insights-activity-logs."
  }
}

run "compaction_write_once_and_lifecycle" {
  command = plan

  variables {
    enable_compacted_parquet_container = true
    compaction_principal_id            = "00000000-0000-0000-0000-000000000011"
    cool_after_days                    = 30
  }

  assert {
    condition     = contains(one(one(azurerm_storage_management_policy.cold_lake[0].rule).filters).prefix_match, "compacted-parquet/") && contains(one(one(azurerm_storage_management_policy.cold_lake[0].rule).filters).blob_types, "blockBlob")
    error_message = "Lifecycle Cool rule targets compacted-parquet/ block blobs only (never raw-logs append blobs)."
  }

  assert {
    condition     = contains(one(azurerm_role_definition.compacted_write_once[0].permissions).data_actions, "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/add/action") && !contains(one(azurerm_role_definition.compacted_write_once[0].permissions).data_actions, "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write")
    error_message = "Compaction custom role grants blobs/add/action without blobs/write or delete."
  }

  assert {
    condition     = azurerm_role_assignment.compacted_write_once[0].condition_version == "2.0" && strcontains(azurerm_role_assignment.compacted_write_once[0].condition, "compacted-parquet")
    error_message = "Compaction role assignment binds ABAC condition v2.0 to compacted-parquet."
  }
}

run "usgov_gates_unsupported_capabilities" {
  command = plan

  variables {
    cloud = "usgov"
  }

  assert {
    condition     = contains(output.c33_near_zero_siem_outputs.unsupportedInCloud, "sentinel") && contains(output.c33_near_zero_siem_outputs.unsupportedInCloud, "auxiliary-logs") && contains(output.c33_near_zero_siem_outputs.unsupportedInCloud, "prompt-shields")
    error_message = "usgov reports unverified capabilities in unsupportedInCloud."
  }
}

run "blocks_sentinel_when_data_lake_attached" {
  command = plan

  variables {
    enable_sentinel              = true
    attest_defender_portal_state = true
    sentinel_data_lake_attached  = true
  }

  expect_failures = [
    azurerm_log_analytics_workspace.siem
  ]
}

run "blocks_sentinel_without_attestation" {
  command = plan

  variables {
    enable_sentinel              = true
    attest_defender_portal_state = false
  }

  expect_failures = [
    azurerm_log_analytics_workspace.siem
  ]
}

run "blocks_unverified_billing_over_0_02_when_strict" {
  command = plan

  variables {
    billing_account_read_access      = false
    block_on_unverified_billing_read = true
    daily_quota_gb                   = 0.05
  }

  expect_failures = [
    azurerm_log_analytics_workspace.siem
  ]
}

run "blocks_activity_log_alert_over_ceiling" {
  command = plan

  variables {
    existing_activity_log_alert_count = 80
  }

  expect_failures = [
    azurerm_monitor_activity_log_alert.admin_security
  ]
}
