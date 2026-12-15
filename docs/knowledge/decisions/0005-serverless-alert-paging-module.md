---
status: proposed
date: 2026-12-15
decision-makers: [owner]
---

# 0005. Custom Terraform module and uv-managed Python apps for serverless alert paging

## Context and Problem Statement

`avd-ops` Decision `0040` and `serverless-alert-paging-spec.md` place the v1 `$0-$2/mo` split-surface
serverless alert paging router (`func-paging-intake`, `func-paging-ack`, `func-paging-guard` across
isolated Storage accounts `stpaginghub`, `stpagingack`, and `stpagingops`) in `avd-hcl`. No Azure
Verified Module (AVM) covers `azurerm_function_app_flex_consumption` (`azurerm ~> 5.10`), exact
secret-ID Key Vault RBAC, custom least-privilege budget-stop ARM roles, Action Groups, Alert
Processing Rules, and `$1.50/$2.00/$10.00` Budgets in one failure-isolated deployment.

## Considered Options

- **Wrap AVM Function App modules on `azurerm < 5.0`:** Conflicts with `avd-hcl`'s `azurerm ~> 5.10`
  provider pin ([Decision 0003](0003-own-modules-on-azurerm-5.md)), lacks `FC1` Flex Consumption
  `512 MB` + `always-ready = 0` split-surface bindings, and pulls `modtm` telemetry.
- **Author a custom `modules/alert-paging/` Terraform module on `azurerm ~> 5.10` + `azapi ~> 2.13`
  + `azuread ~> 3.0` with embedded `uv`-managed Python apps:** Keeps one provider generation across
  `avd-hcl`, enforces exact Storage subresource and Key Vault secret-ID RBAC, and ships deterministic
  offline `terraform test`, `pytest`/Azurite, and Cloud Shell parity runbooks in one PR.

## Decision Outcome

Chosen option: custom `modules/alert-paging/` module with `uv`-managed Python Flex Consumption apps
(`apps/intake`, `apps/ack`, `apps/guard` sharing `paging_core`) and PowerShell/Bash Cloud Shell
parity runbooks under `modules/alert-paging/scripts/`.

### Consequences

- Good, because all `avd-hcl` modules remain on `azurerm ~> 5.10` with zero AVM version split and
  zero paid SaaS/VNet/NAT dependencies.
- Good, because `create_entra_apps` defaults to `false` to preserve privileged-bootstrap separation
  while supporting optional single-apply Entra app creation when `true`.
- Bad, because `avd-hcl` owns maintenance of the Terraform Flex Consumption resource definitions and
  Python runtime dependencies until an upstream AVM Flex Consumption module targets `azurerm 5.x`.
