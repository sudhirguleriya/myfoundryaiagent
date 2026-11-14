# Creates (or reuses) the Entra app registration for the web chat's "Sign in with Microsoft",
# registers the redirect URI, and stores the client ID and secret in the minjo-web azd env.
#
# Run from src\minjo-web AFTER its first `azd provision` (that creates the web URL),
# then run `azd up` to apply sign-in and deploy the app. Safe to run again.
#
# The app registration is single tenant and only asks for delegated User.Read.
# A new client secret is created when the app registration is new, or when none is stored in the
# azd env yet. It expires after 6 months.

$ErrorActionPreference = 'Stop'
# azd writes notices such as "Update available" to stderr. In Windows PowerShell 5.1 with
# ErrorActionPreference Stop, that makes even `azd ... 2>$null` fail, so azd runs through these helpers.
$env:AZD_SKIP_UPDATE_CHECK = 'true'
function Invoke-Azd { $ErrorActionPreference = 'Continue'; & azd @args 2>$null }
function Invoke-AzdText { $ErrorActionPreference = 'Continue'; (& azd @args 2>&1 | ForEach-Object { "$_" }) -join "`n" }
$envName = Invoke-Azd env get-value AZURE_ENV_NAME
$redirect = Invoke-Azd env get-value WEB_REDIRECT_URI
if (-not $redirect -or $redirect -like 'ERROR*') { throw 'WEB_REDIRECT_URI is not set. Run this from src\minjo-web after azd provision.' }

$graph = (Invoke-Azd auth token --scope https://graph.microsoft.com/.default --output json | ConvertFrom-Json).token
$headers = @{ Authorization = "Bearer $graph"; 'Content-Type' = 'application/json' }
$name = "Minjo web chat ($envName)"

$app = (Invoke-RestMethod -Headers $headers -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=displayName eq '$name'").value | Select-Object -First 1
$createdApp = -not $app
if ($app) {
    "Using existing app registration $name ($($app.appId))"
} else {
    $body = @{
        displayName = $name
        signInAudience = 'AzureADMyOrg'
        web = @{ redirectUris = @($redirect) }
        requiredResourceAccess = @(@{
            resourceAppId = '00000003-0000-0000-c000-000000000000'                                    # Microsoft Graph
            resourceAccess = @(@{ id = 'e1fe6dd8-ba31-4d61-89e7-88639da4683d'; type = 'Scope' })     # User.Read
        })
    } | ConvertTo-Json -Depth 6
    $app = Invoke-RestMethod -Method Post -Headers $headers -Uri 'https://graph.microsoft.com/v1.0/applications' -Body $body
    Invoke-RestMethod -Method Post -Headers $headers -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' -Body (@{ appId = $app.appId } | ConvertTo-Json) | Out-Null
    "Created app registration $name ($($app.appId))"
}

# Make sure the redirect URI matches the current web URL
Invoke-RestMethod -Method Patch -Headers $headers -Uri "https://graph.microsoft.com/v1.0/applications/$($app.id)" -Body (@{ web = @{ redirectUris = @($redirect) } } | ConvertTo-Json -Depth 4) | Out-Null
"Redirect URI: $redirect"

Invoke-Azd env set OAUTH_AZURE_AD_CLIENT_ID $app.appId | Out-Null
$existingSecret = Invoke-Azd env get-value OAUTH_AZURE_AD_CLIENT_SECRET
# A secret stored for an app registration that was since deleted is useless, so a new app always gets a new secret
if ($createdApp -or -not $existingSecret -or $existingSecret -like 'ERROR*') {
    $pw = @{ passwordCredential = @{ displayName = 'chainlit'; endDateTime = (Get-Date).AddMonths(6).ToUniversalTime().ToString('o') } } | ConvertTo-Json
    $secret = Invoke-RestMethod -Method Post -Headers $headers -Uri "https://graph.microsoft.com/v1.0/applications/$($app.id)/addPassword" -Body $pw
    Invoke-Azd env set OAUTH_AZURE_AD_CLIENT_SECRET $secret.secretText | Out-Null
    "New client secret stored in the azd env (expires $($secret.endDateTime))"
} else {
    'Client secret already in the azd env; not creating a new one'
}
'Next: azd up'
