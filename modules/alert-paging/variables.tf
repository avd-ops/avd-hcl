variable "prefix" {
  description = "Short naming prefix for alert paging resources (lowercase alphanumeric and hyphens, 3-12 chars)."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9-]{3,12}$", var.prefix))
    error_message = "prefix must be 3-12 lowercase alphanumeric characters or hyphens."
  }
}

variable "location" {
  description = "Secondary platform-management Azure region for failure-isolated alert paging."
  type        = string
}

variable "resource_group_name" {
  description = "Existing resource group in the secondary platform-management region."
  type        = string
}

variable "subscription_id" {
  description = "Azure subscription resource ID (/subscriptions/<uuid>) hosting the paging resource group."
  type        = string
  validation {
    condition     = can(regex("^/subscriptions/[0-9a-fA-F-]{36}$", var.subscription_id))
    error_message = "subscription_id must be a /subscriptions/<uuid> resource ID."
  }
}

variable "tags" {
  description = "Tags applied to all created alert paging resources."
  type        = map(string)
  default     = {}
}

variable "python_runtime_version" {
  description = "Python runtime version for Flex Consumption apps."
  type        = string
  default     = "3.12"
  validation {
    condition     = contains(["3.11", "3.12"], var.python_runtime_version)
    error_message = "python_runtime_version must be 3.11 or 3.12."
  }
}

variable "storage_replication_type" {
  description = "Storage replication type across stpaginghub, stpagingack, and stpagingops (LRS for $0-$2/mo baseline; RAGRS requires allow_paid_ragrs = true)."
  type        = string
  default     = "LRS"
  validation {
    condition     = contains(["LRS", "RAGRS"], var.storage_replication_type)
    error_message = "storage_replication_type must be LRS or RAGRS."
  }
}

variable "allow_paid_ragrs" {
  description = "Explicit opt-in required when setting storage_replication_type = RAGRS (sits outside the $0-$2/mo LRS baseline)."
  type        = bool
  default     = false
}

variable "storage_network_default_action" {
  description = "Storage network default action (Allow for VNet-free $0-$2/mo Flex Consumption relying on Entra RBAC + allowSharedKeyAccess=false; Deny only when subnet/IP rules are supplied)."
  type        = string
  default     = "Allow"
  validation {
    condition     = contains(["Allow", "Deny"], var.storage_network_default_action)
    error_message = "storage_network_default_action must be Allow or Deny."
  }
}

variable "allowed_subnet_ids" {
  description = "Optional subnet IDs permitted on storage accounts when storage_network_default_action = Deny."
  type        = list(string)
  default     = []
}

variable "allowed_operator_ip_prefixes" {
  description = "Optional operator IPv4/CIDR prefixes permitted on storage firewalls (/32 stripped for Storage ip_rules; /31 rejected) and Function App SCM endpoints."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for p in var.allowed_operator_ip_prefixes : !endswith(p, "/31")])
    error_message = "Azure Storage ip_rules and App Service SCM reject /31 prefixes; use /32 or /30+."
  }
}

variable "shared_key_deny_policy_definition_id" {
  description = "Optional built-in or custom Azure Policy definition ID to enforce allowSharedKeyAccess = false at resource-group scope."
  type        = string
  default     = null
}

variable "durable_task_hub_name" {
  description = "Durable Task Hub name on stpaginghub (3-45 alphanumeric chars)."
  type        = string
  default     = "PagingHub"
  validation {
    condition     = can(regex("^[A-Za-z][A-Za-z0-9]{2,44}$", var.durable_task_hub_name))
    error_message = "durable_task_hub_name must start with a letter and be 3-45 alphanumeric characters."
  }
}

variable "chat_channel_type" {
  description = "Strictly OSS outbound notification channel type for Primary/Secondary paging."
  type        = string
  default     = "ntfy"
  validation {
    condition     = contains(["mattermost", "matrix", "zulip", "ntfy", "none"], var.chat_channel_type)
    error_message = "chat_channel_type must be mattermost, matrix, zulip, ntfy, or none."
  }
}

variable "allowed_subscription_ids" {
  description = "Allowlisted subscription UUIDs permitted in func-paging-intake alertTargetIDs payloads (at least one required)."
  type        = list(string)
  validation {
    condition     = length(var.allowed_subscription_ids) > 0 && alltrue([for s in var.allowed_subscription_ids : can(regex("^[0-9a-fA-F-]{36}$", s))])
    error_message = "allowed_subscription_ids must contain at least one 36-char subscription UUID."
  }
}

variable "create_entra_apps" {
  description = "Create Entra ID app registrations and service principals for intake, ack, and guard (set false when provisioned in separate privileged bootstrap)."
  type        = bool
  default     = false
}

variable "intake_entra_client_id" {
  description = "Entra application client ID for func-paging-intake UseAadAuth (required when create_entra_apps = false)."
  type        = string
  default     = null
}

variable "intake_entra_sp_object_id" {
  description = "Entra enterprise service principal object ID for func-paging-intake Action Group aad_auth (required when create_entra_apps = false)."
  type        = string
  default     = null
}

variable "intake_entra_audience" {
  description = "Dedicated Entra token audience URI for func-paging-intake."
  type        = string
  default     = "api://func-paging-intake"
}

variable "ack_entra_client_id" {
  description = "Entra application client ID for func-paging-ack Easy Auth (required when create_entra_apps = false)."
  type        = string
  default     = null
}

variable "ack_entra_audience" {
  description = "Entra audience URI for func-paging-ack."
  type        = string
  default     = "api://func-paging-ack"
}

variable "ack_allowed_group_ids" {
  description = "Entra responder security group object IDs permitted to access func-paging-ack."
  type        = list(string)
  default     = []
}

variable "ack_allowed_identity_ids" {
  description = "Entra responder object IDs permitted to access func-paging-ack when not using group claims."
  type        = list(string)
  default     = []
}

variable "guard_entra_client_id" {
  description = "Entra application client ID for func-paging-guard UseAadAuth (required when create_entra_apps = false)."
  type        = string
  default     = null
}

variable "guard_entra_sp_object_id" {
  description = "Entra enterprise service principal object ID for func-paging-guard Action Group aad_auth (required when create_entra_apps = false)."
  type        = string
  default     = null
}

variable "guard_entra_audience" {
  description = "Dedicated Entra token audience URI for func-paging-guard (distinct from intake_entra_audience)."
  type        = string
  default     = "api://func-paging-guard"
}

variable "azure_monitor_allowed_app_ids" {
  description = "Allowlisted Entra caller app IDs (Azure Monitor Action Group / first-party webhook app IDs) for intake and guard (at least one required)."
  type        = list(string)
  validation {
    condition     = length(var.azure_monitor_allowed_app_ids) > 0 && alltrue([for id in var.azure_monitor_allowed_app_ids : can(regex("^[0-9a-fA-F-]{36}$", id))])
    error_message = "azure_monitor_allowed_app_ids must contain at least one 36-char Entra application UUID."
  }
}

variable "ack_hmac_current_version" {
  description = "Current 32-hex Key Vault secret version ID for /secrets/ack-hmac."
  type        = string
  default     = ""
  validation {
    condition     = var.ack_hmac_current_version == "" || can(regex("^[0-9a-f]{32}$", var.ack_hmac_current_version))
    error_message = "ack_hmac_current_version must be empty or 32 lowercase hex characters."
  }
}

variable "ack_hmac_allowed_versions" {
  description = "Allowlisted 32-hex Key Vault secret version IDs for /secrets/ack-hmac (>=24h rotation grace)."
  type        = list(string)
  default     = []
}

variable "ack_csrf_current_version" {
  description = "Current 32-hex Key Vault secret version ID for /secrets/ack-csrf."
  type        = string
  default     = ""
  validation {
    condition     = var.ack_csrf_current_version == "" || can(regex("^[0-9a-f]{32}$", var.ack_csrf_current_version))
    error_message = "ack_csrf_current_version must be empty or 32 lowercase hex characters."
  }
}

variable "ack_csrf_allowed_versions" {
  description = "Allowlisted 32-hex Key Vault secret version IDs for /secrets/ack-csrf (>=24h rotation grace)."
  type        = list(string)
  default     = []
}

variable "webhook_ntfy_current_version" {
  description = "Current 32-hex Key Vault secret version ID for /secrets/webhook-ntfy."
  type        = string
  default     = ""
  validation {
    condition     = var.webhook_ntfy_current_version == "" || can(regex("^[0-9a-f]{32}$", var.webhook_ntfy_current_version))
    error_message = "webhook_ntfy_current_version must be empty or 32 lowercase hex characters."
  }
}

variable "webhook_chat_current_version" {
  description = "Current 32-hex Key Vault secret version ID for /secrets/webhook-chat."
  type        = string
  default     = ""
  validation {
    condition     = var.webhook_chat_current_version == "" || can(regex("^[0-9a-f]{32}$", var.webhook_chat_current_version))
    error_message = "webhook_chat_current_version must be empty or 32 lowercase hex characters."
  }
}

variable "key_vault_purge_protection_enabled" {
  description = "Enable Key Vault purge protection (false in lab so Step 6 teardown can purge cleanly; true for always-on reference)."
  type        = bool
  default     = false
}

variable "key_vault_soft_delete_retention_days" {
  description = "Key Vault soft-delete retention days (7 minimum in lab, 90 in always-on reference)."
  type        = number
  default     = 7
  validation {
    condition     = var.key_vault_soft_delete_retention_days >= 7 && var.key_vault_soft_delete_retention_days <= 90
    error_message = "key_vault_soft_delete_retention_days must be between 7 and 90."
  }
}

variable "key_vault_suffix" {
  description = "Optional deterministic suffix override for Key Vault naming when Purge Protection requires recreation under a new suffix."
  type        = string
  default     = null
}

variable "schedule_operator_principal_ids" {
  description = "Principal object IDs granted Storage Table Data Contributor strictly on stpagingops OnCallSchedule and OnCallOverrides."
  type        = list(string)
  default     = []
}

variable "retention_operator_principal_ids" {
  description = "Principal object IDs granted least-privilege retention/break-glass access on stpaginghub and stpagingack AckNonces."
  type        = list(string)
  default     = []
}

variable "fallback_email_addresses" {
  description = "Operator email addresses for ag-paging-fallback-free."
  type        = list(string)
  validation {
    condition     = length(var.fallback_email_addresses) > 0
    error_message = "At least one fallback_email_addresses entry is required for ag-paging-fallback-free."
  }
}

variable "fallback_push_emails" {
  description = "Azure mobile app push notification emails for ag-paging-fallback-free."
  type        = list(string)
  default     = []
}

variable "budget_email_addresses" {
  description = "Operator email addresses for ag-paging-budget-warn and ag-paging-budget-stop (defaults to fallback_email_addresses when empty)."
  type        = list(string)
  default     = []
}

variable "budget_push_emails" {
  description = "Azure mobile app push notification emails for ag-paging-budget-warn and ag-paging-budget-stop."
  type        = list(string)
  default     = []
}

variable "enable_pstn_fallback" {
  description = "Optional US-only SMS/Voice fallback Action Group (ag-paging-fallback-pstn) with Resolved suppressed on Voice; omitted in non-US $0-$2/mo tiers."
  type        = bool
  default     = false
}

variable "allow_paid_non_us_pstn" {
  description = "Explicit opt-in required to allow non-US (country_code != 1) PSTN receivers outside US free grants."
  type        = bool
  default     = false
}

variable "pstn_sms_receivers" {
  description = "Optional US-only SMS receivers for ag-paging-fallback-pstn."
  type = list(object({
    name         = string
    country_code = string
    phone_number = string
  }))
  default = []
}

variable "pstn_voice_receivers" {
  description = "Optional US-only Voice receivers for ag-paging-fallback-pstn."
  type = list(object({
    name         = string
    country_code = string
    phone_number = string
  }))
  default = []
}

variable "enable_app_insights" {
  description = "Temporary explicit-RG-scoped staging Application Insights and Log Analytics workspace (disabled by default in $0 idle lab)."
  type        = bool
  default     = false
}

variable "staging_log_analytics_daily_quota_gb" {
  description = "Daily cap in GB/day for temporary staging Log Analytics workspace when enable_app_insights = true."
  type        = number
  default     = 0.05
  validation {
    condition     = var.staging_log_analytics_daily_quota_gb > 0
    error_message = "staging_log_analytics_daily_quota_gb must be greater than 0."
  }
}

variable "staging_log_analytics_retention_days" {
  description = "Retention days for temporary staging Log Analytics workspace when enable_app_insights = true."
  type        = number
  default     = 30
  validation {
    condition     = var.staging_log_analytics_retention_days >= 30 && var.staging_log_analytics_retention_days <= 730
    error_message = "staging_log_analytics_retention_days must be between 30 and 730."
  }
}

variable "budget_start_date" {
  description = "First day of the month in RFC3339 UTC format (YYYY-MM-01T00:00:00Z) for Azure Consumption Budgets."
  type        = string
  validation {
    condition     = can(regex("^\\d{4}-\\d{2}-01T00:00:00Z$", var.budget_start_date))
    error_message = "budget_start_date must be YYYY-MM-01T00:00:00Z."
  }
}

variable "budget_warn_amount" {
  description = "Monthly early-warning budget cap in USD routed strictly to ag-paging-budget-warn Email/Push."
  type        = number
  default     = 1.50
  validation {
    condition     = var.budget_warn_amount > 0
    error_message = "budget_warn_amount must be positive."
  }
}

variable "budget_stop_amount" {
  description = "Monthly circuit-breaker stop budget cap in USD routed to ag-paging-budget-stop."
  type        = number
  default     = 2.00
  validation {
    condition     = var.budget_stop_amount > 0
    error_message = "budget_stop_amount must be positive."
  }
}

variable "enable_staging_budget" {
  description = "Provision separate $10.00/mo staging proving-check budget so temporary staging LA/App Insights ingestion never trips the $2.00/mo paging stop."
  type        = bool
  default     = false
}

variable "staging_resource_group_name" {
  description = "Optional isolated resource group name for temporary staging Log Analytics, Application Insights, and $10/mo staging budget (prevents staging telemetry from tripping the $2/mo paging stop)."
  type        = string
  default     = null
}

variable "staging_budget_amount" {
  description = "Monthly staging proving-check budget amount in USD when enable_staging_budget = true."
  type        = number
  default     = 10.00
}

variable "workload_resource_group_scopes" {
  description = "Onboarded workload resource group IDs covered by apr-budget-halt and apr-budget-halt-fallback."
  type        = list(string)
  default     = []
}

variable "workload_subscription_budgets" {
  description = "Optional onboarded workload subscriptions receiving local $2.00/mo budgets wired to ag-paging-budget-warn / ag-paging-budget-stop."
  type = map(object({
    subscription_id = string
    amount          = optional(number, 2.00)
  }))
  default = {}
}

variable "enable_canary_alert_rule" {
  description = "Enable the on-demand paging-canary Metric Alert rule targeting webhook-only ag-paging-canary (false in $0 idle lab)."
  type        = bool
  default     = false
}

variable "maintenance_suppression_schedules" {
  description = "Optional planned AVD maintenance suppression schedules (excluding paging-health rules)."
  type = map(object({
    scopes          = list(string)
    effective_from  = string
    effective_until = string
    time_zone       = string
  }))
  default = {}
}

variable "extra_guard_action_rule_ids" {
  description = "Optional workload-RG Alert Processing Rule IDs that func-paging-guard MI is authorized to toggle on $2.00/mo breach."
  type        = list(string)
  default     = []
}

variable "extra_guard_metric_alert_ids" {
  description = "Optional paid workload Metric Alert IDs that func-paging-guard MI is authorized to disable on $2.00/mo breach."
  type        = list(string)
  default     = []
}
