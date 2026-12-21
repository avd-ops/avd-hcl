# avd-hcl

Part of [avd-ops](https://avd-ops.dev/), the open toolkit for Azure Virtual Desktop.

> **Community research project. Use at your own risk. No warranty.** Provided as is, with no warranty. Not affiliated with
> or endorsed by the author's employer, Microsoft, HashiCorp or Nerdio.

> [!NOTE]
> **Retired read-only under [ADR 0053](https://github.com/avd-ops/avd-ops/blob/main/docs/knowledge/decisions/0053-recenter-on-measurement-benchmarking-and-governed-automation.md).** No OpenTofu port or further HCL feature development is planned here. For new greenfield Azure Virtual Desktop deployments, adopt [Azure/FederalAVD](https://github.com/Azure/FederalAVD) or upstream [Azure Verified Modules (AVM)](https://aka.ms/avm). The active `avd-ops` measurement, benchmarking, remediation, and governed automation tools (`avd-current-state`, `avd-assess`, `avd-benchmark`, `avd-remediate`, `avd-second-brain`, and `avd-swarm`) work against any AVD estate regardless of deployer.

Native Azure Virtual Desktop, deployed and operated with the HashiCorp stack: Terraform for the
estate, Packer for golden images, Azure Key Vault and managed identities for secrets (no Vault
server, decision 0004), and Ansible only if it turns out to earn its place. No vendor management plane sits in the path.

**Status: phases 1–3, built and tested offline only.** The platform stage builds pooled or
personal Entra-joined host pools with FSLogix, autoscale (or Start VM on Connect), blue/green
host rotation, optional daily auto-shutdown, optional monthly budgets and AVD Insights; the
images stage and Packer template build the Compute Gallery and golden image with WDOT; nothing
has run against Azure yet.
The plan is [docs/knowledge/port-plan.md](docs/knowledge/port-plan.md); what is built is
[docs/knowledge/platform.md](docs/knowledge/platform.md).

## How it connects

| Direction | Repo | Relationship |
|---|---|---|
| Front door | [avd-ops](https://github.com/avd-ops/avd-ops#readme) | Overview, [repo page](https://avd-ops.dev/docs/repos/avd-hcl.html), and platform decisions |
| Bicep sibling | [avd-landing-zone](https://github.com/avd-ops/avd-landing-zone#readme) | Inspiration for estate patterns and real-run lessons (stays fully separate) |
| Origin | [nerdio-hcl](https://github.com/nickprignano/nerdio-hcl#readme) | Eight-phase guided setup and keyless pipeline pattern |
| Standards | [avd-assess](https://github.com/avd-ops/avd-assess#readme) | Target posture and pinned Microsoft Learn claims |

## Layout

| Path | What |
|---|---|
| `modules/` | One module per role: foundation, network, fslogix-storage, key-vault, monitoring, control-plane, session-hosts, image-gallery, and run-secrets for the values that never touch state. Each has `tests/` for `terraform test`, except run-secrets, tested through the root |
| `environments/example/01-platform/` | The platform root that wires the modules together; copy it per environment |
| `environments/example/02-images/` | The Compute Gallery root for golden images; copy it per environment |
| `packer/avd-win11/` | Packer golden-image template (Windows 11 Enterprise multi-session + Microsoft 365 Apps + WDOT) |
| `schema/parameters.json` | The one list of deployment parameters behind every front door |
| `scripts/schema/` | The schema check CI runs, and `answers.py` (`init` asks the questions, `render` writes the tfvars) |
| `modules/deploy-pipeline/`, `environments/example/00-pipeline/` | The gated pipeline: state storage, plan and apply identities, GitHub environments |
| `scripts/preflight.py`, `scripts/readiness/` | The read-only readiness check before the platform stage |
| `scripts/pipeline/` | `bootstrap.sh` (one-time setup from Cloud Shell) and `stage.sh` (what the Deploy workflow runs) |

## Try it offline

From Cloud Shell, with no Azure changes (mock providers only):

```bash
git clone https://github.com/avd-ops/avd-hcl.git && cd avd-hcl
for d in modules/*/ environments/example/*/; do [ -d "$d/tests" ] && (cd "$d" && terraform init -backend=false >/dev/null && terraform test); done
python3 scripts/schema/check.py && python3 -m unittest discover -s scripts/schema
python3 -m unittest discover -s scripts/readiness -t scripts
```

## Where it comes from

- **[nerdio-hcl](https://github.com/nickprignano/nerdio-hcl)** (Apache-2.0) for the approach: a
  guided setup in eight phases, one parameter schema behind the chat, the CLI and the Actions
  form, a keyless pipeline where nothing applies without a reviewer's yes, and a read-only
  readiness check. Everything that exists only to talk to Nerdio Manager is left out.
- **[avd-landing-zone](https://github.com/avd-ops/avd-landing-zone)** (MIT) for what a good AVD
  estate looks like and the lessons from its real runs. The landing zone is Bicep and stays
  fully separate; it never depends on this kit.

Full credits: [CREDITS.md](CREDITS.md) and [NOTICE](NOTICE).

## Rules in short

- HCL first; scripts only as thin bootstrap glue. Everything works from Azure Cloud Shell, an iPad
  included.
- Keyless: workload identity federation and managed identities, Key Vault for any hand-off.
- Least privilege, every right written down; privileged roles through PIM; no Global Admin
  shortcuts.
- Plan first, every change a pull request, nothing applies without an explicit yes.
- Nothing identifies a real environment. Real values live in git-ignored tfvars.

Details: [docs/guardrails.md](docs/guardrails.md).

## Contributing

Turn on the secret-scanning pre-commit hook once per clone. It fails closed if gitleaks is
missing and prints how to install it in Cloud Shell:

```bash
git config core.hooksPath .githooks
```

CI runs the same scan over full history, `terraform fmt`, `validate` and `test` in every module
and root, the schema check, and the guards in `.github/workflows/ci.yml`. Every reuse gets a row
in [CREDITS.md](CREDITS.md), and a public Microsoft ID gets a line in `.github/public-ids.txt`.

## License

[Apache License 2.0](LICENSE). Components the kit downloads or calls keep their own terms; see
[NOTICE](NOTICE).
