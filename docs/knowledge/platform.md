---
title: "Platform stage: modules and gotchas"
summary: "What the platform stage builds, how each module maps to the landing zone's design, and what writing it in Terraform on azurerm 5 taught"
topic: platform
status: built-offline
last_reviewed: 2026-12-15
---

# Platform stage: modules and gotchas

`environments/example/01-platform` builds a pooled or personal Entra-joined host pool in one apply,
from the modules in `modules/`, and `environments/example/02-images` builds the Azure Compute
Gallery that `packer/avd-win11` publishes golden images into. Everything is tested offline with
`terraform test` and mocked providers; it has not run against Azure yet (that needs a written
estimate and the owner's exact go).

| Module | What it builds | Comes from |
|---|---|---|
| `foundation` | Resource groups by role (network, control plane, session hosts, storage, monitoring) | nerdio-hcl `modules/foundation` |
| `network` | Spoke VNet, session host and private endpoint subnets, NSGs, privatelink zones, optional hub peering, NAT gateway | nerdio-hcl `modules/network` |
| `fslogix-storage` | Premium Azure Files with Entra Kerberos, private endpoint, SMB roles, logs | nerdio-hcl `modules/fslogix-storage` |
| `key-vault` | RBAC vault with purge protection and a private endpoint, holding the break-glass credential | avd-landing-zone `keyVault.bicep` |
| `monitoring` | Log Analytics (Entra auth only), AVD Insights data collection rule, optional alert action group and monthly subscription budget | avd-landing-zone `monitoring.bicep` and `budget.bicep` |
| `control-plane` | Pooled or Personal host pool, registration token, desktop app group, workspace, user assignment, pooled scaling plan, diagnostics | avd-landing-zone `controlPlane.bicep` |
| `session-hosts` | Trusted Launch VMs with blue/green `host_generation` naming, a break-glass secret per host, Entra join (optional Intune), AMA, guest configuration, the two run commands, optional daily auto-shutdown, sign-in roles | avd-landing-zone `sessionHosts.bicep`, `autoShutdown.bicep` and `scripts/sessionhost/` |
| `image-gallery` | Azure Compute Gallery and Trusted Launch image definition for `02-images` and `packer/avd-win11` | nerdio-hcl `modules/image-gallery` and avd-landing-zone `imagePipeline.bicep` |
| `run-secrets` | The run's ephemeral values: a new break-glass password and the host pool's registration token | New |

The parameter schema (`schema/parameters.json`) answers the root's variables; `scripts/schema/check.py`
fails CI when a parameter points at a variable that doesn't exist, or a required variable has no
parameter.

## Lessons carried over as tests

Each is a `terraform test` run, so a change that undoes it fails CI.

- **NAT gateway IP zones follow the region** (landing zone lesson 0001): no zones means a regional
  IP. nerdio-hcl's module always sets zones 1-3, which fails in a region without zones.
- **SMB channel encryption allows AES-128-GCM and AES-256-GCM** (landing zone lesson 0028):
  AES-256-GCM alone denies Entra Kerberos sign-ins from cloud-only users. nerdio-hcl's module sets
  AES-256-GCM only.
- **The admin password is generated and kept in Key Vault** (lesson 0002), one secret per host,
  written once, because Azure applies it only at creation.
- **Extensions and run commands ignore later changes** (lesson 0026): rewriting them fails on a
  host autoscale has deallocated. A new token, tag or FSLogix setting reaches hosts by rebuilding
  them via `host_generation` (`""`, `"a"`, or `"b"`).
- **Key Vault and Log Analytics soft delete** (lessons 0022 and 0023): the provider recovers a
  soft-deleted vault and deletes the workspace permanently on destroy.
- **WDOT silent failure when its event log is missing** (lesson 0031): `packer/avd-win11/scripts/03-wdot.ps1`
  creates the `WDOT` classic event log before running `Windows_VDOT.ps1` and checks for the
  `HKLM:\SOFTWARE\WDOT` marker key afterward so a silent skip fails the image build.
- **Personal host pools skip the pooled scaling plan**: `control-plane` sets `Persistent` load
  balancing, `Automatic` or `Direct` personal assignment, `maximum_sessions_allowed = 1`, and
  `start_vm_on_connect = true`, while skipping `azurerm_virtual_desktop_scaling_plan` unless the
  pool is `Pooled`.
- **Blue/green host naming stays within the 15-character NetBIOS limit**: `session-hosts` appends
  `host_generation` (`"a"` or `"b"`) after `substr(name_prefix, 0, 10)` so `<prefix><gen>-NNN`
  never exceeds 15 characters.

## Gotchas found while writing it

- **Power On Off Contributor belongs at subscription scope.** Microsoft's autoscale page says a
  lower scope, such as a resource group, "prevents autoscale from working properly"
  ([Learn](https://learn.microsoft.com/azure/virtual-desktop/autoscale-create-assign-scaling-plan#assign-permissions-to-the-azure-virtual-desktop-service-principal)).
  The root grants it there; the landing zone grants it on its two resource groups.
- **No secret in state** (guardrail 5). azurerm 5.10 has write-only attributes for a few
  resources, but not for a VM's `admin_password`, a run command's protected parameters or the
  host pool registration token, which `azurerm_virtual_desktop_host_pool_registration_info` keeps
  in state. So:
  - the password is an ephemeral `random_password`;
  - the token's expiry is set on the host pool with `azapi_update_resource`, and the token is
    read with the ephemeral `azapi_resource_action` `retrieveRegistrationToken`;
  - the VM, the per-host password secret and the registration run command are `azapi_resource`s
    whose `sensitive_body` is write-only, with a fixed `sensitive_body_version` so each is written
    once.
- **A Key Vault with public access off can't be written through its data plane** from a runner
  outside the VNet. `azurerm_key_vault_secret` uses the data plane, so secrets go through ARM
  (`Microsoft.KeyVault/vaults/secrets`) with azapi. Because ARM rejects `DELETE` on Key Vault
  secrets (`HTTP 405 DeleteNotSupported`), secrets use `azapi_resource_action` (`method = "PUT"`)
  instead of `azapi_resource`, letting the vault deletion clean them up.
- **Run commands through ARM fail the apply when their script fails**, with `asyncExecution =
  false` and `treatFailureAsDeploymentFailure = true`, the same as the landing zone's Bicep.
  azurerm's run command resource has no such setting.
- **A host keeps the zone it was created in.** Zones are handed out round robin, so editing
  `availability_zones` would move existing hosts and rebuild them; the VM ignores later zone
  changes, so the edit applies to new hosts only.
- **Session hosts need exactly one way out.** The subnets have no default outbound access, and
  peering alone doesn't send internet traffic through a hub, so without the NAT gateway the
  network module routes 0.0.0.0/0 to `egress_firewall_ip`. A plan with neither fails.
- **The NSG's outbound allow rules restrict nothing** while the default AllowInternetOutBound rule
  applies. They name the flows; locking egress down is the hub firewall's job or later hardening.
- **Power On Off Contributor is one assignment per subscription.** A second environment in the
  same subscription sets `grant_avd_power_role = false`, or the apply fails on the existing
  assignment and a destroy would remove it from every host pool. Even with `depends_on`, ARM needs
  a short `time_sleep` (30s) after the role assignment before creating the scaling plan.
- **Encryption at host needs a subscription feature.** The root reads
  `Microsoft.Compute/EncryptionAtHost` at plan time (`type = "Microsoft.Compute/features@2021-07-01"`
  for azapi v2.13+) and stops before creating anything when it isn't registered, with the commands
  to fix it.
- **Mock providers can't hold ephemeral resources** ("No ephemeral resource types in mock
  providers"), even with `override_module`. The ephemeral reads use their own provider alias
  (`azapi.secrets`), which the root test configures as a real provider with placeholder settings
  and never calls, because the test plans zero hosts and skips the read. The random provider runs
  unmocked; it works offline.
- **Azure rejects Key Vault names with two hyphens in a row**, so the prefix allows single hyphens
  only.
- **`count` can't depend on an ID from the same apply.** `count = var.workspace_id == null ? 0 : 1`
  fails at plan when the workspace is created in the same run; the root test caught it. The
  modules take the workspace ID as required instead.
- **Mock providers return unknown computed values at plan**, so a test asserts on inputs (or on
  `mock_resource` defaults for IDs that other resources validate), not on computed attributes.
- **azurerm validates resource ID shapes at plan**, so test inputs need full, well-formed
  placeholder IDs, not short strings.

## Real-run lessons (sandbox)

- **Host pool `scheduled_agent_updates`:** set `timezone = var.time_zone` and
  `use_session_host_timezone = false` (`azurerm` `#23881` omits `UseSessionHostLocalTime` on
  create when `use_session_host_timezone = true`).
- **`AADLoginForWindows` v2.0:** pass `settings = null` (not `"{}"`) when `enroll_in_intune =
  false`, otherwise the extension fails with `'mdmId' setting was not found`.
- **Compute Gallery Trusted Launch:** `azurerm_shared_image` must set `trusted_launch_enabled =
  true` (not `trusted_launch_supported`) to match Packer's `TrustedLaunch` build VM, and
  `gallery.storage_account_type` must be configurable (e.g., `Standard_LRS` in regions without
  `Standard_ZRS`).
- **Packer HCL2 and `shell-local` on Windows:** Packer HCL2 has no `tostring()` (use
  `"${var.disconnected_session_hours}"`). `shell-local` on Windows hosts needs
  `tempfile_extension = ".sh"`, `execute_command = ["bash", "-e", "{{.Script}}"]`, and
  forward-slash `wdot_zip` paths.
- **WDOT JSON in Windows PowerShell 5.1:** `@(ConvertFrom-Json ...)` double-wraps JSON arrays;
  check `-is [array]` before wrapping.
- **Sysprep on Win11 24H2 TrustedLaunch:** Marketplace TrustedLaunch images enable BitLocker
  Device Encryption by default, failing `Sysprep /generalize` with `0x80310039` unless decrypted
  first (`Disable-BitLocker` until `FullyDecrypted`). Drop `/mode:vm` (incompatible with `/quiet`),
  remove both `Panther\unattend.xml` and `Sysprep\unattend.xml`, and only fail if `Sysprep.exe`
  exits without `ImageState` reaching `IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE`
  (`IMAGE_STATE_UNDEPLOYABLE` is a normal intermediate state while Sysprep runs).

## Brownfield & Hybrid AD DS

- **Identity model switch (`identity_model`):** `entra_only` (default) joins hosts with
  `AADLoginForWindows`, sets `targetisaadjoined:i:1;enablerdsaadauth:i:1` in host pool RDP
  properties, and configures FSLogix storage for `AADKERB`. `ad_ds` joins hosts with
  `JsonADDomainExtension` (reading the domain-join password via `protected_settings_from_key_vault`
  so no secret enters state), omits `targetisaadjoined:i:1` from default RDP properties, and
  configures FSLogix storage for `AD` SMB.
- **Brownfield `existing_*` inputs:** `foundation` (`existing_resource_group_names`), `network`
  (`existing_vnet_id`, `existing_session_hosts_subnet_id`, `existing_private_endpoints_subnet_id`),
  `monitoring` (`existing_log_analytics_workspace_id`), `key-vault` (`existing_key_vault_id`),
  `fslogix-storage` (`existing_storage_account_id`, `existing_share_name`), and `control-plane`
  (`existing_workspace_id`) allow reusing existing infrastructure without recreating it.
- **Adopting an existing host pool / control plane with `import {}`:** To bring an existing host
  pool, desktop application group, or workspace under Terraform management instead of creating new
  ones, add `import {}` blocks in a separate `imports.tf` in your environment root:

```hcl
import {
  to = module.control_plane.azurerm_virtual_desktop_host_pool.this
  id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/hostPools/vdpool-existing"
}

import {
  to = module.control_plane.azurerm_virtual_desktop_application_group.desktop
  id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/applicationGroups/vdag-existing"
}
```

## Estate Stage, Private Link, RemoteApp, Entra DS, Verify & Handover

- **Per-host-pool `estate` stage (`environments/example/03-host-pool/`):** Attaches an
  independent host pool, application group, scaling plan, and session hosts to an existing
  platform (workspace, VNet, Key Vault, Log Analytics, FSLogix share).
- **AVD Private Link (`enable_avd_private_link` / `enable_private_link`):** Adds
  `privatelink.wvd.microsoft.com` in `modules/network` and `connection` / `feed` private
  endpoints in `modules/control-plane`, disabling public network access when enabled.
- **RemoteApp & Entra Domain Services (`entra_ds`):** `modules/control-plane` supports
  `app_group_type = "RemoteApp"` (setting `preferred_app_group_type = "RailApplications"` on
  the host pool and publishing `azurerm_virtual_desktop_application` items). `entra_ds` joins
  hosts via `JsonADDomainExtension` and sets FSLogix `directory_type = "AADDS"`.
- **Verify & Handover (`scripts/verify/check.py`, `scripts/handover/runbook.py`):** Read-only
  post-deploy health checks via `az` CLI and markdown runbook generation from Terraform outputs.
- **Azure Government (`cloud = "usgov"`):** Supported across `modules/network`,
  `modules/hub-network`, `modules/fslogix-storage`, `modules/power-platform-policy`, all
  `environments/example/` roots (`environment = "usgovernment"` on `azurerm`/`azuread`/`azapi`
  providers), `packer/avd-win11`, `schema/parameters.json`, and `scripts/pipeline/` /
  `scripts/readiness/` (`AzureUSGovernment`). Verified offline with mocked providers and unit
  tests; not yet tested against a live Azure Government subscription.
- **Azure Local (`host_placement = "azure-local"`):** `modules/azure-local-session-hosts`
  deploys `Microsoft.HybridCompute/machines` (`kind = "HCI"`),
  `Microsoft.AzureStackHCI/networkInterfaces`, `Microsoft.AzureStackHCI/virtualMachineInstances`
  (`vmSize = "Custom"`), `AADLoginForWindows` (native Entra ID join only in v1), and
  `CustomScriptExtension` (FSLogix on `local_smb_profile_path` and AVD registration token) via
  `azapi_resource`, keeping `local_admin_password` and `registration_token` in write-only
  `sensitive_body`. Both `01-platform` and `03-host-pool` skip Azure Files (`modules/fslogix-storage`)
  and Azure VM session hosts (`modules/session-hosts`) when `host_placement = "azure-local"`,
  emitting the optional `azure_local` output object. Verified offline with mocked `azapi` tests;
  in live sandbox batch `b20261117-2111-part3`, `vm_instance` exceeded the default 30m `azapi_resource`
  create timeout (raised to `60m`) and `03-host-pool` hit a scaling-plan RBAC 400 (`scaling_plan_enabled`
  now defaults to `false` when `host_placement = "azure-local"`).

## Serverless Alert Paging (`modules/alert-paging/`)

Implemented per `avd-ops` [Decision 0040](https://github.com/avd-ops/avd-ops/blob/main/docs/knowledge/decisions/0040-serverless-avd-alz-alert-paging.md) and [Serverless AVD and ALZ alert paging specification](https://github.com/avd-ops/avd-ops/blob/main/docs/knowledge/concepts/serverless-alert-paging-spec.md):

- **Split-surface Flex Consumption & isolated Storage:** Deploys three `512 MB` (`always-ready = 0`) Python Flex Consumption apps (`intake`, `ack`, `guard` at `3` / `2` / `1` max instances) across three isolated `Standard_LRS` (`shared_access_key_enabled = false`) Storage accounts (`stpaginghub`, `stpagingack`, `stpagingops`) and a Key Vault with exact secret-ID RBAC.
- **`azurerm_function_app_flex_consumption` lessons caught offline:**
  - `auth_settings_v2` requires a `login {}` block (`token_store_enabled = false`) even on webhook-only `Return401` apps (`intake` and `guard`), not only on `RedirectToLoginPage` (`ack`).
  - `site_config.detailed_error_logging_enabled` is computed/read-only on Flex Consumption (`azurerm 5.16.0`) and cannot be explicitly set in HCL.
  - Passing `CANARY_ALERT_RULE_ID = azurerm_monitor_metric_alert.canary.id` into `intake` `app_settings` creates a Terraform dependency cycle when `canary` scopes `intake.id`; compute the deterministic `metricAlerts` ARM ID in `locals` instead.
- **Offline verification:** Verified Terraform plan/policy preconditions via `terraform test` (mocked `azurerm`, `azapi`, `azuread`), Python Check 1a lifecycle/ETag/Azurite tests, Check 2 negative auth/redaction tests, and Cloud Shell PowerShell/Bash parity runbooks; live Azure proving checks remain gated on written cost estimate and `go batch <id> $<total>`.

