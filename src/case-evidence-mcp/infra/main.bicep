targetScope = 'subscription'

@minLength(1)
@maxLength(64)
@description('Name of the azd environment, used to name resources')
param environmentName string

@minLength(1)
@description('Azure region for all resources')
param location string

@secure()
@description('API key that callers must send in the x-api-key header')
param mcpApiKey string

@description('Set by azd: true once the container app exists, so a re-provision keeps the deployed image')
param mcpExists bool = false

var tags = { 'azd-env-name': environmentName }

resource rg 'Microsoft.Resources/resourceGroups@2024-03-01' = {
  name: 'rg-${environmentName}'
  location: location
  tags: tags
}

module resources 'resources.bicep' = {
  name: 'resources'
  scope: rg
  params: {
    location: location
    tags: tags
    resourceToken: uniqueString(subscription().id, rg.id, location)
    mcpApiKey: mcpApiKey
    mcpExists: mcpExists
  }
}

output AZURE_RESOURCE_GROUP string = rg.name
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = resources.outputs.registryLoginServer
output CASE_MCP_URL string = resources.outputs.mcpUrl
