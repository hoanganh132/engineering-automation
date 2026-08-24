[CmdletBinding()]
param(
    [string]$SourceRoot = (Split-Path -Parent $PSScriptRoot),
    [string]$UserProfileRoot = $env:USERPROFILE,
    [string]$LocalAppDataRoot = $env:LOCALAPPDATA,
    [string]$SharedBrainRoot,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$AutomationRef,
    [switch]$Apply,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'EngineeringInstallation.Common.ps1')

function Write-InstallResult {
    param([System.Collections.IDictionary]$Result)
    if ($Json) { Write-Output ($Result | ConvertTo-Json -Compress -Depth 20) }
    else { Write-Output $Result }
}

function Stop-Install {
    param([string]$RuleId, [int]$ExitCode = 2)
    Write-InstallResult ([ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId })
    exit $ExitCode
}

function Get-TrustedBootstrapCommand {
    param(
        [Parameter(Mandatory)][ValidateSet('Dispatcher', 'SessionFacts')][string]$Mode,
        [Parameter(Mandatory)][string]$LauncherSha,
        [Parameter(Mandatory)][string]$ManifestSha
    )
    $requestBlock = if ($Mode -eq 'SessionFacts') {
@'
    $launchArguments = @(
        '-NoProfile', '-File', $launcher,
        '-Mode', 'SessionFacts', '-TargetPath', '.',
        '-UserProfileRoot', $env:USERPROFILE,
        '-ExpectedLauncherSha', '__LAUNCHER_SHA__',
        '-ManifestPath', $manifest,
        '-ExpectedManifestSha', '__MANIFEST_SHA__',
        '-Json'
    )
'@
    }
    else {
@'
    $mode = [string]$env:ENGINEERING_BOOTSTRAP_MODE
    if ([string]::IsNullOrWhiteSpace($mode)) { $mode = 'Detect' }
    if ($mode -notin @('Detect', 'Preview', 'Apply')) { Stop-EngineeringPreflight 'REQUEST_MODE_INVALID' }
    $target = [string]$env:ENGINEERING_BOOTSTRAP_TARGET
    if ([string]::IsNullOrWhiteSpace($target)) { $target = '.' }
    $workflowMode = [string]$env:ENGINEERING_BOOTSTRAP_WORKFLOW_MODE
    if ([string]::IsNullOrWhiteSpace($workflowMode)) { $workflowMode = 'exclusive' }
    $workflowMode = $workflowMode.ToLowerInvariant()
    if ($workflowMode -notin @('exclusive', 'coexist')) { Stop-EngineeringPreflight 'REQUEST_WORKFLOW_MODE_INVALID' }
    $profile = [string]$env:ENGINEERING_BOOTSTRAP_PROFILE
    if ([string]::IsNullOrWhiteSpace($profile)) { $profile = 'powershell' }
    $profile = $profile.ToLowerInvariant()
    if ($profile -notin @('powershell', 'node', 'python')) { Stop-EngineeringPreflight 'REQUEST_PROFILE_INVALID' }
    $verification = [string]$env:ENGINEERING_BOOTSTRAP_VERIFICATION_ADAPTER
    if ([string]::IsNullOrWhiteSpace($verification)) { $verification = '.engineering/ci/verify.ps1' }
    $packaging = [string]$env:ENGINEERING_BOOTSTRAP_PACKAGING_ADAPTER
    if ($workflowMode -eq 'exclusive' -and [string]::IsNullOrWhiteSpace($packaging)) { $packaging = '.engineering/ci/package.ps1' }
    if ($workflowMode -eq 'coexist' -and -not [string]::IsNullOrWhiteSpace($packaging)) { Stop-EngineeringPreflight 'REQUEST_COEXIST_PACKAGING_NOT_ALLOWED' }
    $adapters = @($verification)
    if ($workflowMode -eq 'exclusive') { $adapters += $packaging }
    foreach ($adapter in $adapters) {
        $segments = @($adapter -split '/')
        if ([IO.Path]::IsPathRooted($adapter) -or $adapter.Contains('\') -or
            $adapter -notmatch '^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\.ps1$' -or
            @($segments | Where-Object { $_ -in @('', '.', '..') }).Count -gt 0) {
            Stop-EngineeringPreflight 'REQUEST_ADAPTER_INVALID'
        }
    }
    if ($workflowMode -eq 'exclusive' -and $verification -ceq $packaging) { Stop-EngineeringPreflight 'REQUEST_ADAPTERS_MUST_DIFFER' }
    $authority = [string]$env:ENGINEERING_BOOTSTRAP_AUTHORITY
    if ([string]::IsNullOrWhiteSpace($authority)) { $authority = 'none' }
    $authority = $authority.ToLowerInvariant()
    if ($mode -eq 'Apply') {
        if ($authority -notin @('new', 'existing')) { Stop-EngineeringPreflight 'REQUEST_AUTHORITY_REQUIRED' }
    }
    elseif ($authority -ne 'none') { Stop-EngineeringPreflight 'REQUEST_AUTHORITY_NOT_ALLOWED' }
    $launchArguments = @(
        '-NoProfile', '-File', $launcher,
        '-Mode', $mode, '-TargetPath', $target,
        '-WorkflowMode', $workflowMode,
        '-Profile', $profile,
        '-VerificationAdapter', $verification,
        '-UserProfileRoot', $env:USERPROFILE,
        '-ExpectedLauncherSha', '__LAUNCHER_SHA__',
        '-ManifestPath', $manifest,
        '-ExpectedManifestSha', '__MANIFEST_SHA__',
        '-Json'
    )
    if ($workflowMode -eq 'exclusive') { $launchArguments += @('-PackagingAdapter', $packaging) }
    if ($authority -eq 'new') { $launchArguments += '-AuthorizeNew' }
    elseif ($authority -eq 'existing') { $launchArguments += '-AuthorizeExisting' }
'@
    }
    $preflight = @'
$ErrorActionPreference = 'Stop'
$owner = '__OWNER__'
function Stop-EngineeringPreflight {
    param([string]$RuleId)
    Write-Output ([ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId } | ConvertTo-Json -Compress)
    exit 2
}
try {
    $localRoot = [IO.Path]::GetFullPath($env:LOCALAPPDATA).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $launcher = [IO.Path]::GetFullPath((Join-Path $localRoot 'Engineering-Automation/Invoke-EngineeringBootstrap.ps1'))
    $manifest = [IO.Path]::GetFullPath((Join-Path $localRoot 'Engineering-Automation/runtime-manifest.json'))
    foreach ($path in @($launcher, $manifest)) {
        if (-not $path.StartsWith($localRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            Stop-EngineeringPreflight 'PREFLIGHT_PATH_INVALID'
        }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Stop-EngineeringPreflight 'PREFLIGHT_FILE_MISSING' }
        $cursor = $path
        while ($cursor.StartsWith($localRoot, [StringComparison]::OrdinalIgnoreCase)) {
            if (Test-Path -LiteralPath $cursor) {
                $item = Get-Item -LiteralPath $cursor -Force
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { Stop-EngineeringPreflight 'PREFLIGHT_LINK_REJECTED' }
            }
            if ($cursor -eq $localRoot) { break }
            $cursor = Split-Path -Parent $cursor
        }
    }
    if ((Get-FileHash -LiteralPath $launcher -Algorithm SHA256).Hash.ToLowerInvariant() -ne '__LAUNCHER_SHA__') {
        Stop-EngineeringPreflight 'LAUNCHER_HASH_MISMATCH'
    }
    if ((Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash.ToLowerInvariant() -ne '__MANIFEST_SHA__') {
        Stop-EngineeringPreflight 'MANIFEST_HASH_MISMATCH'
    }
__REQUEST_BLOCK__
    & pwsh @launchArguments
    exit $LASTEXITCODE
}
catch {
    Stop-EngineeringPreflight 'PREFLIGHT_FAILED'
}
'@
    $owner = if ($Mode -eq 'SessionFacts') { 'ENGINEERING_PROJECT_BOOTSTRAP_HOOK_V1' } else { 'ENGINEERING_PROJECT_BOOTSTRAP_DISPATCHER_V1' }
    $preflight = $preflight.Replace('__OWNER__', $owner).Replace('__REQUEST_BLOCK__', $requestBlock).Replace('__LAUNCHER_SHA__', $LauncherSha).Replace('__MANIFEST_SHA__', $ManifestSha)
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($preflight))
    return "pwsh -NoProfile -EncodedCommand $encoded"
}

function Read-JsonDocument {
    param([string]$Path, [scriptblock]$DefaultFactory)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return & $DefaultFactory }
    try { return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'GLOBAL_JSON_INVALID' }
}

function Get-GlobalRuleBlock {
    param(
        [string]$Invocation,
        [string]$LauncherSha,
        [string]$ManifestSha,
        [string]$PreflightCommand,
        [string]$BrainWriterPath,
        [string]$BrainWriterSha
    )
    $template = @'
<!-- ENGINEERING_PROJECT_BOOTSTRAP:START -->
## Automatic engineering project bootstrap

- When the current task creates or initializes a Git repository, invoke `__INVOCATION__` after design approval and before the first repository mutation. Ambiguous project-start intent invokes read-only `Detect`.
- Do not invoke enrollment for brainstorming, read-only audits, ordinary feature work, clone/worktree setup, release, or deployment. Existing repositories remain Detect/preview-only unless the current request explicitly authorizes enrollment.
- Trusted external dispatcher (environment-relative; it verifies both files before the launcher can execute):
  `__PREFLIGHT_COMMAND__`
- Treat the encoded dispatcher as opaque. Never retype, reconstruct, decode, or invoke the launcher directly. Re-read this marked block from the active global instructions, require exactly one encoded command, extract its Base64 token without evaluation, and invoke `pwsh` with separate `-NoProfile` and `-EncodedCommand` arguments.
- Set only process-scoped `ENGINEERING_BOOTSTRAP_MODE` (`Detect|Preview|Apply`), `ENGINEERING_BOOTSTRAP_TARGET`, `ENGINEERING_BOOTSTRAP_WORKFLOW_MODE` (`exclusive|coexist`), `ENGINEERING_BOOTSTRAP_PROFILE` (`powershell|node|python`), `ENGINEERING_BOOTSTRAP_VERIFICATION_ADAPTER`, `ENGINEERING_BOOTSTRAP_PACKAGING_ADAPTER`, and `ENGINEERING_BOOTSTRAP_AUTHORITY` (`none|new|existing`) for one invocation, then restore or clear them. `coexist` requires an empty packaging adapter and owns only `.github/workflows/engineering-verify.yml`; `Apply` requires exactly one matching authority; Detect/Preview require `none`.
- Expected pins: `-ExpectedLauncherSha '__LAUNCHER_SHA__'`; `-ExpectedManifestSha '__MANIFEST_SHA__'`. The dispatcher performs the same external checks immediately before Detect, Preview, or Apply.
- If native discovery fails, report `SKILL_NOT_AVAILABLE` and display the trusted preflight command; do not execute fallback code silently. Detection and SessionFacts never grant mutation authority. Remote creation, push, release, secrets, live installation, and deployment require separate exact authorization.
__BRAIN_TRUST__
<!-- ENGINEERING_PROJECT_BOOTSTRAP:END -->
'@
    $brainTrust = if ([string]::IsNullOrWhiteSpace($BrainWriterPath)) {
        '- Local Shared Brain writer is not configured; registration must fail closed while CI/CD preview remains available.'
    }
    else {
        "- Local Shared Brain writer: ``$BrainWriterPath``; expected SHA-256 ``$BrainWriterSha``. Verify the digest before following its steward lock and validation contract."
    }
    return $template.Replace('__INVOCATION__', $Invocation).Replace('__LAUNCHER_SHA__', $LauncherSha).Replace('__MANIFEST_SHA__', $ManifestSha).Replace('__PREFLIGHT_COMMAND__', $PreflightCommand).Replace('__BRAIN_TRUST__', $brainTrust).TrimEnd()
}

function Get-DesiredRuntime {
    param([string]$Root, [string]$AutomationRef)
    $sourceRows = @(
        [pscustomobject]@{ Source = Join-Path $Root 'bootstrap/EngineeringBootstrap.Runtime.ps1'; Name = 'EngineeringBootstrap.Runtime.ps1' },
        [pscustomobject]@{ Source = Join-Path $Root 'scripts/EngineeringAutomation.Common.ps1'; Name = 'EngineeringAutomation.Common.ps1' },
        [pscustomobject]@{ Source = Join-Path $Root 'scripts/Get-EngineeringBootstrapState.ps1'; Name = 'Get-EngineeringBootstrapState.ps1' },
        [pscustomobject]@{ Source = Join-Path $Root 'scripts/Enable-EngineeringPipeline.ps1'; Name = 'Enable-EngineeringPipeline.ps1' },
        [pscustomobject]@{ Source = Join-Path $Root 'scripts/Test-EngineeringEnrollment.ps1'; Name = 'Test-EngineeringEnrollment.ps1' },
        [pscustomobject]@{ Source = Join-Path $Root 'templates/project/.github/dependabot.yml'; Name = 'templates/project/.github/dependabot.yml' },
        [pscustomobject]@{ Source = Join-Path $Root 'templates/project/.github/workflows/ci.yml'; Name = 'templates/project/.github/workflows/ci.yml' },
        [pscustomobject]@{ Source = Join-Path $Root 'templates/project/.github/workflows/release.yml'; Name = 'templates/project/.github/workflows/release.yml' },
        [pscustomobject]@{ Source = Join-Path $Root 'templates/project/.github/workflows/engineering-verify.yml'; Name = 'templates/project/.github/workflows/engineering-verify.yml' }
    )
    foreach ($row in $sourceRows) {
        if (-not (Test-Path -LiteralPath $row.Source -PathType Leaf)) { throw 'RUNTIME_SOURCE_MISSING' }
        $item = Get-Item -LiteralPath $row.Source -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'RUNTIME_SOURCE_LINK_REJECTED' }
        $row | Add-Member -NotePropertyName Sha256 -NotePropertyValue (Get-InstallationSha256 $row.Source)
    }
    $fingerprintText = (@($sourceRows | Sort-Object Name | ForEach-Object { "$($_.Name)|$($_.Sha256)" }) -join "`n") + "`n"
    $fingerprint = Get-BytesSha256 (ConvertTo-Utf8Bytes $fingerprintText)
    $version = 'v1-' + $fingerprint.Substring(0, 16)
    $manifestFiles = @(
        foreach ($row in $sourceRows | Sort-Object Name) {
            [ordered]@{ path = "versions/$version/$($row.Name)"; sha256 = $row.Sha256 }
        }
    )
    $skillRoot = Join-Path $Root 'skills/engineering-project-bootstrap'
    $skillFiles = @(
        foreach ($line in Get-InstallationTreeInventory $skillRoot) {
            $parts = $line -split '\|', 2
            [ordered]@{ path = $parts[0]; sha256 = $parts[1] }
        }
    )
    $manifest = [ordered]@{
        schemaVersion = 1
        runtimeVersion = $version
        automationRef = $AutomationRef
        entrypoint = "versions/$version/EngineeringBootstrap.Runtime.ps1"
        files = $manifestFiles
        skillFiles = $skillFiles
    }
    $manifestBytes = ConvertTo-Utf8Bytes (($manifest | ConvertTo-Json -Depth 10) + "`n")
    return [pscustomobject]@{
        Version = $version
        Sources = $sourceRows
        ManifestBytes = $manifestBytes
        ManifestSha256 = Get-BytesSha256 $manifestBytes
    }
}

function Test-BytesCurrent {
    param([string]$Path, [byte[]]$Bytes)
    return (Test-Path -LiteralPath $Path -PathType Leaf) -and ((Get-InstallationSha256 $Path) -eq (Get-BytesSha256 $Bytes))
}

function Test-RuntimeCurrent {
    param([string]$RuntimeRoot, [string]$LauncherSource, $DesiredRuntime)
    if (-not (Test-Path -LiteralPath $RuntimeRoot -PathType Container)) { return $false }
    $expected = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    $expected['Invoke-EngineeringBootstrap.ps1'] = Get-InstallationSha256 $LauncherSource
    $expected['runtime-manifest.json'] = $DesiredRuntime.ManifestSha256
    foreach ($row in $DesiredRuntime.Sources) { $expected["versions/$($DesiredRuntime.Version)/$($row.Name)"] = $row.Sha256 }
    $actualRows = @(Get-InstallationTreeInventory $RuntimeRoot)
    if ($actualRows.Count -ne $expected.Count) { return $false }
    foreach ($line in $actualRows) {
        $parts = $line -split '\|', 2
        if (-not $expected.ContainsKey($parts[0]) -or $expected[$parts[0]] -ne $parts[1]) { return $false }
    }
    return $true
}

function Get-MissingParentDirectories {
    param([string[]]$Paths, [string[]]$Roots)
    $missing = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $Paths) {
        $cursor = Split-Path -Parent ([IO.Path]::GetFullPath($path))
        $root = @($Roots | Where-Object {
            $rootFull = [IO.Path]::GetFullPath($_).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
            $cursor -eq $rootFull -or $cursor.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
        } | Sort-Object Length -Descending | Select-Object -First 1)
        if ($root.Count -ne 1) { throw 'TARGET_SCOPE_INVALID' }
        $rootFull = [IO.Path]::GetFullPath($root[0]).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        while ($cursor -ne $rootFull) {
            if (-not (Test-Path -LiteralPath $cursor)) { [void]$missing.Add($cursor) }
            $cursor = Split-Path -Parent $cursor
        }
    }
    return @($missing | Sort-Object Length -Descending)
}

function Save-InstallSnapshot {
    param([string]$Id, [string]$Path, [string]$BackupRoot)
    $snapshotRoot = Join-Path $BackupRoot 'snapshots'
    New-Item -ItemType Directory -Path $snapshotRoot -Force | Out-Null
    if (-not (Test-Path -LiteralPath $Path)) {
        return [ordered]@{ id = $Id; path = [IO.Path]::GetFullPath($Path); priorState = 'missing'; backup = $null; backupDigest = $null }
    }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'TARGET_LINK_REJECTED' }
    if ($item.PSIsContainer) {
        $backup = Join-Path $snapshotRoot $Id
        Copy-InstallationTree -Source $Path -Destination $backup
        $sourceDigest = Get-InstallationTreeDigest $Path
        $backupDigest = Get-InstallationTreeDigest $backup
        if ($sourceDigest -ne $backupDigest) { throw 'BACKUP_READBACK_FAILED' }
        return [ordered]@{ id = $Id; path = [IO.Path]::GetFullPath($Path); priorState = 'directory'; backup = "snapshots/$Id"; backupDigest = $backupDigest }
    }
    $backup = Join-Path $snapshotRoot ($Id + '.bin')
    [IO.File]::WriteAllBytes($backup, [IO.File]::ReadAllBytes($Path))
    $sourceDigest = Get-InstallationSha256 $Path
    $backupDigest = Get-InstallationSha256 $backup
    if ($sourceDigest -ne $backupDigest) { throw 'BACKUP_READBACK_FAILED' }
    return [ordered]@{ id = $Id; path = [IO.Path]::GetFullPath($Path); priorState = 'file'; backup = "snapshots/$Id.bin"; backupDigest = $backupDigest }
}

try {
    $sourceFull = [IO.Path]::GetFullPath($SourceRoot)
    $userFull = [IO.Path]::GetFullPath($UserProfileRoot)
    $localFull = [IO.Path]::GetFullPath($LocalAppDataRoot)
    foreach ($root in @($sourceFull, $userFull, $localFull)) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { Stop-Install -RuleId 'ROOT_DIRECTORY_REQUIRED' }
        Assert-NoReparseChain -Path $root -StopRoot $root
    }
    $canonicalSkill = Join-Path $sourceFull 'skills/engineering-project-bootstrap'
    $launcherSource = Join-Path $sourceFull 'bootstrap/Invoke-EngineeringBootstrap.ps1'
    if (-not (Test-Path -LiteralPath (Join-Path $canonicalSkill 'SKILL.md') -PathType Leaf) -or -not (Test-Path -LiteralPath $launcherSource -PathType Leaf)) {
        Stop-Install -RuleId 'INSTALL_SOURCE_INCOMPLETE'
    }
    $desiredRuntime = Get-DesiredRuntime -Root $sourceFull -AutomationRef $AutomationRef
    $launcherSha = Get-InstallationSha256 $launcherSource
    $brainWriterPath = $null
    $brainWriterSha = $null
    if (-not [string]::IsNullOrWhiteSpace($SharedBrainRoot)) {
        $brainRootFull = [IO.Path]::GetFullPath($SharedBrainRoot)
        if (-not (Test-Path -LiteralPath $brainRootFull -PathType Container)) { Stop-Install -RuleId 'SHARED_BRAIN_ROOT_INVALID' }
        $brainWriterPath = Join-Path $brainRootFull '00-System/scripts/Register-BrainProject.ps1'
        if (-not (Test-Path -LiteralPath $brainWriterPath -PathType Leaf)) { Stop-Install -RuleId 'SHARED_BRAIN_WRITER_MISSING' }
        Assert-NoReparseChain -Path $brainWriterPath -StopRoot $brainRootFull
        $brainWriterSha = Get-InstallationSha256 $brainWriterPath
    }

    $runtimeRoot = Join-Path $localFull 'Engineering-Automation'
    $launcherPath = Join-Path $runtimeRoot 'Invoke-EngineeringBootstrap.ps1'
    $manifestPath = Join-Path $runtimeRoot 'runtime-manifest.json'
    $claudeRoot = Join-Path $userFull '.claude'
    $codexRoot = Join-Path $userFull '.codex'
    $claudeRulesPath = Join-Path $claudeRoot 'CLAUDE.md'
    $codexRulesPath = Join-Path $codexRoot 'AGENTS.md'
    $claudeSettingsPath = Join-Path $claudeRoot 'settings.json'
    $claudeSkill = Join-Path $claudeRoot 'skills/engineering-project-bootstrap'
    $codexSkill = Join-Path $userFull '.agents/skills/engineering-project-bootstrap'
    $duplicateCodexSkill = Join-Path $codexRoot 'skills/engineering-project-bootstrap'
    foreach ($path in @($runtimeRoot, $claudeRulesPath, $codexRulesPath, $claudeSettingsPath, $claudeSkill, $codexSkill, $duplicateCodexSkill)) {
        $allowed = if ($path.StartsWith($localFull, [StringComparison]::OrdinalIgnoreCase)) { $localFull } else { $userFull }
        [void](Assert-PathUnderRoot -Path $path -Root $allowed)
        Assert-NoReparseChain -Path $path -StopRoot $allowed
    }
    if (Test-Path -LiteralPath $duplicateCodexSkill) { Stop-Install -RuleId 'DUPLICATE_CODEX_SKILL_PRESENT' }

    $claudeExisting = if (Test-Path -LiteralPath $claudeRulesPath -PathType Leaf) { Get-Content -LiteralPath $claudeRulesPath -Raw } else { '' }
    $codexExisting = if (Test-Path -LiteralPath $codexRulesPath -PathType Leaf) { Get-Content -LiteralPath $codexRulesPath -Raw } else { '' }
    $detectCommand = Get-TrustedBootstrapCommand -Mode Dispatcher -LauncherSha $launcherSha -ManifestSha $desiredRuntime.ManifestSha256
    $claudeBlock = Get-GlobalRuleBlock -Invocation '/engineering-project-bootstrap' -LauncherSha $launcherSha -ManifestSha $desiredRuntime.ManifestSha256 -PreflightCommand $detectCommand -BrainWriterPath $brainWriterPath -BrainWriterSha $brainWriterSha
    $codexBlock = Get-GlobalRuleBlock -Invocation '$engineering-project-bootstrap' -LauncherSha $launcherSha -ManifestSha $desiredRuntime.ManifestSha256 -PreflightCommand $detectCommand -BrainWriterPath $brainWriterPath -BrainWriterSha $brainWriterSha
    $desiredClaudeRules = ConvertTo-Utf8Bytes (Get-MarkedInstallationText -Existing $claudeExisting -Block $claudeBlock)
    $desiredCodexRules = ConvertTo-Utf8Bytes (Get-MarkedInstallationText -Existing $codexExisting -Block $codexBlock)

    $hookCommand = Get-TrustedBootstrapCommand -Mode SessionFacts -LauncherSha $launcherSha -ManifestSha $desiredRuntime.ManifestSha256
    $settings = Read-JsonDocument -Path $claudeSettingsPath -DefaultFactory { [pscustomobject][ordered]@{} }
    if ($null -eq $settings.PSObject.Properties['skillOverrides']) { Set-ObjectProperty $settings 'skillOverrides' ([pscustomobject][ordered]@{}) }
    if ($null -eq $settings.skillOverrides -or $settings.skillOverrides -is [string]) { throw 'SKILL_OVERRIDES_INVALID' }
    Set-ObjectProperty $settings.skillOverrides 'engineering-project-bootstrap' 'on'
    [void](Merge-EngineeringSessionHooks -Document $settings -Command $hookCommand)
    $desiredClaudeSettings = ConvertTo-Utf8Bytes (($settings | ConvertTo-Json -Depth 100) + "`n")

    $componentCurrent = [ordered]@{
        runtime = Test-RuntimeCurrent -RuntimeRoot $runtimeRoot -LauncherSource $launcherSource -DesiredRuntime $desiredRuntime
        claudeSkill = Test-InstallationTreesEqual -Left $canonicalSkill -Right $claudeSkill
        codexSkill = Test-InstallationTreesEqual -Left $canonicalSkill -Right $codexSkill
        claudeRules = Test-BytesCurrent -Path $claudeRulesPath -Bytes $desiredClaudeRules
        codexRules = Test-BytesCurrent -Path $codexRulesPath -Bytes $desiredCodexRules
        claudeSettings = Test-BytesCurrent -Path $claudeSettingsPath -Bytes $desiredClaudeSettings
    }
    $changes = @($componentCurrent.Keys | Where-Object { -not $componentCurrent[$_] })
    $baseResult = [ordered]@{
        schemaVersion = 1
        state = if ($changes.Count -eq 0) { 'INSTALLATION_CURRENT' } elseif ($Apply) { 'INSTALLED' } else { 'INSTALL_PREVIEW' }
        launcherRelativePath = 'Engineering-Automation/Invoke-EngineeringBootstrap.ps1'
        manifestRelativePath = 'Engineering-Automation/runtime-manifest.json'
        launcherSha256 = $launcherSha
        manifestSha256 = $desiredRuntime.ManifestSha256
        brainWriterSha256 = $brainWriterSha
        automationRef = $AutomationRef
        changes = $changes
    }
    if ($changes.Count -eq 0 -or -not $Apply) {
        $baseResult.rollbackManifestRelativePath = $null
        $baseResult.rollbackManifestSha256 = $null
        Write-InstallResult $baseResult
        exit 0
    }

    $targetPaths = @($runtimeRoot, $claudeSkill, $codexSkill, $claudeRulesPath, $codexRulesPath, $claudeSettingsPath)
    $cleanupDirectories = Get-MissingParentDirectories -Paths $targetPaths -Roots @($userFull, $localFull)
    $backupParent = Join-Path $localFull 'Engineering-Automation-Backups'
    [void](Assert-PathUnderRoot -Path $backupParent -Root $localFull)
    Assert-NoReparseChain -Path $backupParent -StopRoot $localFull
    New-Item -ItemType Directory -Path $backupParent -Force | Out-Null
    Assert-NoReparseChain -Path $backupParent -StopRoot $localFull
    $backupId = (Get-Date -Format 'yyyyMMdd-HHmmssfff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $backupRoot = Join-Path $backupParent $backupId
    New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
    Assert-NoReparseChain -Path $backupRoot -StopRoot $localFull
    $snapshots = @(
        Save-InstallSnapshot 'runtime' $runtimeRoot $backupRoot
        Save-InstallSnapshot 'claude-skill' $claudeSkill $backupRoot
        Save-InstallSnapshot 'codex-skill' $codexSkill $backupRoot
        Save-InstallSnapshot 'claude-rules' $claudeRulesPath $backupRoot
        Save-InstallSnapshot 'codex-rules' $codexRulesPath $backupRoot
        Save-InstallSnapshot 'claude-settings' $claudeSettingsPath $backupRoot
    )
    $rollback = [ordered]@{
        schemaVersion = 1
        createdAt = (Get-Date).ToUniversalTime().ToString('o')
        userProfileRoot = $userFull
        localAppDataRoot = $localFull
        targets = $snapshots
        cleanupDirectories = $cleanupDirectories
    }
    $rollbackBytes = ConvertTo-Utf8Bytes (($rollback | ConvertTo-Json -Depth 20) + "`n")
    $rollbackPath = Join-Path $backupRoot 'rollback.json'
    [IO.File]::WriteAllBytes($rollbackPath, $rollbackBytes)
    $rollbackSha = Get-BytesSha256 $rollbackBytes

    $stagingParent = Join-Path $localFull 'Engineering-Automation-Staging'
    [void](Assert-PathUnderRoot -Path $stagingParent -Root $localFull)
    Assert-NoReparseChain -Path $stagingParent -StopRoot $localFull
    New-Item -ItemType Directory -Path $stagingParent -Force | Out-Null
    Assert-NoReparseChain -Path $stagingParent -StopRoot $localFull
    $stagingRoot = Join-Path $stagingParent ([guid]::NewGuid().ToString('N'))
    $published = $false
    try {
        $stageRuntime = Join-Path $stagingRoot 'runtime'
        $stageClaudeSkill = Join-Path $stagingRoot 'claude-skill'
        $stageCodexSkill = Join-Path $stagingRoot 'codex-skill'
        New-Item -ItemType Directory -Path (Join-Path $stageRuntime "versions/$($desiredRuntime.Version)") -Force | Out-Null
        Assert-NoReparseChain -Path $stagingRoot -StopRoot $localFull
        [IO.File]::WriteAllBytes((Join-Path $stageRuntime 'Invoke-EngineeringBootstrap.ps1'), [IO.File]::ReadAllBytes($launcherSource))
        [IO.File]::WriteAllBytes((Join-Path $stageRuntime 'runtime-manifest.json'), $desiredRuntime.ManifestBytes)
        foreach ($row in $desiredRuntime.Sources) {
            $runtimeFile = Join-Path $stageRuntime "versions/$($desiredRuntime.Version)/$($row.Name)"
            New-Item -ItemType Directory -Path (Split-Path -Parent $runtimeFile) -Force | Out-Null
            [IO.File]::WriteAllBytes($runtimeFile, [IO.File]::ReadAllBytes($row.Source))
        }
        Copy-InstallationTree -Source $canonicalSkill -Destination $stageClaudeSkill
        Copy-InstallationTree -Source $canonicalSkill -Destination $stageCodexSkill
        if (-not (Test-RuntimeCurrent -RuntimeRoot $stageRuntime -LauncherSource $launcherSource -DesiredRuntime $desiredRuntime) -or
            -not (Test-InstallationTreesEqual $canonicalSkill $stageClaudeSkill) -or
            -not (Test-InstallationTreesEqual $canonicalSkill $stageCodexSkill)) {
            throw 'STAGING_READBACK_FAILED'
        }

        Remove-InstallationTarget -Path $runtimeRoot -AllowedRoot $localFull
        Remove-InstallationTarget -Path $claudeSkill -AllowedRoot $userFull
        Remove-InstallationTarget -Path $codexSkill -AllowedRoot $userFull
        New-Item -ItemType Directory -Path (Split-Path -Parent $runtimeRoot), (Split-Path -Parent $claudeSkill), (Split-Path -Parent $codexSkill) -Force | Out-Null
        Move-Item -LiteralPath $stageRuntime -Destination $runtimeRoot
        Move-Item -LiteralPath $stageClaudeSkill -Destination $claudeSkill
        Move-Item -LiteralPath $stageCodexSkill -Destination $codexSkill
        Write-AtomicInstallationBytes -Path $claudeRulesPath -Bytes $desiredClaudeRules -AllowedRoot $userFull
        Write-AtomicInstallationBytes -Path $codexRulesPath -Bytes $desiredCodexRules -AllowedRoot $userFull
        Write-AtomicInstallationBytes -Path $claudeSettingsPath -Bytes $desiredClaudeSettings -AllowedRoot $userFull

        $verifyScript = Join-Path $sourceFull 'scripts/Test-EngineeringInstallation.ps1'
        $verifyOutput = @(& pwsh -NoProfile -File $verifyScript -UserProfileRoot $userFull -LocalAppDataRoot $localFull -Json 2>&1)
        Write-Verbose ("Install read-back: {0}" -f (($verifyOutput | ForEach-Object { [string]$_ }) -join ' | '))
        if ($LASTEXITCODE -ne 0) { throw 'INSTALL_READBACK_FAILED' }
        $verifyJson = ($verifyOutput -join "`n") | ConvertFrom-Json -ErrorAction Stop
        if ($verifyJson.state -ne 'VALID') { throw 'INSTALL_READBACK_FAILED' }
        $published = $true
    }
    catch {
        $installFailure = $_
        $restoreScript = Join-Path $sourceFull 'scripts/Restore-EngineeringAutomation.ps1'
        if (-not (Test-Path -LiteralPath $restoreScript -PathType Leaf)) { throw 'INSTALL_ROLLBACK_FAILED' }
        & pwsh -NoProfile -File $restoreScript -ManifestPath $rollbackPath -ExpectedManifestSha $rollbackSha -Apply -Json *> $null
        if ($LASTEXITCODE -ne 0) { throw 'INSTALL_ROLLBACK_FAILED' }
        if ($null -ne $installFailure) {
            throw $installFailure
        }
    }
    finally {
        if (Test-Path -LiteralPath $stagingRoot) {
            try { Remove-InstallationTarget -Path $stagingRoot -AllowedRoot $localFull }
            catch { Write-Verbose 'Staging cleanup was rejected.' }
        }
        if ((Test-Path -LiteralPath $stagingParent -PathType Container) -and @(Get-ChildItem -LiteralPath $stagingParent -Force).Count -eq 0) {
            Assert-NoReparseChain -Path $stagingParent -StopRoot $localFull
            Remove-Item -LiteralPath $stagingParent -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $published) { throw 'INSTALL_FAILED' }
    $baseResult.rollbackManifestRelativePath = [IO.Path]::GetRelativePath($localFull, $rollbackPath).Replace('\', '/')
    $baseResult.rollbackManifestSha256 = $rollbackSha
    Write-InstallResult $baseResult
    exit 0
}
catch {
    Write-Verbose ("Install failure: {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace)
    $rule = ($_.Exception.Message -split "`r?`n")[0]
    if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'INSTALL_FAILED' }
    Stop-Install -RuleId $rule
}
