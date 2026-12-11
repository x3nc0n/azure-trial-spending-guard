targetScope = 'subscription'
param namePrefix string
param allowedVmSkus array
param allowedAmlVmSkus array
param allowedAppServiceSkus array
param allowedSqlSkus array
param allowedApimSkus array

var controls = [
  {
    key: 'vmss'
    type: 'Microsoft.Compute/virtualMachineScaleSets'
    alias: 'Microsoft.Compute/virtualMachineScaleSets/sku.name'
    allowed: allowedVmSkus
  }
  {
    key: 'app'
    type: 'Microsoft.Web/serverfarms'
    alias: 'Microsoft.Web/serverfarms/sku.name'
    allowed: allowedAppServiceSkus
  }
  {
    key: 'sql'
    type: 'Microsoft.Sql/servers/databases'
    alias: 'Microsoft.Sql/servers/databases/sku.name'
    allowed: allowedSqlSkus
  }
  {
    key: 'apim'
    type: 'Microsoft.ApiManagement/service'
    alias: 'Microsoft.ApiManagement/service/sku.name'
    allowed: allowedApimSkus
  }
]
resource skuPolicies 'Microsoft.Authorization/policyDefinitions@2023-04-01' = [for control in controls: {
  name: '${namePrefix}-${control.key}'
  properties: {
    policyType: 'Custom'
    mode: 'All'
    displayName: '${namePrefix}: restrict ${control.type} SKUs'
    metadata: { category: 'Cost Management', version: '1.0.0' }
    policyRule: {
      if: {
        allOf: concat([
          { field: 'type', equals: control.type }
          { field: control.alias, notIn: control.allowed }
        ], control.key == 'sql' ? [{ field: 'name', notEquals: 'master' }] : [])
      }
      then: { effect: 'Deny' }
    }
  }
}]

// Adapted from Azure/Enterprise-Scale Deny-MachineLearning-Compute-VmSize (MIT); see NOTICE.
resource aml 'Microsoft.Authorization/policyDefinitions@2023-04-01' = {
  name: '${namePrefix}-aml'
  properties: {
    policyType: 'Custom'
    mode: 'All'
    displayName: '${namePrefix}: CPU-only AML compute allowlist'
    metadata: { category: 'Cost Management', version: '1.0.0', source: 'https://github.com/Azure/Enterprise-Scale/' }
    policyRule: {
      if: {
        allOf: [
          { field: 'type', equals: 'Microsoft.MachineLearningServices/workspaces/computes' }
          { field: 'Microsoft.MachineLearningServices/workspaces/computes/computeType', in: ['AmlCompute', 'ComputeInstance'] }
          { field: 'Microsoft.MachineLearningServices/workspaces/computes/vmSize', notIn: allowedAmlVmSkus }
        ]
      }
      then: { effect: 'Deny' }
    }
  }
}
var references = [for (control, i) in controls: {
  policyDefinitionId: skuPolicies[i].id
  policyDefinitionReferenceId: control.key
}]
resource initiative 'Microsoft.Authorization/policySetDefinitions@2023-04-01' = {
  name: '${namePrefix}-trial'
  properties: {
    policyType: 'Custom'
    displayName: '${namePrefix}: preventive trial cost controls'
    metadata: { category: 'Cost Management', version: '1.0.0' }
    policyDefinitions: concat([
      {
        policyDefinitionId: tenantResourceId('Microsoft.Authorization/policyDefinitions', 'cccc23c7-8427-4f53-ad12-b6a63eb452b3')
        policyDefinitionReferenceId: 'virtualMachines'
        parameters: { listOfAllowedSKUs: { value: allowedVmSkus } }
      }
      { policyDefinitionId: aml.id, policyDefinitionReferenceId: 'aml' }
    ], references)
  }
}
output initiativeId string = initiative.id
