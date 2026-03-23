# =============================================================
# StateReader.psm1
# Reads current state of a Power Platform environment from all
# API sources and returns a normalised EnvironmentState object.
# =============================================================

using module ./Helpers.psm1

#region --- State object classes ---

class DataverseTeamState {
    [string]   $TeamId
    [string]   $TeamName
    [string]   $EntraGroupId
    [string]   $MembershipType
    [string[]] $SecurityRoles
}

class ApplicationUserState {
    [string]   $ClientId
    [string]   $SystemUserId
    [string[]] $SecurityRoles
}

class SolutionState {
    [string]   $SolutionUniqueName
    [string]   $DisplayName
    [string]   $Version
    [bool]     $IsManaged
    [datetime] $InstalledOn
    [datetime] $ModifiedOn
}

class EnvironmentVariableState {
    [string] $SchemaName
    [string] $Type
    [string] $CurrentValue
    [string] $CurrentValueHash
    [bool]   $HasCurrentValue
}

class ConnectionReferenceState {
    [string] $LogicalName
    [string] $DisplayName
    [string] $ConnectorId
    [bool]   $HasConnection
}

class DlpPolicyState {
    [string] $PolicyName
    [string] $DisplayName
    [string] $EnvironmentType
    [bool]   $AppliesToThisEnvironment
}

class EnvironmentState {
    [string]   $EnvironmentId
    [string]   $DisplayName
    [string]   $Location
    [string]   $Sku
    [string]   $Domain
    [string]   $LinkedAzureSubscriptionId
    [datetime] $CreatedTime
    [string]   $StateCode

    [string]   $SecurityGroupId
    [string]   $SecurityGroupDisplayName
    [DataverseTeamState[]]       $DataverseTeams
    [ApplicationUserState[]]     $ApplicationUsers

    [bool]     $DataverseEnabled
    [bool]     $AuditEnabled
    [bool]     $AuditLogReadOperations
    [int]      $AuditRetentionDays
    [string]   $PluginTraceLogSetting
    [bool]     $RelevanceSearchEnabled

    [bool]     $ManagedEnvironmentEnabled
    [string]   $SharingMode
    [int]      $MaxShareLimit
    [string]   $SolutionCheckerEnforcement
    [bool]     $WelcomeContentEnabled
    [string]   $WelcomeContentUrl
    [bool]     $WeeklyDigestEnabled
    [string]   $CrossGeographyAIDataMovement
    [bool]     $BingSearchEnabled

    [DlpPolicyState[]]           $DlpPolicies
    [SolutionState[]]            $InstalledSolutions
    [EnvironmentVariableState[]] $EnvironmentVariables
    [ConnectionReferenceState[]] $ConnectionReferences

    [datetime] $ReadTimestamp
    [string[]] $ReadErrors
    [bool]     $ReadComplete
}

#endregion

#region --- Main reader ---

function Get-EnvironmentCurrentState {
    [OutputType([EnvironmentState])]
    param(
        [Parameter(Mandatory)] [string]    $EnvironmentId,
        [Parameter(Mandatory)] [hashtable] $Tokens,
        [string]  $DataverseUrl,
        [int]     $CacheMaxAgeMinutes = 30,
        [switch]  $ForceRefresh
    )

    $state       = [EnvironmentState]::new()
    $errors      = [System.Collections.Generic.List[string]]::new()
    $state.ReadTimestamp  = [datetime]::UtcNow
    $state.EnvironmentId  = $EnvironmentId

    # 1. BAP API — core properties + security group
    try {
        $env = Invoke-BapApi -Method GET `
            -Path "providers/Microsoft.BusinessAppPlatform/scopes/admin/environments/$EnvironmentId" `
            -ApiVersion "2021-04-01" `
            -Token $Tokens['bap']

        $state.DisplayName               = $env.properties.displayName
        $state.Location                  = $env.location
        $state.Sku                       = $env.properties.environmentSku
        $state.Domain                    = $env.properties.domainName
        $state.LinkedAzureSubscriptionId = $env.properties.linkedEnvironmentMetadata.linkedSubscriptionId
        $state.StateCode                 = $env.properties.states.management.id
        $state.CreatedTime               = [datetime]$env.properties.createdTime
        $state.DataverseEnabled          = ($null -ne $env.properties.linkedEnvironmentMetadata.instanceUrl)
        $state.SecurityGroupId           = if ([string]::IsNullOrEmpty($env.properties.securityGroupId)) { $null }
                                           else { $env.properties.securityGroupId }
    }
    catch { $errors.Add("BAP core: $($_.Exception.Message)") }

    # 2. BAP API — DLP policies
    try {
        $allPolicies = Invoke-BapApi -Method GET `
            -Path "providers/Microsoft.BusinessAppPlatform/apiPolicies" `
            -ApiVersion "2018-11-01" `
            -Token $Tokens['bap']

        $state.DlpPolicies = $allPolicies.value | ForEach-Object {
            $p    = $_
            $type = $p.properties.environments.environmentType
            $appliesToThis = switch ($type) {
                "AllEnvironments"    { $true }
                "OnlyEnvironments"   {
                    $p.properties.environments.environments.id -contains
                    "/providers/Microsoft.BusinessAppPlatform/environments/$EnvironmentId"
                }
                "ExceptEnvironments" {
                    $p.properties.environments.environments.id -notcontains
                    "/providers/Microsoft.BusinessAppPlatform/environments/$EnvironmentId"
                }
                default { $false }
            }
            [DlpPolicyState]@{
                PolicyName               = $p.name
                DisplayName              = $p.properties.displayName
                EnvironmentType          = $type
                AppliesToThisEnvironment = $appliesToThis
            }
        }
    }
    catch {
        $errors.Add("BAP DLP: $($_.Exception.Message)")
        $state.DlpPolicies = @()
    }

    # 3. Power Platform API — managed environment settings
    try {
        $mgd = Invoke-PowerPlatformApi -Method GET `
            -Path "environmentmanagement/environments/$EnvironmentId/governanceConfiguration" `
            -ApiVersion "2022-03-01-preview" `
            -Token $Tokens['powerplatform']

        $state.ManagedEnvironmentEnabled    = ($mgd.protectionLevel -eq "Standard")
        $state.SharingMode                  = $mgd.settings?.powerApps?.sharingControlMode
        $state.MaxShareLimit                = $mgd.settings?.powerApps?.maxSharingLimit ?? 0
        $state.SolutionCheckerEnforcement   = $mgd.settings?.solutions?.solutionCheckerEnforcementLevel
        $state.WelcomeContentEnabled        = $mgd.settings?.nucleus?.makeEnvironmentCustomizations?.isWelcomeContentEnabled
        $state.WelcomeContentUrl            = $mgd.settings?.nucleus?.makeEnvironmentCustomizations?.welcomeContentUrl
        $state.WeeklyDigestEnabled          = $mgd.settings?.nucleus?.adminDigest?.isEnabled
        $state.CrossGeographyAIDataMovement = $mgd.settings?.generativeAISettings?.crossGeographyDataMovement
        $state.BingSearchEnabled            = ($mgd.settings?.generativeAISettings?.bingWebSearch?.status -eq "Enabled")
    }
    catch { $errors.Add("PP API managed env: $($_.Exception.Message)") }

    # 4-7. Dataverse — only if provisioned
    if ($state.DataverseEnabled -and $DataverseUrl) {

        # 4. Org settings
        try {
            $org = Invoke-DataverseApi -Method GET `
                -Url "$DataverseUrl/api/data/v9.2/organizations" `
                -Select "isauditenabled,auditretentionperiodnew,plugintracelogsetting,isexternalsearchindexenabled,isreadsaudited" `
                -Token $Tokens['dataverse']

            $o = $org.value[0]
            $state.AuditEnabled           = $o.isauditenabled
            $state.AuditLogReadOperations = $o.isreadsaudited
            $state.AuditRetentionDays     = $o.auditretentionperiodnew
            $state.RelevanceSearchEnabled = $o.isexternalsearchindexenabled
            $state.PluginTraceLogSetting  = switch ($o.plugintracelogsetting) {
                0 { "Off" }; 1 { "Exception" }; 2 { "All" }; default { "Unknown" }
            }
        }
        catch { $errors.Add("Dataverse org settings: $($_.Exception.Message)") }

        # 5. Group teams + roles (batched)
        try {
            $teams = Invoke-DataverseApi -Method GET `
                -Url "$DataverseUrl/api/data/v9.2/teams" `
                -Select "teamid,name,azureactivedirectoryobjectid,membershiptype" `
                -Filter "teamtype eq 2" `
                -Token $Tokens['dataverse']

            $teamIds = $teams.value | ForEach-Object { $_.teamid }
            $roleMap = Get-TeamRolesBatch -TeamIds $teamIds -DataverseUrl $DataverseUrl `
                                          -Token $Tokens['dataverse']

            $state.DataverseTeams = $teams.value | ForEach-Object {
                [DataverseTeamState]@{
                    TeamId         = $_.teamid
                    TeamName       = $_.name
                    EntraGroupId   = $_.azureactivedirectoryobjectid
                    MembershipType = switch ($_.membershiptype) {
                        0 { "Members" }; 1 { "MembersAndGuests" }; default { "Unknown" }
                    }
                    SecurityRoles  = @($roleMap[$_.teamid] ?? @())
                }
            }
        }
        catch {
            $errors.Add("Dataverse teams: $($_.Exception.Message)")
            $state.DataverseTeams = @()
        }

        # 6. Installed solutions
        try {
            $solutions = Invoke-DataverseApi -Method GET `
                -Url "$DataverseUrl/api/data/v9.2/solutions" `
                -Select "uniquename,friendlyname,version,ismanaged,installedon,modifiedon" `
                -Filter "isvisible eq true" `
                -Token $Tokens['dataverse']

            $state.InstalledSolutions = $solutions.value | ForEach-Object {
                [SolutionState]@{
                    SolutionUniqueName = $_.uniquename
                    DisplayName        = $_.friendlyname
                    Version            = $_.version
                    IsManaged          = $_.ismanaged
                    InstalledOn        = [datetime]$_.installedon
                    ModifiedOn         = [datetime]$_.modifiedon
                }
            }
        }
        catch {
            $errors.Add("Dataverse solutions: $($_.Exception.Message)")
            $state.InstalledSolutions = @()
        }

        # 7. Environment variables
        try {
            $varDefs = Invoke-DataverseApi -Method GET `
                -Url "$DataverseUrl/api/data/v9.2/environmentvariabledefinitions" `
                -Select "environmentvariabledefinitionid,schemaname,type" `
                -Token $Tokens['dataverse']

            $varValues = Invoke-DataverseApi -Method GET `
                -Url "$DataverseUrl/api/data/v9.2/environmentvariablevalues" `
                -Select "environmentvariabledefinitionid,value" `
                -Token $Tokens['dataverse']

            $valueIndex = @{}
            $varValues.value | ForEach-Object {
                $valueIndex[$_.'_environmentvariabledefinitionid_value'] = $_.value
            }

            $state.EnvironmentVariables = $varDefs.value | ForEach-Object {
                $def      = $_
                $rawValue = $valueIndex[$def.environmentvariabledefinitionid]
                $isSecret = $def.type -eq 5

                [EnvironmentVariableState]@{
                    SchemaName       = $def.schemaname
                    Type             = switch ($def.type) {
                        0{"String"};1{"Number"};2{"Boolean"};3{"JSON"};4{"DataSource"};5{"Secret"};default{"Unknown"}
                    }
                    CurrentValue     = if ($isSecret) { $null } else { $rawValue }
                    CurrentValueHash = if ($isSecret -and $rawValue) {
                        $sha   = [System.Security.Cryptography.SHA256]::Create()
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($rawValue)
                        [Convert]::ToBase64String($sha.ComputeHash($bytes))
                    } else { $null }
                    HasCurrentValue  = ($null -ne $rawValue)
                }
            }
        }
        catch {
            $errors.Add("Dataverse env vars: $($_.Exception.Message)")
            $state.EnvironmentVariables = @()
        }
    }

    $state.ReadErrors  = $errors.ToArray()
    $state.ReadComplete = ($errors.Count -eq 0)
    return $state
}

#endregion

#region --- Batch helpers ---

function Get-TeamRolesBatch {
    param([string[]] $TeamIds, [string] $DataverseUrl, [string] $Token)

    $roleMap = @{}
    if (-not $TeamIds -or $TeamIds.Count -eq 0) { return $roleMap }

    # Build OData $batch request
    $batchId  = [guid]::NewGuid().ToString()
    $boundary = "batch_$batchId"
    $bodyParts = $TeamIds | ForEach-Object {
        $teamId = $_
        "--$boundary`r`n" +
        "Content-Type: application/http`r`n" +
        "Content-Transfer-Encoding: binary`r`n`r`n" +
        "GET $DataverseUrl/api/data/v9.2/teams($teamId)/teamroles_association?`$select=name HTTP/1.1`r`n" +
        "Accept: application/json`r`n`r`n"
    }
    $body = ($bodyParts -join "") + "--$boundary--"

    try {
        $response = Invoke-RestMethod -Method POST `
            -Uri "$DataverseUrl/api/data/v9.2/`$batch" `
            -Headers @{ Authorization = "Bearer $Token"; "Content-Type" = "multipart/mixed;boundary=$boundary" } `
            -Body $body

        # Parse multipart response — extract JSON bodies per team
        $parts = $response -split "--batchresponse_[a-f0-9-]+"
        for ($i = 0; $i -lt $TeamIds.Count -and $i -lt $parts.Count; $i++) {
            $jsonStart = $parts[$i].IndexOf('{')
            if ($jsonStart -ge 0) {
                $json  = $parts[$i].Substring($jsonStart)
                $data  = $json | ConvertFrom-Json
                $roles = @($data.value.name)
                $roleMap[$TeamIds[$i]] = $roles
            }
        }
    }
    catch {
        # Fall back to sequential reads if batch fails
        Write-Warning "Batch role read failed, falling back to sequential: $($_.Exception.Message)"
        foreach ($teamId in $TeamIds) {
            try {
                $roles = Invoke-DataverseApi -Method GET `
                    -Url "$DataverseUrl/api/data/v9.2/teams($teamId)/teamroles_association" `
                    -Select "name" `
                    -Token $Token
                $roleMap[$teamId] = @($roles.value.name)
            }
            catch { $roleMap[$teamId] = @() }
        }
    }

    return $roleMap
}

#endregion

Export-ModuleMember -Function Get-EnvironmentCurrentState, Get-TeamRolesBatch
