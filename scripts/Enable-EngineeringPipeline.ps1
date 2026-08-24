[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TargetPath,
    [ValidateSet('exclusive', 'coexist')][string]$WorkflowMode = 'exclusive',
    [Parameter(Mandatory)][ValidateSet('powershell', 'node', 'python')][string]$Profile,
    [Parameter(Mandatory)][string]$VerificationAdapter,
    [string]$PackagingAdapter = '.engineering/ci/package.ps1',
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

function New-EngineeringMarkerText {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][ValidateSet('exclusive', 'coexist')][string]$WorkflowMode,
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$AutomationRef,
        [Parameter(Mandatory)][string]$VerificationAdapter,
        [AllowNull()][string]$PackagingAdapter,
        [Parameter(Mandatory)][System.Collections.IDictionary]$DesiredManagedFiles
    )
    $managedFiles = foreach ($inventoryEntry in @(Get-EngineeringManagedInventory -WorkflowMode $WorkflowMode)) {
        $relative = [string]$inventoryEntry.Path
        if ([string]$inventoryEntry.HashMode -ne 'text-lf') { throw 'MANAGED_HASH_MODE_UNSUPPORTED' }
        [ordered]@{
            role = [string]$inventoryEntry.Role
            path = $relative
            hashMode = [string]$inventoryEntry.HashMode
            sha256 = Get-EngineeringTextSha256 -Text ([string]$DesiredManagedFiles[$relative])
        }
    }
    $verificationPath = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $VerificationAdapter -MustExist
    $verificationHash = Get-EngineeringFileHashRecord -Path $verificationPath -HashMode 'text-lf'
    $projectFiles = @(
        [ordered]@{ role = 'verification'; path = $VerificationAdapter; hashMode = $verificationHash.HashMode; sha256 = $verificationHash.Sha256 }
    )
    if ($WorkflowMode -eq 'exclusive') {
        $packagingPath = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $PackagingAdapter -MustExist
        $packagingHash = Get-EngineeringFileHashRecord -Path $packagingPath -HashMode 'text-lf'
        $projectFiles += [ordered]@{ role = 'packaging'; path = $PackagingAdapter; hashMode = $packagingHash.HashMode; sha256 = $packagingHash.Sha256 }
    }
    $marker = [ordered]@{
        schemaVersion = 1
        toolingVersion = $script:EngineeringToolingVersion
        workflowMode = $WorkflowMode
        profile = $Profile
        runner = $script:EngineeringProfileRunners[$Profile]
        automationRef = $AutomationRef
        verificationAdapter = $VerificationAdapter
        packagingAdapter = $PackagingAdapter
        artifactRoot = '.engineering/artifacts'
        managedFiles = @($managedFiles)
        projectFiles = @($projectFiles)
    }
    return ($marker | ConvertTo-Json -Depth 12) + "`n"
}

function Write-EngineeringExistingFileAtomic {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][byte[]]$Bytes,
        [Parameter(Mandatory)][string]$ExpectedCurrentSha256,
        [Parameter(Mandatory)][ref]$ReplacementAttempted
    )
    $ReplacementAttempted.Value = $false
    $target = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $RelativePath -MustExist
    if ((Get-EngineeringSha256 -Path $target) -cne $ExpectedCurrentSha256) { throw 'MANAGED_CONCURRENT_CHANGE' }
    $parent = Split-Path -Parent $target
    Assert-EngineeringNoReparseChain -Root $Repository -Path $parent
    $pending = Join-Path $parent ('.engineering-update-' + [guid]::NewGuid().ToString('N'))
    try {
        $stream = [IO.FileStream]::new($pending, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $stream.Write($Bytes, 0, $Bytes.Length)
            $stream.Flush($true)
        }
        finally { $stream.Dispose() }
        $pendingRelative = [IO.Path]::GetRelativePath($Repository, $pending).Replace('\', '/')
        $null = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $pendingRelative -MustExist
        $target = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $RelativePath -MustExist
        if ((Get-EngineeringSha256 -Path $target) -cne $ExpectedCurrentSha256) { throw 'MANAGED_CONCURRENT_CHANGE' }
        $ReplacementAttempted.Value = $true
        [IO.File]::Move($pending, $target, $true)
        $desiredSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
        if ((Get-EngineeringSha256 -Path $target) -cne $desiredSha) { throw 'MANAGED_UPDATE_READBACK_FAILED' }
        return $desiredSha
    }
    finally {
        Remove-EngineeringPendingFileSafely -Repository $Repository -Path $pending
    }
}

function New-EngineeringManagedUpdatePlan {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][System.Collections.IDictionary]$DesiredManagedFiles,
        [Parameter(Mandatory)][string]$MarkerText
    )
    $documents = [ordered]@{}
    foreach ($entry in $DesiredManagedFiles.GetEnumerator()) { $documents[[string]$entry.Key] = [string]$entry.Value }
    $documents['.engineering/pipeline.json'] = $MarkerText
    $plans = [Collections.Generic.List[object]]::new()
    foreach ($entry in $documents.GetEnumerator()) {
        $relative = [string]$entry.Key
        $target = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $relative -MustExist
        $originalBytes = [IO.File]::ReadAllBytes($target)
        $desiredBytes = [Text.UTF8Encoding]::new($false).GetBytes([string]$entry.Value)
        $originalSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($originalBytes)).ToLowerInvariant()
        $desiredSha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($desiredBytes)).ToLowerInvariant()
        $originalTextSha = Get-EngineeringTextSha256 -Text ([IO.File]::ReadAllText($target))
        $desiredTextSha = Get-EngineeringTextSha256 -Text ([string]$entry.Value)
        if ($originalTextSha -cne $desiredTextSha) {
            $plans.Add([pscustomobject]@{
                RelativePath = $relative
                OriginalBytes = $originalBytes
                OriginalSha256 = $originalSha
                DesiredBytes = $desiredBytes
                DesiredSha256 = $desiredSha
            })
        }
    }
    return $plans.ToArray()
}

function Invoke-EngineeringManagedUpdate {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][object[]]$Plans,
        [Parameter(Mandatory)][ValidateSet('exclusive', 'coexist')][string]$WorkflowMode,
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$AutomationRef,
        [Parameter(Mandatory)][string]$VerificationAdapter,
        [AllowNull()][string]$PackagingAdapter
    )
    $applied = [Collections.Generic.List[object]]::new()
    try {
        foreach ($plan in @($Plans)) {
            $replacementAttempted = $false
            try {
                $null = Write-EngineeringExistingFileAtomic -Repository $Repository -RelativePath $plan.RelativePath -Bytes $plan.DesiredBytes -ExpectedCurrentSha256 $plan.OriginalSha256 -ReplacementAttempted ([ref]$replacementAttempted)
            }
            finally {
                if ($replacementAttempted) { $applied.Add($plan) }
            }
        }
        $readback = Get-EngineeringEnrollmentResult -Repository $Repository
        if ($readback.State -ne 'CURRENT' -or
            [string]$readback.Marker.workflowMode -cne $WorkflowMode -or
            [string]$readback.Marker.profile -cne $Profile -or
            [string]$readback.Marker.automationRef -cne $AutomationRef -or
            [string]$readback.Marker.verificationAdapter -cne $VerificationAdapter -or
            [string]$readback.Marker.packagingAdapter -cne [string]$PackagingAdapter) {
            throw 'MANAGED_UPDATE_READBACK_FAILED'
        }
    }
    catch {
        $failureReason = ConvertTo-EngineeringPublicReason -Message $_.Exception.Message
        $rollbackFailed = $false
        for ($index = $applied.Count - 1; $index -ge 0; $index--) {
            $plan = $applied[$index]
            try {
                $currentSha = Get-EngineeringSha256 -Path (Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $plan.RelativePath -MustExist)
                if ($currentSha -ceq $plan.OriginalSha256) { continue }
                if ($currentSha -cne $plan.DesiredSha256) { $rollbackFailed = $true; continue }
                $restoreAttempted = $false
                $null = Write-EngineeringExistingFileAtomic -Repository $Repository -RelativePath $plan.RelativePath -Bytes $plan.OriginalBytes -ExpectedCurrentSha256 $plan.DesiredSha256 -ReplacementAttempted ([ref]$restoreAttempted)
                if ((Get-EngineeringSha256 -Path (Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $plan.RelativePath -MustExist)) -cne $plan.OriginalSha256) {
                    $rollbackFailed = $true
                }
            }
            catch { $rollbackFailed = $true }
        }
        if ($rollbackFailed) { throw 'MANAGED_UPDATE_ROLLBACK_FAILED' }
        if ($failureReason -eq 'MANAGED_CONCURRENT_CHANGE') { throw $failureReason }
        throw 'MANAGED_UPDATE_FAILED_RECOVERED'
    }
}

try {
    $repository = Resolve-EngineeringRepository -TargetPath $TargetPath
    $canonicalWorkflowMode = $WorkflowMode.ToLowerInvariant()
    $canonicalProfile = $Profile.ToLowerInvariant()
    $canonicalVerificationAdapter = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $VerificationAdapter
    $canonicalPackagingAdapter = $null
    if ($canonicalWorkflowMode -eq 'exclusive') {
        $canonicalPackagingAdapter = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $PackagingAdapter
    }
    $verificationPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $canonicalVerificationAdapter -MustExist
    if ([IO.Path]::GetExtension($verificationPath) -ne '.ps1') { throw 'ADAPTER_EXTENSION_UNSUPPORTED' }
    if ($canonicalWorkflowMode -eq 'exclusive') {
        $packagingPath = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $canonicalPackagingAdapter -MustExist
        if ([IO.Path]::GetExtension($packagingPath) -ne '.ps1') { throw 'ADAPTER_EXTENSION_UNSUPPORTED' }
        if ($canonicalVerificationAdapter -eq $canonicalPackagingAdapter) { throw 'ADAPTER_PATHS_MUST_DIFFER' }
    }

    $desired = Get-EngineeringDesiredManagedFiles -Profile $canonicalProfile -AutomationRef $AutomationRef -WorkflowMode $canonicalWorkflowMode

    $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
    if ($enrollment.State -eq 'CURRENT') {
        $marker = $enrollment.Marker
        $markerWorkflowMode = if (@($marker.PSObject.Properties.Name) -contains 'workflowMode') { [string]$marker.workflowMode } else { 'exclusive' }
        if ($markerWorkflowMode -cne $canonicalWorkflowMode) {
            Publish-Result -State 'UNSUPPORTED' -Reason 'WORKFLOW_MODE_CHANGE_NOT_SUPPORTED' -ExitCode 4
        }
        if ($markerWorkflowMode -ceq $canonicalWorkflowMode -and
            [string]$marker.profile -ceq $canonicalProfile -and
            [string]$marker.automationRef -ceq $AutomationRef -and
            [string]$marker.verificationAdapter -ceq $canonicalVerificationAdapter -and
            [string]$marker.packagingAdapter -ceq [string]$canonicalPackagingAdapter) {
            Publish-Result -State 'ENROLLMENT_CURRENT' -Reason 'ZERO_DIFF'
        }
        $markerText = New-EngineeringMarkerText -Repository $repository -WorkflowMode $canonicalWorkflowMode -Profile $canonicalProfile -AutomationRef $AutomationRef -VerificationAdapter $canonicalVerificationAdapter -PackagingAdapter $canonicalPackagingAdapter -DesiredManagedFiles $desired
        $updatePlan = @(New-EngineeringManagedUpdatePlan -Repository $repository -DesiredManagedFiles $desired -MarkerText $markerText)
        $updateFiles = @($updatePlan | ForEach-Object RelativePath)
        if (-not $Apply -or -not $AuthorizeExisting) {
            Publish-Result -State 'REPAIR_PREVIEW' -Reason 'REQUESTED_CONFIGURATION_MISMATCH' -Files $updateFiles
        }
        Invoke-EngineeringManagedUpdate -Repository $repository -Plans $updatePlan -WorkflowMode $canonicalWorkflowMode -Profile $canonicalProfile -AutomationRef $AutomationRef -VerificationAdapter $canonicalVerificationAdapter -PackagingAdapter $canonicalPackagingAdapter
        Publish-Result -State 'APPLIED' -Reason 'EXISTING_BASELINE_UPDATED' -Files $updateFiles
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

        $markerText = New-EngineeringMarkerText -Repository $repository -WorkflowMode $canonicalWorkflowMode -Profile $canonicalProfile -AutomationRef $AutomationRef -VerificationAdapter $canonicalVerificationAdapter -PackagingAdapter $canonicalPackagingAdapter -DesiredManagedFiles $desired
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
