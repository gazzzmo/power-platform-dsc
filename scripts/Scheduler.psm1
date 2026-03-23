# =============================================================
# Scheduler.psm1
# Reads all manifests, determines execution mode for each,
# and dispatches to the appropriate sub-pipeline.
# =============================================================

using module ./Helpers.psm1

function Invoke-Scheduler {
    param(
        [Parameter(Mandatory)] [string]   $ManifestsDir,
        [Parameter(Mandatory)] [string]   $BuildReason,    # IndividualCI | Schedule | Manual
        [string[]] $ChangedFiles = @()
    )

    Write-Host "Scheduler starting | BuildReason=$BuildReason | ManifestsDir=$ManifestsDir"

    # Install yaml module if needed
    if (-not (Get-Module -ListAvailable powershell-yaml)) {
        Install-Module powershell-yaml -Force -Scope CurrentUser
    }

    $manifests            = Get-AllManifests -ManifestsDir $ManifestsDir
    $existingEnvironments = Get-AllEnvironments -Token $env:TOKEN_BAP
    $dispatched           = [System.Collections.Generic.List[hashtable]]::new()

    foreach ($manifest in $manifests) {
        $mode = Resolve-ExecutionMode `
            -Manifest             $manifest `
            -ExistingEnvironments $existingEnvironments `
            -ChangedFiles         $ChangedFiles `
            -BuildReason          $BuildReason

        Write-Host "[$($manifest.metadata.name)] Mode: $mode"

        if ($mode -eq 'Skip') { continue }

        $dvUrl = Get-DataverseUrl -Domain $manifest.identity.domain

        $job = Dispatch-Pipeline `
            -Mode         $mode `
            -Manifest     $manifest `
            -ManifestPath (Join-Path $ManifestsDir "$($manifest.metadata.name).yaml") `
            -DataverseUrl $dvUrl

        if ($job) {
            $dispatched.Add(@{ Manifest=$manifest.metadata.name; Mode=$mode; JobId=$job.id })
        }
    }

    # Orphan detection
    $manifestDomains = $manifests | ForEach-Object { $_.identity.domain }
    $orphans = $existingEnvironments | Where-Object {
        $_.properties.domainName -notin $manifestDomains -and
        -not [string]::IsNullOrEmpty($_.properties.domainName)
    }
    foreach ($orphan in $orphans) {
        Write-Warning "ORPHAN: $($orphan.properties.displayName) ($($orphan.name)) — no manifest found"
        Send-GovernanceAlert -Type OrphanEnvironment -Environment $orphan
    }

    Write-Host "Scheduler complete | Dispatched: $($dispatched.Count) | Orphans: $($orphans.Count)"
    return $dispatched
}

function Get-AllManifests {
    param([string] $ManifestsDir)

    Get-ChildItem -Path $ManifestsDir -Filter "*.yaml" | ForEach-Object {
        try { Import-Manifest $_.FullName }
        catch { Write-Warning "Failed to parse $($_.Name): $($_.Exception.Message)" }
    } | Where-Object { $_ }
}

function Resolve-ExecutionMode {
    param($Manifest, $ExistingEnvironments, [string[]] $ChangedFiles, [string] $BuildReason)

    $envName = $Manifest.metadata.name

    # Decommission: date has arrived
    if ($Manifest.lifecycle.decommissionDate) {
        $decommDate = [datetime]$Manifest.lifecycle.decommissionDate
        if ([datetime]::UtcNow -ge $decommDate) { return 'Decommission' }

        $daysUntil = ($decommDate - [datetime]::UtcNow).TotalDays
        $warnDays  = $Manifest.lifecycle.decommissionPolicy.preDecommissionNotificationDays ?? 30
        if ($daysUntil -le $warnDays) {
            Send-GovernanceAlert -Type DecommissionWarning -Manifest $Manifest -DaysUntil $daysUntil
        }
    }

    # Bootstrap: environment doesn't exist yet
    $exists = $ExistingEnvironments | Where-Object { $_.properties.domainName -eq $Manifest.identity.domain }
    if (-not $exists) { return 'Bootstrap' }

    # Reconciler disabled
    if ($Manifest.metadata.reconciler.enabled -eq $false) {
        Write-Host "[$envName] Reconciler disabled in manifest — skipping"
        return 'Skip'
    }

    # Scheduled run — always reconcile
    if ($BuildReason -eq 'Schedule') { return 'Reconcile' }

    # Manual run — always reconcile
    if ($BuildReason -eq 'Manual') { return 'Reconcile' }

    # Push — only reconcile if relevant files changed
    if ($BuildReason -eq 'IndividualCI') {
        $manifestFile      = "environments/$envName.yaml"
        $referencedPolicies = @($Manifest.governance.dlpPolicies |
            Where-Object { $_.scope -eq 'environment' } |
            ForEach-Object { "policies/$($_.ref).yaml" })

        $relevantFiles  = @($manifestFile) + $referencedPolicies
        $hasRelevant    = $ChangedFiles | Where-Object { $_ -in $relevantFiles }

        if ($hasRelevant) { return 'Reconcile' }
        return 'Skip'
    }

    return 'Reconcile'
}

function Dispatch-Pipeline {
    param([string] $Mode, $Manifest, [string] $ManifestPath, [string] $DataverseUrl)

    $pipelineIdMap = @{
        Bootstrap    = $env:PIPELINE_ID_BOOTSTRAP
        Reconcile    = $env:PIPELINE_ID_RECONCILE
        Decommission = $env:PIPELINE_ID_DECOMMISSION
    }

    $pipelineId = $pipelineIdMap[$Mode]
    if (-not $pipelineId) {
        Write-Warning "No pipeline ID configured for mode: $Mode"
        return $null
    }

    $body = @{
        resources            = @{ repositories = @{ self = @{ refName = "refs/heads/main" } } }
        templateParameters   = @{
            environmentId = $Manifest.metadata.name
            manifestPath  = $ManifestPath
            dataverseUrl  = $DataverseUrl
        }
    } | ConvertTo-Json -Depth 5

    try {
        $orgUrl  = $env:ORGANIZATION_URL
        $project = $env:PROJECT_NAME
        $token   = $env:SYSTEM_ACCESSTOKEN

        $response = Invoke-RestMethod `
            -Method POST `
            -Uri "${orgUrl}${project}/_apis/pipelines/${pipelineId}/runs?api-version=7.0" `
            -Headers @{ Authorization="Bearer $token" } `
            -Body $body `
            -ContentType 'application/json'

        Write-Host "  Dispatched pipeline $pipelineId run $($response.id)"
        return $response
    }
    catch {
        Write-Warning "Failed to dispatch $Mode pipeline for $($Manifest.metadata.name): $($_.Exception.Message)"
        return $null
    }
}

function Get-ChangedManifestFiles {
    param([string] $BuildReason)

    if ($BuildReason -ne 'IndividualCI') { return @() }

    try {
        $lastGoodSha = Get-LastSuccessfulBuildSha
        $currentSha  = git rev-parse HEAD 2>$null

        if (-not $lastGoodSha -or -not $currentSha) { return @() }

        $changed = git diff --name-only "$lastGoodSha" "$currentSha" 2>$null
        return @($changed | Where-Object { $_ -match '^(environments|policies)/' })
    }
    catch {
        Write-Warning "Could not determine changed files: $($_.Exception.Message)"
        return @()
    }
}

function Get-LastSuccessfulBuildSha {
    # Query ADO REST API for last successful build on this pipeline
    try {
        $orgUrl     = $env:ORGANIZATION_URL
        $project    = $env:PROJECT_NAME
        $pipelineId = $env:BUILD_DEFINITION_ID
        $token      = $env:SYSTEM_ACCESSTOKEN

        $builds = Invoke-RestMethod `
            -Uri "${orgUrl}${project}/_apis/build/builds?definitions=$pipelineId&resultFilter=succeeded&`$top=1&api-version=7.0" `
            -Headers @{ Authorization="Bearer $token" }

        return $builds.value[0]?.sourceVersion
    }
    catch { return $null }
}

Export-ModuleMember -Function Invoke-Scheduler, Resolve-ExecutionMode, Get-ChangedManifestFiles
