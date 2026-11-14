# Deploys the whole project in the right order: MCP server -> Minjo agent -> web chat.
#
# Run from the repo root:   .\scripts\deploy-all.ps1
#
# Safe to run again: every step creates what's missing and leaves what exists.
# It takes 30-45 minutes on a fresh deploy (creating a Container Apps environment alone
# can take 15 minutes). Don't interrupt it: a stopped azd command keeps running in Azure,
# and the next run then fails with "DeploymentActive" until it finishes.
#
# azd may ask "Proceed with deployment anyway?" about role assignment permissions.
# Answer Yes: the projects create role assignments, and Owner on the subscription covers them.
#
# Switches:
#   -SkipMcp / -SkipAgent / -SkipWeb   skip a project (for example, to redeploy only the web chat)

param(
    [switch]$SkipMcp,
    [switch]$SkipAgent,
    [switch]$SkipWeb
)

$ErrorActionPreference = 'Stop'
# azd writes notices such as "Update available" to stderr, which Windows PowerShell 5.1
# would treat as fatal errors under Stop. azd runs through these helpers instead.
$env:AZD_SKIP_UPDATE_CHECK = 'true'
function Invoke-Azd { $ErrorActionPreference = 'Continue'; & azd @args 2>$null }
function Invoke-AzdLive {
    # Runs azd with its normal live output; stops the script if azd fails
    $ErrorActionPreference = 'Continue'
    & azd @args
    if ($LASTEXITCODE -ne 0) { throw "azd $($args -join ' ') failed (exit code $LASTEXITCODE). Fix the error above, then run this script again." }
}
function Get-AzdValue([string]$name) {
    $v = Invoke-Azd env get-value $name
    if (-not $v -or "$v" -like 'ERROR*') { return $null }
    return "$v".Trim()
}
function Write-Stage([string]$text) { Write-Host ''; Write-Host "=== $text ===" -ForegroundColor Cyan }

$root = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path (Join-Path $root 'azure.yaml'))) { throw 'Could not find the repo root (azure.yaml).' }
Set-Location $root

# --- Azure helpers (REST, so the Azure CLI isn't needed) ---
$script:subId = $null
function Get-ArmHeaders {
    $t = (Invoke-Azd auth token --scope https://management.azure.com/.default --output json | ConvertFrom-Json).token
    return @{ Authorization = "Bearer $t" }
}
function Test-ResourceGroup([string]$rg) {
    if (-not $rg) { return $false }
    try {
        Invoke-RestMethod -Headers (Get-ArmHeaders) -Uri "https://management.azure.com/subscriptions/$script:subId/resourcegroups/$rg`?api-version=2021-04-01" | Out-Null
        return $true
    } catch { return $false }
}
function Wait-NoActiveDeployment([string]$rg) {
    # An earlier, interrupted azd run can still be deploying in Azure
    if (-not (Test-ResourceGroup $rg)) { return }
    while ($true) {
        $running = (Invoke-RestMethod -Headers (Get-ArmHeaders) -Uri "https://management.azure.com/subscriptions/$script:subId/resourceGroups/$rg/providers/Microsoft.Resources/deployments?api-version=2021-04-01").value |
            Where-Object { $_.properties.provisioningState -in @('Running', 'Accepted') }
        if (-not $running) { return }
        Write-Host "Waiting for a deployment already running in $rg ($(@($running.name) -join ', ')) ..." -ForegroundColor Yellow
        Start-Sleep -Seconds 60
    }
}

# --- 0. Checks ---
Write-Stage '0. Checks'
$ErrorActionPreference = 'Continue'
$status = & azd auth login --check-status 2>&1 | Out-String
$ErrorActionPreference = 'Stop'
if ($status -notmatch 'Logged in') { throw 'Not signed in. Run: azd auth login' }
Write-Host ($status.Trim() -split "`n")[0]
foreach ($tool in @('azd', 'uv', 'python')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "$tool is not installed. See Prerequisites in IMPLEMENTATION.md." }
}
$script:subId = Get-AzdValue AZURE_SUBSCRIPTION_ID
if (-not $script:subId) { throw 'AZURE_SUBSCRIPTION_ID is not set in the agent environment (repo root).' }
Write-Host "Subscription: $script:subId"

# --- 1. MCP server ---
$mcpDir = Join-Path $root 'src\case-evidence-mcp'
if (-not $SkipMcp) {
    Write-Stage '1. MCP server'
    Push-Location $mcpDir
    try {
        $mcpRg = Get-AzdValue AZURE_RESOURCE_GROUP
        if (-not $mcpRg) { $mcpRg = "rg-$(Get-AzdValue AZURE_ENV_NAME)" }
        if (-not (Get-AzdValue MCP_API_KEY)) {
            $b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
            Invoke-Azd env set MCP_API_KEY ([Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_')) | Out-Null
            Write-Host 'Generated a new MCP API key'
        }
        if (-not (Test-ResourceGroup $mcpRg)) {
            # After azd down the app is gone; the first provision must use the placeholder image
            Invoke-Azd env set SERVICE_MCP_RESOURCE_EXISTS false | Out-Null
        }
        Wait-NoActiveDeployment $mcpRg
        Invoke-AzdLive up
        $mcpUrl = Get-AzdValue CASE_MCP_URL
        $code = curl.exe -s -o NUL -w '%{http_code}' --max-time 120 -X POST -d '{}' $mcpUrl
        if ($code -ne '401') { throw "MCP check failed: a request without the key returned $code, expected 401 ($mcpUrl)." }
        Write-Host "MCP server OK at $mcpUrl (rejects requests without the key)" -ForegroundColor Green
    } finally { Pop-Location }
}

# --- 2. Foundry and the Minjo agent ---
if (-not $SkipAgent) {
    Write-Stage '2. Foundry and the Minjo agent'
    $foundryRg = Get-AzdValue AZURE_RESOURCE_GROUP
    if (Test-ResourceGroup $foundryRg) {
        Write-Host "Using the existing Foundry resource group $foundryRg"
        Wait-NoActiveDeployment $foundryRg
        Invoke-AzdLive provision
    } else {
        # Rule 1: a new Foundry account must never reuse an old name
        & (Join-Path $PSScriptRoot 'prepare-foundry-provision.ps1')
        Invoke-AzdLive provision
    }
    & (Join-Path $PSScriptRoot 'create-guardrail.ps1')

    # Rule 2: the agent needs the MCP server's current URL and key
    Push-Location $mcpDir
    $mcpUrl = Get-AzdValue CASE_MCP_URL; $mcpKey = Get-AzdValue MCP_API_KEY
    Pop-Location
    if (-not $mcpUrl -or -not $mcpKey) { throw 'The MCP server has no URL or key yet. Run without -SkipMcp.' }
    Invoke-Azd env set CASE_MCP_URL $mcpUrl | Out-Null
    Invoke-Azd env set CASE_MCP_API_KEY $mcpKey | Out-Null

    Invoke-AzdLive deploy

    # Smoke test. The first call can fail while the container starts, so retry.
    $endpoint = Get-AzdValue AGENT_AGENT_FRAMEWORK_AGENT_BASIC_RESPONSES_RESPONSES_ENDPOINT
    $body = Join-Path $env:TEMP 'minjo-smoke.json'
    '{"input":"Please resolve case CASE-1005"}' | Set-Content $body -Encoding ascii
    $ok = $false
    foreach ($attempt in 1..4) {
        $token = (Invoke-Azd auth token --scope https://ai.azure.com/.default --output json | ConvertFrom-Json).token
        $out = curl.exe -s -w "`n%{http_code}" --max-time 240 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' --data-binary "@$body" $endpoint
        if (($out | Select-Object -Last 1) -eq '200' -and ($out -join ' ') -match 'Decline refund') { $ok = $true; break }
        Write-Host "Agent not ready yet (attempt $attempt): $((($out | Select-Object -SkipLast 1) -join ' ').Substring(0, [Math]::Min(160, (($out | Select-Object -SkipLast 1) -join ' ').Length)))" -ForegroundColor Yellow
        Start-Sleep -Seconds 45
    }
    if (-not $ok) { throw 'The agent did not resolve CASE-1005. See Lessons learned in IMPLEMENTATION.md (409 / 500 errors).' }
    Write-Host 'Minjo OK: CASE-1005 resolved (Decline refund)' -ForegroundColor Green
}

# --- 3. Web chat ---
if (-not $SkipWeb) {
    Write-Stage '3. Web chat'
    # Rule 3: point the web chat at the current agent before provisioning
    $agentUrl = (Get-AzdValue AGENT_AGENT_FRAMEWORK_AGENT_BASIC_RESPONSES_RESPONSES_ENDPOINT) -replace '/responses\?api-version=v1$', ''
    $account = Get-AzdValue AZURE_AI_ACCOUNT_NAME
    $foundryRg = Get-AzdValue AZURE_RESOURCE_GROUP
    if (-not $agentUrl -or -not $account) { throw 'The agent is not deployed yet. Run without -SkipAgent.' }

    Push-Location (Join-Path $root 'src\minjo-web')
    try {
        Invoke-Azd env set MINJO_AGENT_URL $agentUrl | Out-Null
        Invoke-Azd env set FOUNDRY_ACCOUNT_NAME $account | Out-Null
        Invoke-Azd env set FOUNDRY_RESOURCE_GROUP $foundryRg | Out-Null
        if (-not (Get-AzdValue CHAINLIT_AUTH_SECRET)) {
            $b = New-Object byte[] 48; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
            Invoke-Azd env set CHAINLIT_AUTH_SECRET ([Convert]::ToBase64String($b)) | Out-Null
            Write-Host 'Generated a new Chainlit auth secret'
        }
        $webRg = Get-AzdValue AZURE_RESOURCE_GROUP
        if (-not $webRg) { $webRg = "rg-$(Get-AzdValue AZURE_ENV_NAME)" }
        if (-not (Test-ResourceGroup $webRg)) { Invoke-Azd env set SERVICE_WEB_RESOURCE_EXISTS false | Out-Null }

        Wait-NoActiveDeployment $webRg
        Wait-NoActiveDeployment $foundryRg   # the web chat assigns a role there
        Invoke-AzdLive provision             # creates the web URL
        if (-not (Get-AzdValue WEB_REDIRECT_URI)) { throw 'azd provision did not produce WEB_REDIRECT_URI.' }

        & (Join-Path $PSScriptRoot 'setup-web-signin.ps1')
        Invoke-AzdLive up                    # applies sign-in and deploys the app

        $webUrl = Get-AzdValue WEB_URL
        $code = curl.exe -s -o NUL -w '%{http_code}' --max-time 180 $webUrl
        Write-Host "Web chat responded with HTTP $code" -ForegroundColor Green
    } finally { Pop-Location }
}

Write-Stage 'Done'
Push-Location (Join-Path $root 'src\minjo-web'); $webUrl = Get-AzdValue WEB_URL; Pop-Location
Write-Host "Web chat: $webUrl"
Write-Host 'Sign in with Microsoft, then try: Please resolve case CASE-1004'
Write-Host 'Commit scripts/used-foundry-accounts.txt if it changed.'
