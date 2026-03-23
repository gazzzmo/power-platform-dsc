# Power Platform Desired State Configuration

A GitOps-style governance system for Power Platform environments. Environments are declared as YAML manifests, and a reconciler continuously ensures the actual state of each environment matches its declaration.

## How it works

1. **Declare** — write a YAML manifest in `/environments/` describing what an environment should look like
2. **Push** — commit to `main`; the scheduler pipeline detects the change and routes to the correct sub-pipeline
3. **Reconcile** — the reconciler reads current state from four APIs, diffs against the manifest, and applies safe changes automatically; destructive changes queue for approval
4. **Report** — every run writes to Dataverse; Power BI surfaces compliance posture across the tenant

## Repository structure

```
pp-governance/
├── environments/          # one YAML manifest per environment
├── policies/              # shared DLP policy templates referenced by manifests
├── pipelines/             # Azure DevOps pipeline definitions
├── scripts/               # PowerShell modules (StateReader, DiffEngine, ApplyLayer, Scheduler)
├── templates/             # starter manifests for common environment patterns
└── .github/               # CODEOWNERS — controls who can approve manifest changes
```

## Quick start

### 1. Prerequisites

- Azure DevOps project with pipelines enabled
- Service Principal with Power Platform Admin role
- Azure Key Vault for secret environment variable values
- Dataverse environment for governance records (the "governance hub")
- Power BI workspace for the reporting dashboard

### 2. Configure pipeline secrets

Create a variable group called `pp-governance-secrets` in Azure DevOps with:

| Variable | Description |
|---|---|
| `TenantId` | Entra ID tenant ID |
| `SpnClientId` | Service principal client ID |
| `SpnClientSecret` | Service principal secret (mark as secret) |
| `GovernanceDataverseUrl` | URL of the governance Dataverse environment |
| `ApprovalFlowTriggerUrl` | HTTP trigger URL for the Power Automate approval flow |
| `ReconcilerCallbackUrl` | HTTP trigger URL for approval callback |

### 3. Import pipelines

Import all four `.yml` files from `/pipelines/` into Azure DevOps. The scheduler pipeline should be the only one with a trigger — the others are triggered programmatically.

### 4. Initialise the governance data model

```powershell
Import-Module ./scripts/Helpers.psm1
$tokens = Get-AllTokens -TenantId $tenantId -ClientId $clientId -ClientSecret $secret
Initialize-GovernanceDataModel -DataverseUrl $governanceDataverseUrl -Token $tokens['dataverse']
```

### 5. Add your first environment

```bash
cp templates/production-environment.yaml environments/my-environment.yaml
# edit my-environment.yaml
git add environments/my-environment.yaml
git commit -m "feat: add my-environment"
git push
```

The scheduler will detect the new manifest and trigger the bootstrap pipeline.

## Execution modes

| Mode | Trigger | Description |
|---|---|---|
| Bootstrap | New manifest committed | Full provisioning of a new environment |
| Reconcile | Schedule (every 6h) or push | Drift detection and remediation |
| Decommission | `decommissionDate` reached or manifest deleted | Backup and teardown |

## Change classification

| Severity | Examples | Action |
|---|---|---|
| AutoApply | Enable managed env, add DLP policy, set env var, add team role | Applied automatically |
| NeedsApproval | Change security group, remove DLP policy, downgrade solution | Queued for human approval |
| FlagOnly | Immutable field mismatch (SKU, region), orphaned team | Reported only — halts reconcile |

## Manifest reference

See `templates/production-environment.yaml` for a fully annotated example of every supported field.

## Contributing

Changes to `environments/*.yaml` require approval from the file's CODEOWNER (defined in `.github/CODEOWNERS`). Changes to shared policies require PP Admin approval.
