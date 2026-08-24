[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepositoryPath,
    [Parameter(Mandatory)][string]$ArtifactRoot,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$ArchiveName = 'release.zip',
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts/EngineeringAutomation.Common.ps1')
Add-Type -AssemblyName System.IO.Compression

function Stop-Package {
    param([string]$RuleId, [int]$ExitCode = 2)
    $result = [ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit $ExitCode
}

function Get-ArtifactFiles {
    param([string]$Root)
    $files = [Collections.Generic.List[IO.FileInfo]]::new()
    $stack = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $stack.Push((Get-Item -LiteralPath $Root -Force))
    while ($stack.Count -gt 0) {
        $directory = $stack.Pop()
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'ARTIFACT_LINK_REJECTED' }
        foreach ($item in Get-ChildItem -LiteralPath $directory.FullName -Force) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'ARTIFACT_LINK_REJECTED' }
            if ($item.PSIsContainer) { $stack.Push($item) } else { $files.Add($item) }
        }
    }
    return @($files | Sort-Object FullName)
}

try {
    $repository = Resolve-EngineeringRepository -TargetPath $RepositoryPath
    try { $artifactDirectory = Resolve-EngineeringRelativePath -Repository $repository -RelativePath $ArtifactRoot -ExpectedType Directory -MustExist }
    catch { Stop-Package -RuleId 'ARTIFACT_PATH_INVALID' }
    $output = [IO.Path]::GetFullPath($OutputDirectory)
    if (-not (Test-Path -LiteralPath $output -PathType Container)) { Stop-Package -RuleId 'OUTPUT_DIRECTORY_REQUIRED' }
    $outputItem = Get-Item -LiteralPath $output -Force
    if ($outputItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { Stop-Package -RuleId 'OUTPUT_LINK_REJECTED' }
    if ($ArchiveName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\.zip$' -or [IO.Path]::GetFileName($ArchiveName) -ne $ArchiveName) {
        Stop-Package -RuleId 'ARCHIVE_NAME_INVALID'
    }
    if ((Test-EngineeringPathUnderRoot -Root $artifactDirectory -Path $output) -or
        [string]::Equals($artifactDirectory.TrimEnd('\', '/'), $output.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Package -RuleId 'OUTPUT_INSIDE_ARTIFACT_ROOT'
    }

    try { $files = @(Get-ArtifactFiles -Root $artifactDirectory) }
    catch { Stop-Package -RuleId 'ARTIFACT_LINK_REJECTED' }
    if ($files.Count -eq 0) { Stop-Package -RuleId 'ARTIFACT_ROOT_EMPTY' }

    $pending = Join-Path $output ('.engineering-package-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $pending | Out-Null
    $published = [Collections.Generic.List[string]]::new()
    try {
        $inventoryRows = @(foreach ($file in $files) {
            $relative = [IO.Path]::GetRelativePath($artifactDirectory, $file.FullName).Replace('\', '/')
            if ($relative.StartsWith('../') -or $relative.StartsWith('/')) { throw 'ARTIFACT_PATH_INVALID' }
            [ordered]@{ path = $relative; size = $file.Length; sha256 = Get-EngineeringSha256 $file.FullName }
        })
        $inventory = [ordered]@{ schemaVersion = 1; files = @($inventoryRows) }
        $inventoryPath = Join-Path $pending 'inventory.json'
        [IO.File]::WriteAllText($inventoryPath, (($inventory | ConvertTo-Json -Depth 8) + "`n"), [Text.UTF8Encoding]::new($false))

        $archivePath = Join-Path $pending $ArchiveName
        $archiveStream = [IO.File]::Open($archivePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $zip = [IO.Compression.ZipArchive]::new($archiveStream, [IO.Compression.ZipArchiveMode]::Create, $true)
            try {
                foreach ($row in $inventoryRows) {
                    $entry = $zip.CreateEntry([string]$row.path, [IO.Compression.CompressionLevel]::Optimal)
                    $entry.LastWriteTime = [datetimeoffset]::new(2000, 1, 1, 0, 0, 0, [timespan]::Zero)
                    $entryStream = $entry.Open()
                    try {
                        $source = [IO.File]::OpenRead((Join-Path $artifactDirectory ([string]$row.path)))
                        try { $source.CopyTo($entryStream) } finally { $source.Dispose() }
                    }
                    finally { $entryStream.Dispose() }
                }
            }
            finally { $zip.Dispose() }
        }
        finally { $archiveStream.Dispose() }

        $readStream = [IO.File]::OpenRead($archivePath)
        try {
            $zip = [IO.Compression.ZipArchive]::new($readStream, [IO.Compression.ZipArchiveMode]::Read)
            try {
                if ($zip.Entries.Count -ne $inventoryRows.Count) { throw 'ARCHIVE_READBACK_FAILED' }
                foreach ($row in $inventoryRows) {
                    $entry = $zip.GetEntry([string]$row.path)
                    if ($null -eq $entry) { throw 'ARCHIVE_READBACK_FAILED' }
                    $stream = $entry.Open()
                    try {
                        $hash = [Security.Cryptography.SHA256]::HashData($stream)
                        if ([Convert]::ToHexString($hash).ToLowerInvariant() -ne [string]$row.sha256) { throw 'ARCHIVE_READBACK_FAILED' }
                    }
                    finally { $stream.Dispose() }
                }
            }
            finally { $zip.Dispose() }
        }
        finally { $readStream.Dispose() }

        $checksumsPath = Join-Path $pending 'checksums.txt'
        $checksumLines = @(
            "$(Get-EngineeringSha256 $archivePath)  $ArchiveName",
            "$(Get-EngineeringSha256 $inventoryPath)  inventory.json"
        )
        [IO.File]::WriteAllText($checksumsPath, (($checksumLines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        foreach ($name in @($ArchiveName, 'inventory.json', 'checksums.txt')) {
            $destination = Join-Path $output $name
            if (Test-Path -LiteralPath $destination) { throw 'OUTPUT_CONFLICT' }
        }
        foreach ($name in @($ArchiveName, 'inventory.json', 'checksums.txt')) {
            $destination = Join-Path $output $name
            Move-Item -LiteralPath (Join-Path $pending $name) -Destination $destination -ErrorAction Stop
            $published.Add($destination)
        }
        $result = [ordered]@{ schemaVersion = 1; state = 'PACKAGED'; archive = $ArchiveName; inventory = 'inventory.json'; checksums = 'checksums.txt'; fileCount = $inventoryRows.Count }
        if ($Json) { Write-EngineeringJson $result } else { $result }
        exit 0
    }
    catch {
        foreach ($path in @($published)) { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } }
        throw
    }
    finally {
        if (Test-Path -LiteralPath $pending -PathType Container) { Remove-Item -LiteralPath $pending -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
catch {
    $rule = ($_.Exception.Message -split "`r?`n")[0]
    if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'PACKAGE_FAILED' }
    Stop-Package -RuleId $rule
}
