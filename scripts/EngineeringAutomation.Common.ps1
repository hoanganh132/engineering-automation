Set-StrictMode -Version Latest

$script:EngineeringToolingVersion = '0.1.0'
$script:EngineeringManagedPaths = @(
    '.github/workflows/ci.yml',
    '.github/workflows/release.yml',
    '.github/dependabot.yml'
)
$script:EngineeringProfileRunners = @{
    powershell = 'windows-latest'
    node       = 'ubuntu-latest'
    python     = 'ubuntu-latest'
}

function Write-EngineeringJson {
    param([Parameter(Mandatory)]$Value)
    $Value | ConvertTo-Json -Depth 12 -Compress
}

function Get-EngineeringSha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Get-EngineeringTextSha256 {
    param([Parameter(Mandatory)][string]$Text)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
    $hash = [Security.Cryptography.SHA256]::HashData($bytes)
    return [Convert]::ToHexString($hash).ToLowerInvariant()
}

function Test-EngineeringPathUnderRoot {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Path)
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $pathFull = [IO.Path]::GetFullPath($Path)
    return $pathFull.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function Assert-EngineeringNoReparseChain {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Path)
    $rootFull = [IO.Path]::GetFullPath($Root)
    $pathFull = [IO.Path]::GetFullPath($Path)
    if (-not (Test-EngineeringPathUnderRoot -Root $rootFull -Path $pathFull) -and
        -not [string]::Equals($rootFull.TrimEnd('\', '/'), $pathFull.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'PATH_OUTSIDE_REPOSITORY'
    }
    $current = $rootFull
    $relative = [IO.Path]::GetRelativePath($rootFull, $pathFull)
    if ($relative -eq '.') { $relative = '' }
    foreach ($segment in @($relative -split '[\\/]' | Where-Object { $_ })) {
        $current = Join-Path $current $segment
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
        }
    }
}

function Resolve-EngineeringRepository {
    param([Parameter(Mandatory)][string]$TargetPath, [switch]$AllowMissingGit)
    if ([string]::IsNullOrWhiteSpace($TargetPath)) { throw 'TARGET_PATH_REQUIRED' }
    $target = [IO.Path]::GetFullPath($TargetPath)
    if (-not (Test-Path -LiteralPath $target -PathType Container)) { throw 'TARGET_NOT_DIRECTORY' }
    $targetItem = Get-Item -LiteralPath $target -Force
    if ($targetItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'TARGET_REPARSE_REJECTED' }
    $top = @(& git -C $target rev-parse --show-toplevel 2>$null) | Select-Object -First 1
    $gitExit = $LASTEXITCODE
    if ($gitExit -ne 0 -or [string]::IsNullOrWhiteSpace($top)) {
        if ($AllowMissingGit) { return $null }
        throw 'GIT_REPOSITORY_REQUIRED'
    }
    $root = [IO.Path]::GetFullPath($top)
    if (-not [string]::Equals($root.TrimEnd('\', '/'), $target.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'TARGET_MUST_BE_REPOSITORY_ROOT'
    }
    Assert-EngineeringNoReparseChain -Root $root -Path $root
    return $root
}

function Resolve-EngineeringRelativePath {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$RelativePath,
        [ValidateSet('Any', 'File', 'Directory')][string]$ExpectedType = 'Any',
        [switch]$MustExist
    )
    if ([string]::IsNullOrWhiteSpace($RelativePath) -or [IO.Path]::IsPathRooted($RelativePath)) { throw 'RELATIVE_PATH_REQUIRED' }
    $normalized = $RelativePath.Replace('\', '/')
    if ($normalized -match '(^|/)\.\.(/|$)' -or $normalized -match '(^|/)\.(/|$)' -or $normalized.StartsWith('/')) {
        throw 'PATH_TRAVERSAL_REJECTED'
    }
    $full = [IO.Path]::GetFullPath((Join-Path $Repository $normalized))
    if (-not (Test-EngineeringPathUnderRoot -Root $Repository -Path $full)) { throw 'PATH_OUTSIDE_REPOSITORY' }
    Assert-EngineeringNoReparseChain -Root $Repository -Path $full
    if ($MustExist -and -not (Test-Path -LiteralPath $full)) { throw 'REQUIRED_PATH_MISSING' }
    if (Test-Path -LiteralPath $full) {
        $item = Get-Item -LiteralPath $full -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
        if ($ExpectedType -eq 'File' -and $item.PSIsContainer) { throw 'REGULAR_FILE_REQUIRED' }
        if ($ExpectedType -eq 'Directory' -and -not $item.PSIsContainer) { throw 'DIRECTORY_REQUIRED' }
    }
    return $full
}

function Resolve-EngineeringRelativeFile {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$RelativePath,
        [switch]$MustExist
    )
    return Resolve-EngineeringRelativePath -Repository $Repository -RelativePath $RelativePath -ExpectedType File -MustExist:$MustExist
}

function Test-EngineeringHasHead {
    param([Parameter(Mandatory)][string]$Repository)
    & git -C $Repository rev-parse --verify HEAD *> $null
    return ($LASTEXITCODE -eq 0)
}

function Get-EngineeringTemplateRoot {
    $repositoryRoot = Split-Path -Parent $PSScriptRoot
    return Join-Path $repositoryRoot 'templates/project'
}

function Get-EngineeringDesiredManagedFiles {
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$AutomationRef
    )
    if (-not $script:EngineeringProfileRunners.ContainsKey($Profile)) { throw 'PROFILE_UNSUPPORTED' }
    if ($AutomationRef -notmatch '^[0-9a-f]{40}$') { throw 'AUTOMATION_REF_INVALID' }
    $templateRoot = Get-EngineeringTemplateRoot
    $result = [ordered]@{}
    foreach ($relative in $script:EngineeringManagedPaths) {
        $templatePath = Join-Path $templateRoot $relative
        if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) { throw 'TEMPLATE_MISSING' }
        $content = [IO.File]::ReadAllText($templatePath).Replace('__AUTOMATION_REF__', $AutomationRef)
        $result[$relative] = $content
    }
    return $result
}

function Get-EngineeringEnrollmentResult {
    param([Parameter(Mandatory)][string]$Repository)
    $markerPath = Join-Path $Repository '.engineering/pipeline.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        return [pscustomobject]@{ State = 'ABSENT'; Reason = 'MARKER_MISSING'; Marker = $null }
    }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($marker.schemaVersion -ne 1) { return [pscustomobject]@{ State = 'UNSUPPORTED'; Reason = 'SCHEMA_UNSUPPORTED'; Marker = $marker } }
        if ($marker.toolingVersion -ne $script:EngineeringToolingVersion) { return [pscustomobject]@{ State = 'STALE'; Reason = 'TOOLING_VERSION_MISMATCH'; Marker = $marker } }
        if (-not $script:EngineeringProfileRunners.ContainsKey([string]$marker.profile)) { return [pscustomobject]@{ State = 'UNSUPPORTED'; Reason = 'PROFILE_UNSUPPORTED'; Marker = $marker } }
        if ([string]$marker.runner -ne $script:EngineeringProfileRunners[[string]$marker.profile]) { return [pscustomobject]@{ State = 'STALE'; Reason = 'RUNNER_MISMATCH'; Marker = $marker } }
        $desired = Get-EngineeringDesiredManagedFiles -Profile ([string]$marker.profile) -AutomationRef ([string]$marker.automationRef)
        $managed = @($marker.managedFiles)
        if ($managed.Count -ne $desired.Count) { return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_INVENTORY_MISMATCH'; Marker = $marker } }
        foreach ($entry in $managed) {
            $relative = [string]$entry.path
            if (-not $desired.Contains($relative)) { return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_PATH_UNKNOWN'; Marker = $marker } }
            $file = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $relative -MustExist
            $actualHash = Get-EngineeringSha256 $file
            if ($actualHash -ne [string]$entry.sha256) { return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_HASH_MISMATCH'; Marker = $marker } }
            if ([IO.File]::ReadAllText($file) -ne [string]$desired[$relative]) { return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_CONTENT_MISMATCH'; Marker = $marker } }
        }
        foreach ($entry in @($marker.projectFiles)) {
            $file = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath ([string]$entry.path) -MustExist
            if ((Get-EngineeringSha256 $file) -ne [string]$entry.sha256) { return [pscustomobject]@{ State = 'STALE'; Reason = 'PROJECT_FILE_HASH_MISMATCH'; Marker = $marker } }
        }
        return [pscustomobject]@{ State = 'CURRENT'; Reason = 'OK'; Marker = $marker }
    }
    catch {
        return [pscustomobject]@{ State = 'STALE'; Reason = ($_.Exception.Message -split "`r?`n")[0]; Marker = $null }
    }
}

function Write-EngineeringFileAtomic {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Content)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $pending = Join-Path $parent ('.engineering-pending-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($pending, $Content, [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $pending -Destination $Path -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $pending -PathType Leaf) { Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue }
    }
}
