param namePrefix string
param initiativeId string
resource assignment 'Microsoft.Authorization/policyAssignments@2024-04-01' = {
  name: 'sg-${uniqueString(namePrefix)}'
  properties: {
    displayName: '${namePrefix} isolated validation'
    policyDefinitionId: initiativeId
    enforcementMode: 'Default'
  }
}
