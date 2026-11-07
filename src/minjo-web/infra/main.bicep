targetScope = 'subscription'

@minLength(1)
@maxLength(64)
@description('Name of the azd environment, used to name resources')
param environmentName string

@minLength(1)
@description('Azure region for all resources')
param location string

@description('Minjo Responses base URL: .../agents/<agent>/endpoint/protocols/openai')
param agentUrl string

@description('Foundry account (Cognitive Services) that hosts Minjo')
param foundryAccountName string

@description('Resource group of the Foundry account')
param foundryResourceGroup string

@secure()
@description('Secret Chainlit uses to sign sign-in tokens')
param chainlitAuthSecret string

@description('Entra app registration client ID for sign-in. Empty until the app registration exists.')
param oauthClientId string = ''

@secure()
@description('Entra app registration client secret for sign-in')
param oauthClientSecret string = ''

@description('Set by azd: true once the container app exists, so a re-provision keeps the deployed image')
param webExists bool = false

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
    agentUrl: agentUrl
    chainlitAuthSecret: chainlitAuthSecret
    oauthClientId: oauthClientId
    oauthClientSecret: oauthClientSecret
    webExists: webExists
  }
}

// Let the web app's identity call Minjo (Foundry User role on the Foundry account)
module foundryAccess 'foundry-access.bicep' = {
  name: 'minjo-web-foundry-access'
  scope: resourceGroup(foundryResourceGroup)
  params: {
    foundryAccountName: foundryAccountName
    principalId: resources.outputs.identityPrincipalId
  }
}

output AZURE_RESOURCE_GROUP string = rg.name
output AZURE_CONTAINER_REGISTRY_ENDPOINT string = resources.outputs.registryLoginServer
output WEB_URL string = resources.outputs.webUrl
output WEB_REDIRECT_URI string = '${resources.outputs.webUrl}/auth/oauth/azure-ad/callback'
