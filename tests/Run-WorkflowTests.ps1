[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$ciWorkflow = Join-Path $repoRoot '.github/workflows/reusable-ci.yml'
$releaseWorkflow = Join-Path $repoRoot '.github/workflows/reusable-release.yml'
$ciTemplate = Join-Path $repoRoot 'templates/project/.github/workflows/ci.yml'
$releaseTemplate = Join-Path $repoRoot 'templates/project/.github/workflows/release.yml'
$coexistTemplate = Join-Path $repoRoot 'templates/project/.github/workflows/engineering-verify.yml'
$script:Passed = 0
$script:Failed = 0

$pins = [ordered]@{
    'actions/checkout'          = '11d5960a326750d5838078e36cf38b85af677262'
    'actions/setup-node'        = '49933ea5288caeca8642d1e84afbd3f7d6820020'
    'actions/setup-python'      = 'a26af69be951a213d495a4c3e4e4022e16d87065'
    'actions/upload-artifact'   = 'ea165f8d65b6e75b540449e92b4886f43607fa02'
    'actions/download-artifact' = 'd3f86a106a0bac45b974a628896c90dbdf5c8093'
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Message)
    if ($Text -notmatch $Pattern) { throw $Message }
}

function Assert-NotMatch {
    param([string]$Text, [string]$Pattern, [string]$Message)
    if ($Text -match $Pattern) { throw $Message }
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

function Get-RequiredText {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "REQUIRED_FILE_MISSING $Path" }
    return [IO.File]::ReadAllText($Path)
}

function Get-JobBlock {
    param([string]$Text, [string]$Job)
    $pattern = "(?ms)^  $([regex]::Escape($Job)):\r?\n(?<body>.*?)(?=^  [A-Za-z0-9_-]+:\r?$|\z)"
    $match = [regex]::Match($Text, $pattern)
    if (-not $match.Success) { throw "JOB_MISSING $Job" }
    return $match.Value
}

function Assert-ExternalActionPins {
    param([string]$Text, [string]$Label)
    $matches = [regex]::Matches($Text, '(?m)^\s*-\s+uses:\s+(?<owner>actions)/(?<action>[a-z-]+)@(?<ref>[^\s#]+)')
    foreach ($match in $matches) {
        $name = "$($match.Groups['owner'].Value)/$($match.Groups['action'].Value)"
        Assert-True $pins.Contains($name) "$Label uses unexpected external action $name"
        Assert-Equal $match.Groups['ref'].Value $pins[$name] "$Label action pin drifted for $name"
    }
    Assert-NotMatch $Text '(?m)^\s*-\s+uses:\s+actions/[a-z-]+@(v|main|master|[0-9a-f]{1,39}\b)' "$Label contains a mutable or short external action ref"
}

function Find-Actionlint {
    if ($env:ACTIONLINT_PATH -and (Test-Path -LiteralPath $env:ACTIONLINT_PATH -PathType Leaf)) {
        return [IO.Path]::GetFullPath($env:ACTIONLINT_PATH)
    }
    $command = Get-Command actionlint -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $local = Join-Path $repoRoot 'tools/.cache/actionlint/actionlint.exe'
    if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }
    return $null
}

function Get-StepScript {
    param([string]$Text, [string]$StepName)
    $lines = @($Text -split "`r?`n")
    $nameLine = "      - name: $StepName"
    $nameIndex = [Array]::IndexOf($lines, $nameLine)
    if ($nameIndex -lt 0) { throw "STEP_MISSING $StepName" }
    $runIndex = -1
    for ($index = $nameIndex + 1; $index -lt $lines.Count; $index++) {
        if ($lines[$index] -eq '        run: |') { $runIndex = $index; break }
        if ($lines[$index].StartsWith('      - name: ')) { break }
    }
    if ($runIndex -lt 0) { throw "STEP_SCRIPT_MISSING $StepName" }
    $body = [Collections.Generic.List[string]]::new()
    for ($index = $runIndex + 1; $index -lt $lines.Count; $index++) {
        $line = $lines[$index]
        if ($line.StartsWith('          ')) { $body.Add($line.Substring(10)); continue }
        if ([string]::IsNullOrWhiteSpace($line)) { $body.Add(''); continue }
        break
    }
    if ($body.Count -eq 0) { throw "STEP_SCRIPT_EMPTY $StepName" }
    return ($body -join "`n")
}

function Invoke-WorkflowStepScript {
    param([string]$Script, [hashtable]$Environment)
    $outputPath = Join-Path ([IO.Path]::GetTempPath()) ('engineering-workflow-output-' + [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($outputPath, '', [Text.UTF8Encoding]::new($false))
    $prior = @{}
    try {
        foreach ($name in @($Environment.Keys + 'GITHUB_OUTPUT')) {
            $prior[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        }
        foreach ($entry in $Environment.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable([string]$entry.Key, [string]$entry.Value, 'Process')
        }
        [Environment]::SetEnvironmentVariable('GITHUB_OUTPUT', $outputPath, 'Process')
        $raw = @(& pwsh -NoProfile -Command $Script 2>&1)
        $exitCode = $LASTEXITCODE
        $outputs = [IO.File]::ReadAllText($outputPath)
        return [pscustomobject]@{ ExitCode = $exitCode; Raw = ($raw -join "`n"); Outputs = $outputs }
    }
    finally {
        foreach ($entry in $prior.GetEnumerator()) {
            [Environment]::SetEnvironmentVariable([string]$entry.Key, $entry.Value, 'Process')
        }
        if (Test-Path -LiteralPath $outputPath -PathType Leaf) { [IO.File]::Delete($outputPath) }
    }
}

Invoke-Test 'reusable CI validates before running an allowlisted adapter' {
    $text = Get-RequiredText $ciWorkflow
    Assert-Match $text '(?ms)^on:\s*\r?\n\s+workflow_call:\s*\r?\n.*?manifest_path:.*?automation_ref:' 'CI workflow_call inputs are incomplete'
    Assert-Match $text '(?ms)^permissions:\s*\r?\n\s+contents:\s+read\s*$' 'CI top-level permissions must be contents read'
    $validate = Get-JobBlock $text 'validate'
    Assert-Match $validate '(?m)^\s{4}runs-on:\s+ubuntu-latest\s*$' 'CI validation must use the fixed hosted runner'
    Assert-Match $validate 'repository:\s+hoanganh132/engineering-automation' 'CI does not checkout the trusted automation repository'
    Assert-Match $validate 'AUTOMATION_REF:\s+\$\{\{\s*inputs\.automation_ref\s*\}\}' 'CI does not validate the supplied automation pin'
    Assert-Match $validate '\^\[0-9a-f\]\{40\}\$' 'CI does not require a full lowercase commit SHA'
    Assert-Match $validate 'runner:\s+\$\{\{\s*steps\.gate\.outputs\.runner\s*\}\}' 'CI exposes an unsanitized runner output'
    Assert-Match $validate 'verification_adapter:\s+\$\{\{\s*steps\.gate\.outputs\.verification_adapter\s*\}\}' 'CI exposes an unsanitized adapter output'
    Assert-Match $validate '(?m)^\s+id:\s+gate\s*$' 'CI lacks a post-validator output gate'
    Assert-Match $validate 'RUNNER_ALLOWLIST_REJECTED' 'CI output gate does not recheck the runner allowlist'
    Assert-Match $validate 'OUTPUT_PATH_REJECTED' 'CI output gate does not reject unsafe adapter output characters'
    Assert-Match $validate 'ref:\s+\$\{\{\s*inputs\.automation_ref\s*\}\}' 'CI automation checkout does not use the caller pin'
    Assert-Match $validate 'path:\s+\.engineering-automation' 'CI automation checkout path is not fixed'
    Assert-Match $validate 'uses:\s+\./\.engineering-automation/actions/validate-pipeline' 'CI does not invoke the checked-out validator'
    $verify = Get-JobBlock $text 'verify'
    Assert-Match $verify '(?m)^\s{4}needs:\s+validate\s*$' 'CI verify must depend on validation'
    Assert-Match $verify 'runs-on:\s+\$\{\{\s*needs\.validate\.outputs\.runner\s*\}\}' 'CI runner is not sourced from validation output'
    Assert-Match $verify 'VERIFICATION_ADAPTER:\s+\$\{\{\s*needs\.validate\.outputs\.verification_adapter\s*\}\}' 'CI adapter is not passed through an environment variable'
    Assert-Match $verify '(?m)^\s+if:\s+needs\.validate\.outputs\.profile\s+==\s+''node''\s*$' 'Node setup is not profile-conditional'
    Assert-Match $verify '(?m)^\s+if:\s+needs\.validate\.outputs\.profile\s+==\s+''python''\s*$' 'Python setup is not profile-conditional'
    Assert-NotMatch $verify '\$\{\{\s*needs\.validate\.outputs\.verification_adapter\s*\}\}[^\r\n]*run:' 'Validated adapter must not be interpolated into shell source'
    Assert-NotMatch $text 'actions/(upload|download)-artifact|secrets\.|secrets:\s+inherit' 'CI must not move artifacts or consume secrets'
    Assert-ExternalActionPins $text 'CI'
}

Invoke-Test 'reusable release separates build and publication authority' {
    $text = Get-RequiredText $releaseWorkflow
    Assert-Match $text '(?ms)^on:\s*\r?\n\s+workflow_call:\s*\r?\n.*?manifest_path:.*?automation_ref:.*?version:' 'Release workflow_call inputs are incomplete'
    Assert-Match $text '(?m)^permissions:\s*\{\}\s*$' 'Release top-level permissions must be empty'
    $validate = Get-JobBlock $text 'validate'
    Assert-Match $validate '(?m)^\s{4}runs-on:\s+ubuntu-latest\s*$' 'Release validation must use the fixed hosted runner'
    Assert-Match $validate 'EVENT_NAME:\s+\$\{\{\s*github\.event_name\s*\}\}' 'Release invocation event is not fail-closed'
    Assert-Match $validate 'DEFAULT_BRANCH:\s+\$\{\{\s*github\.event\.repository\.default_branch\s*\}\}' 'Default branch is not validated'
    Assert-Match $validate 'AUTOMATION_REF:\s+\$\{\{\s*inputs\.automation_ref\s*\}\}' 'Release does not validate the supplied automation pin'
    Assert-Match $validate '\^\[0-9a-f\]\{40\}\$' 'Release does not require a full lowercase commit SHA'
    Assert-Match $validate 'runner:\s+\$\{\{\s*steps\.gate\.outputs\.runner\s*\}\}' 'Release exposes an unsanitized runner output'
    Assert-Match $validate 'packaging_adapter:\s+\$\{\{\s*steps\.gate\.outputs\.packaging_adapter\s*\}\}' 'Release exposes an unsanitized packaging adapter output'
    Assert-Match $validate 'artifact_root:\s+\$\{\{\s*steps\.gate\.outputs\.artifact_root\s*\}\}' 'Release exposes an unsanitized artifact root output'
    Assert-Match $validate '(?m)^\s+id:\s+gate\s*$' 'Release lacks a post-validator output gate'
    Assert-Match $validate 'RUNNER_ALLOWLIST_REJECTED' 'Release output gate does not recheck the runner allowlist'
    Assert-Match $validate 'OUTPUT_PATH_REJECTED' 'Release output gate does not reject unsafe path output characters'
    Assert-Match $validate 'uses:\s+\./\.engineering-automation/actions/validate-pipeline' 'Release does not invoke the checked-out validator'
    $build = Get-JobBlock $text 'build'
    Assert-Match $build '(?m)^\s{4}needs:\s+validate\s*$' 'Release build must depend on validation'
    Assert-Match $build '(?ms)^\s{4}permissions:\s*\r?\n\s{6}contents:\s+read\s*$' 'Release build must be read-only'
    Assert-Match $build 'VERIFICATION_ADAPTER:\s+\$\{\{\s*needs\.validate\.outputs\.verification_adapter\s*\}\}' 'Release verification adapter is not validation-derived'
    Assert-Match $build 'PACKAGING_ADAPTER:\s+\$\{\{\s*needs\.validate\.outputs\.packaging_adapter\s*\}\}' 'Release packaging adapter is not validation-derived'
    Assert-Match $build 'uses:\s+\./\.engineering-automation/actions/package-release' 'Release does not use the checked-out packager'
    Assert-Match $build "uses:\s+actions/upload-artifact@$($pins['actions/upload-artifact'])" 'Release candidate is not uploaded with the approved pin'
    $publish = Get-JobBlock $text 'publish'
    Assert-Match $publish '(?m)^\s{4}needs:\s+\[validate, build\]\s*$' 'Publisher must depend on validation and build'
    Assert-Match $publish '(?ms)^\s{4}permissions:\s*\r?\n\s{6}contents:\s+write\s*$' 'Only publisher may receive contents write'
    Assert-Match $publish "uses:\s+actions/download-artifact@$($pins['actions/download-artifact'])" 'Publisher does not download the candidate with the approved pin'
    Assert-Match $publish 'name:\s+Read back candidate checksums' 'Publisher lacks a downloaded-candidate readback gate'
    Assert-Match $publish 'uses:\s+\./\.engineering-automation/actions/publish-release' 'Publisher does not invoke the checked-out publisher'
    Assert-Match $publish 'repository:\s+hoanganh132/engineering-automation' 'Publisher must checkout automation code only'
    Assert-NotMatch $publish 'ref:\s+\$\{\{\s*github\.sha\s*\}\}' 'Publisher must not checkout project source'
    Assert-Equal ([regex]::Matches($publish, "uses:\s+actions/checkout@$($pins['actions/checkout'])").Count) 1 'Publisher must have exactly one automation-only checkout'
    $downloadIndex = $publish.IndexOf('actions/download-artifact@', [StringComparison]::Ordinal)
    $readbackIndex = $publish.IndexOf('name: Read back candidate checksums', [StringComparison]::Ordinal)
    $publishIndex = $publish.IndexOf('./.engineering-automation/actions/publish-release', [StringComparison]::Ordinal)
    Assert-True ($downloadIndex -ge 0 -and $downloadIndex -lt $readbackIndex -and $readbackIndex -lt $publishIndex) 'Publisher order must be download, readback, publish'
    Assert-ExternalActionPins $text 'Release'
}

Invoke-Test 'release runs project adapters before mounting trusted automation in the caller workspace' {
    $text = Get-RequiredText $releaseWorkflow
    $build = Get-JobBlock $text 'build'
    $verifyIndex = $build.IndexOf('name: Run validated verification adapter', [StringComparison]::Ordinal)
    $packageAdapterIndex = $build.IndexOf('name: Run validated packaging adapter', [StringComparison]::Ordinal)
    $automationCheckoutIndex = $build.IndexOf('name: Checkout trusted automation', [StringComparison]::Ordinal)
    $centralPackagerIndex = $build.IndexOf('./.engineering-automation/actions/package-release', [StringComparison]::Ordinal)
    Assert-True (
        $verifyIndex -ge 0 -and
        $verifyIndex -lt $packageAdapterIndex -and
        $packageAdapterIndex -lt $automationCheckoutIndex -and
        $automationCheckoutIndex -lt $centralPackagerIndex
    ) 'Release must run project verification and packaging before mounting trusted automation beneath the caller workspace'
}

Invoke-Test 'caller templates pin and pass one automation ref' {
    $ci = Get-RequiredText $ciTemplate
    $release = Get-RequiredText $releaseTemplate
    Assert-Match $ci 'uses:\s+hoanganh132/engineering-automation/\.github/workflows/reusable-ci\.yml@__AUTOMATION_REF__' 'CI caller does not pin the reusable workflow'
    Assert-Match $ci '(?m)^\s+automation_ref:\s+__AUTOMATION_REF__\s*$' 'CI caller does not pass its automation pin'
    Assert-Match $release 'uses:\s+hoanganh132/engineering-automation/\.github/workflows/reusable-release\.yml@__AUTOMATION_REF__' 'Release caller does not pin the reusable workflow'
    Assert-Match $release '(?m)^\s+automation_ref:\s+__AUTOMATION_REF__\s*$' 'Release caller does not pass its automation pin'
    Assert-Match $release '(?ms)^on:\s*\r?\n\s+workflow_dispatch:' 'Release caller must be manual dispatch only'
    Assert-NotMatch $release '(?m)^\s+(push|pull_request|schedule):' 'Release caller exposes an automatic publication path'
    foreach ($entry in @(@{ Name = 'CI'; Text = $ci }, @{ Name = 'Release'; Text = $release })) {
        $placeholders = [regex]::Matches($entry.Text, '__[A-Z0-9_]+__') | ForEach-Object Value
        Assert-Equal @($placeholders).Count 2 "$($entry.Name) caller has an unexpected placeholder count"
        Assert-True (@($placeholders | Where-Object { $_ -ne '__AUTOMATION_REF__' }).Count -eq 0) "$($entry.Name) caller contains an unsupported placeholder"
    }
}

Invoke-Test 'coexist caller is namespaced read-only verification without release authority' {
    $text = Get-RequiredText $coexistTemplate
    Assert-Match $text '(?m)^name:\s+Engineering Verify\s*$' 'coexist workflow name is not distinct'
    Assert-Match $text '(?ms)^permissions:\s*\r?\n\s+contents:\s+read\s*$' 'coexist permissions are not read-only'
    Assert-Match $text '(?ms)^concurrency:\s*\r?\n\s+group:\s+engineering-verify-\$\{\{\s*github\.ref\s*\}\}\s*\r?\n\s+cancel-in-progress:\s+true\s*$' 'coexist concurrency namespace is unsafe'
    Assert-Match $text 'uses:\s+hoanganh132/engineering-automation/\.github/workflows/reusable-ci\.yml@__AUTOMATION_REF__' 'coexist caller does not pin reusable CI'
    Assert-Match $text '(?m)^\s+automation_ref:\s+__AUTOMATION_REF__\s*$' 'coexist caller does not pass its automation pin'
    Assert-NotMatch $text '(?i)workflow_dispatch|secrets\.|contents:\s+write|reusable-release|deploy|publish' 'coexist caller exposes release deployment or secret authority'
    $placeholders = [regex]::Matches($text, '__[A-Z0-9_]+__') | ForEach-Object Value
    Assert-Equal @($placeholders).Count 2 'coexist caller has an unexpected placeholder count'
    Assert-True (@($placeholders | Where-Object { $_ -ne '__AUTOMATION_REF__' }).Count -eq 0) 'coexist caller contains an unsupported placeholder'
}

Invoke-Test 'post-validator gates execute fail-closed for output injection' {
    $ci = Get-StepScript (Get-RequiredText $ciWorkflow) 'Enforce validated output allowlist'
    $validCi = Invoke-WorkflowStepScript $ci @{
        VALIDATED_PROFILE = 'node'
        VALIDATED_RUNNER = 'ubuntu-latest'
        VALIDATED_VERIFICATION_ADAPTER = '.engineering/ci/verify.ps1'
    }
    Assert-Equal $validCi.ExitCode 0 $validCi.Raw
    Assert-Match $validCi.Outputs '(?m)^runner=ubuntu-latest\r?$' 'CI gate did not emit the allowlisted runner'
    $injectedCi = Invoke-WorkflowStepScript $ci @{
        VALIDATED_PROFILE = 'node'
        VALIDATED_RUNNER = 'ubuntu-latest'
        VALIDATED_VERIFICATION_ADAPTER = "safe.ps1`nrunner=self-hosted"
    }
    Assert-True ($injectedCi.ExitCode -ne 0) 'CI gate accepted an output-name injection payload'
    Assert-Equal $injectedCi.Outputs '' 'CI gate emitted outputs after rejecting injection'

    $release = Get-StepScript (Get-RequiredText $releaseWorkflow) 'Enforce validated output allowlist'
    $validRelease = Invoke-WorkflowStepScript $release @{
        VALIDATED_PROFILE = 'powershell'
        VALIDATED_RUNNER = 'windows-latest'
        VALIDATED_VERIFICATION_ADAPTER = '.engineering/ci/verify.ps1'
        VALIDATED_PACKAGING_ADAPTER = '.engineering/ci/package.ps1'
        VALIDATED_ARTIFACT_ROOT = '.engineering/artifacts'
    }
    Assert-Equal $validRelease.ExitCode 0 $validRelease.Raw
    Assert-Match $validRelease.Outputs '(?m)^artifact_root=\.engineering/artifacts\r?$' 'Release gate did not emit the validated artifact root'
    $injectedRelease = Invoke-WorkflowStepScript $release @{
        VALIDATED_PROFILE = 'python'
        VALIDATED_RUNNER = "ubuntu-latest`nrunner=self-hosted"
        VALIDATED_VERIFICATION_ADAPTER = '.engineering/ci/verify.ps1'
        VALIDATED_PACKAGING_ADAPTER = '.engineering/ci/package.ps1'
        VALIDATED_ARTIFACT_ROOT = '.engineering/artifacts'
    }
    Assert-True ($injectedRelease.ExitCode -ne 0) 'Release gate accepted a runner injection payload'
    Assert-Equal $injectedRelease.Outputs '' 'Release gate emitted outputs after rejecting injection'
}

Invoke-Test 'workflow files are actionlint-clean when actionlint is available' {
    $actionlint = Find-Actionlint
    if (-not $actionlint) {
        Write-Output 'SKIP actionlint unavailable; structural contract checks remain active'
        return
    }
    $output = @(& $actionlint $ciWorkflow $releaseWorkflow $ciTemplate $releaseTemplate $coexistTemplate 2>&1)
    Assert-Equal $LASTEXITCODE 0 (($output -join "`n").Trim())
}

Write-Output "SUMMARY passed=$script:Passed failed=$script:Failed"
if ($script:Failed -gt 0) { exit 1 }
exit 0
