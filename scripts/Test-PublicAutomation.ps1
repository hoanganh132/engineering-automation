[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path,
    [string[]]$ForbiddenTerm = @(),
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'EngineeringAutomation.Common.ps1')

$unixHomePrefix = '/' + 'home' + '/'
$rules = [ordered]@{
    SECRET_PATTERN = '(?i)(ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN (RSA |OPENSSH |EC )?PRIVATE KEY-----)'
    USER_ABSOLUTE_PATH = ('(?i)([A-Z]:[\\/]Users[\\/][^\\/\s]+|' + [regex]::Escape($unixHomePrefix) + '[^/\s]+)')
}

function Get-PublicScanFiles {
    param([Parameter(Mandatory)][string]$Root)
    $topOutput = @(& git -C $Root rev-parse --show-toplevel 2>$null)
    $topExit = $LASTEXITCODE
    $top = $topOutput | Select-Object -First 1
    if ($topExit -eq 0 -and -not [string]::IsNullOrWhiteSpace($top) -and
        [string]::Equals([IO.Path]::GetFullPath($top).TrimEnd('\', '/'), $Root.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        $startInfo = [Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = 'git'
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.StandardOutputEncoding = [Text.UTF8Encoding]::new($false, $true)
        $startInfo.StandardErrorEncoding = [Text.UTF8Encoding]::new($false, $true)
        foreach ($argument in @('-C', $Root, 'ls-files', '--cached', '--others', '--exclude-standard', '-z')) {
            $startInfo.ArgumentList.Add($argument)
        }
        $process = [Diagnostics.Process]::new()
        $process.StartInfo = $startInfo
        try {
            if (-not $process.Start()) { throw 'GIT_SCAN_ENUMERATION_FAILED' }
            $stdout = $process.StandardOutput.ReadToEnd()
            $null = $process.StandardError.ReadToEnd()
            $process.WaitForExit()
            if ($process.ExitCode -ne 0) { throw 'GIT_SCAN_ENUMERATION_FAILED' }
        }
        finally { $process.Dispose() }
        foreach ($relative in @($stdout.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries))) {
            $full = [IO.Path]::GetFullPath((Join-Path $Root $relative))
            if (-not (Test-EngineeringPathUnderRoot -Root $Root -Path $full)) { throw 'GIT_SCAN_PATH_INVALID' }
            Assert-EngineeringNoReparseChain -Root $Root -Path (Split-Path -Parent $full)
            $item = Get-Item -LiteralPath $full -Force -ErrorAction Stop
            if (-not $item.PSIsContainer) { $item }
        }
        return
    }
    Get-ChildItem -LiteralPath $Root -Recurse -Force -File | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }
}

try {
    $root = [IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw 'SCAN_ROOT_REQUIRED' }
    $findings = [Collections.Generic.List[object]]::new()
    foreach ($file in Get-PublicScanFiles -Root $root) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $findings.Add([ordered]@{ ruleId = 'REPARSE_FILE'; path = [IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/') })
            continue
        }
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        if ($bytes -contains 0) {
            $findings.Add([ordered]@{ ruleId = 'BINARY_FILE'; path = [IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/') })
            continue
        }
        $text = [Text.UTF8Encoding]::new($false, $false).GetString($bytes)
        $relative = [IO.Path]::GetRelativePath($root, $file.FullName).Replace('\', '/')
        foreach ($entry in $rules.GetEnumerator()) {
            if ($text -match [string]$entry.Value) { $findings.Add([ordered]@{ ruleId = [string]$entry.Key; path = $relative }) }
        }
        foreach ($term in $ForbiddenTerm) {
            if (-not [string]::IsNullOrWhiteSpace($term) -and $text.IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $findings.Add([ordered]@{ ruleId = 'FORBIDDEN_TERM'; path = $relative })
            }
        }
    }
    $state = if ($findings.Count -eq 0) { 'CLEAN' } else { 'REJECTED' }
    $result = [ordered]@{ schemaVersion = 1; state = $state; findings = @($findings) }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    if ($findings.Count -gt 0) { exit 2 }
    exit 0
}
catch {
    $result = [ordered]@{ schemaVersion = 1; state = 'REJECTED'; findings = @([ordered]@{ ruleId = 'SCAN_FAILED'; path = '<root>' }) }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 2
}
