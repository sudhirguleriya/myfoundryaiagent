# Creates the minjo-guardrail content filter policy and attaches it to the model deployment.
#
# Run from the repo root after `azd provision` of the agent project. Safe to run again.
#
# The policy is Microsoft.DefaultV2 (hate, sexual, violence, self-harm, jailbreak,
# protected material) plus 29 PII and secret detection filters on model output.
#
# It is attached to the MODEL DEPLOYMENT, not the agent: an agent-level
# `policies: - type: rai_policy` block in azure.yaml made Foundry block every reply.

$ErrorActionPreference = 'Stop'
# azd writes notices such as "Update available" to stderr. In Windows PowerShell 5.1 with
# ErrorActionPreference Stop, that makes even `azd ... 2>$null` fail, so azd runs through these helpers.
$env:AZD_SKIP_UPDATE_CHECK = 'true'
function Invoke-Azd { $ErrorActionPreference = 'Continue'; & azd @args 2>$null }
function Invoke-AzdText { $ErrorActionPreference = 'Continue'; (& azd @args 2>&1 | ForEach-Object { "$_" }) -join "`n" }
$sub = Invoke-Azd env get-value AZURE_SUBSCRIPTION_ID
$rg = Invoke-Azd env get-value AZURE_RESOURCE_GROUP
$account = Invoke-Azd env get-value AZURE_AI_ACCOUNT_NAME
$deployment = Invoke-Azd env get-value AZURE_AI_MODEL_DEPLOYMENT_NAME
if (-not $sub -or -not $rg -or -not $account -or -not $deployment) {
    throw 'Run this from the repo root after azd provision (needs AZURE_SUBSCRIPTION_ID, AZURE_RESOURCE_GROUP, AZURE_AI_ACCOUNT_NAME, AZURE_AI_MODEL_DEPLOYMENT_NAME).'
}

$token = (Invoke-Azd auth token --scope https://management.azure.com/.default --output json | ConvertFrom-Json).token
$headers = @{ Authorization = "Bearer $token"; 'Content-Type' = 'application/json' }
$accountUrl = "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.CognitiveServices/accounts/$account"

# 1. Start from Microsoft's default policy
$base = (Invoke-RestMethod -Headers $headers -Uri "$accountUrl/raiPolicies?api-version=2025-10-01-preview").value |
    Where-Object { $_.name -eq 'Microsoft.DefaultV2' }
$filters = @($base.properties.contentFilters | ForEach-Object {
    $f = @{ name = $_.name; source = $_.source; blocking = $_.blocking; enabled = $_.enabled }
    if ($_.severityThreshold) { $f.severityThreshold = $_.severityThreshold }
    $f
})

# 2. Add PII and secret detection on model output
$pii = @(
    'Credit card Protection', 'ABA routing number Protection', 'SWIFT code Protection',
    'International Banking Account Number (IBAN) Protection', 'U.S. Bank Account Number Protection',
    'EU debit card number Protection', 'Canada bank account number Protection', 'Australia bank account number Protection',
    'U.S. Social Security Number (SSN) Protection', 'U.S. Individual Taxpayer Identification Number (ITIN) Protection',
    'U.S. Driver''s License Number Protection', 'U.S. or U.K. Passport Number Protection',
    'U.K. National Insurance Number (NINO) Protection', 'U.K. Driver''s License Number Protection',
    'EU national identification number Protection', 'EU passport number Protection', 'EU driver''s license number Protection',
    'Canada passport number Protection', 'Australia passport number Protection', 'Australia tax file number Protection',
    'Azure Storage Account Key Protection', 'Azure Storage Account Key (Generic) Protection', 'Azure SAS Protection',
    'Azure DocumentDB Auth Key Protection', 'Azure IAAS Database Connection String and Azure SQL Connection String Protection',
    'SQL Server Connection String Protection', 'Azure Service Bus Connection String Protection',
    'Azure Redis Cache Connection String Protection', 'Azure IoT Connection String Protection'
)
foreach ($name in $pii) { $filters += @{ name = $name; source = 'Completion'; blocking = $true; enabled = $true } }

$body = @{ properties = @{ mode = 'Blocking'; basePolicyName = 'Microsoft.DefaultV2'; contentFilters = $filters } } | ConvertTo-Json -Depth 6
$policy = Invoke-RestMethod -Method Put -Headers $headers -Uri "$accountUrl/raiPolicies/minjo-guardrail?api-version=2025-10-01-preview" -Body $body
"Policy $($policy.name): $(@($policy.properties.contentFilters).Count) filters"

# 3. Attach it to the model deployment
$depUrl = "$accountUrl/deployments/$deployment`?api-version=2025-06-01"
$dep = Invoke-RestMethod -Headers $headers -Uri $depUrl
$depBody = @{
    sku = @{ name = $dep.sku.name; capacity = $dep.sku.capacity }
    properties = @{
        model = @{ format = $dep.properties.model.format; name = $dep.properties.model.name; version = $dep.properties.model.version }
        raiPolicyName = 'minjo-guardrail'
        versionUpgradeOption = $dep.properties.versionUpgradeOption
    }
} | ConvertTo-Json -Depth 6
$updated = Invoke-RestMethod -Method Put -Headers $headers -Uri $depUrl -Body $depBody
"Deployment $deployment now uses: $($updated.properties.raiPolicyName)"

# 4. Record the account name, so it's never provisioned again after this deployment is deleted
$usedFile = Join-Path $PSScriptRoot 'used-foundry-accounts.txt'
if (-not ((Get-Content $usedFile) -contains $account)) {
    Add-Content -Path $usedFile -Value $account
    "Recorded $account in scripts/used-foundry-accounts.txt (commit this file)"
}
