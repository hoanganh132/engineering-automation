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
    $canonicalProfile = $Profile.ToLowerInvariant()
    $canonicalVerificationAdapter = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $VerificationAdapter
    $canonicalPackagingAdapter = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $PackagingAdapter
    $verificationPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $canonicalVerificationAdapter -MustExist
    $packagingPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $canonicalPackagingAdapter -MustExist
    if ([IO.Path]::GetExtension($verificationPath) -ne '.ps1' -or [IO.Path]::GetExtension($packagingPath) -ne '.ps1') { throw 'ADAPTER_EXTENSION_UNSUPPORTED' }
    if ($canonicalVerificationAdapter -eq $canonicalPackagingAdapter) { throw 'ADAPTER_PATHS_MUST_DIFFER' }

    $desired = Get-EngineeringDesiredManagedFiles -Profile $canonicalProfile -AutomationRef $AutomationRef

    $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
    if ($enrollment.State -eq 'CURRENT') {
        $marker = $enrollment.Marker
        if ([string]$marker.profile -ceq $canonicalProfile -and
            [string]$marker.automationRef -ceq $AutomationRef -and
            [string]$marker.verificationAdapter -ceq $canonicalVerificationAdapter -and
            [string]$marker.packagingAdapter -ceq $canonicalPackagingAdapter) {
            Publish-Result -State 'ENROLLMENT_CURRENT' -Reason 'ZERO_DIFF'
        }
        Publish-Result -State 'REPAIR_PREVIEW' -Reason 'REQUESTED_CONFIGURATION_MISMATCH'
    }
    if ($enrollment.State -eq 'STALE' -or $enrollment.State -eq 'UNSUPPORTED') {
        Publish-Result -State 'REPAIR_PREVIEW' -Reason $enrollment.Reason
    }

    $conflicts = @(
        foreach ($relative in $desired.Keys) {
            $candidate = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath ([string]$relative)
            if (Test-Path -LiteralPath $candidate) { [string]$relative }
        }
    )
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

    $createdFiles = [Collections.Generic.List[string]]::new()
    $createdDirectories = [Collections.Generic.List[string]]::new()
    try {
        foreach ($entry in $desired.GetEnumerator()) {
            Write-EngineeringFileAtomic -Repository $repository -RelativePath ([string]$entry.Key) -Content ([string]$entry.Value) -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories
        }

        $managedFiles = foreach ($inventoryEntry in $script:EngineeringManagedInventory) {
            $relative = [string]$inventoryEntry.Path
            $path = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $relative -MustExist
            $hash = Get-EngineeringFileHashRecord -Path $path -HashMode ([string]$inventoryEntry.HashMode)
            [ordered]@{
                role = [string]$inventoryEntry.Role
                path = $relative
                hashMode = $hash.HashMode
                sha256 = $hash.Sha256
            }
        }
        $verificationHash = Get-EngineeringFileHashRecord -Path $verificationPath -HashMode 'text-lf'
        $packagingHash = Get-EngineeringFileHashRecord -Path $packagingPath -HashMode 'text-lf'
        $projectFiles = @(
            [ordered]@{ role = 'verification'; path = $canonicalVerificationAdapter; hashMode = $verificationHash.HashMode; sha256 = $verificationHash.Sha256 },
            [ordered]@{ role = 'packaging'; path = $canonicalPackagingAdapter; hashMode = $packagingHash.HashMode; sha256 = $packagingHash.Sha256 }
        )
        $marker = [ordered]@{
            schemaVersion = 1
            toolingVersion = $script:EngineeringToolingVersion
            profile = $canonicalProfile
            runner = $script:EngineeringProfileRunners[$canonicalProfile]
            automationRef = $AutomationRef
            verificationAdapter = $canonicalVerificationAdapter
            packagingAdapter = $canonicalPackagingAdapter
            artifactRoot = '.engineering/artifacts'
            managedFiles = @($managedFiles)
            projectFiles = @($projectFiles)
        }
        $markerText = ($marker | ConvertTo-Json -Depth 12) + "`n"
        Write-EngineeringFileAtomic -Repository $repository -RelativePath '.engineering/pipeline.json' -Content $markerText -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories
        Publish-Result -State 'APPLIED' -Reason 'LOCAL_BASELINE_ENROLLED' -Files @($desired.Keys + '.engineering/pipeline.json')
    }
    catch {
        Undo-EngineeringCreatedPaths -Repository $repository -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories
        throw
    }
}
catch {
    $reason = ConvertTo-EngineeringPublicReason -Message $_.Exception.Message
    Publish-Result -State 'UNSUPPORTED' -Reason $reason -ExitCode 4
}
