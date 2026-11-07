// Reads the image an existing container app is running. It's a separate
// module so it can read the app before the main template updates it.
param exists bool
param name string

resource existingApp 'Microsoft.App/containerApps@2024-03-01' existing = if (exists) {
  name: name
}

output containers array = exists ? existingApp.properties.template.containers : []
