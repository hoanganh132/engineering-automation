[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TargetPath,
    [ValidateSet('exclusive', 'coexist')][string]$WorkflowMode = 'exclusive',
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'EngineeringAutomation.Common.ps1')

try {
    $reportedWorkflowMode = $WorkflowMode.ToLowerInvariant()
    $repository = Resolve-EngineeringRepository -TargetPath $TargetPath -AllowMissingGit
    if ($null -eq $repository) {
        $result = [ordered]@{ schemaVersion = 1; state = 'NO_REPO'; reason = 'GIT_REPOSITORY_NOT_FOUND'; workflowMode = $reportedWorkflowMode; mutationAuthorized = $false }
    }
    else {
        $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
        if ($enrollment.State -eq 'CURRENT') {
            $state = 'CURRENT'
            $reason = 'OK'
            $reportedWorkflowMode = if (@($enrollment.Marker.PSObject.Properties.Name) -contains 'workflowMode') { [string]$enrollment.Marker.workflowMode } else { 'exclusive' }
        }
        elseif ($enrollment.State -eq 'STALE') {
            $state = 'STALE'
            $reason = $enrollment.Reason
        }
        elseif ($enrollment.State -eq 'UNSUPPORTED') {
            $state = 'UNSUPPORTED'
            $reason = $enrollment.Reason
        }
        else {
            $managedPaths = @(Get-EngineeringManagedInventory -WorkflowMode $WorkflowMode | ForEach-Object Path)
            $conflicts = @($managedPaths | Where-Object { Test-Path -LiteralPath (Join-Path $repository $_) })
            if ($conflicts.Count -gt 0) {
                $state = 'CONFLICT'
                $reason = 'UNMANAGED_PIPELINE_FILES_PRESENT'
            }
            elseif (Test-EngineeringHasHead -Repository $repository) {
                $state = 'UNMANAGED_EXISTING'
                $reason = 'MARKER_MISSING'
            }
            else {
                $state = 'UNMANAGED_NEW'
                $reason = 'MARKER_MISSING'
            }
        }
        $result = [ordered]@{
            schemaVersion = 1
            state = $state
            reason = $reason
            workflowMode = $reportedWorkflowMode
            mutationAuthorized = $false
        }
    }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 0
}
catch {
    $result = [ordered]@{ schemaVersion = 1; state = 'UNSUPPORTED'; reason = (ConvertTo-EngineeringPublicReason -Message $_.Exception.Message); mutationAuthorized = $false }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 4
}
