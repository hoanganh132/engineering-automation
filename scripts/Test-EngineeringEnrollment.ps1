[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TargetPath,
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'EngineeringAutomation.Common.ps1')

try {
    $repository = Resolve-EngineeringRepository -TargetPath $TargetPath
    $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
    $state = $enrollment.State
    $exitCode = switch ($state) {
        'CURRENT' { 0 }
        'ABSENT' { 2 }
        'STALE' { 3 }
        default { 4 }
    }
    $result = [ordered]@{
        schemaVersion = 1
        state = $state
        reason = $enrollment.Reason
    }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit $exitCode
}
catch {
    $result = [ordered]@{ schemaVersion = 1; state = 'UNSUPPORTED'; reason = (ConvertTo-EngineeringPublicReason -Message $_.Exception.Message) }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 4
}
