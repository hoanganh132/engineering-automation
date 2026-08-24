[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$stateScript = Join-Path $repoRoot 'scripts/Get-EngineeringBootstrapState.ps1'
$enableScript = Join-Path $repoRoot 'scripts/Enable-EngineeringPipeline.ps1'
$testScript = Join-Path $repoRoot 'scripts/Test-EngineeringEnrollment.ps1'
$commonScript = Join-Path $repoRoot 'scripts/EngineeringAutomation.Common.ps1'
$automationRef = '1111111111111111111111111111111111111111'
$script:Passed = 0
$script:Failed = 0
$script:TempRoots = [Collections.Generic.List[string]]::new()
$script:TestReparsePoints = [Collections.Generic.List[string]]::new()

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) { throw "$Message expected=<$Expected> actual=<$Actual>" }
}

function Invoke-Test {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:Passed++
        Write-Output "PASS $Name"
    }
    catch {
        $script:Failed++
        Write-Output "FAIL $Name | $($_.Exception.Message)"
    }
}

function New-TestRepository {
    param([switch]$WithHead)
    $path = Join-Path ([IO.Path]::GetTempPath()) ('engineering-automation-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path | Out-Null
    $script:TempRoots.Add($path)
    & git -C $path init -b main | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'TEST_GIT_INIT_FAILED' }
    & git -C $path config user.name 'Automation Test' | Out-Null
    & git -C $path config user.email 'automation-test@example.invalid' | Out-Null
    if ($WithHead) {
        [IO.File]::WriteAllText((Join-Path $path 'README.md'), "# Existing`n", [Text.UTF8Encoding]::new($false))
        & git -C $path add -- README.md | Out-Null
        & git -C $path commit -m 'test: baseline' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'TEST_GIT_COMMIT_FAILED' }
    }
    return $path
}

function Add-TestAdapters {
    param([string]$Repository, [switch]$WritesSentinel)
    $adapterRoot = Join-Path $Repository '.engineering/ci'
    New-Item -ItemType Directory -Path $adapterRoot -Force | Out-Null
    $verify = Join-Path $adapterRoot 'verify.ps1'
    $package = Join-Path $adapterRoot 'package.ps1'
    $verifyBody = if ($WritesSentinel) {
        "[IO.File]::WriteAllText((Join-Path `$PSScriptRoot '../../adapter-ran.txt'),'ran')`n"
    }
    else { "Write-Output 'verify fixture'`n" }
    [IO.File]::WriteAllText($verify, $verifyBody, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($package, "Write-Output 'package fixture'`n", [Text.UTF8Encoding]::new($false))
}

function Add-TestAlternateAdapters {
    param([string]$Repository)
    $adapterRoot = Join-Path $Repository '.engineering/ci'
    [IO.File]::WriteAllText((Join-Path $adapterRoot 'verify-alt.ps1'), "Write-Output 'alternate verify fixture'`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $adapterRoot 'package-alt.ps1'), "Write-Output 'alternate package fixture'`n", [Text.UTF8Encoding]::new($false))
}

function Get-TreeFingerprint {
    param([string]$Root)
    $rows = foreach ($item in Get-ChildItem -LiteralPath $Root -Recurse -Force) {
        $relative = [IO.Path]::GetRelativePath($Root, $item.FullName).Replace('\', '/')
        if ($relative -eq '.git' -or $relative.StartsWith('.git/', [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            "L|$relative"
        }
        elseif ($item.PSIsContainer) {
            "D|$relative"
        }
        else {
            "F|$relative|$((Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant())"
        }
    }
    return (@($rows | Sort-Object) -join "`n")
}

function Get-EnrollmentSnapshot {
    param([string]$Repository)
    $markerPath = Join-Path $Repository '.engineering/pipeline.json'
    $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
    $paths = @($marker.managedFiles.path) + @($marker.projectFiles.path) + '.engineering/pipeline.json'
    $rows = foreach ($relative in $paths | Sort-Object -Unique) {
        $file = Join-Path $Repository $relative
        $item = Get-Item -LiteralPath $file
        "$relative|$((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant())|$($item.LastWriteTimeUtc.Ticks)"
    }
    return ($rows -join "`n")
}

function Invoke-AutomationScript {
    param([string]$Script, [string[]]$Arguments)
    if (-not (Test-Path -LiteralPath $Script -PathType Leaf)) {
        return [pscustomobject]@{ ExitCode = 127; Json = $null; Raw = 'SCRIPT_MISSING' }
    }
    $lines = @(& pwsh -NoProfile -File $Script @Arguments 2>&1)
    $exit = $LASTEXITCODE
    $raw = ($lines -join "`n").Trim()
    $json = $null
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        try { $json = $raw | ConvertFrom-Json -ErrorAction Stop } catch { }
    }
    return [pscustomobject]@{ ExitCode = $exit; Json = $json; Raw = $raw }
}

function New-FaultInjectedEnableScript {
    param([Parameter(Mandatory)][string]$Needle, [Parameter(Mandatory)][string]$Replacement)
    $sourceRoot = Join-Path ([IO.Path]::GetTempPath()) ('engineering-automation-source-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $sourceRoot | Out-Null
    $script:TempRoots.Add($sourceRoot)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'scripts') -Destination (Join-Path $sourceRoot 'scripts') -Recurse
    Copy-Item -LiteralPath (Join-Path $repoRoot 'templates') -Destination (Join-Path $sourceRoot 'templates') -Recurse
    $path = Join-Path $sourceRoot 'scripts/Enable-EngineeringPipeline.ps1'
    $text = [IO.File]::ReadAllText($path)
    if ([regex]::Matches($text, [regex]::Escape($Needle)).Count -ne 1) { throw 'FAULT_INJECTION_ANCHOR_INVALID' }
    [IO.File]::WriteAllText($path, $text.Replace($Needle, $Replacement), [Text.UTF8Encoding]::new($false))
    return $path
}

try {
    Invoke-Test 'non-repository Detect returns NO_REPO without writes' {
        $path = Join-Path ([IO.Path]::GetTempPath()) ('engineering-no-repo-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $path | Out-Null
        $script:TempRoots.Add($path)
        $before = Get-TreeFingerprint $path
        $result = Invoke-AutomationScript $stateScript @('-TargetPath', $path, '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'NO_REPO' 'wrong Detect state'
        Assert-Equal (Get-TreeFingerprint $path) $before 'Detect mutated a non-repository'
    }

    Invoke-Test 'new repository preview is zero-write' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'PREVIEW_NEW' 'wrong preview state'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'preview changed the repository'
    }

    Invoke-Test 'authorized new Apply is idempotent and current' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $first = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $first.ExitCode 0 $first.Raw
        Assert-Equal $first.Json.state 'APPLIED' 'first Apply did not publish'
        $validation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $validation.ExitCode 0 $validation.Raw
        Assert-Equal $validation.Json.state 'CURRENT' 'enrollment is not current after Apply'
        $beforeSecond = Get-EnrollmentSnapshot $repo
        Start-Sleep -Milliseconds 25
        $second = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $second.ExitCode 0 $second.Raw
        Assert-Equal $second.Json.state 'ENROLLMENT_CURRENT' 'second Apply was not a no-op'
        Assert-Equal (Get-EnrollmentSnapshot $repo) $beforeSecond 'second Apply changed hashes or mtimes'
    }

    Invoke-Test 'profile casing is canonicalized before enrollment' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'Node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $marker = Get-Content -LiteralPath (Join-Path $repo '.engineering/pipeline.json') -Raw | ConvertFrom-Json
        Assert-True ([string]$marker.profile -ceq 'node') 'marker persisted non-canonical profile casing'
        Assert-Equal $marker.runner 'ubuntu-latest' 'profile casing selected the wrong runner'
        $second = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $second.ExitCode 0 $second.Raw
        Assert-Equal $second.Json.state 'ENROLLMENT_CURRENT' 'canonical profile repeat was not zero-diff'
    }

    Invoke-Test 'CURRENT enrollment does not ignore requested profile adapters or automation ref' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        Add-TestAlternateAdapters $repo
        $first = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $first.ExitCode 0 $first.Raw
        $before = Get-TreeFingerprint $repo
        $cases = @(
            @('-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef),
            @('-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify-alt.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef),
            @('-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package-alt.ps1', '-AutomationRef', $automationRef),
            @('-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', '2222222222222222222222222222222222222222')
        )
        foreach ($case in $cases) {
            $arguments = @('-TargetPath', $repo) + $case + @('-Apply', '-AuthorizeNew', '-Json')
            $result = Invoke-AutomationScript $enableScript $arguments
            Assert-Equal $result.ExitCode 0 $result.Raw
            Assert-Equal $result.Json.state 'REPAIR_PREVIEW' 'requested configuration mismatch was ignored'
            Assert-Equal $result.Json.reason 'REQUESTED_CONFIGURATION_MISMATCH' 'wrong mismatch reason'
            Assert-True (@($result.Json.files) -contains '.engineering/pipeline.json') 'repair preview did not identify the marker update'
            Assert-Equal (Get-TreeFingerprint $repo) $before 'configuration mismatch mutated the repository'
        }
    }

    Invoke-Test 'authorized existing Apply upgrades the pinned automation ref' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        $first = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $first.ExitCode 0 $first.Raw
        $nextRef = '2222222222222222222222222222222222222222'
        $dependabotPath = Join-Path $repo '.github/dependabot.yml'
        $dependabotText = [IO.File]::ReadAllText($dependabotPath).Replace("`r`n", "`n").Replace("`r", "`n")
        [IO.File]::WriteAllText($dependabotPath, $dependabotText.Replace("`n", "`r`n"), [Text.UTF8Encoding]::new($false))
        $dependabotMtime = (Get-Item -LiteralPath $dependabotPath).LastWriteTimeUtc.Ticks
        $upgrade = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $nextRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $upgrade.ExitCode 0 $upgrade.Raw
        Assert-Equal $upgrade.Json.state 'APPLIED' 'authorized existing upgrade did not apply'
        Assert-Equal $upgrade.Json.reason 'EXISTING_BASELINE_UPDATED' 'existing upgrade reported the wrong reason'
        Assert-Equal (@($upgrade.Json.files | Sort-Object) -join "`n") ((@('.engineering/pipeline.json', '.github/workflows/ci.yml', '.github/workflows/release.yml') | Sort-Object) -join "`n") 'existing upgrade did not report the exact changed paths'
        Assert-Equal (Get-Item -LiteralPath $dependabotPath).LastWriteTimeUtc.Ticks $dependabotMtime 'existing upgrade rewrote an unchanged managed file'
        $marker = Get-Content -LiteralPath (Join-Path $repo '.engineering/pipeline.json') -Raw | ConvertFrom-Json
        Assert-Equal $marker.automationRef $nextRef 'existing upgrade did not persist the new immutable ref'
        $validation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $validation.ExitCode 0 $validation.Raw
        Assert-Equal $validation.Json.state 'CURRENT' 'upgraded enrollment is not current'
        $beforeRepeat = Get-EnrollmentSnapshot $repo
        $repeat = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $nextRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $repeat.Json.state 'ENROLLMENT_CURRENT' 'repeated existing upgrade was not idempotent'
        Assert-Equal (Get-EnrollmentSnapshot $repo) $beforeRepeat 'repeated existing upgrade changed hashes or mtimes'
    }

    Invoke-Test 'failed existing upgrade restores the prior managed baseline' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        $first = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $first.ExitCode 0 $first.Raw
        $before = Get-TreeFingerprint $repo
        $lockedPath = Join-Path $repo '.github/workflows/release.yml'
        $lock = [IO.File]::Open($lockedPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $upgrade = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', '2222222222222222222222222222222222222222', '-Apply', '-AuthorizeExisting', '-Json')
        }
        finally { $lock.Dispose() }
        Assert-Equal $upgrade.ExitCode 4 $upgrade.Raw
        Assert-Equal $upgrade.Json.reason 'MANAGED_UPDATE_FAILED_RECOVERED' 'failed update did not report successful rollback'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'failed update did not restore the prior bytes'
        $validation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $validation.Json.state 'CURRENT' 'failed update left enrollment stale'
    }

    Invoke-Test 'post-replace failure restores the file that was already moved' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        $first = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $first.ExitCode 0 $first.Raw
        $before = Get-TreeFingerprint $repo
        $needle = '[IO.File]::Move($pending, $target, $true)'
        $replacement = @'
[IO.File]::Move($pending, $target, $true)
        if (-not (Get-Variable -Name EngineeringInjectedPostMove -Scope Script -ErrorAction SilentlyContinue)) {
            $script:EngineeringInjectedPostMove = $true
            throw 'INJECTED_POST_MOVE_FAILURE'
        }
'@
        $faultedScript = New-FaultInjectedEnableScript -Needle $needle -Replacement $replacement.TrimEnd()
        $upgrade = Invoke-AutomationScript $faultedScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', '2222222222222222222222222222222222222222', '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $upgrade.ExitCode 4 $upgrade.Raw
        Assert-Equal $upgrade.Json.reason 'MANAGED_UPDATE_FAILED_RECOVERED' 'post-replace fault reported the wrong recovery state'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'post-replace fault left the moved file mutated'
    }

    Invoke-Test 'concurrent change is preserved and reported after rolling back owned writes' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        $first = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $first.ExitCode 0 $first.Raw
        $ciPath = Join-Path $repo '.github/workflows/ci.yml'
        $markerPath = Join-Path $repo '.engineering/pipeline.json'
        $ciBefore = (Get-FileHash -LiteralPath $ciPath -Algorithm SHA256).Hash
        $markerBefore = (Get-FileHash -LiteralPath $markerPath -Algorithm SHA256).Hash
        $needle = '$null = Write-EngineeringExistingFileAtomic -Repository $Repository -RelativePath $plan.RelativePath -Bytes $plan.DesiredBytes -ExpectedCurrentSha256 $plan.OriginalSha256 -ReplacementAttempted ([ref]$replacementAttempted)'
        $replacement = @'
if ($plan.RelativePath -eq '.github/workflows/release.yml' -and -not (Get-Variable -Name EngineeringInjectedConcurrentChange -Scope Script -ErrorAction SilentlyContinue)) {
                $script:EngineeringInjectedConcurrentChange = $true
                [IO.File]::AppendAllText((Join-Path $Repository $plan.RelativePath), "# concurrent change`n", [Text.UTF8Encoding]::new($false))
            }
            $null = Write-EngineeringExistingFileAtomic -Repository $Repository -RelativePath $plan.RelativePath -Bytes $plan.DesiredBytes -ExpectedCurrentSha256 $plan.OriginalSha256 -ReplacementAttempted ([ref]$replacementAttempted)
'@
        $faultedScript = New-FaultInjectedEnableScript -Needle $needle -Replacement $replacement.TrimEnd()
        $upgrade = Invoke-AutomationScript $faultedScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', '2222222222222222222222222222222222222222', '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $upgrade.ExitCode 4 $upgrade.Raw
        Assert-Equal $upgrade.Json.reason 'MANAGED_CONCURRENT_CHANGE' 'concurrent update was reported as a recovered baseline'
        Assert-Equal (Get-FileHash -LiteralPath $ciPath -Algorithm SHA256).Hash $ciBefore 'owned CI write was not rolled back after concurrency denial'
        Assert-Equal (Get-FileHash -LiteralPath $markerPath -Algorithm SHA256).Hash $markerBefore 'marker changed despite concurrency denial'
        Assert-True ((Get-Content -LiteralPath (Join-Path $repo '.github/workflows/release.yml') -Raw) -like '*# concurrent change*') 'concurrent change was overwritten'
    }

    Invoke-Test 'CURRENT requires canonical managed inventory and project roles' {
        $mutations = @(
            @{ Name = 'missing project inventory'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Apply = { param($marker) $marker.projectFiles = @() } },
            @{ Name = 'duplicate managed inventory'; Reason = 'MANAGED_INVENTORY_MISMATCH'; Apply = { param($marker) $marker.managedFiles = @($marker.managedFiles[0], $marker.managedFiles[0], $marker.managedFiles[2]) } },
            @{ Name = 'duplicate project role'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Apply = { param($marker) $marker.projectFiles[1].role = 'verification' } },
            @{ Name = 'adapter field disagrees with role inventory'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Apply = { param($marker) $marker.verificationAdapter = '.engineering/ci/package.ps1' } }
        )
        foreach ($mutation in $mutations) {
            $repo = New-TestRepository
            Add-TestAdapters $repo
            $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
            Assert-Equal $apply.ExitCode 0 $apply.Raw
            $markerPath = Join-Path $repo '.engineering/pipeline.json'
            $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
            & $mutation.Apply $marker
            [IO.File]::WriteAllText($markerPath, (($marker | ConvertTo-Json -Depth 12) + "`n"), [Text.UTF8Encoding]::new($false))
            $result = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
            Assert-Equal $result.ExitCode 3 "$($mutation.Name): $($result.Raw)"
            Assert-Equal $result.Json.state 'STALE' "$($mutation.Name): wrong state"
            Assert-Equal $result.Json.reason $mutation.Reason "$($mutation.Name): wrong reason"
        }
    }

    Invoke-Test 'marker records canonical inventory roles and hash modes' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $marker = Get-Content -LiteralPath (Join-Path $repo '.engineering/pipeline.json') -Raw | ConvertFrom-Json
        $managedRoles = @($marker.managedFiles | ForEach-Object { "$($_.role)|$($_.path)|$($_.hashMode)" })
        Assert-Equal ($managedRoles -join "`n") (@(
            'ci-workflow|.github/workflows/ci.yml|text-lf',
            'release-workflow|.github/workflows/release.yml|text-lf',
            'dependency-updates|.github/dependabot.yml|text-lf'
        ) -join "`n") 'managed inventory is not canonical'
        $projectRoles = @($marker.projectFiles | ForEach-Object { "$($_.role)|$($_.path)|$($_.hashMode)" })
        Assert-Equal ($projectRoles -join "`n") (@(
            'verification|.engineering/ci/verify.ps1|text-lf',
            'packaging|.engineering/ci/package.ps1|text-lf'
        ) -join "`n") 'project role inventory is not canonical'
    }

    Invoke-Test 'text-lf hashes remain current after CRLF checkout conversion' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        foreach ($relative in @('.github/workflows/ci.yml', '.engineering/ci/verify.ps1')) {
            $path = Join-Path $repo $relative
            $canonical = [IO.File]::ReadAllText($path).Replace("`r`n", "`n").Replace("`r", "`n")
            [IO.File]::WriteAllText($path, $canonical.Replace("`n", "`r`n"), [Text.UTF8Encoding]::new($false))
        }
        $result = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'CURRENT' 'line-ending conversion made enrollment stale'
    }

    Invoke-Test 'text-lf hashing accepts empty adapter files' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        [IO.File]::WriteAllText((Join-Path $repo '.engineering/ci/verify.ps1'), '', [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $repo '.engineering/ci/package.ps1'), '', [Text.UTF8Encoding]::new($false))
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $result = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'CURRENT' 'empty text adapters could not be validated'
    }

    Invoke-Test 'canonical relative paths reject control and non-allowlisted characters' {
        . $commonScript
        $invalidPaths = @(
            ".engineering/ci/verify`nINJECT=1.ps1",
            ".engineering/ci/verify`t.ps1",
            '.engineering/ci/verify script.ps1',
            '.engineering/ci/xác-minh.ps1'
        )
        foreach ($path in $invalidPaths) {
            $reason = $null
            try { $null = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $path }
            catch { $reason = ($_.Exception.Message -split "`r?`n")[0] }
            Assert-Equal $reason 'PATH_CHARACTER_REJECTED' 'unsafe relative path character was accepted'
        }
        Assert-Equal (ConvertTo-EngineeringCanonicalRelativePath -RelativePath '.engineering\ci\verify.ps1') '.engineering/ci/verify.ps1' 'valid ASCII path did not canonicalize'
    }

    Invoke-Test 'binary hash mode preserves raw bytes without text normalization' {
        . $commonScript
        $root = Join-Path ([IO.Path]::GetTempPath()) ('engineering-automation-binary-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root | Out-Null
        $script:TempRoots.Add($root)
        $path = Join-Path $root 'fixture.bin'
        [IO.File]::WriteAllBytes($path, [byte[]]@(0, 13, 10, 255, 13, 1, 10))
        $expected = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $record = Get-EngineeringFileHashRecord -Path $path -HashMode 'binary'
        Assert-Equal $record.HashMode 'binary' 'binary policy was not recorded'
        Assert-Equal $record.Sha256 $expected 'binary bytes were normalized before hashing'
    }

    Invoke-Test 'existing repository without authority remains preview-only' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'PREVIEW_EXISTING' 'existing repository was not preview-only'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'existing repository changed without authority'
    }

    Invoke-Test 'conflicting managed file fails closed without writes' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $workflowRoot = Join-Path $repo '.github/workflows'
        New-Item -ItemType Directory -Path $workflowRoot -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $workflowRoot 'ci.yml'), "name: existing`n", [Text.UTF8Encoding]::new($false))
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.state 'CONFLICT' 'conflict did not fail closed'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'conflict path changed files'
    }

    Invoke-Test 'junction in managed path fails closed without escape writes' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $outside = Join-Path ([IO.Path]::GetTempPath()) ('engineering-automation-outside-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $outside | Out-Null
        $script:TempRoots.Add($outside)
        $junction = Join-Path $repo '.github'
        New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null
        $script:TestReparsePoints.Add($junction)
        $beforeRepo = Get-TreeFingerprint $repo
        $beforeOutside = Get-TreeFingerprint $outside
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $result.ExitCode 4 $result.Raw
        Assert-Equal $result.Json.state 'UNSUPPORTED' 'junction was not rejected'
        Assert-Equal $result.Json.reason 'REPARSE_POINT_REJECTED' 'wrong junction rejection reason'
        Assert-Equal (Get-TreeFingerprint $repo) $beforeRepo 'junction rejection changed repository structure'
        Assert-Equal (Get-TreeFingerprint $outside) $beforeOutside 'managed write escaped through junction'
    }

    Invoke-Test 'atomic writer revalidates a stale path before writing' {
        . $commonScript
        $repo = New-TestRepository
        $outside = Join-Path ([IO.Path]::GetTempPath()) ('engineering-automation-race-outside-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $outside | Out-Null
        $script:TempRoots.Add($outside)
        $workflowRoot = Join-Path $repo '.github/workflows'
        New-Item -ItemType Directory -Path $workflowRoot -Force | Out-Null
        $null = Resolve-EngineeringRelativeFile -Repository $repo -RelativePath '.github/workflows/ci.yml'
        [IO.Directory]::Delete($workflowRoot)
        New-Item -ItemType Junction -Path $workflowRoot -Target $outside | Out-Null
        $script:TestReparsePoints.Add($workflowRoot)
        $beforeOutside = Get-TreeFingerprint $outside
        $createdFiles = [Collections.Generic.List[string]]::new()
        $createdDirectories = [Collections.Generic.List[string]]::new()
        $reason = $null
        try {
            Write-EngineeringFileAtomic -Repository $repo -RelativePath '.github/workflows/ci.yml' -Content "name: blocked`n" -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories
        }
        catch {
            $reason = ($_.Exception.Message -split "`r?`n")[0]
        }
        Assert-Equal $reason 'REPARSE_POINT_REJECTED' 'atomic writer trusted a stale resolved path'
        Assert-Equal (Get-TreeFingerprint $outside) $beforeOutside 'atomic write escaped after path replacement'
        Assert-Equal $createdFiles.Count 0 'rejected atomic write recorded a file'
    }

    Invoke-Test 'pending cleanup refuses a reparse escape' {
        . $commonScript
        $repo = New-TestRepository
        $outside = Join-Path ([IO.Path]::GetTempPath()) ('engineering-automation-cleanup-outside-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $outside | Out-Null
        $script:TempRoots.Add($outside)
        $workflowRoot = Join-Path $repo '.github/workflows'
        New-Item -ItemType Directory -Path (Split-Path -Parent $workflowRoot) -Force | Out-Null
        New-Item -ItemType Junction -Path $workflowRoot -Target $outside | Out-Null
        $script:TestReparsePoints.Add($workflowRoot)
        $outsidePending = Join-Path $outside '.engineering-pending-fixed'
        [IO.File]::WriteAllText($outsidePending, 'outside', [Text.UTF8Encoding]::new($false))
        $logicalPending = Join-Path $workflowRoot '.engineering-pending-fixed'
        Remove-EngineeringPendingFileSafely -Repository $repo -Path $logicalPending
        Assert-True (Test-Path -LiteralPath $outsidePending -PathType Leaf) 'pending cleanup deleted through a reparse point'
        Assert-Equal ([IO.File]::ReadAllText($outsidePending)) 'outside' 'pending cleanup modified an outside file'
    }

    Invoke-Test 'rollback removes tracked files and newly created empty directories' {
        . $commonScript
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $before = Get-TreeFingerprint $repo
        $createdFiles = [Collections.Generic.List[string]]::new()
        $createdDirectories = [Collections.Generic.List[string]]::new()
        Write-EngineeringFileAtomic -Repository $repo -RelativePath '.github/workflows/ci.yml' -Content "name: temporary`n" -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories
        Assert-True ($createdFiles.Count -gt 0 -and $createdDirectories.Count -gt 0) 'test setup did not create rollback targets'
        Undo-EngineeringCreatedPaths -Repository $repo -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories
        Assert-Equal (Get-TreeFingerprint $repo) $before 'rollback did not restore the exact file and directory tree'
    }

    Invoke-Test 'rollback reports incomplete cleanup instead of swallowing it' {
        . $commonScript
        $repo = New-TestRepository
        $createdDirectory = Join-Path $repo '.github'
        New-Item -ItemType Directory -Path $createdDirectory | Out-Null
        [IO.File]::WriteAllText((Join-Path $createdDirectory 'concurrent.txt'), 'preserve', [Text.UTF8Encoding]::new($false))
        $createdFiles = [Collections.Generic.List[string]]::new()
        $createdDirectories = [Collections.Generic.List[string]]::new()
        $createdDirectories.Add($createdDirectory)
        $reason = $null
        try { Undo-EngineeringCreatedPaths -Repository $repo -CreatedFiles $createdFiles -CreatedDirectories $createdDirectories }
        catch { $reason = ($_.Exception.Message -split "`r?`n")[0] }
        Assert-Equal $reason 'ROLLBACK_INCOMPLETE' 'rollback swallowed an incomplete cleanup'
        Assert-True (Test-Path -LiteralPath (Join-Path $createdDirectory 'concurrent.txt') -PathType Leaf) 'rollback deleted an untracked concurrent file'
    }

    Invoke-Test 'failed Apply rolls back newly created directories' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        New-Item -ItemType Directory -Path (Join-Path $repo '.engineering/pipeline.json') | Out-Null
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $result.ExitCode 4 $result.Raw
        Assert-Equal $result.Json.state 'UNSUPPORTED' 'invalid marker destination did not fail closed'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'failed Apply left files or directories behind'
    }

    Invoke-Test 'coexist enrollment preserves mature pipeline files and needs no packaging adapter' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        Remove-Item -LiteralPath (Join-Path $repo '.engineering/ci/package.ps1')
        $workflowRoot = Join-Path $repo '.github/workflows'
        New-Item -ItemType Directory -Path $workflowRoot -Force | Out-Null
        $customFiles = [ordered]@{
            '.github/workflows/ci.yml' = "name: Mature CI`n"
            '.github/workflows/release.yml' = "name: Mature Release`n"
            '.github/dependabot.yml' = "version: 2`n"
        }
        foreach ($entry in $customFiles.GetEnumerator()) {
            $path = Join-Path $repo ([string]$entry.Key)
            New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
            [IO.File]::WriteAllText($path, [string]$entry.Value, [Text.UTF8Encoding]::new($false))
        }
        $customHashes = @{}
        foreach ($relative in $customFiles.Keys) { $customHashes[$relative] = (Get-FileHash -LiteralPath (Join-Path $repo $relative) -Algorithm SHA256).Hash }

        $before = Get-TreeFingerprint $repo
        $preview = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $automationRef, '-Json')
        Assert-Equal $preview.ExitCode 0 $preview.Raw
        Assert-Equal $preview.Json.state 'PREVIEW_EXISTING' 'coexist did not preview an existing repository'
        Assert-Equal ((@($preview.Json.files) | Sort-Object) -join "`n") ((@('.engineering/pipeline.json', '.github/workflows/engineering-verify.yml') | Sort-Object) -join "`n") 'coexist preview proposed the wrong paths'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'coexist preview mutated the repository'

        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        Assert-Equal $apply.Json.state 'APPLIED' 'coexist Apply failed'
        foreach ($relative in $customFiles.Keys) {
            Assert-Equal (Get-FileHash -LiteralPath (Join-Path $repo $relative) -Algorithm SHA256).Hash $customHashes[$relative] "coexist changed $relative"
        }
        Assert-True (Test-Path -LiteralPath (Join-Path $repo '.github/workflows/engineering-verify.yml') -PathType Leaf) 'namespaced verification workflow missing'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repo '.github/workflows/engineering-release.yml'))) 'coexist created release authority'
        $marker = Get-Content -LiteralPath (Join-Path $repo '.engineering/pipeline.json') -Raw | ConvertFrom-Json
        Assert-Equal $marker.workflowMode 'coexist' 'marker did not persist coexist mode'
        Assert-True ([string]::IsNullOrEmpty([string]$marker.packagingAdapter)) 'coexist marker retained a packaging adapter'
        Assert-Equal @($marker.projectFiles).Count 1 'coexist marker did not record exactly one project adapter'
        Assert-Equal @($marker.managedFiles).Count 1 'coexist marker did not record exactly one managed workflow'

        $validation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $validation.ExitCode 0 $validation.Raw
        $detect = Invoke-AutomationScript $stateScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $detect.ExitCode 0 $detect.Raw
        Assert-Equal $detect.Json.state 'CURRENT' 'default Detect did not recognize the persisted coexist enrollment'
        Assert-Equal $detect.Json.workflowMode 'coexist' 'Detect did not report the persisted coexist ownership mode'
        $repeat = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $automationRef, '-Json')
        Assert-Equal $repeat.ExitCode 0 $repeat.Raw
        Assert-Equal $repeat.Json.state 'ENROLLMENT_CURRENT' 'coexist repeat preview was not current'

        $nextRef = '2222222222222222222222222222222222222222'
        $upgradePreview = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $nextRef, '-Json')
        Assert-Equal $upgradePreview.ExitCode 0 $upgradePreview.Raw
        Assert-Equal $upgradePreview.Json.state 'REPAIR_PREVIEW' 'coexist ref upgrade did not require explicit authorization'
        Assert-Equal ((@($upgradePreview.Json.files) | Sort-Object) -join "`n") ((@('.engineering/pipeline.json', '.github/workflows/engineering-verify.yml') | Sort-Object) -join "`n") 'coexist ref upgrade proposed the wrong paths'

        $upgrade = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $nextRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $upgrade.ExitCode 0 $upgrade.Raw
        Assert-Equal $upgrade.Json.state 'APPLIED' 'authorized coexist ref upgrade did not apply'
        foreach ($relative in $customFiles.Keys) {
            Assert-Equal (Get-FileHash -LiteralPath (Join-Path $repo $relative) -Algorithm SHA256).Hash $customHashes[$relative] "coexist upgrade changed $relative"
        }
        $upgradedMarker = Get-Content -LiteralPath (Join-Path $repo '.engineering/pipeline.json') -Raw | ConvertFrom-Json
        Assert-Equal $upgradedMarker.automationRef $nextRef 'coexist upgrade did not persist the new immutable ref'
        Assert-Equal $upgradedMarker.workflowMode 'coexist' 'coexist upgrade changed workflow ownership mode'
        $upgradedValidation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $upgradedValidation.ExitCode 0 $upgradedValidation.Raw
        Assert-Equal $upgradedValidation.Json.state 'CURRENT' 'upgraded coexist enrollment is not current'
    }

    Invoke-Test 'coexist namespaced workflow collision fails closed without writes' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        Remove-Item -LiteralPath (Join-Path $repo '.engineering/ci/package.ps1')
        $path = Join-Path $repo '.github/workflows/engineering-verify.yml'
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [IO.File]::WriteAllText($path, "name: Existing namespaced workflow`n", [Text.UTF8Encoding]::new($false))
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.state 'CONFLICT' 'namespaced collision did not fail closed'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'collision changed repository files'
    }

    Invoke-Test 'coexist Detect classifies mature custom CI without claiming ownership' {
        $repo = New-TestRepository -WithHead
        $path = Join-Path $repo '.github/workflows/ci.yml'
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [IO.File]::WriteAllText($path, "name: Mature CI`n", [Text.UTF8Encoding]::new($false))
        $exclusive = Invoke-AutomationScript $stateScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $exclusive.ExitCode 0 $exclusive.Raw
        Assert-Equal $exclusive.Json.state 'CONFLICT' 'exclusive Detect did not protect existing CI'
        Assert-Equal $exclusive.Json.workflowMode 'exclusive' 'exclusive Detect did not report its selected ownership mode'
        $coexist = Invoke-AutomationScript $stateScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Json')
        Assert-Equal $coexist.ExitCode 0 $coexist.Raw
        Assert-Equal $coexist.Json.state 'UNMANAGED_EXISTING' 'coexist Detect claimed mature CI ownership'
        Assert-Equal $coexist.Json.workflowMode 'coexist' 'coexist Detect did not report its selected ownership mode'
    }

    Invoke-Test 'coexist failed Apply removes only newly owned paths' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        Remove-Item -LiteralPath (Join-Path $repo '.engineering/ci/package.ps1')
        $customPath = Join-Path $repo '.github/workflows/ci.yml'
        New-Item -ItemType Directory -Path (Split-Path -Parent $customPath) -Force | Out-Null
        [IO.File]::WriteAllText($customPath, "name: Mature CI`n", [Text.UTF8Encoding]::new($false))
        New-Item -ItemType Directory -Path (Join-Path $repo '.engineering/pipeline.json') | Out-Null
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $result.ExitCode 4 $result.Raw
        Assert-Equal (Get-TreeFingerprint $repo) $before 'coexist rollback changed custom files or left namespaced artifacts'
    }

    Invoke-Test 'workflow ownership mode cannot be changed implicitly' {
        $repo = New-TestRepository -WithHead
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $before = Get-TreeFingerprint $repo
        $switch = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-WorkflowMode', 'coexist', '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeExisting', '-Json')
        Assert-Equal $switch.ExitCode 4 $switch.Raw
        Assert-Equal $switch.Json.state 'UNSUPPORTED' 'workflow ownership mode change did not fail closed'
        Assert-Equal $switch.Json.reason 'WORKFLOW_MODE_CHANGE_NOT_SUPPORTED' 'workflow ownership mode change reported the wrong reason'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'workflow ownership mode change mutated managed files'
    }

    Invoke-Test 'legacy exclusive marker without workflowMode remains current' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $markerPath = Join-Path $repo '.engineering/pipeline.json'
        $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
        $marker.PSObject.Properties.Remove('workflowMode')
        [IO.File]::WriteAllText($markerPath, (($marker | ConvertTo-Json -Depth 12) + "`n"), [Text.UTF8Encoding]::new($false))
        $validation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $validation.ExitCode 0 $validation.Raw
        Assert-Equal $validation.Json.state 'CURRENT' 'legacy exclusive marker was not backward-compatible'
    }

    Invoke-Test 'workflow mode marker must use canonical lowercase' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $markerPath = Join-Path $repo '.engineering/pipeline.json'
        $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
        $marker.workflowMode = 'Exclusive'
        [IO.File]::WriteAllText($markerPath, (($marker | ConvertTo-Json -Depth 12) + "`n"), [Text.UTF8Encoding]::new($false))
        $validation = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $validation.ExitCode 4 $validation.Raw
        Assert-Equal $validation.Json.state 'UNSUPPORTED' 'mixed-case workflow mode was accepted as canonical'
        Assert-Equal $validation.Json.reason 'WORKFLOW_MODE_UNSUPPORTED' 'mixed-case workflow mode reported the wrong reason'
    }

    Invoke-Test 'tampered managed file is STALE and is not repaired implicitly' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        Add-Content -LiteralPath (Join-Path $repo '.github/workflows/ci.yml') -Value '# tampered'
        $before = Get-TreeFingerprint $repo
        $result = Invoke-AutomationScript $testScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $result.ExitCode 3 $result.Raw
        Assert-Equal $result.Json.state 'STALE' 'tampering was not detected'
        Assert-Equal (Get-TreeFingerprint $repo) $before 'validation repaired a tampered file'
    }

    Invoke-Test 'Detect never executes repository adapters' {
        $repo = New-TestRepository
        Add-TestAdapters $repo -WritesSentinel
        $result = Invoke-AutomationScript $stateScript @('-TargetPath', $repo, '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repo '.engineering/adapter-ran.txt'))) 'Detect executed an adapter'
    }

    Invoke-Test 'JSON state and validation outputs redact absolute repository path' {
        $repo = New-TestRepository
        Add-TestAdapters $repo
        $apply = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Apply', '-AuthorizeNew', '-Json')
        Assert-Equal $apply.ExitCode 0 $apply.Raw
        $enableError = Invoke-AutomationScript $enableScript @('-TargetPath', $repo, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/missing.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', $automationRef, '-Json')
        Assert-Equal $enableError.ExitCode 4 $enableError.Raw
        foreach ($result in @($apply, $enableError)) {
            Assert-True ($result.Json.PSObject.Properties.Name -notcontains 'repository') 'Enable JSON exposed repository property'
            Assert-True (-not $result.Raw.Contains((Split-Path -Leaf $repo), [StringComparison]::OrdinalIgnoreCase)) 'Enable JSON exposed repository path text'
        }
        foreach ($scriptPath in @($stateScript, $testScript)) {
            $result = Invoke-AutomationScript $scriptPath @('-TargetPath', $repo, '-Json')
            Assert-Equal $result.ExitCode 0 $result.Raw
            Assert-True ($result.Json.PSObject.Properties.Name -notcontains 'repository') 'JSON exposed repository property'
            Assert-True (-not $result.Raw.Contains((Split-Path -Leaf $repo), [StringComparison]::OrdinalIgnoreCase)) 'JSON exposed repository path text'
        }
    }
}
finally {
    foreach ($path in @($script:TestReparsePoints)) {
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                [IO.Directory]::Delete($path)
            }
        }
    }
    foreach ($path in @($script:TempRoots)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-Output "RESULT passed=$script:Passed failed=$script:Failed"
if ($script:Failed -gt 0) { exit 1 }
