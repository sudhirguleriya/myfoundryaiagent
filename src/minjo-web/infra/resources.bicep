param location string
param tags object
param resourceToken string
param agentUrl string

@secure()
param chainlitAuthSecret string

param oauthClientId string

@secure()
param oauthClientSecret string

param webExists bool

// Image used before the first `azd deploy`; azd deploy replaces it with ours
var placeholderImage = 'mcr.microsoft.com/k8se/quickstart:latest'
var appName = 'ca-web-${resourceToken}'
var signInConfigured = !empty(oauthClientId)

// Logs from the container go here
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${resourceToken}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

// Private registry that stores the web app's image
resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: 'cr${resourceToken}'
  location: location
  tags: tags
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: false
  }
}

// One identity for pulling the image and for calling Minjo
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-web-${resourceToken}'
  location: location
  tags: tags
}

var acrPullRoleId = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '7f951dda-4ed3-4680-a7ca-43fe172d538d')

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, identity.id, acrPullRoleId)
  scope: registry
  properties: {
    roleDefinitionId: acrPullRoleId
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource environment 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${resourceToken}'
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
  }
}

module existingImage 'fetch-container-image.bicep' = {
  name: 'web-existing-image'
  params: {
    exists: webExists
    name: appName
  }
}

var webUrl = 'https://${appName}.${environment.properties.defaultDomain}'

// Sign-in settings are added only once the Entra app registration exists
var oauthSecrets = signInConfigured ? [ { name: 'oauth-client-secret', value: oauthClientSecret } ] : []
var oauthEnv = signInConfigured ? [
  { name: 'OAUTH_AZURE_AD_CLIENT_ID', value: oauthClientId }
  { name: 'OAUTH_AZURE_AD_CLIENT_SECRET', secretRef: 'oauth-client-secret' }
  { name: 'OAUTH_AZURE_AD_TENANT_ID', value: tenant().tenantId }
  { name: 'OAUTH_AZURE_AD_ENABLE_SINGLE_TENANT', value: 'true' }
] : []

resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: appName
  location: location
  // azd finds the app to deploy to by this tag
  tags: union(tags, { 'azd-service-name': 'web' })
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity.id}': {} }
  }
  dependsOn: [ acrPull ]
  properties: {
    managedEnvironmentId: environment.id
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8000
        transport: 'auto'
        allowInsecure: false
        // Chainlit keeps each chat's state in memory, so a browser must stay on one replica
        stickySessions: { affinity: 'sticky' }
      }
      registries: [
        {
          server: registry.properties.loginServer
          identity: identity.id
        }
      ]
      secrets: concat([ { name: 'chainlit-auth-secret', value: chainlitAuthSecret } ], oauthSecrets)
    }
    template: {
      containers: [
        {
          name: 'web'
          image: webExists ? existingImage.outputs.containers[0].image : placeholderImage
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: concat([
            { name: 'MINJO_AGENT_URL', value: agentUrl }
            { name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }
            { name: 'CHAINLIT_URL', value: webUrl }
            { name: 'CHAINLIT_AUTH_SECRET', secretRef: 'chainlit-auth-secret' }
            // The app refuses to start without sign-in, so it's never exposed without it
            { name: 'REQUIRE_AUTH', value: 'true' }
          ], oauthEnv)
        }
      ]
      scale: {
        minReplicas: 0
        maxReplicas: 1
      }
    }
  }
}

output registryLoginServer string = registry.properties.loginServer
output identityPrincipalId string = identity.properties.principalId
output webUrl string = webUrl
