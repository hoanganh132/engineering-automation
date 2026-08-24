[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Detect', 'Preview', 'Apply', 'SessionFacts', 'Verify')][string]$Mode,
    [string]$TargetPath = '.',
    [ValidateSet('exclusive', 'coexist')][string]$WorkflowMode = 'exclusive',
    [string]$Profile = 'powershell',
    [string]$VerificationAdapter = '.engineering/ci/verify.ps1',
    [AllowEmptyString()][string]$PackagingAdapter = '',
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$AutomationRef,
    [switch]$AuthorizeNew,
    [switch]$AuthorizeExisting,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$getStateScript = Join-Path $PSScriptRoot 'Get-EngineeringBootstrapState.ps1'
$enableScript = Join-Path $PSScriptRoot 'Enable-EngineeringPipeline.ps1'

function Write-RuntimeJson {
    param([hashtable]$Value)
    Write-Output ($Value | ConvertTo-Json -Compress -Depth 10)
}

function Stop-Runtime {
    param([string]$RuleId, [int]$ExitCode = 2)
    if ($Json) { Write-RuntimeJson ([ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId }) }
    else { Write-Output "REJECTED $RuleId" }
    exit $ExitCode
}

function Invoke-ChildJson {
    param([string]$Script, [string[]]$Arguments)
    $lines = @(& pwsh -NoProfile -File $Script @Arguments 2>&1)
    $exitCode = $LASTEXITCODE
    $raw = ($lines -join "`n").Trim()
    $value = $null
    if ($raw) { try { $value = $raw | ConvertFrom-Json -ErrorAction Stop } catch { } }
    return [pscustomobject]@{ ExitCode = $exitCode; Raw = $raw; Json = $value }
}

if ($Mode -eq 'Verify') {
    if ($Json) { Write-RuntimeJson ([ordered]@{ schemaVersion = 1; state = 'RUNTIME_VERIFIED' }) }
    else { Write-Output 'RUNTIME_VERIFIED' }
    exit 0
}

if ($WorkflowMode -eq 'exclusive' -and [string]::IsNullOrWhiteSpace($PackagingAdapter)) {
    $PackagingAdapter = '.engineering/ci/package.ps1'
}
elseif ($WorkflowMode -eq 'coexist' -and -not [string]::IsNullOrWhiteSpace($PackagingAdapter)) {
    Stop-Runtime -RuleId 'COEXIST_PACKAGING_NOT_ALLOWED'
}

if ($Mode -in @('Detect', 'SessionFacts')) {
    $state = Invoke-ChildJson -Script $getStateScript -Arguments @('-TargetPath', $TargetPath, '-WorkflowMode', $WorkflowMode, '-Json')
    if ($state.ExitCode -ne 0 -or $null -eq $state.Json) { Stop-Runtime -RuleId 'DETECT_FAILED' }
    if ($Mode -eq 'SessionFacts') {
        $facts = [ordered]@{
            schemaVersion = 1
            state = [string]$state.Json.state
            workflowMode = [string]$state.Json.workflowMode
            managed = [bool]($state.Json.state -eq 'CURRENT')
            advisory = $true
            authority = 'none'
        }
        if ($Json) { Write-RuntimeJson $facts }
        else { Write-Output "ENGINEERING_BOOTSTRAP_FACTS state=$($facts.state) managed=$($facts.managed) advisory=true authority=none" }
    }
    else {
        if ($Json) { Write-Output ($state.Json | ConvertTo-Json -Compress -Depth 12) }
        else { Write-Output $state.Raw }
    }
    exit 0
}

if ($AuthorizeNew -and $AuthorizeExisting) { Stop-Runtime -RuleId 'AUTHORITY_AMBIGUOUS' }
$enableArguments = @(
    '-TargetPath', $TargetPath,
    '-WorkflowMode', $WorkflowMode,
    '-Profile', $Profile,
    '-VerificationAdapter', $VerificationAdapter,
    '-AutomationRef', $AutomationRef,
    '-Json'
)
if ($WorkflowMode -eq 'exclusive') { $enableArguments += @('-PackagingAdapter', $PackagingAdapter) }
if ($Mode -eq 'Apply') {
    if (-not $AuthorizeNew -and -not $AuthorizeExisting) { Stop-Runtime -RuleId 'AUTHORITY_REQUIRED' }
    $enableArguments += '-Apply'
    if ($AuthorizeNew) { $enableArguments += '-AuthorizeNew' }
    if ($AuthorizeExisting) { $enableArguments += '-AuthorizeExisting' }
}
$result = Invoke-ChildJson -Script $enableScript -Arguments $enableArguments
if ($result.Raw) { Write-Output $result.Raw }
exit $result.ExitCode
