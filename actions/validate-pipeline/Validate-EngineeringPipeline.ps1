[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepositoryPath,
    [string]$ManifestPath = '.engineering/pipeline.json',
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts/EngineeringAutomation.Common.ps1')

function Stop-Validation {
    param([string]$RuleId, [string]$SafePath = '.engineering/pipeline.json')
    $result = [ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId; path = $SafePath }
    if ($RuleId -eq 'ENROLLMENT_REQUIRED') {
        $result.commands = [ordered]@{
            claude = '/engineering-project-bootstrap'
            codex = '$engineering-project-bootstrap'
        }
    }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 2
}

function Test-SafeOutputPath {
    param([string]$Path, [switch]$PowerShellFile)
    $pattern = if ($PowerShellFile) {
        '^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\.ps1$'
    }
    else {
        '^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*$'
    }
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path -notmatch $pattern) { return $false }
    return @($Path.Split('/') | Where-Object { $_ -in @('', '.', '..') }).Count -eq 0
}

try {
    $repository = Resolve-EngineeringRepository -TargetPath $RepositoryPath
    try { $manifestFile = Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $ManifestPath }
    catch { Stop-Validation -RuleId 'MANIFEST_PATH_INVALID' -SafePath $ManifestPath.Replace('\', '/') }
    if (-not (Test-Path -LiteralPath $manifestFile -PathType Leaf)) {
        Stop-Validation -RuleId 'ENROLLMENT_REQUIRED' -SafePath '.engineering/pipeline.json'
    }
    try { $manifest = Get-Content -LiteralPath $manifestFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { Stop-Validation -RuleId 'MANIFEST_JSON_INVALID' -SafePath $ManifestPath.Replace('\', '/') }

    if ($manifest.schemaVersion -ne 1) { Stop-Validation -RuleId 'SCHEMA_UNSUPPORTED' }
    $profile = [string]$manifest.profile
    if (-not $script:EngineeringProfileRunners.ContainsKey($profile)) { Stop-Validation -RuleId 'PROFILE_UNSUPPORTED' }
    $runner = $script:EngineeringProfileRunners[$profile]
    if ([string]$manifest.runner -ne $runner) { Stop-Validation -RuleId 'RUNNER_NOT_ALLOWLISTED' }

    $workflowMode = 'exclusive'
    if (@($manifest.PSObject.Properties.Name) -contains 'workflowMode') { $workflowMode = [string]$manifest.workflowMode }
    if ($workflowMode -cnotin @('exclusive', 'coexist')) { Stop-Validation -RuleId 'WORKFLOW_MODE_UNSUPPORTED' }

    $verification = [string]$manifest.verificationAdapter
    $packaging = [string]$manifest.packagingAdapter
    try {
        if (-not (Test-SafeOutputPath -Path $verification -PowerShellFile)) { throw 'invalid' }
        [void](Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $verification -MustExist)
    }
    catch { Stop-Validation -RuleId 'ADAPTER_PATH_INVALID' -SafePath '.engineering/ci/verify.ps1' }
    if ($workflowMode -eq 'exclusive') {
        try {
            if (-not (Test-SafeOutputPath -Path $packaging -PowerShellFile)) { throw 'invalid' }
            [void](Resolve-EngineeringRelativeFile -Repository $repository -RelativePath $packaging -MustExist)
        }
        catch { Stop-Validation -RuleId 'ADAPTER_PATH_INVALID' -SafePath '.engineering/ci/package.ps1' }
    }
    elseif (-not [string]::IsNullOrEmpty($packaging)) {
        Stop-Validation -RuleId 'ADAPTER_PATH_INVALID' -SafePath '.engineering/ci/package.ps1'
    }

    $artifactRoot = [string]$manifest.artifactRoot
    try {
        if (-not (Test-SafeOutputPath -Path $artifactRoot)) { throw 'invalid' }
        [void](Resolve-EngineeringRelativePath -Repository $repository -RelativePath $artifactRoot -ExpectedType Any)
    }
    catch { Stop-Validation -RuleId 'ARTIFACT_PATH_INVALID' -SafePath '.engineering/artifacts' }

    $enrollment = Get-EngineeringEnrollmentResult -Repository $repository
    if ($enrollment.State -ne 'CURRENT') { Stop-Validation -RuleId 'ENROLLMENT_NOT_CURRENT' }

    if ($env:GITHUB_OUTPUT) {
        @(
            "profile=$profile",
            "runner=$runner",
            "verification_adapter=$verification",
            "packaging_adapter=$packaging",
            "artifact_root=$artifactRoot"
        ) | Add-Content -LiteralPath $env:GITHUB_OUTPUT -Encoding utf8
    }
    $result = [ordered]@{
        schemaVersion = 1
        state = 'VALID'
        workflowMode = $workflowMode
        profile = $profile
        runner = $runner
        verificationAdapter = $verification
        packagingAdapter = $packaging
        artifactRoot = $artifactRoot
    }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 0
}
catch {
    Stop-Validation -RuleId 'VALIDATION_FAILED'
}
