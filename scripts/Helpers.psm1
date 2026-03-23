# =============================================================
# Helpers.psm1 — Shared utility functions
# =============================================================

#region --- Token acquisition ---

function Get-AllTokens {
    param(
        [Parameter(Mandatory)] [string] $TenantId,
        [Parameter(Mandatory)] [string] $ClientId,
        [Parameter(Mandatory)] [string] $ClientSecret
    )

    $audiences = @{
        bap          = "https://api.bap.microsoft.com"
        powerplatform = "https://api.powerplatform.com"
        dataverse    = "https://org.crm6.dynamics.com"   # overridden per env at call site
        management   = "https://management.azure.com"
    }

    $tokens = @{}
    foreach ($key in $audiences.Keys) {
        $tokens[$key] = Get-ClientCredentialToken `
            -TenantId     $TenantId `
            -ClientId     $ClientId `
            -ClientSecret $ClientSecret `
            -Audience     $audiences[$key]
    }
    return $tokens
}

function Get-ClientCredentialToken {
    param(
        [string] $TenantId,
        [string] $ClientId,
        [string] $ClientSecret,
        [string] $Audience
    )

    $body = @{
        grant_type    = "client_credentials"
        client_id     = $ClientId
        client_secret = $ClientSecret
        scope         = "$Audience/.default"
    }

    $response = Invoke-RestMethod `
        -Method POST `
        -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
        -Body $body `
        -ContentType "application/x-www-form-urlencoded"

    return $response.access_token
}

function Build-TokenMap {
    # Reads pre-set environment variables (set by the scheduler pipeline step)
    return @{
        bap           = $env:TOKEN_BAP
        powerplatform = $env:TOKEN_POWERPLATFORM
        dataverse     = $env:TOKEN_DATAVERSE
    }
}

#endregion

#region --- Manifest parsing ---

function Import-Manifest {
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path $Path)) {
        throw "Manifest not found: $Path"
    }

    # Requires powershell-yaml module: Install-Module powershell-yaml
    $content = Get-Content $Path -Raw
    return ConvertFrom-Yaml $content
}

function Test-ManifestSchema {
    param($Manifest)

    $errors = [System.Collections.Generic.List[string]]::new()

    # Required top-level fields
    $required = @('apiVersion','kind','metadata','identity','dataverse','access','governance','lifecycle')
    foreach ($field in $required) {
        if (-not $Manifest.$field) {
            $errors.Add("Missing required field: $field")
        }
    }

    # apiVersion check
    if ($Manifest.apiVersion -ne 'ppd/v1') {
        $errors.Add("Unsupported apiVersion: $($Manifest.apiVersion). Expected: ppd/v1")
    }

    # kind check
    if ($Manifest.kind -ne 'PowerPlatformEnvironment') {
        $errors.Add("Unsupported kind: $($Manifest.kind)")
    }

    # Identity validations
    $validSkus = @('Production','Sandbox','Trial','Developer')
    if ($Manifest.identity.sku -notin $validSkus) {
        $errors.Add("Invalid sku: $($Manifest.identity.sku). Valid: $($validSkus -join ', ')")
    }

    if (-not $Manifest.identity.domain) {
        $errors.Add("identity.domain is required")
    }

    # Name format check (no spaces, lowercase preferred)
    if ($Manifest.metadata.name -match '\s') {
        $errors.Add("metadata.name must not contain spaces")
    }

    # Owner email
    if (-not $Manifest.metadata.owner.email) {
        $errors.Add("metadata.owner.email is required")
    }

    return $errors
}

#endregion

#region --- API invocation ---

function Invoke-ApiWithRetry {
    param(
        [string]    $Method,
        [string]    $Uri,
        [string]    $Token,
        [hashtable] $Body,
        [string]    $ContentType = "application/json",
        [int]       $MaxRetries  = 3
    )

    $attempt = 0
    while ($attempt -lt $MaxRetries) {
        try {
            $params = @{
                Method  = $Method
                Uri     = $Uri
                Headers = @{
                    Authorization  = "Bearer $Token"
                    "OData-Version" = "4.0"
                    Accept         = "application/json"
                }
            }
            if ($Body) {
                $params.Body        = ($Body | ConvertTo-Json -Depth 10)
                $params.ContentType = $ContentType
            }
            return Invoke-RestMethod @params
        }
        catch {
            $status = $_.Exception.Response?.StatusCode?.value__

            if ($status -eq 429) {
                $retryAfter = [int]($_.Exception.Response.Headers['Retry-After'] ?? 30)
                Write-Warning "Rate limited — waiting $retryAfter seconds"
                Start-Sleep -Seconds $retryAfter
                $attempt++
                continue
            }

            if ($status -eq 401 -and $attempt -eq 0) {
                Write-Warning "401 Unauthorized — token may have expired"
            }

            throw
        }
    }
    throw "Max retries ($MaxRetries) exceeded for $Uri"
}

function Invoke-BapApi {
    param([string]$Method, [string]$Path, [string]$ApiVersion, [string]$Token, [hashtable]$Body)
    $uri = "https://api.bap.microsoft.com/$Path`?api-version=$ApiVersion"
    return Invoke-ApiWithRetry -Method $Method -Uri $uri -Token $Token -Body $Body
}

function Invoke-PowerPlatformApi {
    param([string]$Method, [string]$Path, [string]$ApiVersion, [string]$Token, [hashtable]$Body)
    $uri = "https://api.powerplatform.com/$Path`?api-version=$ApiVersion"
    return Invoke-ApiWithRetry -Method $Method -Uri $uri -Token $Token -Body $Body
}

function Invoke-DataverseApi {
    param(
        [string] $Method,
        [string] $Url,
        [string] $Select,
        [string] $Filter,
        [string] $Token,
        [hashtable] $Body
    )

    $query  = $Url
    $params = @()
    if ($Select) { $params += "`$select=$Select" }
    if ($Filter) { $params += "`$filter=$Filter" }
    if ($params) { $query += "?" + ($params -join "&") }

    return Invoke-ApiWithRetry -Method $Method -Uri $query -Token $Token -Body $Body
}

#endregion

#region --- Alerting ---

function Send-GovernanceAlert {
    param(
        [string] $Type,          # FlagAlert | OrphanEnvironment | DecommissionWarning | PostBootstrapDrift
        $DeltaSet,
        $Manifest,
        $RunRecord,
        $Environment,
        [double] $DaysUntil
    )

    $webhookUrl = $env:GOVERNANCE_ALERT_WEBHOOK

    $message = switch ($Type) {
        'FlagAlert' {
            @{
                title = "Power Platform — Governance Flags Detected"
                text  = "Environment **$($DeltaSet.ManifestName)** has $($DeltaSet.FlagItems().Count) flag(s) requiring manual resolution. Reconcile halted."
            }
        }
        'OrphanEnvironment' {
            @{
                title = "Power Platform — Orphaned Environment Detected"
                text  = "Environment **$($Environment.properties.displayName)** exists in the tenant but has no manifest. Please create a manifest or decommission the environment."
            }
        }
        'DecommissionWarning' {
            @{
                title = "Power Platform — Decommission Warning"
                text  = "Environment **$($Manifest.metadata.name)** is scheduled for decommission in **$([math]::Round($DaysUntil)) days** ($($Manifest.lifecycle.decommissionDate))."
            }
        }
        'PostBootstrapDrift' {
            @{
                title = "Power Platform — Post-Bootstrap Drift"
                text  = "Environment **$($DeltaSet.ManifestName)** has drift immediately after provisioning. $($DeltaSet.Deltas.Count) delta item(s) detected."
            }
        }
    }

    if ($webhookUrl -and $message) {
        try {
            Invoke-RestMethod -Method POST -Uri $webhookUrl `
                -Body ($message | ConvertTo-Json) -ContentType 'application/json'
        }
        catch {
            Write-Warning "Failed to send governance alert: $($_.Exception.Message)"
        }
    }

    # Always write to host
    Write-Host "[GOVERNANCE ALERT] $($message.title): $($message.text)"
}

#endregion

#region --- Misc ---

function Get-DataverseUrl {
    param([string] $Domain)
    # Derives the Dataverse URL from the environment domain
    # Assumes crm6 (Australia) — adjust suffix for your region
    return "https://$Domain.crm6.dynamics.com"
}

function Get-AllEnvironments {
    param([string] $Token)
    $result = Invoke-BapApi -Method GET `
        -Path "providers/Microsoft.BusinessAppPlatform/scopes/admin/environments" `
        -ApiVersion "2021-04-01" `
        -Token $Token
    return $result.value
}

function Test-DomainAvailability {
    param([string] $Domain, [string] $Token)
    try {
        $result = Invoke-BapApi -Method GET `
            -Path "providers/Microsoft.BusinessAppPlatform/environments/validateDomainName" `
            -ApiVersion "2021-04-01" `
            -Token $Token
        return $result.available
    }
    catch {
        return $false
    }
}

function Get-TenantCapacity {
    param([string] $Token)
    $result = Invoke-BapApi -Method GET `
        -Path "providers/Microsoft.BusinessAppPlatform/scopes/admin/capacities" `
        -ApiVersion "2021-04-01" `
        -Token $Token
    return @{
        AvailableGB = [math]::Round($result.value.availableCapacity / 1024, 2)
    }
}

function Write-RunLog {
    param($RunRecord, [string] $Message)
    $ts   = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $line = "[$ts] $Message"
    $RunRecord.LogLines += $line
    Write-Host $line
}

function Get-KeyVaultSecret {
    param([string] $VaultName, [string] $SecretName)
    # Uses Az.KeyVault module
    $secret = Get-AzKeyVaultSecret -VaultName $VaultName -Name $SecretName -AsPlainText
    return $secret
}

function Get-KeyVaultSecretHash {
    param([string] $VaultName, [string] $SecretName)
    $value = Get-KeyVaultSecret -VaultName $VaultName -SecretName $SecretName
    $sha   = [System.Security.Cryptography.SHA256]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($value)
    return [Convert]::ToBase64String($sha.ComputeHash($bytes))
}

Export-ModuleMember -Function *
