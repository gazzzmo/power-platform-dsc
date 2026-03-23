# =============================================================
# DiffEngine.psm1
# Compares a manifest against current EnvironmentState and
# produces a classified, override-filtered DeltaSet.
# =============================================================

using module ./StateReader.psm1

#region --- Enums and classes ---

enum DriftSeverity { None; AutoApply; NeedsApproval; FlagOnly }
enum ChangeType    { Add; Update; Remove; ImmutableMismatch }

class DeltaItem {
    [string]       $Domain
    [string]       $Property
    [ChangeType]   $ChangeType
    [DriftSeverity] $Severity
    [object]       $DesiredValue
    [object]       $CurrentValue
    [string]       $Reason
    [string]       $ApplyFunction
    [hashtable]    $ApplyParams
    [bool]         $Suppressed
    [string]       $SuppressedBy
}

class DeltaSet {
    [string]      $EnvironmentId
    [string]      $ManifestName
    [datetime]    $ComputedAt
    [DeltaItem[]] $Deltas
    [bool]        $HasAutoApply
    [bool]        $HasPendingApprovals
    [bool]        $HasFlags
    [bool]        $IsCompliant

    [DeltaItem[]] AutoApplyItems()  { return $this.Deltas | Where-Object { $_.Severity -eq 'AutoApply'      -and -not $_.Suppressed } }
    [DeltaItem[]] ApprovalItems()   { return $this.Deltas | Where-Object { $_.Severity -eq 'NeedsApproval'  -and -not $_.Suppressed } }
    [DeltaItem[]] FlagItems()       { return $this.Deltas | Where-Object { $_.Severity -eq 'FlagOnly'       -and -not $_.Suppressed } }
}

#endregion

#region --- Orchestrator ---

function Invoke-DiffEngine {
    [OutputType([DeltaSet])]
    param(
        [Parameter(Mandatory)] $Manifest,
        [Parameter(Mandatory)] [EnvironmentState] $CurrentState
    )

    $deltas = [System.Collections.Generic.List[DeltaItem]]::new()
    $deltas.AddRange((Compare-Identity      -Manifest $Manifest -State $CurrentState))
    $deltas.AddRange((Compare-Access        -Manifest $Manifest -State $CurrentState))
    $deltas.AddRange((Compare-Governance    -Manifest $Manifest -State $CurrentState))
    $deltas.AddRange((Compare-Dataverse     -Manifest $Manifest -State $CurrentState))
    $deltas.AddRange((Compare-Solutions     -Manifest $Manifest -State $CurrentState))
    $deltas.AddRange((Compare-Configuration -Manifest $Manifest -State $CurrentState))

    # Override suppression
    $activeOverrides = @($Manifest.overrides | Where-Object {
        $_.expiresDate -and ([datetime]$_.expiresDate) -gt [datetime]::UtcNow
    })
    foreach ($delta in $deltas) {
        $override = Find-MatchingOverride -Delta $delta -Overrides $activeOverrides
        if ($override) {
            $delta.Suppressed   = $true
            $delta.SuppressedBy = $override.id
        }
    }

    $sorted = $deltas | Sort-Object {
        switch ($_.Severity) { 'FlagOnly'{0}; 'NeedsApproval'{1}; 'AutoApply'{2}; default{3} }
    }

    return [DeltaSet]@{
        EnvironmentId       = $CurrentState.EnvironmentId
        ManifestName        = $Manifest.metadata.name
        ComputedAt          = [datetime]::UtcNow
        Deltas              = $sorted
        HasAutoApply        = ($sorted | Where-Object { $_.Severity -eq 'AutoApply'     -and -not $_.Suppressed }).Count -gt 0
        HasPendingApprovals = ($sorted | Where-Object { $_.Severity -eq 'NeedsApproval' -and -not $_.Suppressed }).Count -gt 0
        HasFlags            = ($sorted | Where-Object { $_.Severity -eq 'FlagOnly'      -and -not $_.Suppressed }).Count -gt 0
        IsCompliant         = ($sorted | Where-Object { -not $_.Suppressed }).Count -eq 0
    }
}

#endregion

#region --- Domain comparators ---

function Compare-Identity {
    param($Manifest, [EnvironmentState] $State)
    $deltas = @()

    @(
        @{ Field='Location'; Desired=$Manifest.identity.location;   Current=$State.Location }
        @{ Field='Sku';      Desired=$Manifest.identity.sku;        Current=$State.Sku }
        @{ Field='Domain';   Desired=$Manifest.identity.domain;     Current=$State.Domain }
    ) | ForEach-Object {
        if ($_.Current -and $_.Desired -and $_.Current -ne $_.Desired) {
            $deltas += [DeltaItem]@{
                Domain='Identity'; Property=$_.Field
                ChangeType=[ChangeType]::ImmutableMismatch; Severity=[DriftSeverity]::FlagOnly
                DesiredValue=$_.Desired; CurrentValue=$_.Current
                Reason="Immutable after creation. Manual intervention required."
            }
        }
    }

    if ($State.DisplayName -ne $Manifest.metadata.displayName) {
        $deltas += [DeltaItem]@{
            Domain='Identity'; Property='DisplayName'
            ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::AutoApply
            DesiredValue=$Manifest.metadata.displayName; CurrentValue=$State.DisplayName
            Reason="Display name drifted from manifest"
            ApplyFunction='Set-EnvironmentDisplayName'
            ApplyParams=@{ DisplayName=$Manifest.metadata.displayName }
        }
    }
    return $deltas
}

function Compare-Access {
    param($Manifest, [EnvironmentState] $State)
    $deltas = @()

    # Security group
    $desiredSG = $Manifest.access.securityGroup.entraGroupId
    $currentSG = $State.SecurityGroupId
    if ($desiredSG -ne $currentSG) {
        $deltas += [DeltaItem]@{
            Domain='Access'; Property='SecurityGroupId'
            ChangeType=if($null -eq $currentSG){[ChangeType]::Add}elseif($null -eq $desiredSG){[ChangeType]::Remove}else{[ChangeType]::Update}
            Severity=[DriftSeverity]::NeedsApproval
            DesiredValue=$desiredSG; CurrentValue=$currentSG
            Reason="Security group change affects environment access for all users."
            ApplyFunction='Set-EnvironmentSecurityGroup'
            ApplyParams=@{ EntraGroupId=$desiredSG }
        }
    }

    # Dataverse teams
    foreach ($desired in $Manifest.access.dataverseTeams) {
        if ($desired.reconcilePolicy -eq 'Unmanaged') { continue }

        $current = $State.DataverseTeams | Where-Object { $_.TeamName -eq $desired.teamName }

        if (-not $current) {
            $deltas += [DeltaItem]@{
                Domain='Access'; Property="DataverseTeam[$($desired.teamName)]"
                ChangeType=[ChangeType]::Add; Severity=[DriftSeverity]::AutoApply
                DesiredValue=$desired; CurrentValue=$null
                Reason="Group team missing — safe to create"
                ApplyFunction='New-DataverseGroupTeam'
                ApplyParams=@{ TeamName=$desired.teamName; EntraGroupId=$desired.entraGroupId; MembershipType=$desired.membershipType; SecurityRoles=$desired.securityRoles }
            }
        }
        else {
            foreach ($role in ($desired.securityRoles | Where-Object { $_ -notin $current.SecurityRoles })) {
                $deltas += [DeltaItem]@{
                    Domain='Access'; Property="DataverseTeam[$($desired.teamName)].SecurityRole"
                    ChangeType=[ChangeType]::Add; Severity=[DriftSeverity]::AutoApply
                    DesiredValue=$role; CurrentValue=$null
                    Reason="Security role missing from team"
                    ApplyFunction='Add-DataverseTeamRole'
                    ApplyParams=@{ TeamId=$current.TeamId; RoleName=$role }
                }
            }
            foreach ($role in ($current.SecurityRoles | Where-Object { $_ -notin $desired.securityRoles })) {
                $deltas += [DeltaItem]@{
                    Domain='Access'; Property="DataverseTeam[$($desired.teamName)].SecurityRole"
                    ChangeType=[ChangeType]::Remove; Severity=[DriftSeverity]::NeedsApproval
                    DesiredValue=$null; CurrentValue=$role
                    Reason="Excess role on team — removal could break apps. Requires approval."
                    ApplyFunction='Remove-DataverseTeamRole'
                    ApplyParams=@{ TeamId=$current.TeamId; RoleName=$role }
                }
            }
            if ($current.EntraGroupId -ne $desired.entraGroupId) {
                $deltas += [DeltaItem]@{
                    Domain='Access'; Property="DataverseTeam[$($desired.teamName)].EntraGroupId"
                    ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::NeedsApproval
                    DesiredValue=$desired.entraGroupId; CurrentValue=$current.EntraGroupId
                    Reason="Changing Entra group on existing team affects all members."
                    ApplyFunction='Update-DataverseTeamGroup'
                    ApplyParams=@{ TeamId=$current.TeamId; EntraGroupId=$desired.entraGroupId }
                }
            }
        }
    }

    # Orphaned teams
    $managedNames = $Manifest.access.dataverseTeams | Where-Object { $_.reconcilePolicy -ne 'Unmanaged' } | ForEach-Object { $_.teamName }
    foreach ($current in ($State.DataverseTeams | Where-Object { $_.TeamName -notin $managedNames })) {
        $deltas += [DeltaItem]@{
            Domain='Access'; Property="DataverseTeam[$($current.TeamName)]"
            ChangeType=[ChangeType]::Remove; Severity=[DriftSeverity]::FlagOnly
            DesiredValue=$null; CurrentValue=$current
            Reason="Team exists but not in manifest. Manual review required before removal."
        }
    }

    return $deltas
}

function Compare-Governance {
    param($Manifest, [EnvironmentState] $State)
    $deltas = @()

    $desiredManaged = $Manifest.governance.managedEnvironment.enabled
    if ($desiredManaged -ne $State.ManagedEnvironmentEnabled) {
        $deltas += [DeltaItem]@{
            Domain='Governance'; Property='ManagedEnvironmentEnabled'
            ChangeType=[ChangeType]::Update
            Severity=if($desiredManaged){[DriftSeverity]::AutoApply}else{[DriftSeverity]::NeedsApproval}
            DesiredValue=$desiredManaged; CurrentValue=$State.ManagedEnvironmentEnabled
            Reason=if($desiredManaged){"Enabling managed environment is non-destructive"}else{"Disabling removes all governance controls. Requires approval."}
            ApplyFunction=if($desiredManaged){'Enable-ManagedEnvironment'}else{'Disable-ManagedEnvironment'}
            ApplyParams=@{}
        }
    }

    if ($State.ManagedEnvironmentEnabled) {
        $mgd = $Manifest.governance.managedEnvironment
        @(
            @{ P='SharingMode';                D=$mgd.sharing.mode;                  C=$State.SharingMode;                 Fn='Set-ManagedEnvSharing' }
            @{ P='SolutionCheckerEnforcement'; D=$mgd.solutionChecker.enforcement;   C=$State.SolutionCheckerEnforcement;  Fn='Set-SolutionCheckerEnforcement' }
            @{ P='WelcomeContentEnabled';      D=$mgd.welcomeContent.enabled;        C=$State.WelcomeContentEnabled;       Fn='Set-WelcomeContent' }
            @{ P='WeeklyDigestEnabled';        D=$mgd.weeklyDigest.enabled;          C=$State.WeeklyDigestEnabled;         Fn='Set-WeeklyDigest' }
            @{ P='CrossGeographyAIDataMovement'; D=$mgd.aiFeatures.crossGeographyDataMovement; C=$State.CrossGeographyAIDataMovement; Fn='Set-AIDataMovement' }
        ) | ForEach-Object {
            if ($_.D -ne $_.C) {
                $deltas += [DeltaItem]@{
                    Domain='Governance'; Property=$_.P
                    ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::AutoApply
                    DesiredValue=$_.D; CurrentValue=$_.C
                    Reason="Managed environment setting drifted from manifest"
                    ApplyFunction=$_.Fn; ApplyParams=@{ Value=$_.D }
                }
            }
        }
    }

    # DLP policies
    $desiredPolicies = $Manifest.governance.dlpPolicies | Where-Object { $_.scope -eq 'environment' }
    $currentPolicies = $State.DlpPolicies | Where-Object { $_.AppliesToThisEnvironment }

    foreach ($desired in $desiredPolicies) {
        $current = $currentPolicies | Where-Object { $_.DisplayName -eq $desired.ref -or $_.PolicyName -eq $desired.ref }
        if (-not $current) {
            $deltas += [DeltaItem]@{
                Domain='Governance'; Property="DlpPolicy[$($desired.ref)]"
                ChangeType=[ChangeType]::Add; Severity=[DriftSeverity]::AutoApply
                DesiredValue=$desired.ref; CurrentValue=$null
                Reason="DLP policy not scoped to environment — safe to apply"
                ApplyFunction='Add-DlpPolicyToEnvironment'
                ApplyParams=@{ PolicyRef=$desired.ref }
            }
        }
    }
    foreach ($current in $currentPolicies) {
        $isDesired = $desiredPolicies | Where-Object { $_.ref -eq $current.DisplayName -or $_.ref -eq $current.PolicyName }
        if (-not $isDesired) {
            $deltas += [DeltaItem]@{
                Domain='Governance'; Property="DlpPolicy[$($current.DisplayName)]"
                ChangeType=[ChangeType]::Remove; Severity=[DriftSeverity]::NeedsApproval
                DesiredValue=$null; CurrentValue=$current.DisplayName
                Reason="DLP policy not in manifest. Removal could expose connectors. Requires approval."
                ApplyFunction='Remove-DlpPolicyFromEnvironment'
                ApplyParams=@{ PolicyName=$current.PolicyName }
            }
        }
    }

    return $deltas
}

function Compare-Dataverse {
    param($Manifest, [EnvironmentState] $State)
    $deltas = @()
    if (-not $State.DataverseEnabled) { return $deltas }

    $dv = $Manifest.dataverse
    @(
        @{ P='AuditEnabled';           D=$dv.audit.enabled;             C=$State.AuditEnabled;           Fn='Set-DataverseAudit' }
        @{ P='AuditLogReadOperations'; D=$dv.audit.logReadOperations;   C=$State.AuditLogReadOperations; Fn='Set-DataverseAuditReadOps' }
        @{ P='AuditRetentionDays';     D=$dv.audit.retentionDays;       C=$State.AuditRetentionDays;     Fn='Set-DataverseAuditRetention' }
        @{ P='PluginTraceLogSetting';  D=$dv.pluginTraceLog;            C=$State.PluginTraceLogSetting;  Fn='Set-PluginTraceLog' }
        @{ P='RelevanceSearchEnabled'; D=$dv.search.relevanceSearchEnabled; C=$State.RelevanceSearchEnabled; Fn='Set-RelevanceSearch' }
    ) | ForEach-Object {
        if ($_.D -ne $_.C) {
            $deltas += [DeltaItem]@{
                Domain='Dataverse'; Property=$_.P
                ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::AutoApply
                DesiredValue=$_.D; CurrentValue=$_.C
                Reason="Dataverse setting drifted from manifest"
                ApplyFunction=$_.Fn; ApplyParams=@{ Value=$_.D }
            }
        }
    }
    return $deltas
}

function Compare-Solutions {
    param($Manifest, [EnvironmentState] $State)
    $deltas = @()

    foreach ($desired in $Manifest.solutions) {
        $current = $State.InstalledSolutions | Where-Object { $_.SolutionUniqueName -eq $desired.solutionUniqueName }

        if (-not $current) {
            $action = $desired.reconcilePolicy.onMissing
            $deltas += [DeltaItem]@{
                Domain='Solutions'; Property="Solution[$($desired.solutionUniqueName)]"
                ChangeType=[ChangeType]::Add
                Severity=if($action -eq 'Install'){[DriftSeverity]::AutoApply}else{[DriftSeverity]::FlagOnly}
                DesiredValue="$($desired.solutionUniqueName) v$($desired.version)"; CurrentValue=$null
                Reason=if($action -eq 'Install'){"Solution missing — will install"}else{"Solution missing — flagged per policy"}
                ApplyFunction='Install-ManagedSolution'; ApplyParams=@{ SolutionDef=$desired }
            }
        }
        else {
            $dVer = [version]$desired.version
            $cVer = [version]$current.Version

            if ($dVer -gt $cVer) {
                $action = $desired.reconcilePolicy.onVersionMismatch
                $deltas += [DeltaItem]@{
                    Domain='Solutions'; Property="Solution[$($desired.solutionUniqueName)].Version"
                    ChangeType=[ChangeType]::Update
                    Severity=switch($action){'Upgrade'{[DriftSeverity]::AutoApply};default{[DriftSeverity]::FlagOnly}}
                    DesiredValue=$desired.version; CurrentValue=$current.Version
                    Reason="Installed version older than manifest. Action: $action"
                    ApplyFunction='Upgrade-ManagedSolution'; ApplyParams=@{ SolutionDef=$desired; Strategy=$desired.upgradeStrategy }
                }
            }
            elseif ($dVer -lt $cVer) {
                $deltas += [DeltaItem]@{
                    Domain='Solutions'; Property="Solution[$($desired.solutionUniqueName)].Version"
                    ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::NeedsApproval
                    DesiredValue=$desired.version; CurrentValue=$current.Version
                    Reason="Installed version NEWER than manifest. Downgrade requires manual intervention."
                }
            }
        }
    }

    # Orphaned managed solutions
    $managedNames = $Manifest.solutions | ForEach-Object { $_.solutionUniqueName }
    $State.InstalledSolutions | Where-Object { $_.SolutionUniqueName -notin $managedNames -and $_.IsManaged } | ForEach-Object {
        $deltas += [DeltaItem]@{
            Domain='Solutions'; Property="Solution[$($_.SolutionUniqueName)]"
            ChangeType=[ChangeType]::Remove; Severity=[DriftSeverity]::FlagOnly
            DesiredValue=$null; CurrentValue="$($_.SolutionUniqueName) v$($_.Version)"
            Reason="Managed solution installed but not in manifest. Manual review required."
        }
    }

    return $deltas
}

function Compare-Configuration {
    param($Manifest, [EnvironmentState] $State)
    $deltas = @()

    foreach ($desired in $Manifest.configuration.environmentVariables) {
        $current = $State.EnvironmentVariables | Where-Object { $_.SchemaName -eq $desired.schemaName }

        if (-not $current -or -not $current.HasCurrentValue) {
            $deltas += [DeltaItem]@{
                Domain='Configuration'; Property="EnvVar[$($desired.schemaName)]"
                ChangeType=[ChangeType]::Add; Severity=[DriftSeverity]::AutoApply
                DesiredValue=if($desired.type -eq 'Secret'){'[secret]'}else{$desired.value}; CurrentValue=$null
                Reason="Environment variable has no current value"
                ApplyFunction='Set-EnvironmentVariable'; ApplyParams=@{ VariableDef=$desired }
            }
        }
        elseif ($desired.type -eq 'Secret') {
            $desiredHash = Get-KeyVaultSecretHash -VaultName $desired.valueRef.keyVault -SecretName $desired.valueRef.secretName
            if ($desiredHash -ne $current.CurrentValueHash) {
                $deltas += [DeltaItem]@{
                    Domain='Configuration'; Property="EnvVar[$($desired.schemaName)]"
                    ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::AutoApply
                    DesiredValue='[secret — value from Key Vault]'; CurrentValue='[secret — differs]'
                    Reason="Secret value differs from Key Vault"
                    ApplyFunction='Set-EnvironmentVariable'; ApplyParams=@{ VariableDef=$desired }
                }
            }
        }
        else {
            if ($current.CurrentValue -ne $desired.value) {
                $deltas += [DeltaItem]@{
                    Domain='Configuration'; Property="EnvVar[$($desired.schemaName)]"
                    ChangeType=[ChangeType]::Update; Severity=[DriftSeverity]::AutoApply
                    DesiredValue=$desired.value; CurrentValue=$current.CurrentValue
                    Reason="Environment variable value drifted from manifest"
                    ApplyFunction='Set-EnvironmentVariable'; ApplyParams=@{ VariableDef=$desired }
                }
            }
        }
    }

    return $deltas
}

#endregion

#region --- Override matching ---

function Find-MatchingOverride {
    param([DeltaItem] $Delta, $Overrides)

    foreach ($override in $Overrides) {
        $match = switch ($override.effect.type) {
            'DlpPolicyException' {
                $Delta.Domain -eq 'Governance' -and
                $Delta.Property -like "DlpPolicy*" -and
                $Delta.Property -match [regex]::Escape($override.effect.policyRef)
            }
            'SolutionVersionFreeze' {
                $Delta.Domain -eq 'Solutions' -and
                $Delta.Property -like "Solution[$($override.effect.solutionName)]*"
            }
            'SecurityGroupFreeze' {
                $Delta.Domain -eq 'Access' -and $Delta.Property -eq 'SecurityGroupId'
            }
            default { $false }
        }
        if ($match) { return $override }
    }
    return $null
}

#endregion

Export-ModuleMember -Function Invoke-DiffEngine
