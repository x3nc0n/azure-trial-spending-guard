param location string = resourceGroup().location
param vmSize string
@secure()
param adminPassword string
resource nsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: 'guard-validation-nsg'
  location: location
  properties: { securityRules: [] }
}
resource network 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: 'guard-validation-vnet'
  location: location
  properties: {
    addressSpace: { addressPrefixes: ['10.212.0.0/16'] }
    subnets: [{ name: 'default', properties: { addressPrefix: '10.212.0.0/24', networkSecurityGroup: { id: nsg.id } } }]
  }
}
resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: 'guard-validation-nic'
  location: location
  properties: {
    ipConfigurations: [{
      name: 'default'
      properties: { privateIPAllocationMethod: 'Dynamic', subnet: { id: '${network.id}/subnets/default' } }
    }]
  }
}
// Validation ONLY. The safe-validation script never deploys this template.
resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: 'guard-validation-vm'
  location: location
  properties: {
    hardwareProfile: { vmSize: vmSize }
    osProfile: { computerName: 'guardvalidate', adminUsername: 'guarduser', adminPassword: adminPassword }
    storageProfile: {
      imageReference: { publisher: 'Canonical', offer: '0001-com-ubuntu-server-jammy', sku: '22_04-lts-gen2', version: 'latest' }
      osDisk: { createOption: 'FromImage' }
    }
    networkProfile: { networkInterfaces: [{ id: nic.id }] }
  }
}
