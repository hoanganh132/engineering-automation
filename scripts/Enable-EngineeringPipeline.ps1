[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TargetPath,
    [Parameter(Mandatory)][ValidateSet('powershell', 'node', 'python')][string]$Profile,
    [Parameter(Mandatory)][string]$VerificationAdapter,
    [Parameter(Mandatory)][string]$PackagingAdapter,
    [Parameter(Mandatory)][string]$AutomationRef,
    [switch]$Apply,
    [switch]$AuthorizeNew,
    [switch]$AuthorizeExisting,
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'EngineeringAutomation.Common.ps1')

function Publish-Result {
    param([string]$State, [string]$Reason, [string[]]$Files = @(), [int]$ExitCode = 0)
    $result = [ordered]@{
        schemaVersion = 1
        state = $State
        reason = $Reason
        files = @($Files)
        applied = ($State -eq 'APPLIED')
    }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit $ExitCode
}

try {
    $repository = Resolve-EngineeringRepository -TargetPath $TargetPath
    $verificationPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $VerificationAdapter -MustExist
    $packagingPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $PackagingAdapter -MustExist
    if ([IO.Path]::GetExtension($verificationPath) -ne '.ps1' -or [IO.Path]::GetExtension($packagingPath) -ne '.ps1') { throw 'ADAPTER_EXTENSION_UNSUPPORTED' }

    $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
    if ($enrollment.State -eq 'CURRENT') { Publish-Result -State 'ENROLLMENT_CURRENT' -Reason 'ZERO_DIFF' }
    if ($enrollment.State -eq 'STALE' -or $enrollment.State -eq 'UNSUPPORTED') {
        Publish-Result -State 'REPAIR_PREVIEW' -Reason $enrollment.Reason
    }

    $desired = Get-EngineeringDesiredManagedFiles -Profile $Profile -AutomationRef $AutomationRef
    $conflicts = @($desired.Keys | Where-Object { Test-Path -LiteralPath (Join-Path $repository $_) })
    if ($conflicts.Count -gt 0) {
        Publish-Result -State 'CONFLICT' -Reason 'UNMANAGED_PIPELINE_FILES_PRESENT' -Files $conflicts -ExitCode 2
    }

    $isNew = -not (Test-EngineeringHasHead -Repository $repository)
    $previewState = if ($isNew) { 'PREVIEW_NEW' } else { 'PREVIEW_EXISTING' }
    $authorized = ($isNew -and $AuthorizeNew) -or ((-not $isNew) -and $AuthorizeExisting)
    if (-not $Apply -or -not $authorized) {
        $reason = if (-not $Apply) { 'APPLY_NOT_REQUESTED' } else { 'AUTHORITY_REQUIRED' }
        Publish-Result -State $previewState -Reason $reason -Files @($desired.Keys + '.engineering/pipeline.json')
    }

    $created = [Collections.Generic.List[string]]::new()
    try {
        foreach ($entry in $desired.GetEnumerator()) {
            $target = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath ([string]$entry.Key)
            Write-EngineeringFileAtomic -Path $target -Content ([string]$entry.Value)
            $created.Add($target)
        }

        $managedFiles = foreach ($relative in $desired.Keys) {
            $path = Join-Path $repository $relative
            [ordered]@{ path = [string]$relative; sha256 = Get-EngineeringSha256 $path }
        }
        $projectFiles = @(
            [ordered]@{ role = 'verification'; path = $VerificationAdapter.Replace('\', '/'); sha256 = Get-EngineeringSha256 $verificationPath },
            [ordered]@{ role = 'packaging'; path = $PackagingAdapter.Replace('\', '/'); sha256 = Get-EngineeringSha256 $packagingPath }
        )
        $marker = [ordered]@{
            schemaVersion = 1
            toolingVersion = $script:EngineeringToolingVersion
            profile = $Profile
            runner = $script:EngineeringProfileRunners[$Profile]
            automationRef = $AutomationRef
            verificationAdapter = $VerificationAdapter.Replace('\', '/')
            packagingAdapter = $PackagingAdapter.Replace('\', '/')
            artifactRoot = '.engineering/artifacts'
            managedFiles = @($managedFiles)
            projectFiles = @($projectFiles)
        }
        $markerPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath '.engineering/pipeline.json'
        $markerText = ($marker | ConvertTo-Json -Depth 12) + "`n"
        Write-EngineeringFileAtomic -Path $markerPath -Content $markerText
        $created.Add($markerPath)
        Publish-Result -State 'APPLIED' -Reason 'LOCAL_BASELINE_ENROLLED' -Files @($desired.Keys + '.engineering/pipeline.json')
    }
    catch {
        foreach ($path in @($created) | Sort-Object Length -Descending) {
            if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
        }
        throw
    }
}
catch {
    $reason = ($_.Exception.Message -split "`r?`n")[0]
    Publish-Result -State 'UNSUPPORTED' -Reason $reason -ExitCode 4
}
