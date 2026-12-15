mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000001"
      object_id = "00000000-0000-0000-0000-000000000002"
    }
  }

  mock_resource "azurerm_storage_account" {
    defaults = {
      id                     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.Storage/storageAccounts/sttest"
      primary_blob_endpoint  = "https://sttest.blob.core.windows.net/"
      primary_queue_endpoint = "https://sttest.queue.core.windows.net/"
      primary_table_endpoint = "https://sttest.table.core.windows.net/"
    }
  }

  mock_resource "azurerm_key_vault" {
    defaults = {
      id        = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.KeyVault/vaults/kv-test-pg"
      vault_uri = "https://kv-test-pg.vault.azure.net/"
    }
  }

  mock_resource "azurerm_service_plan" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.Web/serverfarms/asp-test"
    }
  }

  mock_resource "azurerm_function_app_flex_consumption" {
    defaults = {
      id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.Web/sites/func-test"
      default_hostname = "func-test.azurewebsites.net"
      identity = [
        {
          principal_id = "00000000-0000-0000-0000-000000000099"
          tenant_id    = "00000000-0000-0000-0000-000000000001"
          type         = "SystemAssigned"
        }
      ]
    }
  }

  mock_resource "azurerm_monitor_action_group" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.Insights/actionGroups/ag-test"
    }
  }

  mock_resource "azurerm_monitor_metric_alert" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.Insights/metricAlerts/alert-test"
    }
  }

  mock_resource "azurerm_monitor_activity_log_alert" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.Insights/activityLogAlerts/alert-act-test"
    }
  }

  mock_resource "azurerm_monitor_alert_processing_rule_suppression" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt"
    }
  }

  mock_resource "azurerm_monitor_alert_processing_rule_action_group" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-paging-test/providers/Microsoft.AlertsManagement/actionRules/apr-budget-halt-fallback"
    }
  }

  mock_resource "azurerm_role_definition" {
    defaults = {
      role_definition_resource_id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/00000000-0000-0000-0000-000000000050"
    }
  }
}

mock_provider "azapi" {}

mock_provider "azuread" {
  mock_resource "azuread_application" {
    defaults = {
      client_id = "00000000-0000-0000-0000-000000000010"
    }
  }

  mock_resource "azuread_service_principal" {
    defaults = {
      object_id = "00000000-0000-0000-0000-000000000020"
    }
  }
}

variables {
  prefix                        = "avd"
  location                      = "westus2"
  resource_group_name           = "rg-paging-test"
  subscription_id               = "/subscriptions/00000000-0000-0000-0000-000000000000"
  budget_start_date             = "2026-12-01T00:00:00Z"
  fallback_email_addresses      = ["oncall@contoso.com"]
  allowed_subscription_ids      = ["00000000-0000-0000-0000-000000000000"]
  azure_monitor_allowed_app_ids = ["00000000-0000-0000-0000-000000000020"]
  intake_entra_client_id        = "00000000-0000-0000-0000-000000000011"
  intake_entra_sp_object_id     = "00000000-0000-0000-0000-000000000012"
  ack_entra_client_id           = "00000000-0000-0000-0000-000000000013"
  guard_entra_client_id         = "00000000-0000-0000-0000-000000000014"
  guard_entra_sp_object_id      = "00000000-0000-0000-0000-000000000015"
}

run "lab_defaults_split_surface_and_guardrails" {
  command = plan

  assert {
    condition     = !azurerm_storage_account.hub.shared_access_key_enabled && !azurerm_storage_account.ack.shared_access_key_enabled && !azurerm_storage_account.ops.shared_access_key_enabled
    error_message = "All three isolated Storage accounts must disable shared key access."
  }

  assert {
    condition     = azurerm_storage_account.hub.account_replication_type == "LRS" && azurerm_storage_account.ack.account_replication_type == "LRS" && azurerm_storage_account.ops.account_replication_type == "LRS"
    error_message = "v1 baseline uses LRS replication across all three accounts."
  }

  assert {
    condition     = azurerm_service_plan.intake.sku_name == "FC1" && azurerm_service_plan.ack.sku_name == "FC1" && azurerm_service_plan.guard.sku_name == "FC1"
    error_message = "All three Function Apps run on separate FC1 Flex Consumption plans."
  }

  assert {
    condition     = azurerm_function_app_flex_consumption.intake.instance_memory_in_mb == 512 && azurerm_function_app_flex_consumption.ack.instance_memory_in_mb == 512 && azurerm_function_app_flex_consumption.guard.instance_memory_in_mb == 512
    error_message = "All three Flex Consumption apps use 512 MB instance memory."
  }

  assert {
    condition     = azurerm_function_app_flex_consumption.intake.maximum_instance_count == 3 && azurerm_function_app_flex_consumption.ack.maximum_instance_count == 2 && azurerm_function_app_flex_consumption.guard.maximum_instance_count == 1
    error_message = "Maximum instance counts match 3 / 2 / 1 (12 + 2 + 1 = 15 combined)."
  }

  assert {
    condition     = length(azurerm_function_app_flex_consumption.intake.always_ready) == 0 && length(azurerm_function_app_flex_consumption.ack.always_ready) == 0 && length(azurerm_function_app_flex_consumption.guard.always_ready) == 0
    error_message = "always-ready must remain 0 in the $0-$2/mo v1 tier."
  }

  assert {
    condition     = one(azurerm_function_app_flex_consumption.intake.site_config).ip_restriction_default_action == "Deny" && one(azurerm_function_app_flex_consumption.guard.site_config).ip_restriction_default_action == "Deny" && one(azurerm_function_app_flex_consumption.ack.site_config).ip_restriction_default_action == "Allow"
    error_message = "intake and guard deny non-AzureMonitor callers; ack stays publicly reachable behind Easy Auth."
  }

  assert {
    condition     = one(azurerm_function_app_flex_consumption.ack.auth_settings_v2).unauthenticated_action == "RedirectToLoginPage" && one(azurerm_function_app_flex_consumption.intake.auth_settings_v2).unauthenticated_action == "Return401" && one(azurerm_function_app_flex_consumption.guard.auth_settings_v2).unauthenticated_action == "Return401"
    error_message = "ack uses RedirectToLoginPage; intake and guard return 401."
  }

  assert {
    condition     = contains(one(one(azurerm_function_app_flex_consumption.guard.auth_settings_v2).active_directory_v2).allowed_audiences, "api://func-paging-guard") && !contains(one(one(azurerm_function_app_flex_consumption.guard.auth_settings_v2).active_directory_v2).allowed_audiences, "api://func-paging-intake")
    error_message = "func-paging-guard pins dedicated Entra audience api://func-paging-guard."
  }

  assert {
    condition     = one(one(azurerm_monitor_action_group.budget_stop.webhook_receiver).aad_auth).identifier_uri == "api://func-paging-guard"
    error_message = "ag-paging-budget-stop uses UseAadAuth WebhookReceiver targeting func-paging-guard."
  }

  assert {
    condition     = length(azurerm_monitor_action_group.fallback_pstn) == 0 && length(azurerm_application_insights.staging) == 0 && length(azurerm_consumption_budget_resource_group.paging_staging) == 0
    error_message = "Optional PSTN fallback, staging App Insights, and $10 staging budget stay off by default."
  }

  assert {
    condition     = azurerm_consumption_budget_resource_group.paging_warn.amount == 1.5 && azurerm_consumption_budget_resource_group.paging_stop.amount == 2.0
    error_message = "Lab budgets default to $1.50 warn and $2.00 stop."
  }

  assert {
    condition     = !azurerm_monitor_alert_processing_rule_suppression.budget_halt.enabled && !azurerm_monitor_alert_processing_rule_action_group.budget_halt_fallback.enabled
    error_message = "apr-budget-halt and apr-budget-halt-fallback are pre-provisioned disabled until $2.00 breach."
  }

  assert {
    condition     = contains(one(azurerm_role_definition.guard_compute_stopper.permissions).actions, "Microsoft.Web/sites/stop/action") && !contains(one(azurerm_role_definition.guard_compute_stopper.permissions).actions, "Microsoft.Web/sites/write") && !contains(one(azurerm_role_definition.guard_compute_stopper.permissions).actions, "Microsoft.Web/sites/delete")
    error_message = "func-paging-guard has stop/action only without sites/write or sites/delete."
  }

  assert {
    condition     = contains(keys(azurerm_role_assignment.intake_kv_secrets), "ack-hmac") && !contains(keys(azurerm_role_assignment.intake_kv_secrets), "ack-csrf") && contains(keys(azurerm_role_assignment.ack_kv_secrets), "ack-csrf")
    error_message = "Key Vault RBAC isolates ack-csrf to func-paging-ack and webhook secrets to func-paging-intake."
  }
}

run "staging_options_pstn_and_entra_app_creation" {
  command = plan

  variables {
    create_entra_apps           = true
    enable_app_insights         = true
    enable_staging_budget       = true
    staging_resource_group_name = "rg-paging-staging-test"
    enable_pstn_fallback        = true
    pstn_sms_receivers = [
      {
        name         = "us-sms"
        country_code = "1"
        phone_number = "5550100"
      }
    ]
    pstn_voice_receivers = [
      {
        name         = "us-voice"
        country_code = "1"
        phone_number = "5550101"
      }
    ]
  }

  assert {
    condition     = length(azurerm_application_insights.staging) == 1 && length(azurerm_consumption_budget_resource_group.paging_staging) == 1 && azurerm_consumption_budget_resource_group.paging_staging[0].amount == 10.0
    error_message = "Staging App Insights and $10.00 staging budget enable cleanly."
  }

  assert {
    condition     = length(azurerm_monitor_action_group.fallback_pstn) == 1 && length(azurerm_monitor_alert_processing_rule_action_group.pstn_fired_only) == 1
    error_message = "Optional US PSTN fallback deploys with Fired-only Sev0/Sev1 alert processing rule."
  }

  assert {
    condition     = azuread_service_principal.ack[0].app_role_assignment_required && azuread_service_principal.intake[0].app_role_assignment_required && azuread_service_principal.guard[0].app_role_assignment_required
    error_message = "Created Entra service principals require explicit app role assignment."
  }

  assert {
    condition     = one(azurerm_function_app_flex_consumption.ack.site_config).application_insights_connection_string == null
    error_message = "func-paging-ack keeps App Insights unset so signed ackUrl query params never enter telemetry."
  }
}

run "blocks_invalid_budget_order" {
  command = plan

  variables {
    budget_warn_amount = 2.50
    budget_stop_amount = 2.00
  }

  expect_failures = [
    azurerm_storage_account.hub
  ]
}

run "blocks_non_us_pstn_without_opt_in" {
  command = plan

  variables {
    enable_pstn_fallback = true
    pstn_sms_receivers = [
      {
        name         = "uk-sms"
        country_code = "44"
        phone_number = "7700900077"
      }
    ]
  }

  expect_failures = [
    azurerm_storage_account.hub
  ]
}

run "blocks_ragrs_without_opt_in" {
  command = plan

  variables {
    storage_replication_type = "RAGRS"
    allow_paid_ragrs         = false
  }

  expect_failures = [
    azurerm_storage_account.hub
  ]
}

run "blocks_shared_audience_between_intake_and_guard" {
  command = plan

  variables {
    guard_entra_audience = "api://func-paging-intake"
  }

  expect_failures = [
    azurerm_storage_account.hub
  ]
}
