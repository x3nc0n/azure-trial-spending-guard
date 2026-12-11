param location string = resourceGroup().location

resource account 'Microsoft.Automation/automationAccounts@2023-11-01' = {
  name: 'guard-bridge-probe'
  location: location
  properties: {
    sku: { name: 'Basic' }
    publicNetworkAccess: true
    disableLocalAuth: true
  }
}
module bridge '../../infra/bridge.bicep' = {
  name: 'guard-job-bridge'
  params: {
    location: location
    automationAccountName: 'guard-bridge-probe'
  }
  dependsOn: [account]
}
output accountId string = account.id
output workflowId string = bridge.outputs.workflowId
