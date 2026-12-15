# Adapted from avd-ops serverless-alert-paging-spec (MIT) and Decision 0040; see CREDITS.md.
# Provider note: callers using azurerm against shared_access_key_enabled = false should set
# storage_use_azuread = true on provider "azurerm".

data "azurerm_client_config" "current" {}

locals {
  clean_prefix = replace(var.prefix, "-", "")
  suffix       = substr(sha1("${var.subscription_id}/${var.resource_group_name}/${var.prefix}"), 0, 6)
  kv_suffix    = coalesce(var.key_vault_suffix, local.suffix)
  tenant_id    = data.azurerm_client_config.current.tenant_id
  rg_scope     = "${var.subscription_id}/resourceGroups/${var.resource_group_name}"

  st_hub_name = substr("st${local.clean_prefix}hub${local.suffix}", 0, 24)
  st_ack_name = substr("st${local.clean_prefix}ack${local.suffix}", 0, 24)
  st_ops_name = substr("st${local.clean_prefix}ops${local.suffix}", 0, 24)
  kv_name     = substr("kv-${var.prefix}-pg-${local.kv_suffix}", 0, 24)

  intake_app_name = "func-${var.prefix}-paging-intake-${local.suffix}"
  ack_app_name    = "func-${var.prefix}-paging-ack-${local.suffix}"
  guard_app_name  = "func-${var.prefix}-paging-guard-${local.suffix}"

  budget_emails = length(var.budget_email_addresses) > 0 ? var.budget_email_addresses : var.fallback_email_addresses
  budget_pushes = length(var.budget_push_emails) > 0 ? var.budget_push_emails : var.fallback_push_emails

  intake_client_id    = var.create_entra_apps ? azuread_application.intake[0].client_id : var.intake_entra_client_id
  intake_sp_object_id = var.create_entra_apps ? azuread_service_principal.intake[0].object_id : var.intake_entra_sp_object_id
  ack_client_id       = var.create_entra_apps ? azuread_application.ack[0].client_id : var.ack_entra_client_id
  guard_client_id     = var.create_entra_apps ? azuread_application.guard[0].client_id : var.guard_entra_client_id
  guard_sp_object_id  = var.create_entra_apps ? azuread_service_principal.guard[0].object_id : var.guard_entra_sp_object_id

  storage_ip_rules = [for p in var.allowed_operator_ip_prefixes : trimsuffix(p, "/32")]

  common_tags = merge(var.tags, {
    workload   = "avd-alert-paging"
    managed-by = "terraform"
  })

  guard_health_alert_name = "alert-${var.prefix}-guard-job-failure"
  canary_alert_rule_name  = "alert-${var.prefix}-paging-canary"
  canary_alert_rule_id    = "${local.rg_scope}/providers/Microsoft.Insights/metricAlerts/${local.canary_alert_rule_name}"
  paging_health_rule_names = [
    "alert-${var.prefix}-intake-http5xx",
    "alert-${var.prefix}-ack-http5xx",
    "alert-${var.prefix}-intake-http401",
    local.guard_health_alert_name,
    "alert-${var.prefix}-paging-stop-action",
    "alert-${var.prefix}-paging-delete-action",
  ]
}

# ---------------------------------------------------------------------------------------------
# Isolated Storage Accounts (stpaginghub, stpagingack, stpagingops)

resource "azurerm_storage_account" "hub" {
  name                            = local.st_hub_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.storage_replication_type
  access_tier                     = "Hot"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  tags                            = merge(local.common_tags, { "avd-paging-role" = "stpaginghub" })

  network_rules {
    default_action             = var.storage_network_default_action
    bypass                     = ["AzureServices"]
    ip_rules                   = local.storage_ip_rules
    virtual_network_subnet_ids = var.allowed_subnet_ids
  }

  lifecycle {
    precondition {
      condition     = var.storage_replication_type != "RAGRS" || var.allow_paid_ragrs
      error_message = "RAGRS replication sits outside the $0-$2/mo LRS baseline and requires allow_paid_ragrs = true."
    }
    precondition {
      condition     = var.intake_entra_audience != var.guard_entra_audience
      error_message = "guard_entra_audience must be distinct from intake_entra_audience."
    }
    precondition {
      condition     = var.budget_warn_amount < var.budget_stop_amount
      error_message = "budget_warn_amount must be strictly less than budget_stop_amount."
    }
    precondition {
      condition     = var.storage_network_default_action != "Deny" || (length(var.allowed_subnet_ids) + length(var.allowed_operator_ip_prefixes)) > 0
      error_message = "storage_network_default_action = Deny requires at least one allowed_subnet_ids or allowed_operator_ip_prefixes entry."
    }
    precondition {
      condition     = !var.enable_pstn_fallback || var.allow_paid_non_us_pstn || alltrue([for r in concat(var.pstn_sms_receivers, var.pstn_voice_receivers) : r.country_code == "1"])
      error_message = "PSTN fallback requires US country_code = 1 unless allow_paid_non_us_pstn = true."
    }
  }
}

resource "azurerm_storage_account" "ack" {
  name                            = local.st_ack_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.storage_replication_type
  access_tier                     = "Hot"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  tags                            = merge(local.common_tags, { "avd-paging-role" = "stpagingack" })

  network_rules {
    default_action             = var.storage_network_default_action
    bypass                     = ["AzureServices"]
    ip_rules                   = local.storage_ip_rules
    virtual_network_subnet_ids = var.allowed_subnet_ids
  }
}

resource "azurerm_storage_account" "ops" {
  name                            = local.st_ops_name
  location                        = var.location
  resource_group_name             = var.resource_group_name
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.storage_replication_type
  access_tier                     = "Hot"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  tags                            = merge(local.common_tags, { "avd-paging-role" = "stpagingops" })

  network_rules {
    default_action             = var.storage_network_default_action
    bypass                     = ["AzureServices"]
    ip_rules                   = local.storage_ip_rules
    virtual_network_subnet_ids = var.allowed_subnet_ids
  }
}

# Optional RG-scoped Azure Policy Deny reinforcing shared_access_key_enabled = false.
resource "azurerm_resource_group_policy_assignment" "deny_shared_key" {
  count                = var.shared_key_deny_policy_definition_id != null ? 1 : 0
  name                 = "${var.prefix}-deny-st-key"
  resource_group_id    = local.rg_scope
  policy_definition_id = var.shared_key_deny_policy_definition_id
  description          = "Enforce allowSharedKeyAccess = false across paging storage accounts."
  enforce              = true
}

# Containers
resource "azurerm_storage_container" "hub" {
  for_each = toset([
    "deploy-intake",
    "azure-webjobs-hosts",
    "azure-webjobs-secrets",
    "${lower(var.durable_task_hub_name)}-leases",
  ])
  name                  = each.key
  storage_account_id    = azurerm_storage_account.hub.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "ack" {
  for_each              = toset(["deploy-ack", "azure-webjobs-hosts", "azure-webjobs-secrets"])
  name                  = each.key
  storage_account_id    = azurerm_storage_account.ack.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "ops" {
  for_each              = toset(["deploy-guard", "azure-webjobs-hosts", "azure-webjobs-secrets"])
  name                  = each.key
  storage_account_id    = azurerm_storage_account.ops.id
  container_access_type = "private"
}

# Queues on stpaginghub (partitionCount = 1 => single control-00 queue + workitems + ack-events + pre-created ack-events-poison)
resource "azurerm_storage_queue" "hub" {
  for_each           = toset(["control-00", "workitems", "ack-events", "ack-events-poison"])
  name               = each.key
  storage_account_id = azurerm_storage_account.hub.id
}

# Tables on stpaginghub
resource "azurerm_storage_table" "hub" {
  for_each = toset([
    "IncidentLocks",
    "ResolvedTombstones",
    "${var.durable_task_hub_name}Instances",
    "${var.durable_task_hub_name}History",
    "${var.durable_task_hub_name}Partitions",
  ])
  name               = each.key
  storage_account_id = azurerm_storage_account.hub.id
}

# Tables on stpagingack
resource "azurerm_storage_table" "ack" {
  name               = "AckNonces"
  storage_account_id = azurerm_storage_account.ack.id
}

# Tables on stpagingops
resource "azurerm_storage_table" "ops" {
  for_each           = toset(["OnCallSchedule", "OnCallOverrides", "CircuitBreakerState"])
  name               = each.key
  storage_account_id = azurerm_storage_account.ops.id
}

# ---------------------------------------------------------------------------------------------
# Key Vault (publicNetworkAccess = Enabled in VNet-free $0-$2/mo tier; exact secret-ID RBAC)

resource "azurerm_key_vault" "paging" {
  name                          = local.kv_name
  location                      = var.location
  resource_group_name           = var.resource_group_name
  tenant_id                     = local.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true
  purge_protection_enabled      = var.key_vault_purge_protection_enabled
  soft_delete_retention_days    = var.key_vault_soft_delete_retention_days
  public_network_access_enabled = true
  tags                          = local.common_tags

  network_acls {
    default_action             = var.storage_network_default_action
    bypass                     = "AzureServices"
    ip_rules                   = var.allowed_operator_ip_prefixes
    virtual_network_subnet_ids = var.allowed_subnet_ids
  }
}

# ---------------------------------------------------------------------------------------------
# Optional Entra ID Applications (disabled by default for privileged bootstrap separation)

resource "azuread_application" "intake" {
  count            = var.create_entra_apps ? 1 : 0
  display_name     = "${var.prefix}-func-paging-intake"
  sign_in_audience = "AzureADMyOrg"
  identifier_uris  = [var.intake_entra_audience]
}

resource "azuread_service_principal" "intake" {
  count                        = var.create_entra_apps ? 1 : 0
  client_id                    = azuread_application.intake[0].client_id
  app_role_assignment_required = true
}

resource "azuread_application" "ack" {
  count            = var.create_entra_apps ? 1 : 0
  display_name     = "${var.prefix}-func-paging-ack"
  sign_in_audience = "AzureADMyOrg"
  identifier_uris  = [var.ack_entra_audience]

  web {
    redirect_uris = ["https://${local.ack_app_name}.azurewebsites.net/.auth/login/aad/callback"]
  }

  app_role {
    allowed_member_types = ["User"]
    description          = "Authorized alert paging responder allowed to view and acknowledge incidents."
    display_name         = "Paging Responder"
    enabled              = true
    id                   = uuidv5("dns", "${var.prefix}.${var.resource_group_name}.paging-responder")
    value                = "Paging.Responder"
  }
}

resource "azuread_service_principal" "ack" {
  count                        = var.create_entra_apps ? 1 : 0
  client_id                    = azuread_application.ack[0].client_id
  app_role_assignment_required = true
}

resource "azuread_application" "guard" {
  count            = var.create_entra_apps ? 1 : 0
  display_name     = "${var.prefix}-func-paging-guard"
  sign_in_audience = "AzureADMyOrg"
  identifier_uris  = [var.guard_entra_audience]
}

resource "azuread_service_principal" "guard" {
  count                        = var.create_entra_apps ? 1 : 0
  client_id                    = azuread_application.guard[0].client_id
  app_role_assignment_required = true
}
