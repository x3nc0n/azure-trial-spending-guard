param location string
param automationAccountName string

resource account 'Microsoft.Automation/automationAccounts@2023-11-01' existing = {
  name: automationAccountName
}
resource bridge 'Microsoft.Logic/workflows@2019-05-01' = {
  name: 'budget-trigger'
  location: location
  identity: { type: 'SystemAssigned' }
  properties: {
    state: 'Enabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      triggers: {
        manual: {
          type: 'Request'
          kind: 'Http'
          inputs: { schema: {} }
        }
      }
      actions: {
        JobName: {
          type: 'Compose'
          inputs: '@guid()'
          runAfter: {}
        }
        StartGuard: {
          type: 'Http'
          inputs: {
            method: 'PUT'
            uri: '${environment().resourceManager}${substring(account.id, 1)}/jobs/@{outputs(\'JobName\')}?api-version=2023-11-01'
            authentication: { type: 'ManagedServiceIdentity', audience: environment().resourceManager }
            body: { properties: { runbook: { name: 'SpendingGuard' }, parameters: {} } }
          }
          runAfter: { JobName: ['Succeeded'] }
        }
      }
      outputs: {
        jobName: {
          type: 'String'
          value: '@outputs(\'JobName\')'
        }
      }
    }
  }
}
resource bridgeAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, bridge.id, 'start-job')
  scope: account
  properties: {
    principalId: bridge.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4fe576fe-1146-4730-92eb-48519fa6bf9f')
  }
}
output workflowId string = bridge.id
