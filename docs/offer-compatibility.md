# Offer compatibility and billing behavior

Reviewed **2026-12-10**. Documentation-based, not a financial/legal guarantee.
Offer terms, agreement type and whether the native limit was removed matter more
than a friendly subscription name. Check the actual offer and limit in Billing.
This project does not enable, alter, or replace a native spending limit.

| Offer / ID | Native behavior documented by Microsoft | Guard usefulness and budget caveats | Live offer testing |
|---|---|---|---|
| Visual Studio Professional `MS-AZR-0059P`, Test Professional `0060P`, Enterprise `0063P`, Enterprise-MPN `0029P` | With native limit enabled, credit exhaustion disables services for the rest of the period; multi-month credits re-enable next period. Dev/test only, restricted quotas/services. Removing limit changes protection. | Earlier warning / lower custom stop tier and SKU prevention. Keep native limit on. Cost Management lists these offers as supported; costs are not remaining credits. | Not tested; primary sources [1], [2], [3]. |
| Azure Free Account / Free Trial `MS-AZR-0044P` | Native credit spending limit applies before upgrading. At exhaustion VMs stop/deallocate and services are disabled; PAYG upgrade removes this protection. Expiry is separate from cost. | Extra warnings/expiry and policies; do not upgrade merely to deploy a guard. Availability/quotas still apply. | Not tested; [1], [2]. |
| PAYG `MS-AZR-0003P`, PAYG Dev/Test `0023P`; MCA Azure Plan `0017G`, Dev/Test `0148G` | No native arbitrary spending limit on PAYG/commitment plans. Services do not automatically stop at a custom budget. | Main use case if willing to accept delayed best-effort actions, residual charges and possible data loss. Confirm Cost Management and Budget API access. | Not tested; [1], [2], [4]. |
| Microsoft for Startups Investor Offer | Current program docs explicitly describe automatic conversion to PAYG and charging payment method after credits are consumed. Do not assume all startup offers share one offer ID or historic behavior. | Preventive policies useful; confirm the actual offer ID. Sponsorship Cost Management incompatibility below can make this budget controller unusable before conversion. Track benefit independently. | Not tested; [5]. |
| Azure Sponsorship `MS-AZR-0036P`, EA Azure Sponsorship `MS-AZR-0136P` | Do not infer native protection from the word sponsorship. Program/offer terms govern exhaustion and transition. | **Currently unsupported by Cost Management** per Microsoft. Do not claim subscription budgets or this full controller work. Policies alone may work, but are not a cap. | Not tested; [2]. |
| Students `MS-AZR-0170P`, Students Starter `0144P`, classic CSP `0145P` | Offer-specific. | Listed unsupported in current Cost Management data document. Do not advertise this budget automation as supported. | Not tested; [2]. |
| Internal validation subscription (`Internal_2014-09-01`, native limit Off) | Internal offer is not an end-user compatibility promise. | See [actual evidence](validation.md); successful ARM installation cannot establish behavior for other offers. | Only safe installation/policy/dry-run validation attempted. Never exhaustion or cancellation. |

Subscriptions with native limits can still incur some separately billed
marketplace/external-service charges. Disabling/deleting resources is not a
universal cap for commitments, support, purchases, taxes or retained data.
Native multi-period re-enable and external automation differ from this controller:
its latch never resets or restarts resources automatically.

**No lifetime balance tracker:** monthly budgets reset and credits are not
subtracted. A grant shared elsewhere, used in previous months, expiring soon,
or excluding particular charges needs external accounting and manual reserves.
Forecast alerts are warnings, not a benefit balance or enforcement authorization.

## Primary sources

1. [Azure spending limit](https://learn.microsoft.com/en-us/azure/cost-management-billing/manage/spending-limit):
   native shutdown/re-enable, no custom cap/PAYG limit, and external-charge gaps.
2. [Understand Cost Management data](https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/understand-cost-mgt-data):
   offer-ID support table, credit exclusions, readiness, and data delay.
3. [Visual Studio Azure benefit FAQ](https://learn.microsoft.com/en-us/visualstudio/subscriptions/faq/subscriber/azure/):
   individual dev/test, monthly exhaustion/reset and service restrictions.
4. [Create budgets](https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/tutorial-acm-create-budgets):
   daily evaluation, monthly reset, actual/forecast alerts, no automatic stop.
5. [Startups Azure usage and billing](https://learn.microsoft.com/en-us/startups/build/getting-started/azure-usage-and-billing):
   Investor Offer automatic PAYG transition.
6. [Subscription cancellation guidance](https://learn.microsoft.com/en-us/azure/cost-management-billing/manage/cancel-azure-subscription)
   and [REST API](https://learn.microsoft.com/en-us/rest/api/subscription/subscription/cancel?view=rest-subscription-2021-10-01):
   offer/authorization-dependent manual option, deliberately not invoked here.
7. [Automation webhook security](https://learn.microsoft.com/en-us/azure/automation/automation-webhooks):
   explains the local-auth bearer mechanism deliberately avoided here. The
   Logic App instead starts the fixed runbook through Entra-authenticated ARM.
8. [Action Groups](https://learn.microsoft.com/en-us/azure/azure-monitor/alerts/action-groups):
   receiver configuration and email verification.
9. [Deploy to Azure button](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/deploy-to-azure-button):
   subscription schema and checked-in ARM artifact.
10. [Logic Apps managed identity](https://learn.microsoft.com/en-us/azure/logic-apps/authenticate-with-managed-identity):
    built-in HTTP action uses Entra authentication to start the fixed Automation job.
