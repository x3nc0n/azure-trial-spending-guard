# Azure trial spending guard

A deployable **best-effort circuit breaker for an existing Azure subscription**:
monthly budgets, budget-triggered automation, an independent hourly expiry/retry
check, and preventive SKU policies. It does **not** create a subscription or
activate an offer.

> **NO WARRANTY. NO FINANCIAL GUARANTEE. This is not a hard spending cap.**
> Cost data is delayed, services can keep billing after shutdown, and automation
> can fail. Keep the native Azure spending limit enabled wherever available.
> Live stop interrupts workloads. Explicitly armed cleanup **permanently deletes
> workload resource groups and data**. Read the limitations before deploying.

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fx3nc0n%2Fazure-trial-spending-guard%2Fmain%2Fazuredeploy.json)

**Deploys in dry-run by default, not protection mode.** The checked-in
[`azuredeploy.json`](azuredeploy.json) contains the nested templates, bootstrap,
and matching runbook source; it does not fetch runtime code from GitHub.
Azure public cloud only. See [offer compatibility](docs/offer-compatibility.md)
and [validation evidence](docs/validation.md).

**State-network prerequisite:** this cloud worker needs an Entra-authenticated,
reachable **public Blob endpoint** (not anonymous/public blob access). Private-only
state storage is unsupported; no private endpoint/worker architecture is included.
Initialization rejects an installed `publicNetworkAccess` other than `Enabled`.
Do not weaken inherited settings. Validation observed ARM/publication success
but a runbook 403 with private-only state storage: **installation success is
not proof that the guard is operational**.

**Governed subscriptions:** Azure Policy disabling Storage shared-key access
(`allowSharedKeyAccess=false`) blocks the button's default deploymentScripts
bootstrap, which needs a key-mounted temporary ACI file share. Set
`useDeploymentScript=false`, then run `scripts\Initialize-Guard.ps1` from the
**same version** of this repository, as described below. Until that extra step
succeeds, only budget/email/policy resources exist: **the guard is not operational**.

## What it does (and doesn't)

| Layer | Behavior |
|---|---|
| Budget | Calendar-month actual-cost thresholds: 50% warning, 70% escalation, 80% stop, 90% cleanup tier; forecast warning at 80%. All configurable. |
| Budget Action Group | Calls a Consumption Logic App, whose managed identity starts a fixed published PowerShell 5.1 runbook through ARM. Email is configured separately. |
| Hourly schedule | Rechecks cost, reasserts the latched trip, and checks optional `cutoffUtc` even without a budget notification. |
| Trusted input | Callback payload is ignored; the bridge passes no job parameters. Every job reads its deployed config and authenticated Budget API `currentSpend`; rejects invalid, expired, changed-amount or filtered budgets. |
| Durable state | Private blob with a renewable lease prevents concurrent jobs. Highest crossed tier wins and persists across retries/monthly resets. Never restarts workloads or automatically clears the trip. |
| Stop | Deallocates **VMs and Uniform VMSS**, stops **Web Apps**. Flexible members use normal VM inventory; their wrapper is skipped. Not a generic shutdown API for every Azure service. |
| Armed cleanup | At highest tier or expiry, deletes all workload RGs except the controller RG, only when **both** `dryRun=false` and `destructiveArmed=true`. |
| Preventive policies | Deny new/updated VM, VMSS, AML compute, App Service plan, SQL DB, and APIM SKUs outside small allowlists. Not retroactive remediation or a quantity limit. |

**Not implemented:** automatic subscription cancellation/disablement, cumulative
lifetime-benefit accounting, credit-balance lookup, automatic cap for every
service/data plane, AKS-specific coverage, or auto-removal of externally created
policy exemptions. Subscription cancellation remains a manual, offer-dependent
[billing operation](https://learn.microsoft.com/en-us/azure/cost-management-billing/manage/cancel-azure-subscription).
This deliberately avoids granting the controller Owner or cancellation rights.

## Deploy and arm deliberately

Requirements: an **existing**, Cost Management-supported subscription; deployment
rights equivalent to Owner (including custom role definitions, role assignments,
policy definitions/assignments, budgets, Storage, Automation, Managed Identity,
Container Instances, and deploymentScripts). Check tenant and scope first.
Restrictive inherited landing-zone policies may prevent installation; do not
weaken them to make this template work. Register required providers before
deployment where your account cannot auto-register them.
The controller uses `Microsoft.Automation`, `Microsoft.Storage`,
`Microsoft.Logic`, `Microsoft.Insights` and `Microsoft.Consumption`;
the default bootstrap also needs `Microsoft.ManagedIdentity` and
`Microsoft.ContainerInstance`. The CLI bootstrap avoids those temporary
container/user-assigned-identity resources.

The portal button uses subscription scope. Enter your own notification address,
budget in your subscription's billing currency, and region. CLI equivalent
(PowerShell, Azure CLI with Bicep installed):

```powershell
az login --tenant YOUR-TENANT-ID
az account show --subscription YOUR-SUBSCRIPTION-ID
az deployment sub create --subscription YOUR-SUBSCRIPTION-ID `
  --location eastus --name trial-guard `
  --template-file .\azuredeploy.json `
  --parameters notificationEmail=you@example.com budgetAmount=100
```

Default `namePrefix=trial-guard` creates `trial-guard-controller`. **Reserve this
RG for the guard only**: it is excluded from all workload cleanup and preventive
policies. Use a unique prefix for each independent installation; do not deploy
two controllers against the same subscription without considering overlap.

### Setup without deploymentScripts (shared-key-restricted environments)

[Deployment scripts require shared-key Storage access](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/deployment-script-template)
for their temporary ACI file share. An Azure Policy that disables shared-key
access (`allowSharedKeyAccess=false`) therefore blocks that bootstrap; use the
CLI alternative below without weakening the policy or adding an exemption.
This is separate from the guard's persistent state account, which disables
shared keys and uses managed identity. Shared-key access and public network
access are independent settings: a shared-key restriction does **not** imply
that public networking is disabled.
Use your signed-in Azure CLI identity for the deployment-time publication step:

```powershell
az deployment sub create --subscription YOUR-SUBSCRIPTION-ID `
  --location eastus --name trial-guard --template-file .\azuredeploy.json `
  --parameters notificationEmail=you@example.com useDeploymentScript=false
pwsh -NoProfile -File .\scripts\Initialize-Guard.ps1 `
  -SubscriptionId YOUR-SUBSCRIPTION-ID -ControllerResourceGroup trial-guard-controller
```

Both steps are required, including after an upgrade/redeployment. Initialization
publishes the local matching runbook and installs the hourly schedule. The ARM
template wires the Logic App/Action Group. Initialization does not execute enforcement.
On a fresh installation there is no deploymentScripts resource, bootstrap identity,
ACI or temporary Storage account in this path. Changing the bootstrap flag does
not remove resources from an older deployment. ARM success alone is **not** initialization success.
The installed persistent state account must still have
`publicNetworkAccess=Enabled`; the CLI route does not bypass private-only
networking. Initialization fails clearly if an inherited setting disables it.

1. Leave `dryRun=true`, `destructiveArmed=false`. Confirm the budget, Action
   Group, enabled Logic App, published runbook and hourly schedule were created.
2. Verify notification delivery (Action Group recipients may need verification);
   email configuration is not proof of receipt. Start `SpendingGuard` manually
   in Automation and inspect the job and private `guard/trip.json` state blob.
3. Use a disposable RG and a past `cutoffUtc` to exercise highest-tier planning.
   The provided [validation script](scripts/Validate-Azure.ps1) does this with
   permissions bounded to that RG. Never perform a destructive subscription-wide
   test in a subscription containing wanted workloads.
4. Choose tiers with enough reserve for **worst-case burn during data lag plus
   action latency**, not a promised safe percentage. Then redeploy deliberately
   with `dryRun=false` for supported stop actions. Recheck permissions and jobs.
5. Only if losing **all workload RGs/data** is acceptable, separately set
   `destructiveArmed=true`. At 90% (default), or at `cutoffUtc`, deletion replaces
   stop. Below 90%, stop still runs. When unarmed, highest tier falls back to
   supported stop with a warning.

Changing configuration requires redeployment. The runbook has **no job parameter
that overrides scope, spend, tier, dry-run, or destructive arming**. An optional
legacy signal parameter is ignored. Budget amount and thresholds must be consistent;
`0 < warning < escalation < stop < delete <= 100`. Invalid ordering fails
bootstrap/runtime rather than permitting an unsafe action.
To disarm or change scope, first disable triggers and stop/wait for active jobs.
Configuration is read once per job; redeployment cannot undo accepted deletions
or change the configuration of a job already running.
ARM deployment is incremental: changing `workloadResourceGroup`, setting
`enablePolicy=false`, or disabling deploymentScripts does **not** delete
previous conditional resources/assignments. For scope or policy changes, remove
the old guard-owned workload role and policy assignments explicitly while jobs
and triggers are stopped, then redeploy and verify the installed scopes. Never
remove inherited assignments or unrelated roles.

### Expiry, reset, upgrade, and recovery

`cutoffUtc` is optional, in `YYYY-MM-DDTHH:mm:ssZ` UTC form. A past cutoff latches
the highest tier. It is not a benefit ledger. The budget has a one-year lifetime,
resets monthly, and is automatically deleted by Azure at expiry.
**Renew by redeploying before expiry**, and check the Action Group linkage.
Redeployment preserves the existing schedule. Hourly execution is independent of
the notification bridge but cannot obtain cost from a missing budget. Monitor
failed jobs and schedule health yourself.

Trips intentionally survive calendar resets, cost corrections, and redeploys.
**Arming a controller that already latched a trip acts on that trip on its next
job, even if current monthly spend fell.** Never reuse a test controller or past
test cutoff for production; the validation script deletes its installations.
To reset after investigation: disable the schedule and Logic App, wait for running
jobs to finish, verify budget/scope/arming and remove the private state blob using
an authorized data-plane identity, then re-enable triggers. A fresh blob starts
at tier zero. Never clear a trip merely to restart expensive workloads.

The runtime uses system-assigned managed identity and REST, with no Az module
installation. Workload custom role grants inventory reads and the three stop
operations; RG deletion is added **only for live, armed deployment**. Cost
Management Reader is subscription scoped. Blob Data Contributor is container
scoped. Isolated validation grants workload rights only in the selected RG.
The Logic App has Automation Job Operator only on the controller account; its
job definition/runbook is fixed, never derived from callback input. Automation
local authentication is disabled; there are no Automation webhooks. The Logic
App callback is a bearer URL: restrict access to its Action Group and workflow,
never print/share the URL, and rotate its signing key if exposed. Requests and
workflow actions have Consumption Logic Apps charges; flooding a leaked callback
can itself incur cost even though it cannot override enforcement settings.
The optional deployment-time identity has Contributor **only on the controller RG** to
publish the embedded runbook and wire its triggers. Keep controller write access
restricted: changing its config/code or attaching its bootstrap identity is a
privileged operation. Deployment operators can access deployment/configuration artifacts.

Bootstrap uses temporary deploymentScripts storage and a container instance
(`cleanupPreference=Always`); the service should remove them even on failure.
Inspect the controller RG for leftovers. Bootstrap identities, deployment records,
and the script resource remain until removed; they do not represent a spend cap.

VMSS mode is hydrated from Compute before stop planning. The
[Uniform wrapper deallocate API is not the Flexible API](https://learn.microsoft.com/en-us/azure/virtual-machine-scale-sets/orchestration-modes-api-comparison):
Flexible member VMs are deallocated individually through normal VM inventory,
only when those VMs are within the configured workload scope. Missing/unknown
mode fails explicitly rather than guessing an API. Empty Flexible sets have no
member to stop and do not prove shutdown behavior.

## Policy coverage and tuning

`enablePolicy=true` creates one subscription initiative with six members:

| Resource | Default allowlist / source |
|---|---|
| VM | `Standard_B1s`, `Standard_B1ms`, `Standard_B2s`; native [Allowed VM SKUs](https://github.com/Azure/azure-policy/blob/master/built-in-policies/policyDefinitions/Compute/VMSkusAllowed_Deny.json), ID `cccc23c7-8427-4f53-ad12-b6a63eb452b3`. Covers **VMs only**, not VMSS. |
| VMSS | Separate custom `sku.name` control with the same VM allowlist. |
| AML ComputeInstance/AmlCompute | `Standard_DS1_v2`, `Standard_DS2_v2`; adapted [ALZ rule](https://github.com/Azure/Enterprise-Scale/blob/main/src/resources/Microsoft.Authorization/policyDefinitions/Deny-MachineLearning-Compute-VmSize.json), **not its GPU-inclusive defaults**. MIT attribution in [NOTICE](NOTICE). |
| App Service plan | `F1`, `D1` only. Does not stop charges in an existing paid/shared plan. Blocks other plans, including some Functions configurations. |
| SQL database | `Basic` only; excludes system `master`. Not Managed Instance, elastic pools, Synapse, Cosmos DB, backups, or every SQL service. |
| API Management | `Consumption` only. Availability and features vary by region/offer; v2 and dedicated tiers denied unless explicitly allowed. |

All effects are **Deny**; `enablePolicy=false` omits this layer on a fresh install
(existing assignments require explicit removal as described above). Change
the service-specific allowlist parameters to tune a profile; allowing larger
SKUs raises risk. Small SKUs can still cost money and many instances can be
expensive. Resource aliases were checked against Azure provider metadata; live
policy behavior is separately reported in the validation evidence.
The default VMSS rule requires an allowed SKU; no-scaling-profile sets that
omit a SKU are not a supported creation profile under this initiative.

Production assignment excludes controller RG and optional `policyExcludedScopes`
(existing RG resource IDs). Exclusions only affect policy, **not workload stop or
cleanup**. Policy exemptions and locks are not removed. Expect propagation delay.
Existing noncompliant resources aren't shut down; later updates may be denied.
No AKS guarantee: node pools/managed RGs and service-managed infrastructure need
separate verified controls. No data-plane consumption, scaling quantity, purchase,
reservation, marketplace, network egress, storage growth, or aggregate spend cap.

## Why spend can exceed the budget

Budgets [do not stop resources by themselves](https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/tutorial-acm-create-budgets).
Data typically lags **8-24 hours for EA/MCA**, and the current data document says
**up to 72 hours for pay-as-you-go**; budgets evaluate daily and email can take
another hour. An hourly job cannot make the source data real time. Budget
`currentSpend` does not provide an authoritative data-freshness timestamp:
the job records retrieval time, **not last usage ingestion time**. Period and
shape checks reject invalid/expired input but cannot detect all stale source data.

Cost Management estimates **do not subtract credits**, exclude taxes/support and
some purchases depending on agreement, and may be rerated. Calendar-month budget
does not match every offer's billing cycle, remaining trial balance, shared
benefit pool, or multi-month/lifetime grant. Set reserves manually, track the
real benefit separately, and use expiry as an additional independent precaution.
50/70/80/90 are illustrative, **not safe promises**.

Stopping a VM does not remove disks, snapshots, IPs, backups, storage, network
services, App Service plans, SQL, AML, commitments or support charges. Autoscale,
external automation, administrators or service-managed resources can restart
workloads or create new ones; hourly reassertion leaves a gap. Stop is not a deny
of all future deployments. RG deletion is asynchronous and may fail due to locks,
dependencies, policy or permissions. Outcomes are recorded; failed jobs fail
explicitly and scheduled retries reassert the persistent trip. Controller and
its nonzero Storage/Automation/Logic Apps costs remain. Service outage, quota,
authentication, token expiry, bootstrap failure, schedule failure, human changes,
and loss of the state store can defeat enforcement.

New subscriptions may need up to 48 hours for Cost Management readiness:
Microsoft's [data guide](https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/understand-cost-mgt-data)
says budgets can be configured immediately, while its budget tutorial warns they
may not be. Try the supported Budget API; report failures and retry later rather
than treating missing data as zero.

## Develop, safely validate, uninstall

```powershell
az bicep install --version v0.49.2
pwsh -NoProfile -File .\scripts\Build.ps1
pwsh -NoProfile -File .\scripts\Validate-Azure.ps1 `
  -SubscriptionId YOUR-APPROVED-SUBSCRIPTION-ID -TenantId YOUR-TENANT-ID `
  -NotificationEmail you@example.com -EvidenceDirectory C:\private\guard-validation
```

The validation script uses the ARM + local CLI bootstrap path and creates uniquely named controller/workload RGs, a
subscription budget, narrowly assigned policy initiative and roles. It never
deploys the VM validation fixture, never cancels a subscription, and never
performs live enforcement by default. It deploys an empty Flexible VMSS with
no VM scaling profile, VM instances, network or autoscale, then attempts real
dry-run Automation execution and the Logic App job bridge. Successful job
completion and expected planning output are required, not just job queuing.
An empty Flexible set itself has no supported stop target; see the separate
observed results and blockers in [validation evidence](docs/validation.md). The policy-probe
phase removes only its own isolated assignment before creating this no-SKU
fixture; it never changes inherited policies. It records blocked probes honestly
and cleans up in `finally`. Its private manifest inventories exact IDs and
verifies absence. It temporarily registers missing providers and restores only
when no other resources use the registration. Do not publish the private evidence
(subscription/tenant/address/config), and do not interrupt cleanup.

The optional `-ValidateDisposableStop` switch additionally verifies the test
RG tag, deployed bounds and workload RBAC, then uses the **operator's ARM REST
identity** to stop only its own free Web App and confirm `Running -> Stopped`.
It does not arm the guard or change its dry-run setting, and is not proof of
live managed-identity runbook enforcement. Without this explicit switch, no
workload stop is issued.

Production uninstall: disable triggers, wait for jobs, inventory installation
objects, delete the subscription budget and assignment(s), remove the guard's
exact role assignments, delete its controller RG, initiative and custom policy
definitions, then delete its unreferenced custom role and subscription deployment
records. Deleting a deployment record alone **does not delete resources**.
Never bulk-delete unrelated roles, policies, exemptions or workloads. There is
no automatic rollback of previous workload deletion or stop.

Source is MIT-licensed, provided AS IS. Official references are documentation, not
an endorsement or warranty by Microsoft or this project's authors.
