param location string = resourceGroup().location
resource plan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: 'guard-test-free'
  location: location
  sku: { name: 'F1', tier: 'Free', capacity: 1 }
  properties: { reserved: false }
}
resource site 'Microsoft.Web/sites@2023-12-01' = {
  name: 'sgtest-${uniqueString(resourceGroup().id)}'
  location: location
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    publicNetworkAccess: 'Disabled'
    siteConfig: { minTlsVersion: '1.2', ftpsState: 'Disabled' }
  }
}
