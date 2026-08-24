[CmdletBinding()]
param(
    [string]$OutputDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools/.cache/actionlint')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$LASTEXITCODE = 0

$version = '1.7.12'
$archiveName = "actionlint_${version}_windows_amd64.zip"
$archiveUri = "https://github.com/rhysd/actionlint/releases/download/v$version/$archiveName"
$expectedArchiveSha256 = '6e7241b51e6817ea6a047693d8e6fed13b31819c9a0dd6c5a726e1592d22f6e9'
$output = [IO.Path]::GetFullPath($OutputDirectory)
if (-not (Test-Path -LiteralPath $output -PathType Container)) {
    New-Item -ItemType Directory -Path $output -Force -ErrorAction Stop | Out-Null
}

$destination = Join-Path $output 'actionlint.exe'
if (Test-Path -LiteralPath $destination -PathType Leaf) {
    $installedVersion = (& $destination -version 2>&1 | Select-Object -First 1).ToString()
    if ($LASTEXITCODE -eq 0 -and $installedVersion -match "\b$([regex]::Escape($version))\b") {
        Write-Output $destination
        exit 0
    }
    throw 'ACTIONLINT_INSTALL_CONFLICT'
}

$pending = Join-Path $output ('.install-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $pending -ErrorAction Stop | Out-Null
try {
    $archive = Join-Path $pending $archiveName
    Invoke-WebRequest -Uri $archiveUri -OutFile $archive -ErrorAction Stop
    $actualArchiveSha256 = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualArchiveSha256 -ne $expectedArchiveSha256) { throw 'ACTIONLINT_ARCHIVE_CHECKSUM_MISMATCH' }
    $expanded = Join-Path $pending 'expanded'
    Expand-Archive -LiteralPath $archive -DestinationPath $expanded -ErrorAction Stop
    $candidate = Join-Path $expanded 'actionlint.exe'
    if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { throw 'ACTIONLINT_BINARY_MISSING' }
    $candidateVersion = (& $candidate -version 2>&1 | Select-Object -First 1).ToString()
    if ($LASTEXITCODE -ne 0 -or $candidateVersion -notmatch "\b$([regex]::Escape($version))\b") {
        throw 'ACTIONLINT_VERSION_MISMATCH'
    }
    Move-Item -LiteralPath $candidate -Destination $destination -ErrorAction Stop
    Write-Output $destination
}
finally {
    $pendingFull = [IO.Path]::GetFullPath($pending)
    if ($pendingFull.StartsWith($output.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        (Test-Path -LiteralPath $pendingFull -PathType Container)) {
        Remove-Item -LiteralPath $pendingFull -Recurse -Force -ErrorAction SilentlyContinue
    }
}
