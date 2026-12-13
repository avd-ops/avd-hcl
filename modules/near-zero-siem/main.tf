# Adapted from avd-landing-zone (MIT, commit 0a212eb), planes/security/bicep/modules/near-zero-siem.bicep and activity-diagnostics.bicep; see CREDITS.md.
# Changes: written in Terraform on azurerm ~> 5.10 with preflight preconditions for Sentinel Data Lake, billing-account headroom, and Activity Log Alert quota.
# Provider note: callers using azurerm against shared_access_key_enabled = false + Deny should set storage_use_azuread = true on provider "azurerm".

locals {
  clean_prefix = replace(var.prefix, "-", "")
  suffix       = substr(sha1("${var.subscription_id}/${var.resource_group_name}/${var.prefix}"), 0, 8)
  storage_name = substr("st${local.clean_prefix}${local.suffix}", 0, 24)
  rg_scope     = "${var.subscription_id}/resourceGroups/${var.resource_group_name}"
  alert_ops    = var.enable_activity_log_alerts ? toset(var.activity_log_alert_operations) : toset([])

  projected_billing_gb = var.existing_billing_account_payg_gb + (var.daily_quota_gb * 31) + var.estimated_burst_gb
  effective_cap_ok = var.billing_account_read_access ? (
    local.projected_billing_gb <= 5.0
    ) : (
    !var.block_on_unverified_billing_read || var.daily_quota_gb <= 0.02
  )

  capability_candidates = ["sentinel", "office-activity", "auxiliary-logs", "prompt-shields"]
  unsupported_in_cloud = var.cloud == "usgov" ? [
    for cap in local.capability_candidates : cap
    if !contains(var.usgov_supported_capabilities, cap)
  ] : []

  activity_log_categories = [
    "Administrative",
    "Security",
    "ServiceHealth",
    "Alert",
    "Recommendation",
    "Policy",
    "Autoscale",
    "ResourceHealth",
  ]
}

resource "azurerm_log_analytics_workspace" "siem" {
  name                         = "log-${var.prefix}-siem-${local.suffix}"
  location                     = var.location
  resource_group_name          = var.resource_group_name
  sku                          = "PerGB2018"
  retention_in_days            = var.retention_in_days
  daily_quota_gb               = var.daily_quota_gb
  local_authentication_enabled = false
  tags                         = merge(var.tags, { "avd-siem-role" = "siem-workspace" })

  lifecycle {
    precondition {
      condition     = !var.enable_sentinel || (var.attest_defender_portal_state && !var.defender_portal_linked && !var.sentinel_data_lake_attached)
      error_message = "enable_sentinel=true requires attest_defender_portal_state=true and neither defender_portal_linked nor sentinel_data_lake_attached active."
    }

    precondition {
      condition     = var.cloud != "usgov" || !var.enable_sentinel || contains(var.usgov_supported_capabilities, "sentinel")
      error_message = "enable_sentinel=true requires verified sentinel support in usgov_supported_capabilities."
    }

    precondition {
      condition     = local.effective_cap_ok
      error_message = "Projected billing-account PAYG ingestion exceeds 5 GB/mo (or daily_quota_gb > 0.02 without Billing Account Reader access)."
    }

    precondition {
      condition     = var.cloud != "usgov" || !var.aux_tables_enabled || contains(var.usgov_supported_capabilities, "auxiliary-logs")
      error_message = "aux_tables_enabled requires verified auxiliary-logs support in usgov_supported_capabilities."
    }
  }
}

resource "azurerm_storage_account" "cold_lake" {
  count                           = var.enable_cold_lake ? 1 : 0
  name                            = local.storage_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  access_tier                     = "Hot"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  tags                            = merge(var.tags, { "avd-siem-role" = "cold-lake" })

  network_rules {
    default_action             = "Deny"
    bypass                     = ["AzureServices"]
    ip_rules                   = var.allowed_operator_ip_prefixes
    virtual_network_subnet_ids = var.allowed_subnet_ids

    dynamic "private_link_access" {
      for_each = var.resource_instance_access_rules
      content {
        endpoint_resource_id = private_link_access.value.endpoint_resource_id
        endpoint_tenant_id   = private_link_access.value.endpoint_tenant_id
      }
    }
  }
}

resource "azurerm_storage_container" "raw_logs" {
  count                 = var.enable_cold_lake && var.enable_raw_logs_container ? 1 : 0
  name                  = "raw-logs"
  storage_account_id    = azurerm_storage_account.cold_lake[0].id
  container_access_type = "private"
}

resource "azurerm_storage_container" "compacted_parquet" {
  count                 = var.enable_cold_lake && var.enable_compacted_parquet_container ? 1 : 0
  name                  = "compacted-parquet"
  storage_account_id    = azurerm_storage_account.cold_lake[0].id
  container_access_type = "private"
}

# Lifecycle tierToCool applies strictly to compacted Parquet block blobs; raw-logs append blobs stay on Hot.
resource "azurerm_storage_management_policy" "cold_lake" {
  count              = var.enable_cold_lake && var.enable_compacted_parquet_container && var.cool_after_days >= 30 ? 1 : 0
  storage_account_id = azurerm_storage_account.cold_lake[0].id

  rule {
    name    = "cool-compacted-parquet"
    enabled = true

    filters {
      prefix_match = ["compacted-parquet/"]
      blob_types   = ["blockBlob"]
    }

    actions {
      base_blob {
        tier_to_cool_after_days_since_modification_greater_than = var.cool_after_days
      }
    }
  }
}

# Write-once compaction role: grants blobs/add/action without blobs/write (overwrite) or delete.
# Caveat: blobs/add/action also permits Append Block and Snapshot operations; pair with container-scoped ABAC and no secondary write role.
resource "azurerm_role_definition" "compacted_write_once" {
  count       = var.enable_cold_lake && var.enable_compacted_parquet_container ? 1 : 0
  name        = "${var.prefix}-compacted-parquet-writeonce"
  scope       = local.rg_scope
  description = "Write-once compaction access on compacted-parquet without overwrite or delete permissions."

  permissions {
    actions          = []
    not_actions      = []
    data_actions     = ["Microsoft.Storage/storageAccounts/blobServices/containers/blobs/add/action"]
    not_data_actions = ["Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write", "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete"]
  }

  assignable_scopes = [local.rg_scope]
}

resource "azurerm_role_assignment" "compacted_write_once" {
  count              = var.enable_cold_lake && var.enable_compacted_parquet_container && var.compaction_principal_id != null ? 1 : 0
  scope              = azurerm_storage_account.cold_lake[0].id
  role_definition_id = azurerm_role_definition.compacted_write_once[0].role_definition_resource_id
  principal_id       = var.compaction_principal_id
  condition          = "@Resource[Microsoft.Storage/storageAccounts/blobServices/containers:name] StringEquals 'compacted-parquet'"
  condition_version  = "2.0"
}

resource "azurerm_monitor_diagnostic_setting" "subscription_activity" {
  name                       = "${var.prefix}-sub-activity"
  target_resource_id         = var.subscription_id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.siem.id
  storage_account_id         = var.enable_cold_lake && var.export_activity_to_blob ? azurerm_storage_account.cold_lake[0].id : null

  dynamic "enabled_log" {
    for_each = toset(local.activity_log_categories)
    content {
      category = enabled_log.value
    }
  }
}

resource "azurerm_monitor_activity_log_alert" "admin_security" {
  for_each            = local.alert_ops
  name                = "${var.prefix}-admin-${substr(sha1(each.value), 0, 8)}"
  location            = "global"
  resource_group_name = var.resource_group_name
  scopes              = [var.subscription_id]
  description         = "Detects administrative security configuration changes at $0 alert rule cost."
  enabled             = true
  tags                = var.tags

  criteria {
    category       = "Administrative"
    operation_name = each.value
  }

  dynamic "action" {
    for_each = var.action_group_id != null ? [var.action_group_id] : []
    content {
      action_group_id = action.value
    }
  }

  lifecycle {
    precondition {
      condition     = (var.existing_activity_log_alert_count + length(local.alert_ops)) <= var.activity_log_alert_ceiling
      error_message = "Total subscription Activity Log Alert rules would exceed activity_log_alert_ceiling (hard Azure cap is 100)."
    }
  }
}
