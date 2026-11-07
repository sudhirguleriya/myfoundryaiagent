// Gives an identity the Foundry User role (formerly Azure AI User) on the
// Foundry account, which lets it call agents in the account's projects.
param foundryAccountName string
param principalId string

var foundryUserRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '53ca6127-db72-4b80-b1b0-d745d6d5456d')

resource account 'Microsoft.CognitiveServices/accounts@2025-06-01' existing = {
  name: foundryAccountName
}

resource foundryUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(account.id, principalId, foundryUserRoleId)
  scope: account
  properties: {
    roleDefinitionId: foundryUserRoleId
    principalId: principalId
    principalType: 'ServicePrincipal'
  }
}
