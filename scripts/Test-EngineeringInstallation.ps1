[CmdletBinding()]
param(
    [string]$UserProfileRoot = $env:USERPROFILE,
    [string]$LocalAppDataRoot = $env:LOCALAPPDATA,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'EngineeringInstallation.Common.ps1')

function Write-VerificationResult {
    param([System.Collections.IDictionary]$Result)
    if ($Json) { Write-Output ($Result | ConvertTo-Json -Compress -Depth 10) }
    else { Write-Output $Result }
}

function Stop-Verification {
    param([string]$RuleId, [int]$ExitCode = 2)
    Write-VerificationResult ([ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId })
    exit $ExitCode
}

function Get-PinnedDigest {
    param([string]$Text, [string]$ParameterName)
    $matches = [regex]::Matches($Text, '["'']?' + [regex]::Escape($ParameterName) + '["'']?\s*(?:,\s*)?["'']([0-9a-fA-F]{64})["'']')
    $values = @($matches | ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() } | Select-Object -Unique)
    if ($values.Count -ne 1) { throw 'GLOBAL_DIGEST_INVALID' }
    return $values[0]
}

function Get-EncodedPreflightScript {
    param([string]$Command)
    if ($Command -notmatch '^pwsh -NoProfile -EncodedCommand ([A-Za-z0-9+/]+={0,2})$') { throw 'PREFLIGHT_COMMAND_INVALID' }
    try { return [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) }
    catch { throw 'PREFLIGHT_COMMAND_INVALID' }
}

function Test-HookDocument {
    param($Document, [string]$LauncherSha, [string]$ManifestSha)
    if ($null -eq $Document.PSObject.Properties['hooks'] -or $null -eq $Document.hooks.PSObject.Properties['SessionStart']) { throw 'SESSION_HOOK_MISSING' }
    foreach ($event in @('startup', 'resume', 'clear', 'compact')) {
        $entries = @($Document.hooks.SessionStart | Where-Object { [string]$_.matcher -eq $event })
        if ($entries.Count -lt 1) { throw 'SESSION_HOOK_MISSING' }
        $commands = @(
            foreach ($entry in $entries) {
                @($entry.hooks) | Where-Object { Test-OwnedEngineeringHook -Command ([string]$_.command) }
            }
        )
        if ($commands.Count -ne 1) { throw 'SESSION_HOOK_DUPLICATE' }
        $command = [string]$commands[0].command
        $decoded = Get-EncodedPreflightScript $command
        if (-not $decoded.Contains("'-Mode', 'SessionFacts'") -or $decoded -like '*ENGINEERING_BOOTSTRAP_MODE*' -or
            $decoded -like '*AuthorizeNew*' -or $decoded -like '*AuthorizeExisting*' -or
            $decoded -notlike '*Get-FileHash*LAUNCHER_HASH_MISMATCH*' -or $decoded -notlike '*MANIFEST_HASH_MISMATCH*') {
            throw 'SESSION_HOOK_UNSAFE'
        }
        if ((Get-PinnedDigest $decoded '-ExpectedLauncherSha') -ne $LauncherSha -or (Get-PinnedDigest $decoded '-ExpectedManifestSha') -ne $ManifestSha) {
            throw 'SESSION_HOOK_DIGEST_MISMATCH'
        }
    }
}

try {
    $userRoot = [IO.Path]::GetFullPath($UserProfileRoot)
    $localRoot = [IO.Path]::GetFullPath($LocalAppDataRoot)
    $runtimeRoot = Join-Path $localRoot 'Engineering-Automation'
    $launcherPath = Join-Path $runtimeRoot 'Invoke-EngineeringBootstrap.ps1'
    $manifestPath = Join-Path $runtimeRoot 'runtime-manifest.json'
    $claudeSkill = Join-Path $userRoot '.claude/skills/engineering-project-bootstrap'
    $codexSkill = Join-Path $userRoot '.agents/skills/engineering-project-bootstrap'
    $duplicateCodexSkill = Join-Path $userRoot '.codex/skills/engineering-project-bootstrap'
    $claudeRulesPath = Join-Path $userRoot '.claude/CLAUDE.md'
    $codexRulesPath = Join-Path $userRoot '.codex/AGENTS.md'
    $claudeSettingsPath = Join-Path $userRoot '.claude/settings.json'
    foreach ($path in @($launcherPath, $manifestPath, (Join-Path $claudeSkill 'SKILL.md'), (Join-Path $codexSkill 'SKILL.md'), $claudeRulesPath, $codexRulesPath, $claudeSettingsPath)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Stop-Verification -RuleId 'INSTALLATION_FILE_MISSING' }
    }
    if (Test-Path -LiteralPath $duplicateCodexSkill) { Stop-Verification -RuleId 'DUPLICATE_CODEX_SKILL_PRESENT' }
    if (-not (Test-InstallationTreesEqual $claudeSkill $codexSkill)) { Stop-Verification -RuleId 'SKILL_PARITY_MISMATCH' }

    $launcherSha = Get-InstallationSha256 $launcherPath
    $manifestSha = Get-InstallationSha256 $manifestPath
    try { $runtimeManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -ErrorAction Stop }
    catch { Stop-Verification -RuleId 'RUNTIME_MANIFEST_INVALID' }
    if ([string]$runtimeManifest.automationRef -notmatch '^[0-9a-f]{40}$') { Stop-Verification -RuleId 'AUTOMATION_REF_INVALID' }
    $expectedSkillRows = @(
        foreach ($row in @($runtimeManifest.skillFiles)) {
            if ([string]$row.path -notmatch '^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*$' -or [string]$row.sha256 -notmatch '^[0-9a-f]{64}$') {
                Stop-Verification -RuleId 'SKILL_INVENTORY_INVALID'
            }
            "$([string]$row.path)|$([string]$row.sha256)"
        }
    )
    if ($expectedSkillRows.Count -lt 1 -or
        ((Get-InstallationTreeInventory $claudeSkill) -join "`n") -cne ($expectedSkillRows -join "`n") -or
        ((Get-InstallationTreeInventory $codexSkill) -join "`n") -cne ($expectedSkillRows -join "`n")) {
        Stop-Verification -RuleId 'SKILL_INVENTORY_MISMATCH'
    }
    $claudeRules = Get-Content -LiteralPath $claudeRulesPath -Raw
    $codexRules = Get-Content -LiteralPath $codexRulesPath -Raw
    foreach ($rules in @($claudeRules, $codexRules)) {
        if ([regex]::Matches($rules, '<!-- ENGINEERING_PROJECT_BOOTSTRAP:START -->').Count -ne 1 -or
            [regex]::Matches($rules, '<!-- ENGINEERING_PROJECT_BOOTSTRAP:END -->').Count -ne 1) {
            Stop-Verification -RuleId 'GLOBAL_MARKER_INVALID'
        }
        if ((Get-PinnedDigest $rules '-ExpectedLauncherSha') -ne $launcherSha -or (Get-PinnedDigest $rules '-ExpectedManifestSha') -ne $manifestSha) {
            Stop-Verification -RuleId 'GLOBAL_DIGEST_MISMATCH'
        }
        $encodedMatches = [regex]::Matches($rules, 'pwsh -NoProfile -EncodedCommand ([A-Za-z0-9+/]+={0,2})')
        if ($encodedMatches.Count -ne 1) { Stop-Verification -RuleId 'GLOBAL_PREFLIGHT_INVALID' }
        try { $preflight = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encodedMatches[0].Groups[1].Value)) }
        catch { Stop-Verification -RuleId 'GLOBAL_PREFLIGHT_INVALID' }
        if ($preflight -notlike '*ENGINEERING_PROJECT_BOOTSTRAP_DISPATCHER_V1*' -or
            $preflight -notlike '*ENGINEERING_BOOTSTRAP_MODE*Detect*Preview*Apply*' -or
            $preflight -notlike '*ENGINEERING_BOOTSTRAP_AUTHORITY*new*existing*' -or
            $preflight -notlike '*Get-FileHash*LAUNCHER_HASH_MISMATCH*' -or
            $preflight -notlike '*MANIFEST_HASH_MISMATCH*' -or
            (Get-PinnedDigest $preflight '-ExpectedLauncherSha') -ne $launcherSha -or
            (Get-PinnedDigest $preflight '-ExpectedManifestSha') -ne $manifestSha) {
            Stop-Verification -RuleId 'GLOBAL_PREFLIGHT_INVALID'
        }
    }
    $brainPattern = 'Local Shared Brain writer: `([^`\r\n]+)`; expected SHA-256 `([0-9a-fA-F]{64})`'
    $claudeBrain = [regex]::Match($claudeRules, $brainPattern)
    $codexBrain = [regex]::Match($codexRules, $brainPattern)
    if ($claudeBrain.Success -ne $codexBrain.Success) { Stop-Verification -RuleId 'BRAIN_TRUST_ANCHOR_MISMATCH' }
    $brainConfigured = $claudeBrain.Success
    if ($brainConfigured) {
        if ($claudeBrain.Groups[1].Value -ne $codexBrain.Groups[1].Value -or
            $claudeBrain.Groups[2].Value.ToLowerInvariant() -ne $codexBrain.Groups[2].Value.ToLowerInvariant()) {
            Stop-Verification -RuleId 'BRAIN_TRUST_ANCHOR_MISMATCH'
        }
        $brainWriter = [IO.Path]::GetFullPath($claudeBrain.Groups[1].Value)
        if (-not (Test-Path -LiteralPath $brainWriter -PathType Leaf) -or
            (Get-InstallationSha256 $brainWriter) -ne $claudeBrain.Groups[2].Value.ToLowerInvariant()) {
            Stop-Verification -RuleId 'BRAIN_WRITER_HASH_MISMATCH'
        }
    }
    if ($claudeRules -notlike '*/engineering-project-bootstrap*' -or $codexRules -notlike '*$engineering-project-bootstrap*') {
        Stop-Verification -RuleId 'GLOBAL_INVOCATION_MISSING'
    }
    try {
        $settings = Get-Content -LiteralPath $claudeSettingsPath -Raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch { Stop-Verification -RuleId 'GLOBAL_JSON_INVALID' }
    if ([string]$settings.skillOverrides.'engineering-project-bootstrap' -ne 'on') { Stop-Verification -RuleId 'CLAUDE_SKILL_DISABLED' }
    Test-HookDocument -Document $settings -LauncherSha $launcherSha -ManifestSha $manifestSha

    $output = @(& pwsh -NoProfile -File $launcherPath -Mode Verify -UserProfileRoot $userRoot -ExpectedLauncherSha $launcherSha -ManifestPath $manifestPath -ExpectedManifestSha $manifestSha -Json 2>&1)
    if ($LASTEXITCODE -ne 0) { Stop-Verification -RuleId 'RUNTIME_VERIFICATION_FAILED' }
    try { $runtime = ($output -join "`n") | ConvertFrom-Json -ErrorAction Stop }
    catch { Stop-Verification -RuleId 'RUNTIME_VERIFICATION_FAILED' }
    if ($runtime.state -ne 'RUNTIME_VERIFIED') { Stop-Verification -RuleId 'RUNTIME_VERIFICATION_FAILED' }

    Write-VerificationResult ([ordered]@{
        schemaVersion = 1
        state = 'VALID'
        launcherSha256 = $launcherSha
        manifestSha256 = $manifestSha
        skillFileCount = @(Get-InstallationTreeInventory $claudeSkill).Count
        hookEvents = 4
        brainConfigured = $brainConfigured
    })
    exit 0
}
catch {
    $rule = ($_.Exception.Message -split "`r?`n")[0]
    if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'INSTALLATION_VERIFICATION_FAILED' }
    Stop-Verification -RuleId $rule
}
