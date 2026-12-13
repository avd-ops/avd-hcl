variable "prefix" {
  description = "Short naming prefix for near-zero SIEM resources (lowercase alphanumeric and hyphens, 3-16 chars)."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9-]{3,16}$", var.prefix))
    error_message = "prefix must be 3-16 lowercase alphanumeric characters or hyphens."
  }
}

variable "location" {
  description = "Azure region for the Log Analytics workspace and cold-lake storage account."
  type        = string
}

variable "cloud" {
  description = "Target Azure cloud profile aligned with avd-assess C26."
  type        = string
  default     = "commercial"
  validation {
    condition     = contains(["commercial", "usgov"], var.cloud)
    error_message = "cloud must be commercial or usgov."
  }
}

variable "resource_group_name" {
  description = "Resource group holding the Log Analytics workspace, cold-lake storage account, and Activity Log Alerts."
  type        = string
}

variable "subscription_id" {
  description = "Target Azure subscription resource ID (/subscriptions/<id>) for Activity Log Alerts and AzureActivity diagnostics."
  type        = string
}

variable "tags" {
  description = "Tags applied to all created resources."
  type        = map(string)
  default     = {}
}

variable "daily_quota_gb" {
  description = "Log Analytics workspace daily ingestion cap in GB/day (0.05 default in lab)."
  type        = number
  default     = 0.05
  validation {
    condition     = var.daily_quota_gb > 0
    error_message = "daily_quota_gb must be greater than 0."
  }
}

variable "retention_in_days" {
  description = "Log Analytics workspace retention in days (31 default in lab)."
  type        = number
  default     = 31
  validation {
    condition     = var.retention_in_days >= 30 && var.retention_in_days <= 730
    error_message = "retention_in_days must be between 30 and 730."
  }
}

variable "enable_sentinel" {
  description = "Opt-in Microsoft Sentinel flag (disabled from day 0 in lab; blocked if Defender portal or Data Lake is active)."
  type        = bool
  default     = false
}

variable "defender_portal_linked" {
  description = "Set true by preflight when the target workspace or tenant is already linked to the unified Defender portal."
  type        = bool
  default     = false
}

variable "sentinel_data_lake_attached" {
  description = "Set true by preflight when Sentinel Data Lake is already attached in the tenant/region."
  type        = bool
  default     = false
}

variable "attest_defender_portal_state" {
  description = "Explicit operator attestation confirming tenant Defender portal and Sentinel Data Lake state before enabling Sentinel."
  type        = bool
  default     = false
}

variable "billing_account_read_access" {
  description = "Whether Billing Account Reader preflight verified existing PAYG Log Analytics consumption."
  type        = bool
  default     = false
}

variable "block_on_unverified_billing_read" {
  description = "Fail plan when billing_account_read_access is false and daily_quota_gb > 0.02 (default aligns to Bicep warn/tighten via preflight)."
  type        = bool
  default     = false
}

variable "existing_billing_account_payg_gb" {
  description = "Existing billing-account-wide PAYG Log Analytics ingestion in GB/month."
  type        = number
  default     = 0
  validation {
    condition     = var.existing_billing_account_payg_gb >= 0
    error_message = "existing_billing_account_payg_gb must be non-negative."
  }
}

variable "estimated_burst_gb" {
  description = "Monthly burst margin above dailyQuotaGb before daily cutoff takes effect."
  type        = number
  default     = 0.25
  validation {
    condition     = var.estimated_burst_gb >= 0
    error_message = "estimated_burst_gb must be non-negative."
  }
}

variable "enable_cold_lake" {
  description = "Deploy the separated Standard_LRS cold-lake Blob storage account for Azure Monitor insights-* exports."
  type        = bool
  default     = true
}

variable "enable_raw_logs_container" {
  description = "Create optional raw-logs staging container inside the cold-lake account (off by default; Azure Monitor writes natively to insights-activity-logs and insights-logs-*)."
  type        = bool
  default     = false
}

variable "export_activity_to_blob" {
  description = "Also export subscription AzureActivity logs to the cold-lake Blob storage account."
  type        = bool
  default     = true
}

variable "enable_compacted_parquet_container" {
  description = "Create optional compacted-parquet container, write-once custom role, and Cool tiering on block blobs."
  type        = bool
  default     = false
}

variable "compaction_principal_id" {
  description = "Optional object ID granted the ABAC-conditioned write-once compaction role on compacted-parquet."
  type        = string
  default     = null
}

variable "compaction_principal_type" {
  description = "Principal type for compaction_principal_id (ServicePrincipal, User, Group, etc.)."
  type        = string
  default     = "ServicePrincipal"
}

variable "cool_after_days" {
  description = "Days before moving compacted Parquet block blobs to Cool tier (>= 30; never applied to raw-logs append blobs)."
  type        = number
  default     = 30
  validation {
    condition     = var.cool_after_days >= 30
    error_message = "cool_after_days must be at least 30 to avoid Cool early-deletion penalties."
  }
}

variable "allowed_operator_ip_prefixes" {
  description = "Explicit operator or same-region compute IPv4/CIDR rules allowed through the cold-lake storage firewall."
  type        = list(string)
  default     = []
}

variable "allowed_subnet_ids" {
  description = "Subnet IDs allowed via free Service Endpoints on the cold-lake storage account."
  type        = list(string)
  default     = []
}

variable "resource_instance_access_rules" {
  description = "Optional resource instance rules for same-tenant Azure resource access to the cold-lake storage account."
  type = list(object({
    endpoint_resource_id = string
    endpoint_tenant_id   = string
  }))
  default = []
}

variable "enable_activity_log_alerts" {
  description = "Deploy $0 Azure Activity Log Alert rules for administrative security changes."
  type        = bool
  default     = true
}

variable "existing_activity_log_alert_count" {
  description = "Existing Activity Log Alert rules in the subscription (all types, toward the hard 100-rule limit)."
  type        = number
  default     = 0
  validation {
    condition     = var.existing_activity_log_alert_count >= 0
    error_message = "existing_activity_log_alert_count must be non-negative."
  }
}

variable "activity_log_alert_ceiling" {
  description = "Maximum allowed total Activity Log Alert rules after deployment (leaves headroom under 100)."
  type        = number
  default     = 80
  validation {
    condition     = var.activity_log_alert_ceiling > 0 && var.activity_log_alert_ceiling <= 100
    error_message = "activity_log_alert_ceiling must be between 1 and 100."
  }
}

variable "activity_log_alert_operations" {
  description = "Administrative operation names monitored by Activity Log Alerts."
  type        = list(string)
  default = [
    "Microsoft.Authorization/roleAssignments/write",
    "Microsoft.Authorization/policyAssignments/write",
    "Microsoft.Insights/diagnosticSettings/write",
    "Microsoft.Insights/diagnosticSettings/delete",
  ]
}

variable "action_group_id" {
  description = "Optional Action Group resource ID attached to Activity Log Alerts."
  type        = string
  default     = null
}

variable "aux_tables_enabled" {
  description = "Flag recording whether Log Analytics Auxiliary Logs are opted in (gated in usgov)."
  type        = bool
  default     = false
}

variable "usgov_supported_capabilities" {
  description = "Capabilities verified as supported when cloud == usgov; omitted items report as unsupported-in-cloud."
  type        = list(string)
  default     = []
}
