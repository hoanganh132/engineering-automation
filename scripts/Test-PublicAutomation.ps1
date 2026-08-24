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

try {
    $root = [IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw 'SCAN_ROOT_REQUIRED' }
    $findings = [Collections.Generic.List[object]]::new()
    foreach ($file in Get-ChildItem -LiteralPath $root -Recurse -Force -File | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' }) {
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
