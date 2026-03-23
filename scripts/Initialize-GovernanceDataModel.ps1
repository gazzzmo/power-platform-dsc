#!/usr/bin/env pwsh
# =============================================================
# Initialize-GovernanceDataModel.ps1
# One-time setup script — creates the Dataverse tables in the
# governance hub environment that the reconciler writes to.
#
# Run this once after setting up your governance environment,
# before running any pipelines.
#
# Prerequisites:
#   Install-Module Microsoft.PowerApps.Administration.PowerShell
#   Install-Module Az.KeyVault
#
# Usage:
#   ./Initialize-GovernanceDataModel.ps1 `
#     -TenantId "<guid>" `
#     -ClientId "<guid>" `
#     -ClientSecret "<secret>" `
#     -DataverseUrl "https://yourorg.crm6.dynamics.com"
# =============================================================

param(
    [Parameter(Mandatory)] [string] $TenantId,
    [Parameter(Mandatory)] [string] $ClientId,
    [Parameter(Mandatory)] [string] $ClientSecret,
    [Parameter(Mandatory)] [string] $DataverseUrl
)

Import-Module "$PSScriptRoot/Helpers.psm1" -Force

$tokens = Get-AllTokens -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret

Write-Host "Initialising governance data model in $DataverseUrl"

# In practice these tables are best deployed via a managed Power Platform solution.
# This script creates them via the Dataverse API for environments where you cannot
# deploy solutions, or for initial bootstrapping.

# The column definitions below map to the fields used by Save-RunRecord and
# the Power BI semantic model. Extend as needed.

$tables = @(
    @{
        LogicalName  = "pp_environment"
        DisplayName  = "Managed Environment"
        PluralName   = "Managed Environments"
        Description  = "Registry of all Power Platform environments managed by the DSC system"
        PrimaryNameColumn = "pp_name"
        Columns = @(
            @{ SchemaName="pp_environmentid";  DisplayName="Environment ID";   Type="String";  MaxLength=100 }
            @{ SchemaName="pp_displayname";    DisplayName="Display Name";     Type="String";  MaxLength=300 }
            @{ SchemaName="pp_sku";            DisplayName="SKU";              Type="String";  MaxLength=50  }
            @{ SchemaName="pp_location";       DisplayName="Location";         Type="String";  MaxLength=100 }
            @{ SchemaName="pp_owner";          DisplayName="Owner";            Type="String";  MaxLength=300 }
            @{ SchemaName="pp_department";     DisplayName="Department";       Type="String";  MaxLength=100 }
            @{ SchemaName="pp_tier";           DisplayName="Tier";             Type="String";  MaxLength=50  }
            @{ SchemaName="pp_ismanaged";      DisplayName="Is Managed Env";   Type="Boolean" }
            @{ SchemaName="pp_iscurrentlycompliant"; DisplayName="Is Compliant"; Type="Boolean" }
            @{ SchemaName="pp_lastseen";       DisplayName="Last Seen";        Type="DateTime" }
            @{ SchemaName="pp_bootstrappedon"; DisplayName="Bootstrapped On";  Type="DateTime" }
        )
    }
    @{
        LogicalName  = "pp_reconcilerrun"
        DisplayName  = "Reconciler Run"
        PluralName   = "Reconciler Runs"
        Description  = "Record of each reconciler execution"
        PrimaryNameColumn = "pp_runid"
        Columns = @(
            @{ SchemaName="pp_runid";          DisplayName="Run ID";           Type="String";  MaxLength=100 }
            @{ SchemaName="pp_environmentid";  DisplayName="Environment ID";   Type="String";  MaxLength=100 }
            @{ SchemaName="pp_manifestname";   DisplayName="Manifest Name";    Type="String";  MaxLength=200 }
            @{ SchemaName="pp_startedat";      DisplayName="Started At";       Type="DateTime" }
            @{ SchemaName="pp_endedat";        DisplayName="Ended At";         Type="DateTime" }
            @{ SchemaName="pp_outcome";        DisplayName="Outcome";          Type="String";  MaxLength=50  }
            @{ SchemaName="pp_appliedcount";   DisplayName="Applied Count";    Type="Integer" }
            @{ SchemaName="pp_failedcount";    DisplayName="Failed Count";     Type="Integer" }
            @{ SchemaName="pp_flagcount";      DisplayName="Flag Count";       Type="Integer" }
            @{ SchemaName="pp_approvalcount";  DisplayName="Approval Count";   Type="Integer" }
            @{ SchemaName="pp_iscompliant";    DisplayName="Is Compliant";     Type="Boolean" }
            @{ SchemaName="pp_whatif";         DisplayName="What-If Run";      Type="Boolean" }
            @{ SchemaName="pp_logtext";        DisplayName="Log";              Type="Memo" }
            @{ SchemaName="pp_deltasetjson";   DisplayName="Delta Set JSON";   Type="Memo" }
        )
    }
    @{
        LogicalName  = "pp_deltaitem"
        DisplayName  = "Delta Item"
        PluralName   = "Delta Items"
        Description  = "Individual change item within a reconciler run"
        PrimaryNameColumn = "pp_property"
        Columns = @(
            @{ SchemaName="pp_runid";          DisplayName="Run ID";           Type="String";  MaxLength=100 }
            @{ SchemaName="pp_domain";         DisplayName="Domain";           Type="String";  MaxLength=100 }
            @{ SchemaName="pp_property";       DisplayName="Property";         Type="String";  MaxLength=300 }
            @{ SchemaName="pp_changetype";     DisplayName="Change Type";      Type="String";  MaxLength=50  }
            @{ SchemaName="pp_severity";       DisplayName="Severity";         Type="String";  MaxLength=50  }
            @{ SchemaName="pp_success";        DisplayName="Success";          Type="Boolean" }
            @{ SchemaName="pp_suppressed";     DisplayName="Suppressed";       Type="Boolean" }
            @{ SchemaName="pp_suppressedby";   DisplayName="Suppressed By";    Type="String";  MaxLength=100 }
            @{ SchemaName="pp_error";          DisplayName="Error";            Type="String";  MaxLength=2000 }
            @{ SchemaName="pp_desiredvalue";   DisplayName="Desired Value";    Type="String";  MaxLength=2000 }
            @{ SchemaName="pp_currentvalue";   DisplayName="Current Value";    Type="String";  MaxLength=2000 }
        )
    }
    @{
        LogicalName  = "pp_compliancesnapshot"
        DisplayName  = "Compliance Snapshot"
        PluralName   = "Compliance Snapshots"
        Description  = "Point-in-time compliance summary per environment — used for trend reporting"
        PrimaryNameColumn = "pp_snapshotid"
        Columns = @(
            @{ SchemaName="pp_snapshotid";     DisplayName="Snapshot ID";      Type="String";  MaxLength=100 }
            @{ SchemaName="pp_environmentid";  DisplayName="Environment ID";   Type="String";  MaxLength=100 }
            @{ SchemaName="pp_snapshottimeutc"; DisplayName="Snapshot Time UTC"; Type="DateTime" }
            @{ SchemaName="pp_iscompliant";    DisplayName="Is Compliant";     Type="Boolean" }
            @{ SchemaName="pp_driftcount";     DisplayName="Drift Count";      Type="Integer" }
            @{ SchemaName="pp_autoapplycount"; DisplayName="Auto-Apply Count"; Type="Integer" }
            @{ SchemaName="pp_approvalcount";  DisplayName="Approval Count";   Type="Integer" }
            @{ SchemaName="pp_flagcount";      DisplayName="Flag Count";       Type="Integer" }
        )
    }
    @{
        LogicalName  = "pp_approvalrequest"
        DisplayName  = "Approval Request"
        PluralName   = "Approval Requests"
        Description  = "Approval requests raised by the reconciler for NeedsApproval delta items"
        PrimaryNameColumn = "pp_requestid"
        Columns = @(
            @{ SchemaName="pp_requestid";      DisplayName="Request ID";       Type="String";  MaxLength=100 }
            @{ SchemaName="pp_runid";          DisplayName="Run ID";           Type="String";  MaxLength=100 }
            @{ SchemaName="pp_environmentid";  DisplayName="Environment ID";   Type="String";  MaxLength=100 }
            @{ SchemaName="pp_requestedat";    DisplayName="Requested At";     Type="DateTime" }
            @{ SchemaName="pp_decidedat";      DisplayName="Decided At";       Type="DateTime" }
            @{ SchemaName="pp_status";         DisplayName="Status";           Type="String";  MaxLength=50  }
            @{ SchemaName="pp_itemcount";      DisplayName="Item Count";       Type="Integer" }
            @{ SchemaName="pp_itemsjson";      DisplayName="Items JSON";       Type="Memo" }
        )
    }
)

foreach ($table in $tables) {
    Write-Host "Creating table: $($table.LogicalName)..."

    $tableBody = @{
        SchemaName  = $table.LogicalName
        DisplayName = @{ LocalizedLabels = @(@{ Label=$table.DisplayName; LanguageCode=1033 }) }
        Description = @{ LocalizedLabels = @(@{ Label=$table.Description; LanguageCode=1033 }) }
        DisplayCollectionName = @{ LocalizedLabels = @(@{ Label=$table.PluralName; LanguageCode=1033 }) }
        HasActivities  = $false
        HasNotes       = $false
        OwnershipType  = "UserOwned"
        PrimaryNameAttribute = $table.PrimaryNameColumn
    }

    try {
        Invoke-DataverseApi -Method POST `
            -Url "$DataverseUrl/api/data/v9.2/EntityDefinitions" `
            -Body $tableBody `
            -Token $tokens['dataverse']
        Write-Host "  Created $($table.LogicalName)"
    }
    catch {
        if ($_.Exception.Message -like "*already exists*") {
            Write-Host "  Table already exists — skipping"
        } else {
            Write-Warning "  Failed to create table: $($_.Exception.Message)"
        }
    }

    foreach ($col in $table.Columns) {
        try {
            $attrBody = @{
                "@odata.type"  = switch ($col.Type) {
                    "String"   { "Microsoft.Dynamics.CRM.StringAttributeMetadata" }
                    "Memo"     { "Microsoft.Dynamics.CRM.MemoAttributeMetadata" }
                    "Integer"  { "Microsoft.Dynamics.CRM.IntegerAttributeMetadata" }
                    "Boolean"  { "Microsoft.Dynamics.CRM.BooleanAttributeMetadata" }
                    "DateTime" { "Microsoft.Dynamics.CRM.DateTimeAttributeMetadata" }
                    default    { "Microsoft.Dynamics.CRM.StringAttributeMetadata" }
                }
                SchemaName   = $col.SchemaName
                DisplayName  = @{ LocalizedLabels = @(@{ Label=$col.DisplayName; LanguageCode=1033 }) }
                RequiredLevel = @{ Value="None" }
            }
            if ($col.MaxLength) { $attrBody.MaxLength = $col.MaxLength }

            Invoke-DataverseApi -Method POST `
                -Url "$DataverseUrl/api/data/v9.2/EntityDefinitions(LogicalName='$($table.LogicalName)')/Attributes" `
                -Body $attrBody `
                -Token $tokens['dataverse']
        }
        catch {
            if ($_.Exception.Message -notlike "*already exists*") {
                Write-Warning "  Column $($col.SchemaName): $($_.Exception.Message)"
            }
        }
    }
}

Write-Host ""
Write-Host "Governance data model initialised."
Write-Host "Next steps:"
Write-Host "  1. Publish all customisations in the governance environment"
Write-Host "  2. Connect Power BI Desktop to this Dataverse environment"
Write-Host "  3. Import the DAX measures from scripts/PowerBI-DAX-Measures.dax"
Write-Host "  4. Configure scheduled refresh in Power BI Service"
