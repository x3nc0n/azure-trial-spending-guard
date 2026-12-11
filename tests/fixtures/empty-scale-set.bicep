param location string = resourceGroup().location

// No scaling profile, SKU, network, or autoscale: this fixture cannot allocate a VM.
resource scaleSet 'Microsoft.Compute/virtualMachineScaleSets@2024-07-01' = {
  name: 'guard-test-empty'
  location: location
  properties: {
    orchestrationMode: 'Flexible'
    platformFaultDomainCount: 1
  }
}

output resourceId string = scaleSet.id
