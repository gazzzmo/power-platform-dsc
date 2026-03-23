# Pipeline setup guide

## Overview

There are four pipelines. Only the **scheduler** has an automatic trigger. The other three are dispatched programmatically by the scheduler.

| Pipeline | File | Trigger |
|---|---|---|
| Scheduler | `scheduler.yml` | Push to `main` (environments/ or policies/) + schedule every 6h |
| Bootstrap | `bootstrap.yml` | Dispatched by scheduler when new manifest detected |
| Reconcile | `reconcile.yml` | Dispatched by scheduler for existing environments |
| Decommission | `decommission.yml` | Dispatched by scheduler when decommission date reached |

## Import steps (Azure DevOps)

1. In your Azure DevOps project, go to **Pipelines → New pipeline**
2. Connect to your repository
3. Select **Existing Azure Pipelines YAML file**
4. Import each `.yml` file, noting the pipeline ID after creation
5. Set the pipeline IDs as variable group values (see below)

## Variable group: `pp-governance-secrets`

Create this variable group in **Pipelines → Library** and mark secret values accordingly.

| Variable | Description | Secret? |
|---|---|---|
| `TenantId` | Entra ID tenant ID | No |
| `SpnClientId` | Service principal client ID | No |
| `SpnClientSecret` | Service principal secret | **Yes** |
| `GovernanceDataverseUrl` | URL of governance Dataverse environment | No |
| `ApprovalFlowTriggerUrl` | HTTP trigger URL for approval Power Automate flow | **Yes** |
| `ReconcilerCallbackUrl` | HTTP trigger URL for approval callback | **Yes** |
| `GovernanceAlertWebhook` | Teams/Slack incoming webhook URL | **Yes** |
| `PowerPlatformAdminEmail` | Email for decommission notifications | No |
| `PipelineIdBootstrap` | Azure DevOps pipeline ID for bootstrap.yml | No |
| `PipelineIdReconcile` | Azure DevOps pipeline ID for reconcile.yml | No |
| `PipelineIdDecommission` | Azure DevOps pipeline ID for decommission.yml | No |

## Service principal permissions required

The SPN needs the following:
- **Power Platform Admin** role (Entra ID)
- **Dataverse System Administrator** in the governance hub environment
- **Azure Key Vault Secrets User** on the governance Key Vault
- **Azure DevOps** — Contribute permission to trigger pipelines (via `System.AccessToken`)

## Power Automate approval flow

The approval flow receives a webhook from the reconciler when NeedsApproval items are detected.

Trigger: **When an HTTP request is received**

Steps:
1. Parse JSON body (schema matches `Submit-ApprovalRequest` payload)
2. **Start and wait for an approval** — send adaptive card to Teams channel
3. Condition on outcome:
   - Approved → POST to `callbackUrl` with `{ "decision": "approved", "runId": "..." }`
   - Rejected → POST to `callbackUrl` with `{ "decision": "rejected", "runId": "..." }`
4. Update `pp_approvalrequest` record in Dataverse with decision and timestamp
