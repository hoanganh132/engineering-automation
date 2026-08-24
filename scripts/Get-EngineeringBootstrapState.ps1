[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TargetPath,
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'EngineeringAutomation.Common.ps1')

try {
    $repository = Resolve-EngineeringRepository -TargetPath $TargetPath -AllowMissingGit
    if ($null -eq $repository) {
        $result = [ordered]@{ schemaVersion = 1; state = 'NO_REPO'; reason = 'GIT_REPOSITORY_NOT_FOUND'; mutationAuthorized = $false }
    }
    else {
        $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
        if ($enrollment.State -eq 'CURRENT') {
            $state = 'CURRENT'
            $reason = 'OK'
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
            $conflicts = @($script:EngineeringManagedPaths | Where-Object { Test-Path -LiteralPath (Join-Path $repository $_) })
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
            repository = $repository
            mutationAuthorized = $false
        }
    }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 0
}
catch {
    $result = [ordered]@{ schemaVersion = 1; state = 'UNSUPPORTED'; reason = ($_.Exception.Message -split "`r?`n")[0]; mutationAuthorized = $false }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 4
}
