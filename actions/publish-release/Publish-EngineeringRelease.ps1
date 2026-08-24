[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$CandidateDirectory,
    [Parameter(Mandatory)][string]$Repository,
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$CommitSha,
    [switch]$Apply,
    [switch]$Json
)

Set-StrictMode -Version Latest
. (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts/EngineeringAutomation.Common.ps1')
Add-Type -AssemblyName System.IO.Compression

function Stop-Publish {
    param([string]$RuleId, [int]$ExitCode = 2)
    $result = [ordered]@{ schemaVersion = 1; state = 'REJECTED'; ruleId = $RuleId }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit $ExitCode
}

function Test-CandidateDirectory {
    param([string]$Directory)
    $root = [IO.Path]::GetFullPath($Directory)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw 'CANDIDATE_DIRECTORY_REQUIRED' }
    $rootItem = Get-Item -LiteralPath $root -Force
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'CANDIDATE_LINK_REJECTED' }
    $inventoryPath = Join-Path $root 'inventory.json'
    $checksumsPath = Join-Path $root 'checksums.txt'
    if (-not (Test-Path -LiteralPath $inventoryPath -PathType Leaf) -or -not (Test-Path -LiteralPath $checksumsPath -PathType Leaf)) {
        throw 'CANDIDATE_FILES_REQUIRED'
    }
    $archives = @(Get-ChildItem -LiteralPath $root -Force -File -Filter '*.zip')
    if ($archives.Count -ne 1) { throw 'CANDIDATE_ARCHIVE_REQUIRED' }
    foreach ($file in @($archives[0], (Get-Item -LiteralPath $inventoryPath), (Get-Item -LiteralPath $checksumsPath))) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'CANDIDATE_LINK_REJECTED' }
    }

    $expected = @{}
    foreach ($line in Get-Content -LiteralPath $checksumsPath) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -notmatch '^([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9._-]*)$') { throw 'CANDIDATE_CHECKSUM_FORMAT_INVALID' }
        $expected[$Matches[2]] = $Matches[1]
    }
    foreach ($name in @($archives[0].Name, 'inventory.json')) {
        if (-not $expected.ContainsKey($name)) { throw 'CANDIDATE_CHECKSUM_REQUIRED' }
        if ((Get-EngineeringSha256 (Join-Path $root $name)) -ne $expected[$name]) { throw 'CANDIDATE_CHECKSUM_MISMATCH' }
    }

    try { $inventory = Get-Content -LiteralPath $inventoryPath -Raw | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'CANDIDATE_INVENTORY_INVALID' }
    if ($inventory.schemaVersion -ne 1) { throw 'CANDIDATE_INVENTORY_INVALID' }
    $rows = @($inventory.files)
    $stream = [IO.File]::OpenRead($archives[0].FullName)
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read)
        try {
            if ($zip.Entries.Count -ne $rows.Count) { throw 'CANDIDATE_ARCHIVE_MISMATCH' }
            foreach ($row in $rows) {
                $path = [string]$row.path
                if ($path.StartsWith('/') -or $path -match '(^|/)\.\.(/|$)') { throw 'CANDIDATE_ARCHIVE_MISMATCH' }
                $entry = $zip.GetEntry($path)
                if ($null -eq $entry) { throw 'CANDIDATE_ARCHIVE_MISMATCH' }
                $entryStream = $entry.Open()
                try {
                    $hash = [Security.Cryptography.SHA256]::HashData($entryStream)
                    if ([Convert]::ToHexString($hash).ToLowerInvariant() -ne [string]$row.sha256) { throw 'CANDIDATE_ARCHIVE_MISMATCH' }
                }
                finally { $entryStream.Dispose() }
            }
        }
        finally { $zip.Dispose() }
    }
    finally { $stream.Dispose() }
    return [pscustomobject]@{ Root = $root; Assets = @($archives[0].Name, 'inventory.json', 'checksums.txt') }
}

function Invoke-GhChecked {
    param([string[]]$Arguments, [string]$RuleId)
    & gh @Arguments *> $null
    if ($LASTEXITCODE -ne 0) { throw $RuleId }
}

try {
    if ($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') { Stop-Publish -RuleId 'REPOSITORY_INVALID' }
    if ($Version -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { Stop-Publish -RuleId 'VERSION_INVALID' }
    if ($CommitSha -notmatch '^[0-9a-f]{40}$') { Stop-Publish -RuleId 'COMMIT_SHA_INVALID' }
    try { $candidate = Test-CandidateDirectory -Directory $CandidateDirectory }
    catch {
        $rule = ($_.Exception.Message -split "`r?`n")[0]
        if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'CANDIDATE_INVALID' }
        Stop-Publish -RuleId $rule
    }
    if (-not $Apply) {
        $result = [ordered]@{ schemaVersion = 1; state = 'PUBLISH_PREVIEW'; repository = $Repository; tag = "v$Version"; commit = $CommitSha; assets = @($candidate.Assets) }
        if ($Json) { Write-EngineeringJson $result } else { $result }
        exit 0
    }
    if ([string]::IsNullOrWhiteSpace($env:GH_TOKEN) -and [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) {
        Stop-Publish -RuleId 'GITHUB_TOKEN_REQUIRED'
    }

    $tag = "v$Version"
    & gh api "repos/$Repository/releases/tags/$tag" *> $null
    if ($LASTEXITCODE -eq 0) { Stop-Publish -RuleId 'VERSION_ALREADY_EXISTS' }
    $immutable = @(& gh api "repos/$Repository/immutable-releases" --jq '.enabled' 2>$null) | Select-Object -First 1
    if ($LASTEXITCODE -ne 0 -or $immutable -ne 'true') { Stop-Publish -RuleId 'IMMUTABLE_RELEASES_REQUIRED' }

    $assetPaths = @($candidate.Assets | ForEach-Object { Join-Path $candidate.Root $_ })
    $createArguments = @('release', 'create', $tag, '--repo', $Repository, '--target', $CommitSha, '--title', $tag, '--draft') + $assetPaths
    Invoke-GhChecked -Arguments $createArguments -RuleId 'DRAFT_RELEASE_CREATE_FAILED'

    $download = Join-Path ([IO.Path]::GetTempPath()) ('engineering-release-readback-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $download | Out-Null
    try {
        Invoke-GhChecked -Arguments @('release', 'download', $tag, '--repo', $Repository, '--dir', $download) -RuleId 'RELEASE_DOWNLOAD_FAILED'
        try { [void](Test-CandidateDirectory -Directory $download) }
        catch { throw 'RELEASE_READBACK_FAILED' }
        Invoke-GhChecked -Arguments @('release', 'edit', $tag, '--repo', $Repository, '--draft=false') -RuleId 'RELEASE_PUBLISH_FAILED'
    }
    finally {
        if (Test-Path -LiteralPath $download -PathType Container) { Remove-Item -LiteralPath $download -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $result = [ordered]@{ schemaVersion = 1; state = 'PUBLISHED'; repository = $Repository; tag = $tag; commit = $CommitSha; assets = @($candidate.Assets) }
    if ($Json) { Write-EngineeringJson $result } else { $result }
    exit 0
}
catch {
    $rule = ($_.Exception.Message -split "`r?`n")[0]
    if ($rule -notmatch '^[A-Z][A-Z0-9_]+$') { $rule = 'PUBLISH_FAILED' }
    Stop-Publish -RuleId $rule
}
