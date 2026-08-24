[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$installScript = Join-Path $repoRoot 'scripts/Install-EngineeringAutomation.ps1'
$verifyScript = Join-Path $repoRoot 'scripts/Test-EngineeringInstallation.ps1'
$restoreScript = Join-Path $repoRoot 'scripts/Restore-EngineeringAutomation.ps1'
$canonicalSkill = Join-Path $repoRoot 'skills/engineering-project-bootstrap'
$script:Passed = 0
$script:Failed = 0
$script:TempRoots = [Collections.Generic.List[string]]::new()

function Assert-True { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
function Assert-Equal { param($Actual, $Expected, [string]$Message) if ($Actual -ne $Expected) { throw "$Message expected=<$Expected> actual=<$Actual>" } }
function Invoke-Test {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:Passed++; Write-Output "PASS $Name" }
    catch { $script:Failed++; Write-Output "FAIL $Name | $($_.Exception.Message)" }
}

function New-TestDirectory {
    param([string]$Prefix = 'engineering-install-test')
    $path = Join-Path ([IO.Path]::GetTempPath()) ($Prefix + '-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path | Out-Null
    $script:TempRoots.Add($path)
    return $path
}

function Write-Utf8 {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

function Invoke-JsonScript {
    param([string]$Script, [string[]]$Arguments)
    if (-not (Test-Path -LiteralPath $Script -PathType Leaf)) {
        return [pscustomobject]@{ ExitCode = 127; Json = $null; Raw = 'SCRIPT_MISSING' }
    }
    $lines = if ($env:ENGINEERING_INSTALL_TEST_VERBOSE -eq '1') {
        @(& pwsh -NoProfile -File $Script @Arguments -Verbose 2>&1)
    }
    else { @(& pwsh -NoProfile -File $Script @Arguments 2>&1) }
    $exit = $LASTEXITCODE
    $raw = ($lines -join "`n").Trim()
    $json = $null
    if ($raw) { try { $json = $raw | ConvertFrom-Json -ErrorAction Stop } catch { } }
    return [pscustomobject]@{ ExitCode = $exit; Json = $json; Raw = $raw }
}

function Get-TreeFingerprint {
    param([string]$Root, [switch]$IncludeMtime)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return 'MISSING' }
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar)
    $rows = foreach ($item in Get-ChildItem -LiteralPath $rootFull -Recurse -Force | Sort-Object FullName) {
        $relative = $item.FullName.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
        if ($item.PSIsContainer) {
            "D|$relative"
        }
        else {
            $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            $mtime = if ($IncludeMtime) { "|$($item.LastWriteTimeUtc.Ticks)" } else { '' }
            "F|$relative|$hash$mtime"
        }
    }
    return ($rows -join "`n")
}

function Get-SkillInventory {
    param([string]$Root)
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar)
    return @(
        Get-ChildItem -LiteralPath $rootFull -Recurse -Force -File |
            Sort-Object FullName |
            ForEach-Object {
                $relative = $_.FullName.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
                "$relative|$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant())"
            }
    )
}

function Get-DecodedHookScript {
    param([string]$Command)
    if ($Command -notmatch '^pwsh -NoProfile -EncodedCommand ([A-Za-z0-9+/]+={0,2})$') { return $null }
    try { return [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) }
    catch { return $null }
}

function Invoke-InstalledHook {
    param([string]$Command, [string]$UserRoot, [string]$LocalRoot, [hashtable]$RequestEnvironment = @{})
    $script = Get-DecodedHookScript $Command
    if ([string]::IsNullOrWhiteSpace($script)) {
        return [pscustomobject]@{ ExitCode = 126; Json = $null; Raw = 'EXTERNAL_PREFLIGHT_MISSING' }
    }
    $encoded = ($Command -split ' ')[-1]
    $priorUser = $env:USERPROFILE
    $priorLocal = $env:LOCALAPPDATA
    $priorRequest = @{}
    try {
        $env:USERPROFILE = $UserRoot
        $env:LOCALAPPDATA = $LocalRoot
        foreach ($name in $RequestEnvironment.Keys) {
            $priorRequest[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, [string]$RequestEnvironment[$name], 'Process')
        }
        $lines = @(& pwsh -NoProfile -EncodedCommand $encoded 2>&1)
        $exit = $LASTEXITCODE
    }
    finally {
        $env:USERPROFILE = $priorUser
        $env:LOCALAPPDATA = $priorLocal
        foreach ($name in $RequestEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $priorRequest[$name], 'Process')
        }
    }
    $raw = ($lines -join "`n").Trim()
    $json = $null
    if ($raw) { try { $json = $raw | ConvertFrom-Json -ErrorAction Stop } catch { } }
    return [pscustomobject]@{ ExitCode = $exit; Json = $json; Raw = $raw }
}

function New-InstallationFixture {
    $root = New-TestDirectory
    $userRoot = Join-Path $root 'user'
    $localRoot = Join-Path $root 'local'
    $claudeRoot = Join-Path $userRoot '.claude'
    $codexRoot = Join-Path $userRoot '.codex'
    $brainRoot = Join-Path $root 'shared-brain'
    $brainWriter = Join-Path $brainRoot '00-System/scripts/Register-BrainProject.ps1'
    New-Item -ItemType Directory -Path $claudeRoot, $codexRoot, $localRoot -Force | Out-Null
    Write-Utf8 (Join-Path $claudeRoot 'CLAUDE.md') "# Existing Claude rules`nKEEP_CLAUDE`n"
    Write-Utf8 (Join-Path $codexRoot 'AGENTS.md') "# Existing Codex rules`nKEEP_CODEX`n"
    $claudeSettings = [ordered]@{
        model = 'fixture-model'
        unrelated = [ordered]@{ keep = 17 }
        skillOverrides = [ordered]@{ 'khoi-tao-du-an' = 'off'; preserved = 'off' }
        hooks = [ordered]@{
            SessionStart = @(
                [ordered]@{
                    matcher = 'startup'
                    hooks = @(
                        [ordered]@{ type = 'command'; command = 'existing-claude-hook'; timeout = 5 }
                        [ordered]@{ type = 'command'; command = 'custom Engineering-Automation audit Invoke-EngineeringBootstrap.ps1'; timeout = 5 }
                    )
                }
            )
        }
    }
    Write-Utf8 (Join-Path $claudeRoot 'settings.json') (($claudeSettings | ConvertTo-Json -Depth 20) + "`n")
    $codexHooks = [ordered]@{
        hooks = [ordered]@{
            SessionStart = @(
                [ordered]@{
                    matcher = 'resume'
                    hooks = @([ordered]@{ type = 'command'; command = 'existing-codex-hook' })
                }
            )
        }
    }
    Write-Utf8 (Join-Path $codexRoot 'hooks.json') (($codexHooks | ConvertTo-Json -Depth 20) + "`n")
    Write-Utf8 $brainWriter "Write-Output 'fixture Brain writer'`n"
    return [pscustomobject]@{
        Root = $root
        UserRoot = $userRoot
        LocalRoot = $localRoot
        ClaudeRoot = $claudeRoot
        CodexRoot = $codexRoot
        BrainRoot = $brainRoot
        BrainWriter = $brainWriter
        Before = Get-TreeFingerprint $root -IncludeMtime
        ClaudeBytes = [IO.File]::ReadAllBytes((Join-Path $claudeRoot 'CLAUDE.md'))
        CodexBytes = [IO.File]::ReadAllBytes((Join-Path $codexRoot 'AGENTS.md'))
        ClaudeSettingsBytes = [IO.File]::ReadAllBytes((Join-Path $claudeRoot 'settings.json'))
        CodexHooksBytes = [IO.File]::ReadAllBytes((Join-Path $codexRoot 'hooks.json'))
    }
}

function Get-InstallArguments {
    param($Fixture, [switch]$Apply, [string]$AutomationRef = '2222222222222222222222222222222222222222')
    $arguments = @('-SourceRoot', $repoRoot, '-UserProfileRoot', $Fixture.UserRoot, '-LocalAppDataRoot', $Fixture.LocalRoot, '-SharedBrainRoot', $Fixture.BrainRoot, '-AutomationRef', $AutomationRef, '-Json')
    if ($Apply) { $arguments += '-Apply' }
    return $arguments
}

try {
    Invoke-Test 'installer preview is zero-write' {
        $fixture = New-InstallationFixture
        $before = Get-TreeFingerprint $fixture.Root -IncludeMtime
        $result = Invoke-JsonScript $installScript (Get-InstallArguments $fixture)
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'INSTALL_PREVIEW' 'preview state is wrong'
        Assert-Equal (Get-TreeFingerprint $fixture.Root -IncludeMtime) $before 'preview mutated fixture files or directories'
    }

    Invoke-Test 'Apply installs byte-identical skills runtime and narrow global integration' {
        $fixture = New-InstallationFixture
        $result = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'INSTALLED' 'install state is wrong'
        $claudeSkill = Join-Path $fixture.ClaudeRoot 'skills/engineering-project-bootstrap'
        $codexSkill = Join-Path $fixture.UserRoot '.agents/skills/engineering-project-bootstrap'
        $expected = Get-SkillInventory $canonicalSkill
        Assert-Equal ((Get-SkillInventory $claudeSkill) -join "`n") ($expected -join "`n") 'Claude skill differs from canonical source'
        Assert-Equal ((Get-SkillInventory $codexSkill) -join "`n") ($expected -join "`n") 'Codex skill differs from canonical source'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.CodexRoot 'skills/engineering-project-bootstrap'))) 'duplicate Codex skill was installed'

        $settings = Get-Content -LiteralPath (Join-Path $fixture.ClaudeRoot 'settings.json') -Raw | ConvertFrom-Json
        Assert-Equal $settings.skillOverrides.'engineering-project-bootstrap' 'on' 'Claude skill was not explicitly enabled'
        Assert-Equal $settings.skillOverrides.'khoi-tao-du-an' 'off' 'overlapping disabled skill was changed'
        Assert-Equal $settings.unrelated.keep 17 'unrelated Claude setting changed'
        Assert-True (@($settings.hooks.SessionStart | Where-Object matcher -eq 'startup').hooks.command -contains 'existing-claude-hook') 'existing Claude hook was removed'
        Assert-True (@($settings.hooks.SessionStart | Where-Object matcher -eq 'startup').hooks.command -contains 'custom Engineering-Automation audit Invoke-EngineeringBootstrap.ps1') 'lookalike user hook was removed'
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.CodexRoot 'hooks.json')))) ([Convert]::ToBase64String($fixture.CodexHooksBytes)) 'installer changed Codex hooks even though AGENTS and native skill provide automatic invocation'
        Assert-True (@($result.Json.changes) -notcontains 'codexHooks') 'installer still manages Codex hooks'
        $rollbackManifest = Get-Content -LiteralPath (Join-Path $fixture.LocalRoot $result.Json.rollbackManifestRelativePath) -Raw | ConvertFrom-Json
        Assert-True (@($rollbackManifest.targets.id) -notcontains 'codex-hooks') 'new rollback manifest still owns Codex hooks'

        $claudeRules = Get-Content -LiteralPath (Join-Path $fixture.ClaudeRoot 'CLAUDE.md') -Raw
        $codexRules = Get-Content -LiteralPath (Join-Path $fixture.CodexRoot 'AGENTS.md') -Raw
        Assert-True ($claudeRules -like '*KEEP_CLAUDE*') 'existing Claude rules were removed'
        Assert-True ($codexRules -like '*KEEP_CODEX*') 'existing Codex rules were removed'
        Assert-Equal ([regex]::Matches($claudeRules, '<!-- ENGINEERING_PROJECT_BOOTSTRAP:START -->').Count) 1 'Claude marker count is wrong'
        Assert-Equal ([regex]::Matches($codexRules, '<!-- ENGINEERING_PROJECT_BOOTSTRAP:START -->').Count) 1 'Codex marker count is wrong'
        Assert-True ($claudeRules -like '*/engineering-project-bootstrap*') 'Claude invocation is missing'
        Assert-True ($codexRules -like '*$engineering-project-bootstrap*') 'Codex invocation is missing'
        foreach ($rules in @($claudeRules, $codexRules)) {
            Assert-True ($rules -like '*Treat the encoded dispatcher as opaque*Never retype*reconstruct*decode*') 'global rules do not prevent dispatcher transcription'
            Assert-True ($rules.Contains('extract its Base64 token without evaluation')) 'global rules do not prohibit evaluating the marked command'
            Assert-True ($rules.Contains('invoke `pwsh` with separate `-NoProfile` and `-EncodedCommand` arguments')) 'global rules do not require safe exact-token execution'
            Assert-True ($rules.Contains('ENGINEERING_BOOTSTRAP_MODE') -and $rules.Contains('ENGINEERING_BOOTSTRAP_WORKFLOW_MODE') -and $rules.Contains('ENGINEERING_BOOTSTRAP_AUTHORITY')) 'global rules omit the allowlisted dispatcher request contract'
        }
        $skillText = Get-Content -LiteralPath (Join-Path $canonicalSkill 'SKILL.md') -Raw
        Assert-True ($skillText -like '*Treat the encoded dispatcher as opaque*Never retype*reconstruct*decode*') 'canonical skill does not prevent dispatcher transcription'
        Assert-True ($skillText.Contains('extract its Base64 token without evaluation')) 'canonical skill does not prohibit evaluating the marked command'
        Assert-True ($skillText.Contains('invoke `pwsh` with separate `-NoProfile` and `-EncodedCommand` arguments')) 'canonical skill does not require safe exact-token execution'
        Assert-True ($skillText.Contains('coexist') -and $skillText.Contains('engineering-verify.yml')) 'canonical skill does not route mature custom-CI repositories to coexist mode'
        foreach ($value in @($result.Json.launcherSha256, $result.Json.manifestSha256)) {
            Assert-True ($value -match '^[0-9a-f]{64}$') 'installer did not return a digest'
            Assert-True ($claudeRules -like "*$value*") 'Claude rules do not pin the expected digest'
            Assert-True ($codexRules -like "*$value*") 'Codex rules do not pin the expected digest'
        }
        $brainWriterSha = (Get-FileHash -LiteralPath $fixture.BrainWriter -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Equal $result.Json.brainWriterSha256 $brainWriterSha 'installer returned the wrong Brain writer digest'
        Assert-True ($claudeRules -like "*$brainWriterSha*") 'Claude rules do not pin the Brain writer'
        Assert-True ($codexRules -like "*$brainWriterSha*") 'Codex rules do not pin the Brain writer'

        $verify = Invoke-JsonScript $verifyScript @('-UserProfileRoot', $fixture.UserRoot, '-LocalAppDataRoot', $fixture.LocalRoot, '-Json')
        Assert-Equal $verify.ExitCode 0 $verify.Raw
        Assert-Equal $verify.Json.state 'VALID' 'installed integration failed read-back verification'
    }

    Invoke-Test 'Claude SessionStart is merged for all events and remains advisory' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $launcherPath = Join-Path $fixture.LocalRoot $install.Json.launcherRelativePath
        $manifestPath = Join-Path $fixture.LocalRoot $install.Json.manifestRelativePath
        $settings = Get-Content -LiteralPath (Join-Path $fixture.ClaudeRoot 'settings.json') -Raw | ConvertFrom-Json
        foreach ($event in @('startup', 'resume', 'clear', 'compact')) {
            $entries = @($settings.hooks.SessionStart | Where-Object matcher -eq $event)
            Assert-Equal $entries.Count 1 "Claude SessionStart entry count is wrong for $event"
            $commands = @($entries[0].hooks.command | Where-Object { (Get-DecodedHookScript $_) -like '*ENGINEERING_PROJECT_BOOTSTRAP_HOOK_V1*' })
            Assert-Equal $commands.Count 1 "Claude engineering hook count is wrong for $event"
            $decoded = Get-DecodedHookScript $commands[0]
            Assert-True ($decoded.Contains("'-Mode', 'SessionFacts'") -and $decoded -notlike '*ENGINEERING_BOOTSTRAP_MODE*') 'hook is not fixed read-only SessionFacts mode'
            Assert-True ($decoded -like '*Get-FileHash*LAUNCHER_HASH_MISMATCH*') 'hook lacks external launcher preflight'
            Assert-True ($decoded -like '*MANIFEST_HASH_MISMATCH*') 'hook lacks external manifest preflight'
            Assert-True ($decoded -notlike '*AuthorizeNew*' -and $decoded -notlike '*AuthorizeExisting*') 'hook grants mutation authority'
        }
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.CodexRoot 'hooks.json')))) ([Convert]::ToBase64String($fixture.CodexHooksBytes)) 'Codex hooks changed during advisory hook installation'

        $target = New-TestDirectory -Prefix 'engineering-session-target'
        & git -C $target init -b main | Out-Null
        $before = Get-TreeFingerprint $target -IncludeMtime
        $facts = Invoke-JsonScript $launcherPath @(
            '-Mode', 'SessionFacts', '-TargetPath', $target,
            '-UserProfileRoot', $fixture.UserRoot,
            '-ExpectedLauncherSha', $install.Json.launcherSha256,
            '-ManifestPath', $manifestPath,
            '-ExpectedManifestSha', $install.Json.manifestSha256,
            '-Json'
        )
        Assert-Equal $facts.ExitCode 0 $facts.Raw
        Assert-Equal $facts.Json.advisory $true 'session facts did not declare advisory status'
        Assert-Equal $facts.Json.authority 'none' 'session detector implied mutation authority'
        Assert-Equal $facts.Json.workflowMode 'exclusive' 'session detector omitted the selected workflow ownership mode'
        Assert-Equal (Get-TreeFingerprint $target -IncludeMtime) $before 'session detector wrote to the target repository'
    }

    Invoke-Test 'second Apply is a zero-diff zero-mtime no-op' {
        $fixture = New-InstallationFixture
        $first = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $first.ExitCode 0 $first.Raw
        $before = Get-TreeFingerprint $fixture.Root -IncludeMtime
        $second = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $second.ExitCode 0 $second.Raw
        Assert-Equal $second.Json.state 'INSTALLATION_CURRENT' 'second Apply did not report current state'
        Assert-Equal (Get-TreeFingerprint $fixture.Root -IncludeMtime) $before 'second Apply changed files directories or mtimes'
    }

    Invoke-Test 'tampered launcher fails closed before loading runtime' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $launcherPath = Join-Path $fixture.LocalRoot $install.Json.launcherRelativePath
        $manifestPath = Join-Path $fixture.LocalRoot $install.Json.manifestRelativePath
        Add-Content -LiteralPath $launcherPath -Value '# tampered'
        $result = Invoke-JsonScript $launcherPath @(
            '-Mode', 'SessionFacts', '-TargetPath', $fixture.Root,
            '-UserProfileRoot', $fixture.UserRoot,
            '-ExpectedLauncherSha', $install.Json.launcherSha256,
            '-ManifestPath', $manifestPath,
            '-ExpectedManifestSha', $install.Json.manifestSha256,
            '-Json'
        )
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'LAUNCHER_HASH_MISMATCH' 'tampered launcher used the wrong rule'
    }

    Invoke-Test 'external preflight rejects a modified launcher before executing it' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $settings = Get-Content -LiteralPath (Join-Path $fixture.ClaudeRoot 'settings.json') -Raw | ConvertFrom-Json
        $command = @($settings.hooks.SessionStart | Where-Object matcher -eq 'startup')[0].hooks |
            ForEach-Object command |
            Where-Object { (Get-DecodedHookScript $_) -like '*ENGINEERING_PROJECT_BOOTSTRAP_HOOK_V1*' } |
            Select-Object -First 1
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$command)) 'external preflight hook was not installed'
        $sentinel = Join-Path $fixture.Root 'tampered-launcher-executed.txt'
        $escapedSentinel = $sentinel.Replace("'", "''")
        $launcherPath = Join-Path $fixture.LocalRoot $install.Json.launcherRelativePath
        Write-Utf8 $launcherPath "Set-Content -LiteralPath '$escapedSentinel' -Value 'executed'`n"
        $result = Invoke-InstalledHook -Command $command -UserRoot $fixture.UserRoot -LocalRoot $fixture.LocalRoot
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'LAUNCHER_HASH_MISMATCH' 'external preflight used the wrong denial'
        Assert-True (-not (Test-Path -LiteralPath $sentinel)) 'modified launcher executed before the hash check'
    }

    Invoke-Test 'tampered manifest fails closed before loading runtime' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $launcherPath = Join-Path $fixture.LocalRoot $install.Json.launcherRelativePath
        $manifestPath = Join-Path $fixture.LocalRoot $install.Json.manifestRelativePath
        Add-Content -LiteralPath $manifestPath -Value ' '
        $result = Invoke-JsonScript $launcherPath @(
            '-Mode', 'SessionFacts', '-TargetPath', $fixture.Root,
            '-UserProfileRoot', $fixture.UserRoot,
            '-ExpectedLauncherSha', $install.Json.launcherSha256,
            '-ManifestPath', $manifestPath,
            '-ExpectedManifestSha', $install.Json.manifestSha256,
            '-Json'
        )
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'MANIFEST_HASH_MISMATCH' 'tampered manifest used the wrong rule'
    }

    Invoke-Test 'matching tampered native skills fail pinned inventory verification' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        foreach ($skill in @(
            (Join-Path $fixture.ClaudeRoot 'skills/engineering-project-bootstrap/SKILL.md'),
            (Join-Path $fixture.UserRoot '.agents/skills/engineering-project-bootstrap/SKILL.md')
        )) {
            Add-Content -LiteralPath $skill -Value '# matching tamper'
        }
        $verify = Invoke-JsonScript $verifyScript @('-UserProfileRoot', $fixture.UserRoot, '-LocalAppDataRoot', $fixture.LocalRoot, '-Json')
        Assert-Equal $verify.ExitCode 2 $verify.Raw
        Assert-Equal $verify.Json.ruleId 'SKILL_INVENTORY_MISMATCH' 'matching skill tamper bypassed pinned inventory'
    }

    Invoke-Test 'rollback rejects modified snapshot payload before changing installation' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $rollbackManifest = Join-Path $fixture.LocalRoot $install.Json.rollbackManifestRelativePath
        $manifest = Get-Content -LiteralPath $rollbackManifest -Raw | ConvertFrom-Json
        $snapshot = @($manifest.targets | Where-Object id -eq 'claude-rules')[0].backup
        Add-Content -LiteralPath (Join-Path (Split-Path -Parent $rollbackManifest) $snapshot) -Value 'modified snapshot'
        $before = Get-TreeFingerprint $fixture.Root
        $restore = Invoke-JsonScript $restoreScript @('-ManifestPath', $rollbackManifest, '-ExpectedManifestSha', $install.Json.rollbackManifestSha256, '-Apply', '-Json')
        Assert-Equal $restore.ExitCode 2 $restore.Raw
        Assert-Equal $restore.Json.ruleId 'ROLLBACK_BACKUP_DIGEST_MISMATCH' 'modified rollback payload was not rejected by digest'
        Assert-Equal (Get-TreeFingerprint $fixture.Root) $before 'rejected rollback changed the installed state'
    }

    Invoke-Test 'installer rejects reparse backup and staging roots without writing through them' {
        foreach ($name in @('Engineering-Automation-Backups', 'Engineering-Automation-Staging')) {
            $fixture = New-InstallationFixture
            $outside = New-TestDirectory -Prefix 'engineering-install-outside'
            $link = Join-Path $fixture.LocalRoot $name
            New-Item -ItemType Junction -Path $link -Target $outside | Out-Null
            $outsideBefore = Get-TreeFingerprint $outside -IncludeMtime
            $result = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
            Assert-Equal $result.ExitCode 2 "$name was accepted: $($result.Raw)"
            Assert-Equal $result.Json.ruleId 'REPARSE_POINT_REJECTED' "$name used the wrong denial"
            Assert-Equal (Get-TreeFingerprint $outside -IncludeMtime) $outsideBefore "$name wrote through a junction"
        }
    }

    Invoke-Test 'restore rejects a reparse staging root before changing installation' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $outside = New-TestDirectory -Prefix 'engineering-restore-outside'
        New-Item -ItemType Junction -Path (Join-Path $fixture.LocalRoot 'Engineering-Automation-Restore-Staging') -Target $outside | Out-Null
        $before = Get-TreeFingerprint $fixture.Root
        $rollbackManifest = Join-Path $fixture.LocalRoot $install.Json.rollbackManifestRelativePath
        $restore = Invoke-JsonScript $restoreScript @('-ManifestPath', $rollbackManifest, '-ExpectedManifestSha', $install.Json.rollbackManifestSha256, '-Apply', '-Json')
        Assert-Equal $restore.ExitCode 2 $restore.Raw
        Assert-Equal $restore.Json.ruleId 'REPARSE_POINT_REJECTED' 'restore staging junction used the wrong denial'
        Assert-Equal (Get-TreeFingerprint $fixture.Root) $before 'rejected restore changed the installed state'
        Assert-Equal (Get-TreeFingerprint $outside) '' 'restore wrote through the staging junction'
    }

    Invoke-Test 'restore recovers current installation when a later target cannot be replaced' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $before = Get-TreeFingerprint $fixture.Root
        $lockedPath = Join-Path $fixture.ClaudeRoot 'CLAUDE.md'
        $lock = [IO.File]::Open($lockedPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $rollbackManifest = Join-Path $fixture.LocalRoot $install.Json.rollbackManifestRelativePath
            $restore = Invoke-JsonScript $restoreScript @('-ManifestPath', $rollbackManifest, '-ExpectedManifestSha', $install.Json.rollbackManifestSha256, '-Apply', '-Json')
        }
        finally { $lock.Dispose() }
        Assert-Equal $restore.ExitCode 2 $restore.Raw
        Assert-Equal $restore.Json.ruleId 'ROLLBACK_APPLY_FAILED_RECOVERED' 'restore did not report successful recovery'
        Assert-Equal (Get-TreeFingerprint $fixture.Root) $before 'failed restore left a partial installation'
    }

    Invoke-Test 'installer surfaces automatic rollback failure' {
        $fixture = New-InstallationFixture
        $source = New-TestDirectory -Prefix 'engineering-install-source'
        foreach ($name in @('bootstrap', 'scripts', 'skills', 'templates')) {
            Copy-Item -LiteralPath (Join-Path $repoRoot $name) -Destination (Join-Path $source $name) -Recurse
        }
        Write-Utf8 (Join-Path $source 'scripts/Test-EngineeringInstallation.ps1') "exit 2`n"
        Write-Utf8 (Join-Path $source 'scripts/Restore-EngineeringAutomation.ps1') "exit 2`n"
        $arguments = @('-SourceRoot', $source, '-UserProfileRoot', $fixture.UserRoot, '-LocalAppDataRoot', $fixture.LocalRoot, '-SharedBrainRoot', $fixture.BrainRoot, '-AutomationRef', '2222222222222222222222222222222222222222', '-Apply', '-Json')
        $result = Invoke-JsonScript (Join-Path $source 'scripts/Install-EngineeringAutomation.ps1') $arguments
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'INSTALL_ROLLBACK_FAILED' 'automatic rollback failure was hidden'
    }

    Invoke-Test 'restore accepts a trusted legacy manifest that owned Codex hooks' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $rollbackManifest = Join-Path $fixture.LocalRoot $install.Json.rollbackManifestRelativePath
        $backupRoot = Split-Path -Parent $rollbackManifest
        $legacySnapshot = Join-Path $backupRoot 'snapshots/codex-hooks.bin'
        [IO.File]::WriteAllBytes($legacySnapshot, $fixture.CodexHooksBytes)
        $manifest = Get-Content -LiteralPath $rollbackManifest -Raw | ConvertFrom-Json
        $manifest.targets = @($manifest.targets) + [pscustomobject][ordered]@{
            id = 'codex-hooks'
            path = Join-Path $fixture.CodexRoot 'hooks.json'
            priorState = 'file'
            backup = 'snapshots/codex-hooks.bin'
            backupDigest = (Get-FileHash -LiteralPath $legacySnapshot -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        Write-Utf8 $rollbackManifest (($manifest | ConvertTo-Json -Depth 20) + "`n")
        Write-Utf8 (Join-Path $fixture.CodexRoot 'hooks.json') "{}`n"
        $manifestSha = (Get-FileHash -LiteralPath $rollbackManifest -Algorithm SHA256).Hash.ToLowerInvariant()
        $restore = Invoke-JsonScript $restoreScript @('-ManifestPath', $rollbackManifest, '-ExpectedManifestSha', $manifestSha, '-Apply', '-Json')
        Assert-Equal $restore.ExitCode 0 $restore.Raw
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.CodexRoot 'hooks.json')))) ([Convert]::ToBase64String($fixture.CodexHooksBytes)) 'legacy Codex hook snapshot was not restored'
    }

    Invoke-Test 'rollback restores exact prior global bytes and removes new integration' {
        $fixture = New-InstallationFixture
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply)
        Assert-Equal $install.ExitCode 0 $install.Raw
        $rollbackManifest = Join-Path $fixture.LocalRoot $install.Json.rollbackManifestRelativePath
        $restore = Invoke-JsonScript $restoreScript @('-ManifestPath', $rollbackManifest, '-ExpectedManifestSha', $install.Json.rollbackManifestSha256, '-Apply', '-Json')
        Assert-Equal $restore.ExitCode 0 $restore.Raw
        Assert-Equal $restore.Json.state 'ROLLED_BACK' 'rollback state is wrong'
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.ClaudeRoot 'CLAUDE.md')))) ([Convert]::ToBase64String($fixture.ClaudeBytes)) 'Claude rules were not restored byte-for-byte'
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.CodexRoot 'AGENTS.md')))) ([Convert]::ToBase64String($fixture.CodexBytes)) 'Codex rules were not restored byte-for-byte'
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.ClaudeRoot 'settings.json')))) ([Convert]::ToBase64String($fixture.ClaudeSettingsBytes)) 'Claude settings were not restored byte-for-byte'
        Assert-Equal ([Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $fixture.CodexRoot 'hooks.json')))) ([Convert]::ToBase64String($fixture.CodexHooksBytes)) 'Codex hooks were not restored byte-for-byte'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.ClaudeRoot 'skills/engineering-project-bootstrap'))) 'Claude skill remained after rollback'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.UserRoot '.agents/skills/engineering-project-bootstrap'))) 'Codex skill remained after rollback'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $fixture.LocalRoot 'Engineering-Automation'))) 'runtime remained after rollback'
    }

    Invoke-Test 'opaque preflight dispatches Preview and Apply with the installed automation ref' {
        $fixture = New-InstallationFixture
        $automationRef = '1111111111111111111111111111111111111111'
        $install = Invoke-JsonScript $installScript (Get-InstallArguments $fixture -Apply -AutomationRef $automationRef)
        Assert-Equal $install.ExitCode 0 $install.Raw

        $rules = Get-Content -LiteralPath (Join-Path $fixture.CodexRoot 'AGENTS.md') -Raw
        $block = [regex]::Match($rules, '(?s)<!-- ENGINEERING_PROJECT_BOOTSTRAP:START -->.*?<!-- ENGINEERING_PROJECT_BOOTSTRAP:END -->').Value
        $commands = [regex]::Matches($block, 'pwsh -NoProfile -EncodedCommand [A-Za-z0-9+/]+={0,2}')
        Assert-Equal $commands.Count 1 'global block must expose exactly one opaque dispatcher'
        $command = $commands[0].Value

        $target = New-TestDirectory -Prefix 'engineering-preflight-target'
        & git -C $target init -b main | Out-Null
        Write-Utf8 (Join-Path $target '.engineering/ci/verify.ps1') "Write-Output 'VERIFY_OK'`n"
        Write-Utf8 (Join-Path $target '.engineering/ci/package.ps1') "Write-Output 'PACKAGE_OK'`n"
        $request = @{
            ENGINEERING_BOOTSTRAP_TARGET = $target
            ENGINEERING_BOOTSTRAP_PROFILE = 'powershell'
            ENGINEERING_BOOTSTRAP_VERIFICATION_ADAPTER = '.engineering/ci/verify.ps1'
            ENGINEERING_BOOTSTRAP_PACKAGING_ADAPTER = '.engineering/ci/package.ps1'
            ENGINEERING_BOOTSTRAP_AUTHORITY = 'none'
        }

        $request.ENGINEERING_BOOTSTRAP_MODE = 'Apply'
        $denied = Invoke-InstalledHook -Command $command -UserRoot $fixture.UserRoot -LocalRoot $fixture.LocalRoot -RequestEnvironment $request
        Assert-Equal $denied.ExitCode 2 $denied.Raw
        Assert-Equal $denied.Json.ruleId 'REQUEST_AUTHORITY_REQUIRED' 'dispatcher allowed Apply without matching authority'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $target '.engineering/pipeline.json'))) 'denied Apply mutated the target'

        $request.ENGINEERING_BOOTSTRAP_MODE = 'Preview'
        $preview = Invoke-InstalledHook -Command $command -UserRoot $fixture.UserRoot -LocalRoot $fixture.LocalRoot -RequestEnvironment $request
        Assert-Equal $preview.ExitCode 0 $preview.Raw
        Assert-Equal $preview.Json.state 'PREVIEW_NEW' 'opaque dispatcher did not reach Preview'

        $request.ENGINEERING_BOOTSTRAP_MODE = 'Apply'
        $request.ENGINEERING_BOOTSTRAP_AUTHORITY = 'new'
        $apply = Invoke-InstalledHook -Command $command -UserRoot $fixture.UserRoot -LocalRoot $fixture.LocalRoot -RequestEnvironment $request
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        Assert-Equal $apply.Json.state 'APPLIED' 'opaque dispatcher did not reach authorized Apply'
        $marker = Get-Content -LiteralPath (Join-Path $target '.engineering/pipeline.json') -Raw | ConvertFrom-Json
        Assert-Equal $marker.automationRef $automationRef 'installed runtime did not supply the configured automation ref'

        $coexistTarget = New-TestDirectory -Prefix 'engineering-preflight-coexist-target'
        & git -C $coexistTarget init -b main | Out-Null
        Write-Utf8 (Join-Path $coexistTarget 'README.md') "# Existing`n"
        & git -C $coexistTarget add -- README.md | Out-Null
        & git -C $coexistTarget -c user.name='Automation Test' -c user.email='automation-test@example.invalid' commit -m 'test: existing' | Out-Null
        Write-Utf8 (Join-Path $coexistTarget '.engineering/ci/verify.ps1') "Write-Output 'VERIFY_OK'`n"
        Write-Utf8 (Join-Path $coexistTarget '.github/workflows/ci.yml') "name: Mature CI`n"
        $customHash = (Get-FileHash -LiteralPath (Join-Path $coexistTarget '.github/workflows/ci.yml') -Algorithm SHA256).Hash
        $coexistRequest = @{
            ENGINEERING_BOOTSTRAP_MODE = 'Preview'
            ENGINEERING_BOOTSTRAP_TARGET = $coexistTarget
            ENGINEERING_BOOTSTRAP_WORKFLOW_MODE = 'coexist'
            ENGINEERING_BOOTSTRAP_PROFILE = 'node'
            ENGINEERING_BOOTSTRAP_VERIFICATION_ADAPTER = '.engineering/ci/verify.ps1'
            ENGINEERING_BOOTSTRAP_PACKAGING_ADAPTER = ''
            ENGINEERING_BOOTSTRAP_AUTHORITY = 'none'
        }
        $coexistPreview = Invoke-InstalledHook -Command $command -UserRoot $fixture.UserRoot -LocalRoot $fixture.LocalRoot -RequestEnvironment $coexistRequest
        Assert-Equal $coexistPreview.ExitCode 0 $coexistPreview.Raw
        Assert-Equal $coexistPreview.Json.state 'PREVIEW_EXISTING' 'opaque dispatcher did not route coexist Preview'
        Assert-True (@($coexistPreview.Json.files) -contains '.github/workflows/engineering-verify.yml') 'coexist Preview omitted namespaced workflow'
        Assert-Equal (Get-FileHash -LiteralPath (Join-Path $coexistTarget '.github/workflows/ci.yml') -Algorithm SHA256).Hash $customHash 'coexist Preview changed mature CI'
    }
}
finally {
    foreach ($path in @($script:TempRoots)) {
        if (Test-Path -LiteralPath $path) {
            Get-ChildItem -LiteralPath $path -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending |
                Remove-Item -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Output "RESULT passed=$script:Passed failed=$script:Failed"
if ($script:Failed -gt 0) { exit 1 }
