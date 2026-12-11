param location string
param config object
param notificationEmail string
param deploymentTime string
param useDeploymentScript bool

var accountName = 'guard-${uniqueString(resourceGroup().id)}'
var runbook = replace(loadTextContent('../src/Guard.Runbook.ps1'), '__CORE__', loadTextContent('../src/Guard.Core.ps1'))

resource account 'Microsoft.Automation/automationAccounts@2023-11-01' = {
  name: accountName
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    sku: { name: 'Basic' }
    publicNetworkAccess: true
    disableLocalAuth: true
  }
}

resource configVariable 'Microsoft.Automation/automationAccounts/variables@2023-11-01' = {
  parent: account
  name: 'GuardConfig'
  properties: {
    isEncrypted: false
    value: '"${base64(string(config))}"'
    description: 'Trusted deployment configuration; webhook cannot override these bounds.'
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: config.StorageAccount
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    publicNetworkAccess: 'Enabled'
    networkAcls: { defaultAction: 'Allow', bypass: 'None' }
  }
}
resource blobs 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
}
resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobs
  name: 'guard'
  properties: { publicAccess: 'None' }
}
resource blobAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(container.id, account.id, 'blob')
  scope: container
  properties: {
    principalId: account.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')
  }
}

module bridge './bridge.bicep' = {
  name: 'guard-job-bridge'
  params: {
    location: location
    automationAccountName: accountName
  }
  dependsOn: [account]
}
resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: 'spending-guard'
  location: 'Global'
  properties: {
    groupShortName: 'SpendGuard'
    enabled: true
    emailReceivers: [{
      name: 'operator'
      emailAddress: notificationEmail
      useCommonAlertSchema: true
    }]
    logicAppReceivers: [{
      name: 'guard'
      resourceId: bridge.outputs.workflowId
      callbackUrl: listCallbackURL(resourceId('Microsoft.Logic/workflows/triggers', 'budget-trigger', 'manual'), '2016-06-01').value
      useCommonAlertSchema: false
    }]
  }
}

resource bootstrapIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = if (useDeploymentScript) {
  name: 'guard-bootstrap'
  location: location
}
resource bootstrapAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (useDeploymentScript) {
  name: guid(resourceGroup().id, bootstrapIdentity.id, 'contributor')
  properties: {
    principalId: bootstrapIdentity!.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'b24988ac-6180-42a0-ab88-20f7382dd24c')
  }
}
resource bootstrap 'Microsoft.Resources/deploymentScripts@2023-08-01' = if (useDeploymentScript) {
  name: 'guard-bootstrap'
  location: location
  kind: 'AzureCLI'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${bootstrapIdentity.id}': {} }
  }
  properties: {
    azCliVersion: '2.89.1'
    timeout: 'PT30M'
    retentionInterval: 'P1D'
    cleanupPreference: 'Always'
    forceUpdateTag: deploymentTime
    environmentVariables: [
      { name: 'SUBSCRIPTION', value: subscription().subscriptionId }
      { name: 'GROUP', value: resourceGroup().name }
      { name: 'LOCATION', value: location }
      { name: 'ACCOUNT', value: account.name }
      { name: 'RUNBOOK_BASE64', value: base64(runbook) }
      { name: 'CONFIG_BASE64', value: base64(string(config)) }
      { name: 'SCHEDULE_START', value: dateTimeAdd(deploymentTime, 'PT1H') }
      { name: 'JOB_SCHEDULE', value: guid(account.id, 'hourly') }
    ]
    scriptContent: loadTextContent('./bootstrap.sh')
  }
  dependsOn: [bootstrapAccess, configVariable, blobAccess, actionGroup]
}

output principalId string = account.identity.principalId
output accountName string = account.name
output actionGroupId string = actionGroup.id
output ready bool = useDeploymentScript ? bootstrap!.properties.outputs.ready : false
