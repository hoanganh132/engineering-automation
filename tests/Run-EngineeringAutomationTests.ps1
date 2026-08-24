[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$stateScript = Join-Path $repoRoot 'scripts/Get-EngineeringBootstrapState.ps1'
$enableScript = Join-Path $repoRoot 'scripts/Enable-EngineeringPipeline.ps1'
$testScript = Join-Path $repoRoot 'scripts/Test-EngineeringEnrollment.ps1'
$automationRef = '1111111111111111111111111111111111111111'
$script:Passed = 0
$script:Failed = 0
$script:TempRoots = [Collections.Generic.List[string]]::new()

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

function Get-TreeFingerprint {
    param([string]$Root)
    $rows = foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -Force -File | Where-Object { $_.FullName -notlike "$(Join-Path $Root '.git')*" }) {
        $relative = [IO.Path]::GetRelativePath($Root, $file.FullName).Replace('\', '/')
        "$relative|$((Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant())"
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
}
finally {
    foreach ($path in @($script:TempRoots)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-Output "RESULT passed=$script:Passed failed=$script:Failed"
if ($script:Failed -gt 0) { exit 1 }
