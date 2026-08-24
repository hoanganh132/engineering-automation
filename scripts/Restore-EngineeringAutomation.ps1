[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ManifestPath,
    [Parameter(Mandatory)][string]$ExpectedManifestSha,
    [switch]$Apply,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'EngineeringInstallation.Common.ps1')

function Write-RestoreResult {
    param([System.Collections.IDictionary]$Result)
    if ($Json) { Write-Output ($Result | ConvertTo-Json -Compress -Depth 10) }
    else { Write-Output $Result }
}

function Stop-Restore {
    param([string]$RuleId, [int]$ExitCode = 2)
    Write-RestoreResult ([ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId })
    exit $ExitCode
}

function Save-CurrentInstallationState {
    param([string]$Id, [string]$Target, [string]$SnapshotRoot)
    if (-not (Test-Path -LiteralPath $Target)) {
        return [pscustomobject]@{ id = $Id; state = 'missing'; source = $null; digest = $null }
    }
    $item = Get-Item -LiteralPath $Target -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
    if ($item.PSIsContainer) {
        $source = Join-Path $SnapshotRoot $Id
        Copy-InstallationTree -Source $Target -Destination $source
        $targetDigest = Get-InstallationTreeDigest $Target
        $snapshotDigest = Get-InstallationTreeDigest $source
        if ($targetDigest -ne $snapshotDigest) { throw 'RECOVERY_SNAPSHOT_READBACK_FAILED' }
        return [pscustomobject]@{ id = $Id; state = 'directory'; source = $source; digest = $snapshotDigest }
    }
    $source = Join-Path $SnapshotRoot ($Id + '.bin')
    [IO.File]::WriteAllBytes($source, [IO.File]::ReadAllBytes($Target))
    $targetDigest = Get-InstallationSha256 $Target
    $snapshotDigest = Get-InstallationSha256 $source
    if ($targetDigest -ne $snapshotDigest) { throw 'RECOVERY_SNAPSHOT_READBACK_FAILED' }
    return [pscustomobject]@{ id = $Id; state = 'file'; source = $source; digest = $snapshotDigest }
}

function Test-InstallationStateMatches {
    param($State, [string]$Target, [string]$AllowedRoot)
    try {
        [void](Assert-PathUnderRoot -Path $Target -Root $AllowedRoot)
        Assert-NoReparseChain -Path $Target -StopRoot $AllowedRoot
        switch ([string]$State.state) {
            'missing' { return -not (Test-Path -LiteralPath $Target) }
            'file' {
                return (Test-Path -LiteralPath $Target -PathType Leaf) -and
                    (Get-InstallationSha256 $Target) -eq [string]$State.digest
            }
            'directory' {
                return (Test-Path -LiteralPath $Target -PathType Container) -and
                    (Get-InstallationTreeDigest $Target) -eq [string]$State.digest
            }
        }
    }
    catch { return $false }
    return $false
}

function Set-InstallationState {
    param($State, [string]$Target, [string]$AllowedRoot)
    Remove-InstallationTarget -Path $Target -AllowedRoot $AllowedRoot
    switch ([string]$State.state) {
        'missing' { }
        'file' {
            Write-AtomicInstallationBytes -Path $Target -Bytes ([IO.File]::ReadAllBytes([string]$State.source)) -AllowedRoot $AllowedRoot
        }
        'directory' {
            New-Item -ItemType Directory -Path (Split-Path -Parent $Target) -Force | Out-Null
            Assert-NoReparseChain -Path (Split-Path -Parent $Target) -StopRoot $AllowedRoot
            Copy-InstallationTree -Source ([string]$State.source) -Destination $Target
        }
        default { throw 'ROLLBACK_STATE_INVALID' }
    }
    if (-not (Test-InstallationStateMatches -State $State -Target $Target -AllowedRoot $AllowedRoot)) {
        throw 'ROLLBACK_READBACK_FAILED'
    }
}

try {
    if ($ExpectedManifestSha -notmatch '^[0-9a-fA-F]{64}$') { Stop-Restore -RuleId 'EXPECTED_DIGEST_INVALID' }
    $manifestFull = [IO.Path]::GetFullPath($ManifestPath)
    if (-not (Test-Path -LiteralPath $manifestFull -PathType Leaf)) { Stop-Restore -RuleId 'ROLLBACK_MANIFEST_MISSING' }
    $item = Get-Item -LiteralPath $manifestFull -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { Stop-Restore -RuleId 'ROLLBACK_MANIFEST_LINK_REJECTED' }
    if ((Get-InstallationSha256 $manifestFull) -ne $ExpectedManifestSha.ToLowerInvariant()) { Stop-Restore -RuleId 'ROLLBACK_MANIFEST_HASH_MISMATCH' }
    try { $manifest = Get-Content -LiteralPath $manifestFull -Raw | ConvertFrom-Json -ErrorAction Stop }
    catch { Stop-Restore -RuleId 'ROLLBACK_MANIFEST_INVALID' }
    if ($manifest.schemaVersion -ne 1) { Stop-Restore -RuleId 'ROLLBACK_MANIFEST_INVALID' }

    $userRoot = [IO.Path]::GetFullPath([string]$manifest.userProfileRoot)
    $localRoot = [IO.Path]::GetFullPath([string]$manifest.localAppDataRoot)
    if (-not (Test-Path -LiteralPath $userRoot -PathType Container) -or -not (Test-Path -LiteralPath $localRoot -PathType Container)) {
        Stop-Restore -RuleId 'ROLLBACK_ROOT_MISSING'
    }
    $expectedTargets = [ordered]@{
        runtime = Join-Path $localRoot 'Engineering-Automation'
        'claude-skill' = Join-Path $userRoot '.claude/skills/engineering-project-bootstrap'
        'codex-skill' = Join-Path $userRoot '.agents/skills/engineering-project-bootstrap'
        'claude-rules' = Join-Path $userRoot '.claude/CLAUDE.md'
        'codex-rules' = Join-Path $userRoot '.codex/AGENTS.md'
        'claude-settings' = Join-Path $userRoot '.claude/settings.json'
    }
    $legacyCodexHooks = Join-Path $userRoot '.codex/hooks.json'
    $rows = @($manifest.targets)
    if ($rows.Count -eq ($expectedTargets.Count + 1) -and @($rows.id) -contains 'codex-hooks') {
        $expectedTargets['codex-hooks'] = $legacyCodexHooks
    }
    if ($rows.Count -ne $expectedTargets.Count) { Stop-Restore -RuleId 'ROLLBACK_TARGETS_INVALID' }
    $backupRoot = Split-Path -Parent $manifestFull
    $backupParent = Join-Path $localRoot 'Engineering-Automation-Backups'
    [void](Assert-PathUnderRoot -Path $backupRoot -Root $backupParent)
    Assert-NoReparseChain -Path $backupRoot -StopRoot $localRoot
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        $id = [string]$row.id
        if (-not $expectedTargets.Contains($id) -or -not $seen.Add($id)) { Stop-Restore -RuleId 'ROLLBACK_TARGETS_INVALID' }
        $expectedPath = [IO.Path]::GetFullPath([string]$expectedTargets[$id])
        if ([IO.Path]::GetFullPath([string]$row.path) -ne $expectedPath) { Stop-Restore -RuleId 'ROLLBACK_TARGETS_INVALID' }
        if ([string]$row.priorState -notin @('missing', 'file', 'directory')) { Stop-Restore -RuleId 'ROLLBACK_TARGETS_INVALID' }
        if ([string]$row.priorState -ne 'missing') {
            $backupRelative = [string]$row.backup
            $backupDigest = [string]$row.backupDigest
            if ($backupRelative -notmatch '^snapshots/[A-Za-z0-9.-]+$') { Stop-Restore -RuleId 'ROLLBACK_BACKUP_INVALID' }
            if ($backupDigest -notmatch '^[0-9a-f]{64}$') { Stop-Restore -RuleId 'ROLLBACK_BACKUP_INVALID' }
            $backupPath = [IO.Path]::GetFullPath((Join-Path $backupRoot $backupRelative.Replace('/', [IO.Path]::DirectorySeparatorChar)))
            [void](Assert-PathUnderRoot -Path $backupPath -Root $backupRoot)
            Assert-NoReparseChain -Path $backupPath -StopRoot $backupRoot
            if ([string]$row.priorState -eq 'file' -and -not (Test-Path -LiteralPath $backupPath -PathType Leaf)) { Stop-Restore -RuleId 'ROLLBACK_BACKUP_MISSING' }
            if ([string]$row.priorState -eq 'directory' -and -not (Test-Path -LiteralPath $backupPath -PathType Container)) { Stop-Restore -RuleId 'ROLLBACK_BACKUP_MISSING' }
            $actualDigest = if ([string]$row.priorState -eq 'directory') { Get-InstallationTreeDigest $backupPath } else { Get-InstallationSha256 $backupPath }
            if ($actualDigest -ne $backupDigest) { Stop-Restore -RuleId 'ROLLBACK_BACKUP_DIGEST_MISMATCH' }
        }
        elseif ($null -ne $row.backup -or $null -ne $row.backupDigest) {
            Stop-Restore -RuleId 'ROLLBACK_BACKUP_INVALID'
        }
    }
    $cleanupRows = @($manifest.cleanupDirectories)
    foreach ($directory in $cleanupRows) {
        $path = [IO.Path]::GetFullPath([string]$directory)
        $allowed = if ($path.StartsWith($localRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $localRoot } else { $userRoot }
        [void](Assert-PathUnderRoot -Path $path -Root $allowed)
        Assert-NoReparseChain -Path $path -StopRoot $allowed
    }
    if (-not $Apply) {
        Write-RestoreResult ([ordered]@{ schemaVersion = 1; state = 'ROLLBACK_PREVIEW'; targetCount = $rows.Count })
        exit 0
    }

    $stageParent = Join-Path $localRoot 'Engineering-Automation-Restore-Staging'
    [void](Assert-PathUnderRoot -Path $stageParent -Root $localRoot)
    Assert-NoReparseChain -Path $stageParent -StopRoot $localRoot
    New-Item -ItemType Directory -Path $stageParent -Force | Out-Null
    Assert-NoReparseChain -Path $stageParent -StopRoot $localRoot
    $stageRoot = Join-Path $stageParent ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null
    Assert-NoReparseChain -Path $stageRoot -StopRoot $localRoot
    try {
        $desiredRoot = Join-Path $stageRoot 'desired'
        $currentRoot = Join-Path $stageRoot 'current'
        New-Item -ItemType Directory -Path $desiredRoot, $currentRoot -Force | Out-Null
        $desiredStates = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($row in $rows) {
            $id = [string]$row.id
            $state = [string]$row.priorState
            $source = $null
            if ($state -ne 'missing') {
                $backupSource = Join-Path $backupRoot ([string]$row.backup).Replace('/', [IO.Path]::DirectorySeparatorChar)
                $stagedName = if ($state -eq 'file') { $id + '.bin' } else { $id }
                $source = Join-Path $desiredRoot $stagedName
                if ($state -eq 'file') { [IO.File]::WriteAllBytes($source, [IO.File]::ReadAllBytes($backupSource)) }
                else { Copy-InstallationTree -Source $backupSource -Destination $source }
                $stagedDigest = if ($state -eq 'file') { Get-InstallationSha256 $source } else { Get-InstallationTreeDigest $source }
                if ($stagedDigest -ne [string]$row.backupDigest) { throw 'ROLLBACK_STAGING_READBACK_FAILED' }
            }
            $desiredStates.Add($id, [pscustomobject]@{ id = $id; state = $state; source = $source; digest = [string]$row.backupDigest })
        }

        $currentStates = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($row in $rows) {
            $id = [string]$row.id
            $target = [string]$expectedTargets[$id]
            $currentStates.Add($id, (Save-CurrentInstallationState -Id $id -Target $target -SnapshotRoot $currentRoot))
        }

        $changed = [Collections.Generic.List[string]]::new()
        try {
            foreach ($row in $rows) {
                $id = [string]$row.id
                $target = [string]$expectedTargets[$id]
                $allowed = if ($target.StartsWith($localRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $localRoot } else { $userRoot }
                $changed.Add($id)
                Set-InstallationState -State $desiredStates[$id] -Target $target -AllowedRoot $allowed
            }
            foreach ($directory in @($cleanupRows | Sort-Object { ([string]$_).Length } -Descending)) {
                $path = [IO.Path]::GetFullPath([string]$directory)
                $allowed = if ($path.StartsWith($localRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $localRoot } else { $userRoot }
                Assert-NoReparseChain -Path $path -StopRoot $allowed
                if ((Test-Path -LiteralPath $path -PathType Container) -and @(Get-ChildItem -LiteralPath $path -Force).Count -eq 0) {
                    Remove-Item -LiteralPath $path -Force
                }
            }
        }
        catch {
            Write-Verbose ("Rollback apply failure before recovery: {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace)
            $recoveryFailed = $false
            $changedIds = $changed.ToArray()
            [array]::Reverse($changedIds)
            foreach ($id in $changedIds) {
                $target = [string]$expectedTargets[$id]
                $allowed = if ($target.StartsWith($localRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $localRoot } else { $userRoot }
                if (Test-InstallationStateMatches -State $currentStates[$id] -Target $target -AllowedRoot $allowed) { continue }
                try { Set-InstallationState -State $currentStates[$id] -Target $target -AllowedRoot $allowed }
                catch { $recoveryFailed = $true }
            }
            if ($recoveryFailed) { throw 'ROLLBACK_RECOVERY_FAILED' }
            throw 'ROLLBACK_APPLY_FAILED_RECOVERED'
        }
    }
    finally {
        if (Test-Path -LiteralPath $stageRoot) {
            try { Remove-InstallationTarget -Path $stageRoot -AllowedRoot $localRoot }
            catch { Write-Verbose 'Restore staging cleanup was rejected.' }
        }
        if ((Test-Path -LiteralPath $stageParent -PathType Container) -and @(Get-ChildItem -LiteralPath $stageParent -Force).Count -eq 0) {
            try {
                Assert-NoReparseChain -Path $stageParent -StopRoot $localRoot
                Remove-Item -LiteralPath $stageParent -Force
            }
            catch { Write-Verbose 'Restore staging parent cleanup was rejected.' }
        }
    }
    Write-RestoreResult ([ordered]@{ schemaVersion = 1; state = 'ROLLED_BACK'; targetCount = $rows.Count })
    exit 0
}
catch {
    Write-Verbose ("Restore failure: {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace)
    $rule = ($_.Exception.Message -split "`r?`n")[0]
    if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'ROLLBACK_FAILED' }
    Stop-Restore -RuleId $rule
}
