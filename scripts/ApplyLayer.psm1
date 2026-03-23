# =============================================================
# ApplyLayer.psm1
# Executes a DeltaSet against a Power Platform environment.
# All apply functions are idempotent — safe to run multiple times.
# =============================================================

using module ./DiffEngine.psm1
using module ./Helpers.psm1

#region --- Run record class ---

class ItemResult {
    [string]   $Property
    [string]   $ChangeType
    [bool]     $Success
    [string]   $Note
    [string]   $Error
    [string]   $Detail
    [datetime] $AttemptedAt
    [datetime] $CompletedAt
}

class RunRecord {
    [string]       $RunId
    [string]       $EnvironmentId
    [string]       $ManifestName
    [datetime]     $StartedAt
    [datetime]     $EndedAt
    [string]       $Outcome
    [int]          $AppliedCount
    [int]          $FailedCount
    [bool]         $WhatIf
    [ItemResult[]] $ItemResults
    [object[]]     $Flags
    [object[]]     $ConvergenceWarnings
    [string[]]     $LogLines

    [void] AddLog([string] $Message) {
        $ts = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $this.LogLines += "[$ts] $Message"
        Write-Host "[$ts] $Message"
    }
}

#endregion

#region --- Orchestrator ---

function Invoke-ApplyLayer {
    [OutputType([RunRecord])]
    param(
        [Parameter(Mandatory)] [DeltaSet]   $DeltaSet,
        [Parameter(Mandatory)] [hashtable]  $Tokens,
        [Parameter(Mandatory)] [string]     $DataverseUrl,
        [string] $RunId       = [guid]::NewGuid().ToString(),
        [switch] $WhatIf,
        [switch] $SkipFlagGate
    )

    $run = [RunRecord]::new()
    $run.RunId         = $RunId
    $run.EnvironmentId = $DeltaSet.EnvironmentId
    $run.ManifestName  = $DeltaSet.ManifestName
    $run.StartedAt     = [datetime]::UtcNow
    $run.WhatIf        = $WhatIf.IsPresent
    $run.LogLines      = @()
    $run.ItemResults   = @()

    $run.AddLog("Apply started | WhatIf=$($WhatIf.IsPresent) | RunId=$RunId")

    # 1. Flag gate
    $flags = $DeltaSet.FlagItems()
    if ($flags.Count -gt 0 -and -not $SkipFlagGate) {
        $run.Outcome = 'HaltedOnFlags'
        $run.Flags   = $flags
        $run.AddLog("HALTED — $($flags.Count) flag(s) require manual resolution:")
        foreach ($f in $flags) { $run.AddLog("  FLAG: $($f.Property) — $($f.Reason)") }
        Send-GovernanceAlert -Type FlagAlert -DeltaSet $DeltaSet -RunRecord $run
        Save-RunRecord -RunRecord $run -DataverseUrl $DataverseUrl -Token $Tokens['dataverse']
        return $run
    }

    # 2. Approval fork
    $approvalItems = $DeltaSet.ApprovalItems()
    if ($approvalItems.Count -gt 0 -and -not $WhatIf) {
        Submit-ApprovalRequest -DeltaSet $DeltaSet -Items $approvalItems -RunId $RunId
        $run.AddLog("Queued $($approvalItems.Count) item(s) for approval")
    }

    # 3. Auto-apply
    $autoItems = $DeltaSet.AutoApplyItems()
    $run.AddLog("Applying $($autoItems.Count) auto-apply change(s)")
    $ordered = Get-ApplyOrder -Items $autoItems

    $appliedCount = 0; $failedCount = 0
    foreach ($item in $ordered) {
        $result = Invoke-DeltaItem -Item $item -Tokens $Tokens -DataverseUrl $DataverseUrl -WhatIf:$WhatIf
        $run.ItemResults += $result

        if ($result.Success) {
            $appliedCount++
            $run.AddLog("  APPLIED: $($item.Property) [$($item.ChangeType)]")
        }
        else {
            $failedCount++
            $run.AddLog("  FAILED:  $($item.Property) — $($result.Error)")
            if ($item.Domain -in @('Identity','Access') -and $item.ChangeType -eq 'Add') {
                $run.AddLog("  ABORTING — critical domain failure")
                break
            }
        }
    }

    # 4. Post-apply verification
    if ($appliedCount -gt 0 -and -not $WhatIf) {
        $run.AddLog("Post-apply verification (waiting 15s for propagation)...")
        Start-Sleep -Seconds 15

        $verifyState = Get-EnvironmentCurrentState -EnvironmentId $DeltaSet.EnvironmentId `
                                                    -Tokens $Tokens -DataverseUrl $DataverseUrl -ForceRefresh
        $verifyDelta = Invoke-DiffEngine -Manifest (Get-Manifest $DeltaSet.ManifestName) -CurrentState $verifyState
        $stillDrifting = $verifyDelta.Deltas | Where-Object { -not $_.Suppressed }

        if ($stillDrifting.Count -gt 0) {
            $run.AddLog("  CONVERGENCE WARNING — $($stillDrifting.Count) item(s) still drifting after apply")
            $run.ConvergenceWarnings = $stillDrifting
        }
        else {
            $run.AddLog("  Verification passed — all changes confirmed")
        }
    }

    # 5. Finalise
    $run.EndedAt      = [datetime]::UtcNow
    $run.AppliedCount = $appliedCount
    $run.FailedCount  = $failedCount
    $run.Outcome      = switch ($true) {
        ($failedCount -gt 0)  { 'PartialSuccess' }
        ($appliedCount -gt 0) { 'Success' }
        default                { 'NothingToDo' }
    }

    Save-RunRecord -RunRecord $run -DataverseUrl $DataverseUrl -Token $Tokens['dataverse']
    return $run
}

#endregion

#region --- Apply ordering ---

function Get-ApplyOrder {
    param([DeltaItem[]] $Items)

    $ordered = [System.Collections.Generic.List[DeltaItem]]::new()

    # Phase 1: Managed environment toggle (must precede its settings)
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Governance' -and $_.Property -eq 'ManagedEnvironmentEnabled' }))
    # Phase 2: Security group
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Access' -and $_.Property -eq 'SecurityGroupId' }))
    # Phase 3: Dataverse teams (before role assignments)
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Access' -and $_.ChangeType -eq 'Add' -and $_.Property -like 'DataverseTeam*' -and $_.Property -notlike '*SecurityRole*' }))
    # Phase 4: Team roles
    $ordered.AddRange(($Items | Where-Object { $_.Property -like '*SecurityRole*' }))
    # Phase 5: Governance settings
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Governance' -and $_.Property -ne 'ManagedEnvironmentEnabled' -and $_.Property -notlike 'DlpPolicy*' }))
    # Phase 6: DLP
    $ordered.AddRange(($Items | Where-Object { $_.Property -like 'DlpPolicy*' }))
    # Phase 7: Dataverse settings
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Dataverse' }))
    # Phase 8: Solutions
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Solutions' }))
    # Phase 9: Configuration (after solutions are installed)
    $ordered.AddRange(($Items | Where-Object { $_.Domain -eq 'Configuration' }))
    # Remainder
    $ordered.AddRange(($Items | Where-Object { $_ -notin $ordered }))

    return $ordered.ToArray()
}

#endregion

#region --- Delta item executor ---

function Invoke-DeltaItem {
    param([DeltaItem] $Item, [hashtable] $Tokens, [string] $DataverseUrl, [switch] $WhatIf)

    $result = [ItemResult]@{
        Property    = $Item.Property
        ChangeType  = $Item.ChangeType.ToString()
        AttemptedAt = [datetime]::UtcNow
    }

    if ($WhatIf) {
        $result.Success = $true
        $result.Note    = "WhatIf — would call $($Item.ApplyFunction)"
        return $result
    }

    try {
        $params = $Item.ApplyParams + @{ Tokens=$Tokens; DataverseUrl=$DataverseUrl }
        & $Item.ApplyFunction @params
        $result.Success     = $true
        $result.CompletedAt = [datetime]::UtcNow
    }
    catch {
        $result.Success = $false
        $result.Error   = $_.Exception.Message
        $result.Detail  = $_.ScriptStackTrace
    }

    return $result
}

#endregion

#region --- Idempotent apply functions ---

function Enable-ManagedEnvironment {
    param([hashtable] $Tokens, [string] $DataverseUrl)
    $current = Invoke-PowerPlatformApi -Method GET -Path "environmentmanagement/environments/$($Tokens['envId'])/governanceConfiguration" -ApiVersion "2022-03-01-preview" -Token $Tokens['powerplatform']
    if ($current.protectionLevel -eq "Standard") { Write-Verbose "Already enabled — no-op"; return }
    Invoke-PowerPlatformApi -Method POST -Path "environmentmanagement/environments/$($Tokens['envId'])/governanceConfiguration" -ApiVersion "2022-03-01-preview" -Token $Tokens['powerplatform'] -Body @{ protectionLevel="Standard" }
}

function Set-EnvironmentSecurityGroup {
    param([string] $EntraGroupId, [hashtable] $Tokens, [string] $DataverseUrl)
    $body = @{ properties = @{ securityGroupId = $EntraGroupId } }
    Invoke-BapApi -Method PATCH -Path "providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/$($Tokens['envId'])" -ApiVersion "2021-04-01" -Token $Tokens['bap'] -Body $body
}

function New-DataverseGroupTeam {
    param([string] $TeamName, [string] $EntraGroupId, [string] $MembershipType, [string[]] $SecurityRoles, [hashtable] $Tokens, [string] $DataverseUrl)

    $existing = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/teams" -Filter "name eq '$TeamName' and teamtype eq 2" -Select "teamid" -Token $Tokens['dataverse']

    if ($existing.value.Count -gt 0) {
        $teamId = $existing.value[0].teamid
    }
    else {
        $bu = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/businessunits" -Filter "parentbusinessunitid eq null" -Select "businessunitid" -Token $Tokens['dataverse']
        $buId = $bu.value[0].businessunitid

        $created = Invoke-DataverseApi -Method POST -Url "$DataverseUrl/api/data/v9.2/teams" -Token $Tokens['dataverse'] -Body @{
            name                         = $TeamName
            teamtype                     = 2
            azureactivedirectoryobjectid = $EntraGroupId
            membershiptype               = switch($MembershipType){"Members"{0};"MembersAndGuests"{1};default{0}}
            "businessunitid@odata.bind"  = "/businessunits($buId)"
        }
        $teamId = $created.teamid
    }

    foreach ($roleName in $SecurityRoles) {
        Add-DataverseTeamRole -TeamId $teamId -RoleName $roleName -Tokens $Tokens -DataverseUrl $DataverseUrl
    }
}

function Add-DataverseTeamRole {
    param([string] $TeamId, [string] $RoleName, [hashtable] $Tokens, [string] $DataverseUrl)

    $role = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/roles" -Filter "name eq '$RoleName'" -Select "roleid" -Token $Tokens['dataverse']
    if ($role.value.Count -eq 0) { throw "Security role '$RoleName' not found" }
    $roleId = $role.value[0].roleid

    $current = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/teams($TeamId)/teamroles_association" -Select "roleid" -Token $Tokens['dataverse']
    if ($current.value.roleid -contains $roleId) { Write-Verbose "Role already assigned — no-op"; return }

    Invoke-DataverseApi -Method POST -Url "$DataverseUrl/api/data/v9.2/teams($TeamId)/teamroles_association/`$ref" -Token $Tokens['dataverse'] -Body @{ '@odata.id'="$DataverseUrl/api/data/v9.2/roles($roleId)" }
}

function Remove-DataverseTeamRole {
    param([string] $TeamId, [string] $RoleName, [hashtable] $Tokens, [string] $DataverseUrl)

    $role = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/roles" -Filter "name eq '$RoleName'" -Select "roleid" -Token $Tokens['dataverse']
    if ($role.value.Count -eq 0) { Write-Verbose "Role not found — no-op"; return }
    $roleId = $role.value[0].roleid

    Invoke-DataverseApi -Method DELETE -Url "$DataverseUrl/api/data/v9.2/teams($TeamId)/teamroles_association(`$id=$roleId)" -Token $Tokens['dataverse']
}

function Set-EnvironmentVariable {
    param([hashtable] $VariableDef, [hashtable] $Tokens, [string] $DataverseUrl)

    $def = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/environmentvariabledefinitions" -Filter "schemaname eq '$($VariableDef.schemaName)'" -Select "environmentvariabledefinitionid" -Token $Tokens['dataverse']
    if ($def.value.Count -eq 0) { throw "Environment variable definition '$($VariableDef.schemaName)' not found" }
    $defId = $def.value[0].environmentvariabledefinitionid

    $value = if ($VariableDef.type -eq 'Secret') {
        Get-KeyVaultSecret -VaultName $VariableDef.valueRef.keyVault -SecretName $VariableDef.valueRef.secretName
    } else { $VariableDef.value }

    $current = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/environmentvariablevalues" -Filter "_environmentvariabledefinitionid_value eq $defId" -Select "environmentvariablevalueid" -Token $Tokens['dataverse']

    if ($current.value.Count -gt 0) {
        $valId = $current.value[0].environmentvariablevalueid
        Invoke-DataverseApi -Method PATCH -Url "$DataverseUrl/api/data/v9.2/environmentvariablevalues($valId)" -Token $Tokens['dataverse'] -Body @{ value=$value }
    }
    else {
        Invoke-DataverseApi -Method POST -Url "$DataverseUrl/api/data/v9.2/environmentvariablevalues" -Token $Tokens['dataverse'] -Body @{
            value = $value
            "EnvironmentVariableDefinitionId@odata.bind" = "/environmentvariabledefinitions($defId)"
        }
    }
}

function Install-ManagedSolution {
    param([hashtable] $SolutionDef, [hashtable] $Tokens, [string] $DataverseUrl)

    $installed = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/solutions" -Filter "uniquename eq '$($SolutionDef.solutionUniqueName)' and version eq '$($SolutionDef.version)'" -Select "solutionid" -Token $Tokens['dataverse']
    if ($installed.value.Count -gt 0) { Write-Verbose "Solution already installed at v$($SolutionDef.version) — no-op"; return }

    $solutionBytes = (Invoke-WebRequest -Uri $SolutionDef.source.uri).Content
    $importJob = Invoke-DataverseApi -Method POST -Url "$DataverseUrl/api/data/v9.2/ImportSolutionAsync" -Token $Tokens['dataverse'] -Body @{
        CustomizationFile = [Convert]::ToBase64String($solutionBytes)
        PublishWorkflows  = $true
        OverwriteUnmanagedCustomizations = $false
        ImportJobId       = [guid]::NewGuid().ToString()
    }

    Wait-DataverseAsyncJob -AsyncJobId $importJob.AsyncJobId -DataverseUrl $DataverseUrl -Token $Tokens['dataverse'] -TimeoutMinutes 20
}

function Wait-DataverseAsyncJob {
    param([string] $AsyncJobId, [string] $DataverseUrl, [string] $Token, [int] $TimeoutMinutes = 20)

    $deadline = [datetime]::UtcNow.AddMinutes($TimeoutMinutes)
    while ([datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 15
        $job = Invoke-DataverseApi -Method GET -Url "$DataverseUrl/api/data/v9.2/asyncoperations($AsyncJobId)" -Select "statecode,statuscode,message" -Token $Token
        switch ($job.statecode) {
            3 { # Completed
                if ($job.statuscode -ne 30) { throw "Async job failed: $($job.message)" }
                return
            }
            2 { throw "Async job cancelled" }
        }
    }
    throw "Async job timed out after $TimeoutMinutes minutes"
}

#endregion

#region --- Approval gate ---

function Submit-ApprovalRequest {
    param([DeltaSet] $DeltaSet, [DeltaItem[]] $Items, [string] $RunId)

    $payload = @{
        runId         = $RunId
        environmentId = $DeltaSet.EnvironmentId
        manifestName  = $DeltaSet.ManifestName
        computedAt    = $DeltaSet.ComputedAt.ToString('o')
        callbackUrl   = $env:RECONCILER_CALLBACK_URL
        items         = @($Items | ForEach-Object {
            @{
                property      = $_.Property
                changeType    = $_.ChangeType.ToString()
                desiredValue  = $_.DesiredValue?.ToString()
                currentValue  = $_.CurrentValue?.ToString()
                reason        = $_.Reason
                applyFunction = $_.ApplyFunction
            }
        })
    }

    Invoke-RestMethod -Method POST -Uri $env:APPROVAL_FLOW_TRIGGER_URL `
        -Body ($payload | ConvertTo-Json -Depth 10) -ContentType 'application/json'
}

#endregion

#region --- Run record persistence ---

function Save-RunRecord {
    param([RunRecord] $RunRecord, [string] $DataverseUrl, [string] $Token)

    try {
        $body = @{
            pp_runid        = $RunRecord.RunId
            pp_environmentid = $RunRecord.EnvironmentId
            pp_manifestname = $RunRecord.ManifestName
            pp_startedat    = $RunRecord.StartedAt.ToString('o')
            pp_endedat      = $RunRecord.EndedAt.ToString('o')
            pp_outcome      = $RunRecord.Outcome
            pp_appliedcount = $RunRecord.AppliedCount
            pp_failedcount  = $RunRecord.FailedCount
            pp_flagcount    = @($RunRecord.Flags).Count
            pp_iscompliant  = ($RunRecord.Outcome -eq 'NothingToDo' -or $RunRecord.Outcome -eq 'Success')
            pp_whatif       = $RunRecord.WhatIf
            pp_logtext      = ($RunRecord.LogLines -join "`n")
        }

        Invoke-DataverseApi -Method POST -Url "$DataverseUrl/api/data/v9.2/pp_reconcilerruns" -Token $Token -Body $body
    }
    catch {
        Write-Warning "Failed to save run record: $($_.Exception.Message)"
    }
}

#endregion

Export-ModuleMember -Function Invoke-ApplyLayer, Get-ApplyOrder, Enable-ManagedEnvironment, Set-EnvironmentSecurityGroup, New-DataverseGroupTeam, Add-DataverseTeamRole, Remove-DataverseTeamRole, Set-EnvironmentVariable, Install-ManagedSolution, Submit-ApprovalRequest, Save-RunRecord
