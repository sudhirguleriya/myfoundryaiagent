# Run this in the repo root BEFORE `azd provision` of the agent project.
#
# It sets a resource group name that has never been used, previews the provision, and
# stops with an error unless the Foundry account will be NEW and never used before.
#
# Why: a Foundry account re-created under a name it had before keeps stale agent state.
# The agent then fails with 409 "project workspace identity changed", 404 "Subdomain does
# not map to a resource" or 500 "session_creation_failed". See IMPLEMENTATION.md.

$ErrorActionPreference = 'Stop'
# azd writes notices such as "Update available" to stderr. In Windows PowerShell 5.1 with
# ErrorActionPreference Stop, that makes even `azd ... 2>$null` fail, so azd runs through these helpers.
$env:AZD_SKIP_UPDATE_CHECK = 'true'
function Invoke-Azd { $ErrorActionPreference = 'Continue'; & azd @args 2>$null }
function Invoke-AzdText { $ErrorActionPreference = 'Continue'; (& azd @args 2>&1 | ForEach-Object { "$_" }) -join "`n" }
$usedFile = Join-Path $PSScriptRoot 'used-foundry-accounts.txt'
$used = Get-Content $usedFile | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object { $_.Trim() }

# 1. A resource group name with date and time, so it's unique even on the same day
$rg = "rg-minjo-foundry-$(Get-Date -Format yyyyMMdd-HHmm)"
Invoke-Azd env set AZURE_RESOURCE_GROUP $rg | Out-Null
"Resource group set to: $rg"

# 2. Preview what azd provision would do
"Running azd provision --preview ..."
$preview = Invoke-AzdText provision --preview --no-prompt
$accountLine = ($preview -split "`n") | Where-Object { $_ -match 'Azure AI Services\s*:' -and $_ -notmatch 'Model Deployment' } | Select-Object -First 1
if (-not $accountLine) {
    $preview
    throw 'Could not find the Azure AI Services account in the preview output (shown above).'
}
$account = ($accountLine -split ':')[-1].Trim()
$action = ($accountLine -split ':')[0].Trim()
"Planned Foundry account: $account ($action)"

# 3. Refuse anything other than a brand-new, never-used account
if ($action -ne 'Create') {
    throw "The account would be '$action', not created. A Foundry account already exists in $rg. Choose another resource group."
}
if ($used -contains $account) {
    throw "'$account' was used before (scripts/used-foundry-accounts.txt). Run this script again to get a different resource group, or change AZD_RESOURCE_TOKEN_SALT."
}
$modified = ($preview -split "`n") | Where-Object { $_ -match '^\s*(Modify|Delete)\s*:' }
if ($modified) {
    $modified
    throw 'The preview would modify or delete existing resources (shown above). Stop and check.'
}

"OK: $account is new. Next: azd provision, then .\scripts\create-guardrail.ps1"
