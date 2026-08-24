[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Detect', 'Preview', 'Apply', 'SessionFacts', 'Verify')][string]$Mode,
    [string]$TargetPath = '.',
    [ValidateSet('exclusive', 'coexist')][string]$WorkflowMode = 'exclusive',
    [string]$Profile = 'powershell',
    [string]$VerificationAdapter = '.engineering/ci/verify.ps1',
    [AllowEmptyString()][string]$PackagingAdapter = '',
    [string]$UserProfileRoot = $env:USERPROFILE,
    [Parameter(Mandatory)][string]$ExpectedLauncherSha,
    [Parameter(Mandatory)][string]$ManifestPath,
    [Parameter(Mandatory)][string]$ExpectedManifestSha,
    [switch]$AuthorizeNew,
    [switch]$AuthorizeExisting,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-LauncherResult {
    param([hashtable]$Result)
    if ($Json) { Write-Output ($Result | ConvertTo-Json -Compress -Depth 12) }
    else { Write-Output $Result }
}

function Stop-Launcher {
    param([string]$RuleId, [int]$ExitCode = 2)
    Write-LauncherResult ([ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId })
    exit $ExitCode
}

function Test-SafeRuntimeFile {
    param([string]$Root, [string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath) -or
        $RelativePath -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or
        $RelativePath.Contains('\') -or
        $RelativePath.StartsWith('/') -or
        $RelativePath -match '(^|/)\.\.(/|$)') {
        throw 'RUNTIME_PATH_INVALID'
    }
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $candidate = [IO.Path]::GetFullPath((Join-Path $rootFull $RelativePath.Replace('/', [IO.Path]::DirectorySeparatorChar)))
    if (-not $candidate.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'RUNTIME_PATH_INVALID'
    }
    $cursor = $candidate
    while ($cursor.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'RUNTIME_LINK_REJECTED' }
        }
        if ($cursor -eq $rootFull) { break }
        $cursor = Split-Path -Parent $cursor
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { throw 'RUNTIME_FILE_MISSING' }
    return $candidate
}

function Test-PinnedSkillDirectory {
    param([string]$Root, [object[]]$ExpectedFiles)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw 'SKILL_INSTALLATION_INVALID' }
    $rootItem = Get-Item -LiteralPath $Root -Force
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'SKILL_INSTALLATION_INVALID' }
    $actualFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -Force -File)
    if ($actualFiles.Count -ne $ExpectedFiles.Count) { throw 'SKILL_INSTALLATION_INVALID' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $ExpectedFiles) {
        $relative = [string]$row.path
        $sha = [string]$row.sha256
        if (-not $seen.Add($relative) -or $sha -notmatch '^[0-9a-f]{64}$') { throw 'SKILL_INVENTORY_INVALID' }
        try { $path = Test-SafeRuntimeFile -Root $Root -RelativePath $relative }
        catch { throw 'SKILL_INSTALLATION_INVALID' }
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha) { throw 'SKILL_INSTALLATION_INVALID' }
    }
}

try {
    if ($ExpectedLauncherSha -notmatch '^[0-9a-fA-F]{64}$' -or $ExpectedManifestSha -notmatch '^[0-9a-fA-F]{64}$') {
        Stop-Launcher -RuleId 'EXPECTED_DIGEST_INVALID'
    }
    $launcherItem = Get-Item -LiteralPath $PSCommandPath -Force
    if ($launcherItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { Stop-Launcher -RuleId 'LAUNCHER_LINK_REJECTED' }
    $actualLauncherSha = (Get-FileHash -LiteralPath $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualLauncherSha -ne $ExpectedLauncherSha.ToLowerInvariant()) { Stop-Launcher -RuleId 'LAUNCHER_HASH_MISMATCH' }

    $manifestFull = [IO.Path]::GetFullPath($ManifestPath)
    if (-not (Test-Path -LiteralPath $manifestFull -PathType Leaf)) { Stop-Launcher -RuleId 'RUNTIME_MANIFEST_MISSING' }
    $manifestItem = Get-Item -LiteralPath $manifestFull -Force
    if ($manifestItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { Stop-Launcher -RuleId 'RUNTIME_MANIFEST_LINK_REJECTED' }
    $actualManifestSha = (Get-FileHash -LiteralPath $manifestFull -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualManifestSha -ne $ExpectedManifestSha.ToLowerInvariant()) { Stop-Launcher -RuleId 'MANIFEST_HASH_MISMATCH' }
    try { $manifest = Get-Content -LiteralPath $manifestFull -Raw | ConvertFrom-Json -ErrorAction Stop }
    catch { Stop-Launcher -RuleId 'RUNTIME_MANIFEST_INVALID' }
    if ($manifest.schemaVersion -ne 1 -or [string]::IsNullOrWhiteSpace([string]$manifest.entrypoint)) {
        Stop-Launcher -RuleId 'RUNTIME_MANIFEST_INVALID'
    }
    $automationRef = [string]$manifest.automationRef
    if ($automationRef -notmatch '^[0-9a-f]{40}$') { Stop-Launcher -RuleId 'AUTOMATION_REF_INVALID' }
    $rows = @($manifest.files)
    if ($rows.Count -lt 1 -or $rows.Count -gt 64) { Stop-Launcher -RuleId 'RUNTIME_MANIFEST_INVALID' }
    $runtimeRoot = Split-Path -Parent $manifestFull
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $entrypointFull = $null
    foreach ($row in $rows) {
        $relative = [string]$row.path
        $sha = [string]$row.sha256
        if (-not $seen.Add($relative) -or $sha -notmatch '^[0-9a-fA-F]{64}$') { Stop-Launcher -RuleId 'RUNTIME_MANIFEST_INVALID' }
        try { $fullPath = Test-SafeRuntimeFile -Root $runtimeRoot -RelativePath $relative }
        catch {
            $rule = ($_.Exception.Message -split "`r?`n")[0]
            if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'RUNTIME_FILE_INVALID' }
            Stop-Launcher -RuleId $rule
        }
        if ((Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha.ToLowerInvariant()) {
            Stop-Launcher -RuleId 'RUNTIME_FILE_HASH_MISMATCH'
        }
        if ($relative -eq [string]$manifest.entrypoint) { $entrypointFull = $fullPath }
    }
    if ($null -eq $entrypointFull) { Stop-Launcher -RuleId 'RUNTIME_ENTRYPOINT_UNLISTED' }

    if ($WorkflowMode -eq 'exclusive' -and [string]::IsNullOrWhiteSpace($PackagingAdapter)) {
        $PackagingAdapter = '.engineering/ci/package.ps1'
    }
    elseif ($WorkflowMode -eq 'coexist' -and -not [string]::IsNullOrWhiteSpace($PackagingAdapter)) {
        Stop-Launcher -RuleId 'COEXIST_PACKAGING_NOT_ALLOWED'
    }

    $skillFiles = @($manifest.skillFiles)
    if ($skillFiles.Count -lt 1 -or $skillFiles.Count -gt 32) { Stop-Launcher -RuleId 'SKILL_INVENTORY_INVALID' }
    $userRoot = [IO.Path]::GetFullPath($UserProfileRoot)
    if (-not (Test-Path -LiteralPath $userRoot -PathType Container)) { Stop-Launcher -RuleId 'USER_PROFILE_ROOT_INVALID' }
    $claudeSkill = Join-Path $userRoot '.claude/skills/engineering-project-bootstrap'
    $codexSkill = Join-Path $userRoot '.agents/skills/engineering-project-bootstrap'
    $duplicateCodexSkill = Join-Path $userRoot '.codex/skills/engineering-project-bootstrap'
    if (Test-Path -LiteralPath $duplicateCodexSkill) { Stop-Launcher -RuleId 'DUPLICATE_CODEX_SKILL_PRESENT' }
    try {
        Test-PinnedSkillDirectory -Root $claudeSkill -ExpectedFiles $skillFiles
        Test-PinnedSkillDirectory -Root $codexSkill -ExpectedFiles $skillFiles
    }
    catch {
        $rule = ($_.Exception.Message -split "`r?`n")[0]
        if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'SKILL_INSTALLATION_INVALID' }
        Stop-Launcher -RuleId $rule
    }

    $runtimeArguments = @(
        '-NoProfile', '-File', $entrypointFull,
        '-Mode', $Mode,
        '-TargetPath', $TargetPath,
        '-WorkflowMode', $WorkflowMode,
        '-Profile', $Profile,
        '-VerificationAdapter', $VerificationAdapter,
        '-AutomationRef', $automationRef
    )
    if ($WorkflowMode -eq 'exclusive') { $runtimeArguments += @('-PackagingAdapter', $PackagingAdapter) }
    if ($AuthorizeNew) { $runtimeArguments += '-AuthorizeNew' }
    if ($AuthorizeExisting) { $runtimeArguments += '-AuthorizeExisting' }
    if ($Json) { $runtimeArguments += '-Json' }
    & pwsh @runtimeArguments
    exit $LASTEXITCODE
}
catch {
    $rule = ($_.Exception.Message -split "`r?`n")[0]
    if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'BOOTSTRAP_LAUNCH_FAILED' }
    Stop-Launcher -RuleId $rule
}
