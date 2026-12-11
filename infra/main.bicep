targetScope = 'subscription'

@description('Azure region supporting Automation and deploymentScripts (Azure public cloud).')
param location string = 'eastus'
@minLength(3)
@maxLength(30)
param namePrefix string = 'trial-guard'
@description('Required notification address. No project operator address is built in.')
param notificationEmail string
@minValue(1)
@description('Monthly calendar budget in the subscription billing currency. NOT remaining credit.')
param budgetAmount int = 100
@minValue(1)
@maxValue(97)
param warningPercent int = 50
@minValue(2)
@maxValue(98)
param escalationPercent int = 70
@minValue(3)
@maxValue(99)
param stopPercent int = 80
@minValue(4)
@maxValue(100)
param deletePercent int = 90
@description('Default true: records plans without stopping or deleting workloads.')
param dryRun bool = true
@description('DANGER: with dryRun=false, permits permanent deletion of every workload RG at deletePercent or cutoffUtc. Controller RG is excluded.')
param destructiveArmed bool = false
@description('Optional UTC Z timestamp. Trips highest tier on/after expiry, independently of cost. No cumulative credit tracking.')
param cutoffUtc string = ''
@description('Empty means subscription-wide. An EXISTING RG name bounds workload enforcement, its RBAC, and this policy assignment to that RG; the budget still measures the full subscription. When changing scope, explicitly remove old guard assignments; incremental ARM does not remove them.')
param workloadResourceGroup string = ''
@description('False skips key-dependent deploymentScripts bootstrap. Then run scripts/Initialize-Guard.ps1 from this checkout to publish/wire the same runbook.')
param useDeploymentScript bool = true
@description('False omits policy resources on a fresh install. It does not remove assignments from earlier incremental deployments; remove old guard-owned assignments explicitly.')
param enablePolicy bool = true
@description('Existing RG resource IDs excluded from production policy assignment (not enforcement). Controller is always excluded.')
param policyExcludedScopes array = []
@description('CPU-only, small defaults. Changing this can permit expensive compute; no quantity or aggregate cost cap.')
param allowedVmSkus array = [
  'Standard_B1s'
  'Standard_B1ms'
  'Standard_B2s'
]
param allowedAmlVmSkus array = [
  'Standard_DS1_v2'
  'Standard_DS2_v2'
]
param allowedAppServiceSkus array = [
  'F1'
  'D1'
]
param allowedSqlSkus array = [
  'Basic'
]
param allowedApimSkus array = [
  'Consumption'
]
@description('First day of current month, UTC. Set deliberately for repeatable deployments.')
param budgetStartDate string = utcNow('yyyy-MM-01')
param deploymentTime string = utcNow()

var controllerName = '${namePrefix}-controller'
var budgetName = '${namePrefix}-monthly'
var suffix = uniqueString(subscription().id, controllerName)
var config = {
  SubscriptionId: subscription().subscriptionId
  ControllerResourceGroup: controllerName
  BudgetName: budgetName
  BudgetAmount: budgetAmount
  ScopeResourceGroup: workloadResourceGroup
  StorageAccount: 'sg${suffix}'
  WarningPercent: warningPercent
  EscalationPercent: escalationPercent
  StopPercent: stopPercent
  DeletePercent: deletePercent
  DryRun: dryRun
  DestructiveArmed: destructiveArmed
  CutoffUtc: cutoffUtc
}

resource controller 'Microsoft.Resources/resourceGroups@2022-09-01' = {
  name: controllerName
  location: location
  tags: {
    application: 'azure-trial-spending-guard'
    guardController: 'true'
  }
}

resource workload 'Microsoft.Resources/resourceGroups@2022-09-01' existing = if (!empty(workloadResourceGroup)) {
  name: workloadResourceGroup
}

resource runtimeRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, namePrefix, 'runtime-v1')
  properties: {
    roleName: '${namePrefix} workload guard'
    description: 'Read inventory and deallocate supported compute; optional explicitly armed RG deletion. No subscription cancellation or IAM writes.'
    type: 'CustomRole'
    assignableScopes: [
      subscription().id
    ]
    permissions: [
      {
        actions: concat([
          '*/read'
          'Microsoft.Compute/virtualMachines/deallocate/action'
          'Microsoft.Compute/virtualMachineScaleSets/deallocate/action'
          'Microsoft.Web/sites/stop/action'
        ], destructiveArmed && !dryRun ? ['Microsoft.Resources/subscriptions/resourceGroups/delete'] : [])
        notActions: []
      }
    ]
  }
}

module runtime './runtime.bicep' = {
  name: '${namePrefix}-runtime'
  scope: controller
  params: {
    location: location
    config: config
    notificationEmail: notificationEmail
    deploymentTime: deploymentTime
    useDeploymentScript: useDeploymentScript
  }
}

resource subscriptionWorkloadRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (empty(workloadResourceGroup)) {
  name: guid(subscription().id, controllerName, runtimeRole.id)
  properties: {
    principalId: runtime.outputs.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: runtimeRole.id
  }
}

module scopedWorkloadRole './workload-access.bicep' = if (!empty(workloadResourceGroup)) {
  name: '${namePrefix}-workload-access'
  scope: workload
  params: {
    principalId: runtime.outputs.principalId
    roleId: runtimeRole.id
  }
}

resource budgetReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(subscription().id, controllerName, 'cost-reader')
  properties: {
    principalId: runtime.outputs.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '72fafb9e-0641-4937-9268-a91bfd8191a3')
  }
}

resource budget 'Microsoft.Consumption/budgets@2024-08-01' = {
  name: budgetName
  properties: {
    category: 'Cost'
    amount: budgetAmount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: '${budgetStartDate}T00:00:00Z'
      endDate: '${dateTimeAdd('${budgetStartDate}T00:00:00Z', 'P1Y', 'yyyy-MM-dd')}T00:00:00Z'
    }
    notifications: {
      Warning: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: warningPercent
        thresholdType: 'Actual'
        contactEmails: [notificationEmail]
      }
      Escalation: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: escalationPercent
        thresholdType: 'Actual'
        contactEmails: [notificationEmail]
      }
      Stop: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: stopPercent
        thresholdType: 'Actual'
        contactEmails: [notificationEmail]
        contactGroups: [runtime.outputs.actionGroupId]
      }
      DestructiveCutoff: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: deletePercent
        thresholdType: 'Actual'
        contactEmails: [notificationEmail]
        contactGroups: [runtime.outputs.actionGroupId]
      }
      ForecastWarning: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: stopPercent
        thresholdType: 'Forecasted'
        contactEmails: [notificationEmail]
      }
    }
  }
}

module policies './policies.bicep' = if (enablePolicy) {
  name: '${namePrefix}-policies'
  params: {
    namePrefix: namePrefix
    allowedVmSkus: allowedVmSkus
    allowedAmlVmSkus: allowedAmlVmSkus
    allowedAppServiceSkus: allowedAppServiceSkus
    allowedSqlSkus: allowedSqlSkus
    allowedApimSkus: allowedApimSkus
  }
}

resource assignment 'Microsoft.Authorization/policyAssignments@2024-04-01' = if (enablePolicy && empty(workloadResourceGroup)) {
  name: 'sg-${uniqueString(namePrefix)}'
  properties: {
    displayName: '${namePrefix} preventive trial SKU guard'
    policyDefinitionId: policies!.outputs.initiativeId
    enforcementMode: 'Default'
    notScopes: concat([controller.id], policyExcludedScopes)
  }
}

module scopedPolicy './policy-assignment.bicep' = if (enablePolicy && !empty(workloadResourceGroup)) {
  name: '${namePrefix}-policy-assignment'
  scope: workload
  params: {
    namePrefix: namePrefix
    initiativeId: policies!.outputs.initiativeId
  }
}

output controllerResourceGroup string = controller.name
output automationAccount string = runtime.outputs.accountName
output budgetResourceId string = budget.id
output workloadRoleId string = runtimeRole.id
output policyInitiativeId string = enablePolicy ? policies!.outputs.initiativeId : ''
output initialization string = useDeploymentScript ? 'Deployment-time bootstrap completed; verify jobs before arming.' : 'REQUIRED: run scripts/Initialize-Guard.ps1 from the matching checkout. ARM success alone is not an operational guard.'
output safety string = dryRun ? 'DRY RUN - no workload mutations' : (destructiveArmed ? 'ARMED - workload RG deletion enabled' : 'LIVE - supported stop actions only; residual spend remains')
