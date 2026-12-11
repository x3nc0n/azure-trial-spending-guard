# Validation evidence and limits

Validation ran **2026-12-10 through 2026-12-11**, using explicitly authorized,
disposable Azure public-cloud resources. This is **not live verification of Visual Studio,
Free Account, PAYG, startup, or Sponsorship exhaustion behavior**.

Subscription/tenant IDs, operator address, callback URLs and raw deployment/job
evidence are deliberately not published. See [offer compatibility](offer-compatibility.md)
for documentation-based claims and their primary sources.

## Local checks

The checked-in subscription ARM artifact is compiled from Bicep **0.49.2**.
The source and embedded PowerShell parse successfully; the Bash bootstrap passes
`bash -n`. Focused behavior checks run on PowerShell 7 and Windows PowerShell 5.1:

- Eleven core scenarios: installed state-network readiness; highest crossed tier and exact boundaries; invalid,
  missing, filtered and expired cost input; ordering/arming validation; controller
  and scope bounds; dry-run, retry and deletion planning; supported/unsupported
  resource types; Uniform/Flexible/unknown VMSS mode handling; explicit failures.
- Twelve mocked full-runbook scenarios: authenticated cost recheck versus forged
  signal, persistent latch across monthly reset/duplicates, lease conflict,
  recorded action failures, expiry, arming, async success/failure, missing async
  status, accepted-without-monitor, already-absent deletion, and Compute-mode
  hydration for both Uniform and Flexible scale sets.
- Three cleanup-classifier scenarios: explicit ARM absence codes, authentication/
  subscription errors that must not prove absence, and unknown errors that must
  remain failures.

Mocks never contact Azure or mutate workloads. They do not prove that every
service/offer accepts a particular operation.

## Observed Azure results

| Probe | Observed result |
|---|---|
| Subscription ARM installation | Succeeded with the local CLI bootstrap route: budget, Action Group, Automation, private identity-secured state account, Logic App, initiative, custom definitions and narrowly scoped RBAC installed. |
| Local initialization | Published the matching PowerShell runbook and verified the hourly schedule/job schedule. No workload action during bootstrap. |
| Expensive VM SKU | `Standard_NC6s_v3` ARM **validation** returned `RequestDisallowedByPolicy`, identifying our exact isolated assignment and native VM allowed-SKU definition. This was not a generic template/authorization failure. No GPU VM was deployed. |
| Allowed VM configuration | **Blocked by regional availability**, not passed: after satisfying a subnet NSG policy, `Standard_B1s` returned `SkuNotAvailable`. No VM was deployed. |
| Free App Service fixture | **Blocked by F1 quota** (`InternalSubscriptionIsOverQuotaForSku`). No paid-tier fallback or quota change. The optional real Web App stop probe was skipped, not passed. |
| Empty Flexible VMSS | Deployed with no VM scaling profile, instances, networking or autoscale; instance count verified zero. This is safe fixture creation, **not stop-plan or shutdown proof**. |
| Actual guard job | **Failed** at initial Blob access with `AuthorizationFailure`/403. Installed state storage had `publicNetworkAccess=Disabled`, incompatible with this public-cloud worker. Durable state, authenticated runtime cost recheck, highest-tier planning and enforcement were **not reached or proven**. |

**The full guard was not operational during validation.** Successful ARM
installation, runbook publication and schedule creation are not successful
runtime enforcement. Final bootstrap code checks the installed storage network
property and rejects private-only or unknown networking with
`STATE_NETWORK_BLOCKED` before publishing/scheduling; focused tests cover that
gate. No inherited setting was weakened, private worker architecture added,
or additional full deployment attempted to evade this limitation.

### Installation constraints found

The default deploymentScripts bootstrap failed with
`KeyBasedAuthenticationNotPermitted` on its temporary storage. Microsoft
[requires shared-key access for deploymentScripts' ACI file share](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/deployment-script-template).
An Azure Policy that disables Storage shared-key access
(`allowSharedKeyAccess=false`) blocks this temporary key-mounted file share.
Do not weaken the policy or add an exemption. The delivered alternative is
`useDeploymentScript=false` followed by `scripts\Initialize-Guard.ps1`.
This avoids the temporary ACI/storage bootstrap, not the independent persistent
state-network requirement. Shared-key restrictions do **not** imply
`publicNetworkAccess=Disabled` and are not an explanation for that separate
networking observation.
**ARM + CLI bootstrap success is not validation of the button's default
deploymentScripts bootstrap.** That default remains unverified live here.

An earlier, now-removed Automation-webhook design published the runbook but hit
webhook generation/list 404 responses and an activity-log BadRequest. Its root
cause was not established. The delivered design instead uses a fixed Logic App
ARM job-start action with managed identity and disables Automation local auth.

The original VM-validation subnet lacked the inherited required NSG. The fixture
was corrected to comply; the inherited policy was not changed or exempted.

### Safe runtime fixture

The final full-stack pass deployed an empty Flexible scale set with **no scaling profile,
VM instances, network, or autoscale**. Microsoft documents
[no-scaling-profile scale sets](https://learn.microsoft.com/en-us/azure/virtual-machine-scale-sets/virtual-machine-scale-sets-scaling-profile).
Instance enumeration was zero; reported capacity was absent/null, not a deployed
VM. No VM was allocated or stopped.

The policy-probe phase first proves the N-series denial, then removes **only its
own** disposable assignment before creating this no-SKU fixture. Production
defaults are not changed; inherited policies remain in force. Policy denial
and fixture creation are separate probes, not a claim that the default VMSS
SKU allowlist permits no-profile scale sets.

Microsoft documents [VMSS-level deallocate as Uniform-only](https://learn.microsoft.com/en-us/azure/virtual-machine-scale-sets/orchestration-modes-api-comparison).
The final runtime hydrates orchestration mode, deallocates Uniform wrappers,
skips Flexible wrappers and uses normal VM inventory for their member VMs.
Missing/unknown mode fails explicitly. This behavior is locally regression-tested,
**not live shutdown-tested** by the empty Flexible fixture.

### Independent job-bridge probe

A separate disposable group deployed the **same shared production
`infra/bridge.bicep` module**, with only an Automation account, Logic App and
account-scoped Automation Job Operator assignment. Its published `SpendingGuard`
probe contained only an intentional, uniquely marked `throw`; it performed no
Azure operations and had no workload mutation permissions.

The managed-identity workflow **Succeeded**, reported its generated ARM job
resource name, and the corresponding Automation job **Failed with the exact
intentional marker**. Both the ARM resource name and the different backend
`properties.jobId` were captured; correlation uses the former. This proves
authenticated bridge job-start and observation of an executed failure, **not
successful production guard execution, Blob access, cost evaluation, or stopping**.
No callback URL is published.

## Cleanup

Every write attempt has a private exact-ID manifest and `finally` cleanup.
The harness inventories resources, group/subscription deployment records,
budgets, policy definitions/initiative/assignment, custom roles/assignments,
identities, Automation children, Logic App versions/runs/trigger, and state
account/container/blob paths. It disables its workflow and hourly schedule,
removes the job schedule, then inventories/stops outstanding owned jobs before
removing roles, groups and subscription-level objects.

Group absence proves descendant removal; subscription-level objects and role
assignments require separate absence checks. Authentication errors, missing
subscriptions, unknown errors and failed inventory are **not cleanup success**.
An immediate post-delete custom-role read was temporarily still positive; a
subsequent exact ARM `RoleDefinitionDoesNotExist` confirmed removal. The harness
now polls boundedly for root-object deletion visibility rather than reporting
immediate read-after-delete consistency as guaranteed.
Temporarily registered providers are restored to inactive only if unused;
pre-existing registrations remain unchanged. `NotRegistered` and `Unregistered`
are both inactive states, not an assertion that the historical label is restored.

The final independent, read-only audit passed **105 exact absence checks across
eight attempt manifests**. All **15 planned/test RG names** were absent: 11
actually created across six write attempts, plus four unused names from two
read-only preflights. Descendant resources were removed with their groups;
subscription budgets, custom roles/assignments, policies and root deployment
records were checked separately. No task-prefixed resources or role assignments
for task-owned principals remained.

Temporarily registered, unused providers were restored inactive; pre-existing
registrations were preserved. Historical first-attempt cleanup errors and the temporary
role-deletion visibility failure were retained in private forensic records,
with successful recovery/recheck evidence and this final independent audit.
Historical Azure activity/audit records and already-ingested shared diagnostic
records are not active deployment resources and were not purged.

## Explicitly not proven

No live cost-threshold notification was induced, and configured email is not
proof of verified delivery. No native credit exhaustion, subscription
cancellation/disablement, live destructive cleanup, paid VM allocation,
production-workload shutdown, or universal financial cap was tested.
Offer compatibility remains based on
the linked Microsoft documentation. VMSS/AML/App Service/SQL/APIM denial rules
were accepted by ARM, but broad negative enforcement testing across those
services was not performed. Cost ingestion delays and retained charges remain
as described in the [README](../README.md).
