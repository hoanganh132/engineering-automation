[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$enableScript = Join-Path $repoRoot 'scripts/Enable-EngineeringPipeline.ps1'
$validateScript = Join-Path $repoRoot 'actions/validate-pipeline/Validate-EngineeringPipeline.ps1'
$packageScript = Join-Path $repoRoot 'actions/package-release/New-EngineeringReleasePackage.ps1'
$publishScript = Join-Path $repoRoot 'actions/publish-release/Publish-EngineeringRelease.ps1'
$scannerScript = Join-Path $repoRoot 'scripts/Test-PublicAutomation.ps1'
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
    param([string]$Prefix = 'engineering-action-test')
    $path = Join-Path ([IO.Path]::GetTempPath()) ($Prefix + '-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path | Out-Null
    $script:TempRoots.Add($path)
    return $path
}

function Invoke-JsonScript {
    param([string]$Script, [string[]]$Arguments)
    if (-not (Test-Path -LiteralPath $Script -PathType Leaf)) { return [pscustomobject]@{ ExitCode = 127; Json = $null; Raw = 'SCRIPT_MISSING' } }
    $lines = @(& pwsh -NoProfile -File $Script @Arguments 2>&1)
    $exit = $LASTEXITCODE
    $raw = ($lines -join "`n").Trim()
    $json = $null
    if ($raw) { try { $json = $raw | ConvertFrom-Json -ErrorAction Stop } catch { } }
    return [pscustomobject]@{ ExitCode = $exit; Json = $json; Raw = $raw }
}

function New-EnrolledRepository {
    $path = New-TestDirectory
    & git -C $path init -b main | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $path '.engineering/ci') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $path '.engineering/ci/verify.ps1'), "Write-Output 'verify'`n", [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $path '.engineering/ci/package.ps1'), "Write-Output 'package'`n", [Text.UTF8Encoding]::new($false))
    $apply = Invoke-JsonScript $enableScript @('-TargetPath', $path, '-Profile', 'powershell', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-PackagingAdapter', '.engineering/ci/package.ps1', '-AutomationRef', '2222222222222222222222222222222222222222', '-Apply', '-AuthorizeNew', '-Json')
    if ($apply.ExitCode -ne 0) { throw "TEST_ENROLLMENT_FAILED $($apply.Raw)" }
    return $path
}

function New-CoexistRepository {
    $path = New-TestDirectory
    & git -C $path init -b main | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $path '.engineering/ci') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $path '.engineering/ci/verify.ps1'), "Write-Output 'verify'`n", [Text.UTF8Encoding]::new($false))
    $apply = Invoke-JsonScript $enableScript @('-TargetPath', $path, '-WorkflowMode', 'coexist', '-Profile', 'node', '-VerificationAdapter', '.engineering/ci/verify.ps1', '-AutomationRef', '2222222222222222222222222222222222222222', '-Apply', '-AuthorizeNew', '-Json')
    if ($apply.ExitCode -ne 0) { throw "TEST_COEXIST_ENROLLMENT_FAILED $($apply.Raw)" }
    return $path
}

function Set-MarkerProperty {
    param([string]$Repository, [string]$Name, $Value)
    $path = Join-Path $Repository '.engineering/pipeline.json'
    $marker = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $marker.$Name = $Value
    [IO.File]::WriteAllText($path, (($marker | ConvertTo-Json -Depth 12) + "`n"), [Text.UTF8Encoding]::new($false))
}

function New-CandidatePackage {
    $repo = New-EnrolledRepository
    $artifactRoot = Join-Path $repo '.engineering/artifacts'
    New-Item -ItemType Directory -Path $artifactRoot -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $artifactRoot 'payload.txt'), "candidate payload`n", [Text.UTF8Encoding]::new($false))
    $output = New-TestDirectory -Prefix 'engineering-candidate'
    $package = Invoke-JsonScript $packageScript @('-RepositoryPath', $repo, '-ArtifactRoot', '.engineering/artifacts', '-OutputDirectory', $output, '-ArchiveName', 'candidate.zip', '-Json')
    if ($package.ExitCode -ne 0) { throw "TEST_PACKAGE_FAILED $($package.Raw)" }
    return [pscustomobject]@{ Repository = $repo; CandidateDirectory = $output }
}

try {
    Invoke-Test 'missing manifest fails with canonical enrollment commands' {
        $repo = New-TestDirectory
        & git -C $repo init -b main | Out-Null
        $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'ENROLLMENT_REQUIRED' 'missing manifest used the wrong rule'
        Assert-Equal $result.Json.commands.claude '/engineering-project-bootstrap' 'Claude enrollment command is wrong'
        Assert-Equal $result.Json.commands.codex '$engineering-project-bootstrap' 'Codex enrollment command is wrong'
    }

    Invoke-Test 'validator accepts current allowlisted manifest' {
        $repo = New-EnrolledRepository
        $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'VALID' 'valid manifest was rejected'
        Assert-Equal $result.Json.runner 'windows-latest' 'runner mapping is wrong'
        Assert-Equal $result.Json.verificationAdapter '.engineering/ci/verify.ps1' 'adapter output is wrong'
    }

    Invoke-Test 'validator accepts verify-only coexist manifest without release authority' {
        $repo = New-CoexistRepository
        $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'VALID' 'verify-only coexist manifest was rejected'
        Assert-Equal $result.Json.workflowMode 'coexist' 'validator did not expose coexist mode'
        Assert-True ([string]::IsNullOrEmpty([string]$result.Json.packagingAdapter)) 'coexist validator exposed a packaging adapter'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repo '.github/workflows/release.yml'))) 'coexist enrollment created generic release workflow'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repo '.github/dependabot.yml'))) 'coexist enrollment created Dependabot ownership'
    }

    Invoke-Test 'validator rejects non-canonical workflow mode casing' {
        $repo = New-EnrolledRepository
        Set-MarkerProperty $repo 'workflowMode' 'Exclusive'
        $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'WORKFLOW_MODE_UNSUPPORTED' 'mixed-case workflow mode did not fail at the workflow-mode boundary'
    }

    Invoke-Test 'validator rejects self-hosted runner without leaking content' {
        $repo = New-EnrolledRepository
        Set-MarkerProperty $repo 'runner' 'self-hosted'
        $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'RUNNER_NOT_ALLOWLISTED' 'wrong runner rejection rule'
        Assert-True ($result.Raw -notmatch 'verify fixture|package fixture') 'diagnostic leaked file content'
    }

    Invoke-Test 'validator rejects traversal adapter path' {
        $repo = New-EnrolledRepository
        Set-MarkerProperty $repo 'verificationAdapter' '../outside.ps1'
        $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'ADAPTER_PATH_INVALID' 'traversal used the wrong rule'
    }

    Invoke-Test 'validator rejects control-character output injection before GITHUB_OUTPUT' {
        $repo = New-EnrolledRepository
        $injected = ".engineering/artifacts`nrunner=self-hosted"
        $markerPath = Join-Path $repo '.engineering/pipeline.json'
        $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
        $marker.artifactRoot = $injected
        [IO.File]::WriteAllText($markerPath, (($marker | ConvertTo-Json -Depth 12) + "`n"), [Text.UTF8Encoding]::new($false))
        $outputPath = Join-Path (New-TestDirectory -Prefix 'engineering-github-output') 'output.txt'
        [IO.File]::WriteAllText($outputPath, '', [Text.UTF8Encoding]::new($false))
        $priorOutput = $env:GITHUB_OUTPUT
        try {
            $env:GITHUB_OUTPUT = $outputPath
            $result = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        }
        finally { $env:GITHUB_OUTPUT = $priorOutput }
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'ARTIFACT_PATH_INVALID' 'control-character injection used the wrong rule'
        Assert-Equal ([IO.File]::ReadAllText($outputPath)) '' 'validator wrote attacker-controlled output names'
    }

    Invoke-Test 'validator rejects unsupported schema and profile' {
        $repo = New-EnrolledRepository
        Set-MarkerProperty $repo 'schemaVersion' 9
        $schema = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $schema.ExitCode 2 $schema.Raw
        Assert-Equal $schema.Json.ruleId 'SCHEMA_UNSUPPORTED' 'schema rejection rule is wrong'
        Set-MarkerProperty $repo 'schemaVersion' 1
        Set-MarkerProperty $repo 'profile' 'arbitrary-shell'
        $profile = Invoke-JsonScript $validateScript @('-RepositoryPath', $repo, '-ManifestPath', '.engineering/pipeline.json', '-Json')
        Assert-Equal $profile.ExitCode 2 $profile.Raw
        Assert-Equal $profile.Json.ruleId 'PROFILE_UNSUPPORTED' 'profile rejection rule is wrong'
    }

    Invoke-Test 'packager creates archive inventory and checksum with read-back' {
        $repo = New-EnrolledRepository
        $artifactRoot = Join-Path $repo '.engineering/artifacts'
        New-Item -ItemType Directory -Path (Join-Path $artifactRoot 'nested') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $artifactRoot 'nested/result.txt'), "release payload`n", [Text.UTF8Encoding]::new($false))
        $output = New-TestDirectory -Prefix 'engineering-package-output'
        $result = Invoke-JsonScript $packageScript @('-RepositoryPath', $repo, '-ArtifactRoot', '.engineering/artifacts', '-OutputDirectory', $output, '-ArchiveName', 'candidate.zip', '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'PACKAGED' 'package did not complete'
        foreach ($name in @('candidate.zip', 'inventory.json', 'checksums.txt')) {
            Assert-True (Test-Path -LiteralPath (Join-Path $output $name) -PathType Leaf) "missing package output $name"
        }
        $inventory = Get-Content -LiteralPath (Join-Path $output 'inventory.json') -Raw | ConvertFrom-Json
        Assert-Equal @($inventory.files).Count 1 'inventory count is wrong'
        Assert-Equal $inventory.files[0].path 'nested/result.txt' 'inventory path is wrong'
    }

    Invoke-Test 'packager rejects a junction and writes no candidate' {
        $repo = New-EnrolledRepository
        $artifactRoot = Join-Path $repo '.engineering/artifacts'
        $outside = New-TestDirectory -Prefix 'engineering-package-outside'
        [IO.File]::WriteAllText((Join-Path $outside 'outside.txt'), 'outside', [Text.UTF8Encoding]::new($false))
        New-Item -ItemType Directory -Path $artifactRoot -Force | Out-Null
        $junction = Join-Path $artifactRoot 'linked'
        New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null
        $output = New-TestDirectory -Prefix 'engineering-package-output'
        try {
            $result = Invoke-JsonScript $packageScript @('-RepositoryPath', $repo, '-ArtifactRoot', '.engineering/artifacts', '-OutputDirectory', $output, '-ArchiveName', 'candidate.zip', '-Json')
            Assert-Equal $result.ExitCode 2 $result.Raw
            Assert-Equal $result.Json.ruleId 'ARTIFACT_LINK_REJECTED' 'link rejection rule is wrong'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $output 'candidate.zip'))) 'rejected package left an archive'
        }
        finally {
            if (Test-Path -LiteralPath $junction) { Remove-Item -LiteralPath $junction -Force -ErrorAction SilentlyContinue }
        }
    }

    Invoke-Test 'publisher preview verifies candidate and performs zero GitHub mutation' {
        $candidate = New-CandidatePackage
        $before = Get-ChildItem -LiteralPath $candidate.CandidateDirectory -File | Sort-Object Name | ForEach-Object { "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)" }
        $result = Invoke-JsonScript $publishScript @('-CandidateDirectory', $candidate.CandidateDirectory, '-Repository', 'example/engineering-project', '-Version', '1.2.3', '-CommitSha', '3333333333333333333333333333333333333333', '-Json')
        Assert-Equal $result.ExitCode 0 $result.Raw
        Assert-Equal $result.Json.state 'PUBLISH_PREVIEW' 'preview state is wrong'
        Assert-Equal @($result.Json.assets).Count 3 'publisher asset count is wrong'
        $after = Get-ChildItem -LiteralPath $candidate.CandidateDirectory -File | Sort-Object Name | ForEach-Object { "$($_.Name)|$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)" }
        Assert-Equal ($after -join "`n") ($before -join "`n") 'publisher preview changed candidate assets'
    }

    Invoke-Test 'publisher rejects a tampered candidate before GitHub access' {
        $candidate = New-CandidatePackage
        Add-Content -LiteralPath (Join-Path $candidate.CandidateDirectory 'candidate.zip') -Value 'tampered'
        $result = Invoke-JsonScript $publishScript @('-CandidateDirectory', $candidate.CandidateDirectory, '-Repository', 'example/engineering-project', '-Version', '1.2.3', '-CommitSha', '3333333333333333333333333333333333333333', '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.ruleId 'CANDIDATE_CHECKSUM_MISMATCH' 'tampering used the wrong rule'
    }

    Invoke-Test 'publisher Apply requires a token after candidate verification' {
        $candidate = New-CandidatePackage
        $priorGitHubToken = $env:GITHUB_TOKEN
        $priorGhToken = $env:GH_TOKEN
        try {
            $env:GITHUB_TOKEN = $null
            $env:GH_TOKEN = $null
            $result = Invoke-JsonScript $publishScript @('-CandidateDirectory', $candidate.CandidateDirectory, '-Repository', 'example/engineering-project', '-Version', '1.2.3', '-CommitSha', '3333333333333333333333333333333333333333', '-Apply', '-Json')
            Assert-Equal $result.ExitCode 2 $result.Raw
            Assert-Equal $result.Json.ruleId 'GITHUB_TOKEN_REQUIRED' 'missing token used the wrong rule'
        }
        finally {
            $env:GITHUB_TOKEN = $priorGitHubToken
            $env:GH_TOKEN = $priorGhToken
        }
    }

    Invoke-Test 'publisher Apply creates verifies and publishes one draft with fake GitHub CLI' {
        $candidate = New-CandidatePackage
        $fakeRoot = New-TestDirectory -Prefix 'engineering-fake-gh'
        $fakeBin = Join-Path $fakeRoot 'bin'
        $fakeState = Join-Path $fakeRoot 'state'
        New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
        $fakeGh = @'
$ErrorActionPreference = 'Stop'
$argumentsList = @($args)
if ($argumentsList[0] -eq 'api' -and $argumentsList[1] -like '*/releases/tags/*') { exit 1 }
if ($argumentsList[0] -eq 'api' -and $argumentsList[1] -like '*/immutable-releases') { Write-Output 'true'; exit 0 }
if ($argumentsList[0] -eq 'release' -and $argumentsList[1] -eq 'create') {
    New-Item -ItemType Directory -Path $env:ENGINEERING_FAKE_GH_STATE -Force | Out-Null
    $assets = @($argumentsList | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    if ($assets.Count -ne 3) { exit 9 }
    foreach ($asset in $assets) { Copy-Item -LiteralPath $asset -Destination $env:ENGINEERING_FAKE_GH_STATE }
    exit 0
}
if ($argumentsList[0] -eq 'release' -and $argumentsList[1] -eq 'download') {
    $index = [Array]::IndexOf($argumentsList, '--dir')
    if ($index -lt 0) { exit 10 }
    $destination = $argumentsList[$index + 1]
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    Copy-Item -Path (Join-Path $env:ENGINEERING_FAKE_GH_STATE '*') -Destination $destination
    exit 0
}
if ($argumentsList[0] -eq 'release' -and $argumentsList[1] -eq 'edit') {
    [IO.File]::WriteAllText((Join-Path $env:ENGINEERING_FAKE_GH_STATE 'published.marker'), 'published')
    exit 0
}
exit 11
'@
        [IO.File]::WriteAllText((Join-Path $fakeBin 'fake-gh.ps1'), $fakeGh, [Text.UTF8Encoding]::new($false))
        $fakeShim = "@pwsh -NoProfile -File `"%~dp0fake-gh.ps1`" %*`r`n@exit /b %ERRORLEVEL%`r`n"
        [IO.File]::WriteAllText((Join-Path $fakeBin 'gh.cmd'), $fakeShim, [Text.ASCIIEncoding]::new())
        $priorPath = $env:PATH
        $priorGitHubToken = $env:GITHUB_TOKEN
        $priorGhToken = $env:GH_TOKEN
        $priorFakeState = $env:ENGINEERING_FAKE_GH_STATE
        try {
            $env:PATH = "$fakeBin$([IO.Path]::PathSeparator)$priorPath"
            $env:ENGINEERING_FAKE_GH_STATE = $fakeState
            $env:GITHUB_TOKEN = $null
            $env:GH_TOKEN = 'fake-value'
            $result = Invoke-JsonScript $publishScript @('-CandidateDirectory', $candidate.CandidateDirectory, '-Repository', 'example/engineering-project', '-Version', '1.2.3', '-CommitSha', '3333333333333333333333333333333333333333', '-Apply', '-Json')
            Assert-Equal $result.ExitCode 0 $result.Raw
            Assert-Equal $result.Json.state 'PUBLISHED' 'publisher did not finish the verified draft flow'
            Assert-True (Test-Path -LiteralPath (Join-Path $fakeState 'published.marker') -PathType Leaf) 'publisher did not publish the verified draft'
            Assert-Equal @(Get-ChildItem -LiteralPath $fakeState -File -Exclude 'published.marker').Count 3 'publisher uploaded the wrong asset set'
        }
        finally {
            $env:PATH = $priorPath
            $env:GITHUB_TOKEN = $priorGitHubToken
            $env:GH_TOKEN = $priorGhToken
            $env:ENGINEERING_FAKE_GH_STATE = $priorFakeState
        }
    }

    Invoke-Test 'public scanner reports rule ids without echoing a synthetic secret' {
        $scanRoot = New-TestDirectory -Prefix 'engineering-public-scan'
        $secret = ('gh' + 'p_' + ('a' * 36))
        [IO.File]::WriteAllText((Join-Path $scanRoot 'bad.txt'), $secret, [Text.UTF8Encoding]::new($false))
        $result = Invoke-JsonScript $scannerScript @('-Path', $scanRoot, '-Json')
        Assert-Equal $result.ExitCode 2 $result.Raw
        Assert-Equal $result.Json.state 'REJECTED' 'scanner accepted a secret pattern'
        Assert-True ($result.Raw -notlike "*$secret*") 'scanner echoed the synthetic secret'
        Assert-True (@($result.Json.findings.ruleId) -contains 'SECRET_PATTERN') 'secret rule id is missing'
    }

    Invoke-Test 'public scanner skips ignored cache files but still scans force-added files' {
        $scanRoot = New-TestDirectory -Prefix 'engineering-public-git-scan'
        & git -C $scanRoot init -b main | Out-Null
        [IO.File]::WriteAllText((Join-Path $scanRoot '.gitignore'), "tools/.cache/`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $scanRoot 'README.md'), "public source`n", [Text.UTF8Encoding]::new($false))
        $cacheRoot = Join-Path $scanRoot 'tools/.cache'
        New-Item -ItemType Directory -Path $cacheRoot -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $cacheRoot 'ignored.bin'), [byte[]]@(0, 1, 2, 3))
        $clean = Invoke-JsonScript $scannerScript @('-Path', $scanRoot, '-Json')
        Assert-Equal $clean.ExitCode 0 $clean.Raw
        Assert-Equal $clean.Json.state 'CLEAN' 'scanner treated an ignored local cache as publishable source'

        $secret = ('gh' + 'p_' + ('b' * 36))
        $forced = Join-Path $cacheRoot 'forced.txt'
        [IO.File]::WriteAllText($forced, $secret, [Text.UTF8Encoding]::new($false))
        & git -C $scanRoot add -f -- 'tools/.cache/forced.txt'
        $rejected = Invoke-JsonScript $scannerScript @('-Path', $scanRoot, '-Json')
        Assert-Equal $rejected.ExitCode 2 $rejected.Raw
        Assert-True (@($rejected.Json.findings.ruleId) -contains 'SECRET_PATTERN') 'scanner skipped a force-added ignored file'
        Assert-True ($rejected.Raw -notlike "*$secret*") 'scanner echoed a force-added synthetic secret'
    }
}
finally {
    foreach ($path in @($script:TempRoots)) {
        if (Test-Path -LiteralPath $path) {
            Get-ChildItem -LiteralPath $path -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Remove-Item -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Write-Output "RESULT passed=$script:Passed failed=$script:Failed"
if ($script:Failed -gt 0) { exit 1 }
