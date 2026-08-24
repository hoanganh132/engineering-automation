Set-StrictMode -Version Latest

$script:EngineeringToolingVersion = '0.1.0'
$script:EngineeringExclusiveManagedInventory = @(
    [pscustomobject]@{ Role = 'ci-workflow'; Path = '.github/workflows/ci.yml'; HashMode = 'text-lf' },
    [pscustomobject]@{ Role = 'release-workflow'; Path = '.github/workflows/release.yml'; HashMode = 'text-lf' },
    [pscustomobject]@{ Role = 'dependency-updates'; Path = '.github/dependabot.yml'; HashMode = 'text-lf' }
)
$script:EngineeringCoexistManagedInventory = @(
    [pscustomobject]@{ Role = 'engineering-verification-workflow'; Path = '.github/workflows/engineering-verify.yml'; HashMode = 'text-lf' }
)
$script:EngineeringManagedInventory = $script:EngineeringExclusiveManagedInventory
$script:EngineeringManagedPaths = @($script:EngineeringManagedInventory | ForEach-Object { $_.Path })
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

function ConvertTo-EngineeringCanonicalText {
    param([AllowEmptyString()][string]$Text)
    return $Text.Replace("`r`n", "`n").Replace("`r", "`n")
}

function Get-EngineeringTextSha256 {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-EngineeringCanonicalText -Text $Text))
    $hash = [Security.Cryptography.SHA256]::HashData($bytes)
    return [Convert]::ToHexString($hash).ToLowerInvariant()
}

# Inventory records persist the mode: text-lf hashes canonical LF UTF-8 text; binary hashes raw bytes.
function Get-EngineeringFileHashRecord {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('text-lf', 'binary')][string]$HashMode
    )
    if ($HashMode -eq 'text-lf') {
        $sha256 = Get-EngineeringTextSha256 -Text ([IO.File]::ReadAllText($Path))
    }
    else {
        $sha256 = Get-EngineeringSha256 -Path $Path
    }
    return [pscustomobject]@{ HashMode = $HashMode; Sha256 = $sha256 }
}

function ConvertTo-EngineeringPublicReason {
    param([AllowEmptyString()][string]$Message)
    $firstLine = ($Message -split "`r?`n")[0]
    if ($firstLine -match '^[A-Z][A-Z0-9_]{2,80}$') { return $firstLine }
    return 'OPERATION_FAILED'
}

function Test-EngineeringPathUnderRoot {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Path)
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $pathFull = [IO.Path]::GetFullPath($Path)
    return $pathFull.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-EngineeringCanonicalRelativePath {
    param([Parameter(Mandatory)][string]$RelativePath)
    if ([string]::IsNullOrWhiteSpace($RelativePath) -or [IO.Path]::IsPathRooted($RelativePath)) { throw 'RELATIVE_PATH_REQUIRED' }
    $normalized = $RelativePath.Replace('\', '/')
    if ($normalized.Contains(':') -or $normalized.StartsWith('/') -or $normalized.EndsWith('/') -or $normalized.Contains('//')) {
        throw 'PATH_TRAVERSAL_REJECTED'
    }
    $segments = @($normalized -split '/')
    if ($segments.Count -eq 0 -or @($segments | Where-Object { [string]::IsNullOrWhiteSpace($_) -or $_ -eq '.' -or $_ -eq '..' }).Count -gt 0) {
        throw 'PATH_TRAVERSAL_REJECTED'
    }
    if (@($segments | Where-Object { $_ -cnotmatch '^[A-Za-z0-9._-]+$' }).Count -gt 0) {
        throw 'PATH_CHARACTER_REJECTED'
    }
    return ($segments -join '/')
}

function Assert-EngineeringNoReparseChain {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Path)
    $rootFull = [IO.Path]::GetFullPath($Root)
    $pathFull = [IO.Path]::GetFullPath($Path)
    if (-not (Test-EngineeringPathUnderRoot -Root $rootFull -Path $pathFull) -and
        -not [string]::Equals($rootFull.TrimEnd('\', '/'), $pathFull.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'PATH_OUTSIDE_REPOSITORY'
    }
    $rootItem = Get-Item -LiteralPath $rootFull -Force -ErrorAction Stop
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'TARGET_REPARSE_REJECTED' }
    if (-not $rootItem.PSIsContainer) { throw 'TARGET_NOT_DIRECTORY' }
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
    $normalized = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $RelativePath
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
    $installed = Join-Path $PSScriptRoot 'templates/project'
    if (Test-Path -LiteralPath $installed -PathType Container) { return $installed }
    $repositoryRoot = Split-Path -Parent $PSScriptRoot
    return Join-Path $repositoryRoot 'templates/project'
}

function Get-EngineeringManagedInventory {
    param([Parameter(Mandatory)][ValidateSet('exclusive', 'coexist')][string]$WorkflowMode)
    if ($WorkflowMode -eq 'coexist') { return @($script:EngineeringCoexistManagedInventory) }
    return @($script:EngineeringExclusiveManagedInventory)
}

function Get-EngineeringDesiredManagedFiles {
    param(
        [Parameter(Mandatory)][string]$Profile,
        [Parameter(Mandatory)][string]$AutomationRef,
        [ValidateSet('exclusive', 'coexist')][string]$WorkflowMode = 'exclusive'
    )
    if (@($script:EngineeringProfileRunners.Keys) -cnotcontains $Profile) { throw 'PROFILE_UNSUPPORTED' }
    if ($AutomationRef -notmatch '^[0-9a-f]{40}$') { throw 'AUTOMATION_REF_INVALID' }
    $templateRoot = Get-EngineeringTemplateRoot
    $result = [ordered]@{}
    foreach ($inventoryEntry in @(Get-EngineeringManagedInventory -WorkflowMode $WorkflowMode)) {
        $relative = [string]$inventoryEntry.Path
        $templatePath = Join-Path $templateRoot $relative
        if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) { throw 'TEMPLATE_MISSING' }
        $content = ConvertTo-EngineeringCanonicalText -Text ([IO.File]::ReadAllText($templatePath).Replace('__AUTOMATION_REF__', $AutomationRef))
        $result[$relative] = $content
    }
    return $result
}

function Test-EngineeringObjectHasProperties {
    param([AllowNull()]$Value, [Parameter(Mandatory)][string[]]$Names)
    if ($null -eq $Value) { return $false }
    $available = @($Value.PSObject.Properties.Name)
    foreach ($name in $Names) {
        if ($available -notcontains $name) { return $false }
    }
    return $true
}

function Get-EngineeringEnrollmentResult {
    param([Parameter(Mandatory)][string]$Repository)
    $markerPath = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath '.engineering/pipeline.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        return [pscustomobject]@{ State = 'ABSENT'; Reason = 'MARKER_MISSING'; Marker = $null }
    }
    try {
        $marker = Get-Content -LiteralPath $markerPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $requiredMarkerProperties = @(
            'schemaVersion', 'toolingVersion', 'profile', 'runner', 'automationRef',
            'verificationAdapter', 'packagingAdapter', 'artifactRoot', 'managedFiles', 'projectFiles'
        )
        if (-not (Test-EngineeringObjectHasProperties -Value $marker -Names $requiredMarkerProperties)) {
            return [pscustomobject]@{ State = 'STALE'; Reason = 'MARKER_CONTRACT_INVALID'; Marker = $marker }
        }
        if ($marker.schemaVersion -ne 1) { return [pscustomobject]@{ State = 'UNSUPPORTED'; Reason = 'SCHEMA_UNSUPPORTED'; Marker = $marker } }
        if ($marker.toolingVersion -ne $script:EngineeringToolingVersion) { return [pscustomobject]@{ State = 'STALE'; Reason = 'TOOLING_VERSION_MISMATCH'; Marker = $marker } }
        if (@($script:EngineeringProfileRunners.Keys) -cnotcontains [string]$marker.profile) { return [pscustomobject]@{ State = 'UNSUPPORTED'; Reason = 'PROFILE_UNSUPPORTED'; Marker = $marker } }
        if ([string]$marker.runner -ne $script:EngineeringProfileRunners[[string]$marker.profile]) { return [pscustomobject]@{ State = 'STALE'; Reason = 'RUNNER_MISMATCH'; Marker = $marker } }
        if ([string]$marker.automationRef -notmatch '^[0-9a-f]{40}$') { return [pscustomobject]@{ State = 'STALE'; Reason = 'AUTOMATION_REF_INVALID'; Marker = $marker } }
        if ([string]$marker.artifactRoot -ne '.engineering/artifacts') { return [pscustomobject]@{ State = 'STALE'; Reason = 'ARTIFACT_ROOT_MISMATCH'; Marker = $marker } }

        $workflowMode = 'exclusive'
        if (@($marker.PSObject.Properties.Name) -contains 'workflowMode') { $workflowMode = [string]$marker.workflowMode }
        if ($workflowMode -cnotin @('exclusive', 'coexist')) { return [pscustomobject]@{ State = 'UNSUPPORTED'; Reason = 'WORKFLOW_MODE_UNSUPPORTED'; Marker = $marker } }

        $verificationAdapter = ConvertTo-EngineeringCanonicalRelativePath -RelativePath ([string]$marker.verificationAdapter)
        $packagingAdapter = $null
        if ($workflowMode -eq 'exclusive') {
            $packagingAdapter = ConvertTo-EngineeringCanonicalRelativePath -RelativePath ([string]$marker.packagingAdapter)
        }
        elseif (-not [string]::IsNullOrEmpty([string]$marker.packagingAdapter)) {
            return [pscustomobject]@{ State = 'STALE'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Marker = $marker }
        }
        if ([string]$marker.verificationAdapter -cne $verificationAdapter -or
            ($workflowMode -eq 'exclusive' -and [string]$marker.packagingAdapter -cne $packagingAdapter) -or
            ($workflowMode -eq 'exclusive' -and $verificationAdapter -eq $packagingAdapter) -or
            [IO.Path]::GetExtension($verificationAdapter) -ne '.ps1' -or
            ($workflowMode -eq 'exclusive' -and [IO.Path]::GetExtension($packagingAdapter) -ne '.ps1')) {
            return [pscustomobject]@{ State = 'STALE'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Marker = $marker }
        }

        $inventory = @(Get-EngineeringManagedInventory -WorkflowMode $workflowMode)
        $desired = Get-EngineeringDesiredManagedFiles -Profile ([string]$marker.profile) -AutomationRef ([string]$marker.automationRef) -WorkflowMode $workflowMode
        $managed = @($marker.managedFiles)
        if ($managed.Count -ne $inventory.Count) { return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_INVENTORY_MISMATCH'; Marker = $marker } }
        for ($index = 0; $index -lt $inventory.Count; $index++) {
            $entry = $managed[$index]
            $expected = $inventory[$index]
            if (-not (Test-EngineeringObjectHasProperties -Value $entry -Names @('role', 'path', 'hashMode', 'sha256')) -or
                [string]$entry.role -cne [string]$expected.Role -or
                [string]$entry.path -cne [string]$expected.Path -or
                [string]$entry.hashMode -cne [string]$expected.HashMode -or
                [string]$entry.sha256 -notmatch '^[0-9a-f]{64}$') {
                return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_INVENTORY_MISMATCH'; Marker = $marker }
            }
            $relative = [string]$expected.Path
            $file = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $relative -MustExist
            $actualHash = Get-EngineeringFileHashRecord -Path $file -HashMode ([string]$expected.HashMode)
            if ($actualHash.Sha256 -cne [string]$entry.sha256) { return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_HASH_MISMATCH'; Marker = $marker } }
            if ((ConvertTo-EngineeringCanonicalText -Text ([IO.File]::ReadAllText($file))) -cne [string]$desired[$relative]) {
                return [pscustomobject]@{ State = 'STALE'; Reason = 'MANAGED_CONTENT_MISMATCH'; Marker = $marker }
            }
        }

        $projectRequirements = @(
            [pscustomobject]@{ Role = 'verification'; Path = $verificationAdapter; HashMode = 'text-lf' }
            if ($workflowMode -eq 'exclusive') {
                [pscustomobject]@{ Role = 'packaging'; Path = $packagingAdapter; HashMode = 'text-lf' }
            }
        )
        $projectFiles = @($marker.projectFiles)
        if ($projectFiles.Count -ne $projectRequirements.Count) {
            return [pscustomobject]@{ State = 'STALE'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Marker = $marker }
        }
        for ($index = 0; $index -lt $projectRequirements.Count; $index++) {
            $entry = $projectFiles[$index]
            $expected = $projectRequirements[$index]
            if (-not (Test-EngineeringObjectHasProperties -Value $entry -Names @('role', 'path', 'hashMode', 'sha256')) -or
                [string]$entry.role -cne [string]$expected.Role -or
                [string]$entry.path -cne [string]$expected.Path -or
                [string]$entry.hashMode -cne [string]$expected.HashMode -or
                [string]$entry.sha256 -notmatch '^[0-9a-f]{64}$') {
                return [pscustomobject]@{ State = 'STALE'; Reason = 'PROJECT_INVENTORY_MISMATCH'; Marker = $marker }
            }
            $file = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath ([string]$expected.Path) -MustExist
            $actualHash = Get-EngineeringFileHashRecord -Path $file -HashMode ([string]$expected.HashMode)
            if ($actualHash.Sha256 -cne [string]$entry.sha256) { return [pscustomobject]@{ State = 'STALE'; Reason = 'PROJECT_FILE_HASH_MISMATCH'; Marker = $marker } }
        }
        return [pscustomobject]@{ State = 'CURRENT'; Reason = 'OK'; Marker = $marker }
    }
    catch {
        return [pscustomobject]@{ State = 'STALE'; Reason = (ConvertTo-EngineeringPublicReason -Message $_.Exception.Message); Marker = $null }
    }
}

function New-EngineeringSafeDirectoryChain {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$CreatedDirectories
    )
    $repositoryFull = [IO.Path]::GetFullPath($Repository).TrimEnd('\', '/')
    $directoryFull = [IO.Path]::GetFullPath($Directory).TrimEnd('\', '/')
    if (-not [string]::Equals($repositoryFull, $directoryFull, [StringComparison]::OrdinalIgnoreCase) -and
        -not (Test-EngineeringPathUnderRoot -Root $repositoryFull -Path $directoryFull)) {
        throw 'PATH_OUTSIDE_REPOSITORY'
    }
    Assert-EngineeringNoReparseChain -Root $repositoryFull -Path $repositoryFull
    if ([string]::Equals($repositoryFull, $directoryFull, [StringComparison]::OrdinalIgnoreCase)) { return }

    $current = $repositoryFull
    $relative = [IO.Path]::GetRelativePath($repositoryFull, $directoryFull)
    foreach ($segment in @($relative -split '[\\/]' | Where-Object { $_ })) {
        Assert-EngineeringNoReparseChain -Root $repositoryFull -Path $current
        $current = Join-Path $current $segment
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) {
            [IO.Directory]::CreateDirectory($current) | Out-Null
            $CreatedDirectories.Add($current)
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
        }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
        if (-not $item.PSIsContainer) { throw 'DIRECTORY_REQUIRED' }
        Assert-EngineeringNoReparseChain -Root $repositoryFull -Path $current
    }
}

function Remove-EngineeringPendingFileSafely {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$Path
    )
    try {
        Assert-EngineeringNoReparseChain -Root $Repository -Path $Path
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and -not $item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
    }
    catch { }
}

function Write-EngineeringFileAtomic {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$RelativePath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$CreatedFiles,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$CreatedDirectories
    )
    $canonicalRelativePath = ConvertTo-EngineeringCanonicalRelativePath -RelativePath $RelativePath
    $target = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $canonicalRelativePath
    $parent = Split-Path -Parent $target
    New-EngineeringSafeDirectoryChain -Repository $Repository -Directory $parent -CreatedDirectories $CreatedDirectories
    $target = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $canonicalRelativePath
    if ($null -ne (Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue)) { throw 'TARGET_ALREADY_EXISTS' }
    Assert-EngineeringNoReparseChain -Root $Repository -Path $parent
    $pending = Join-Path $parent ('.engineering-pending-' + [guid]::NewGuid().ToString('N'))
    try {
        $stream = [IO.FileStream]::new($pending, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Content)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally {
            $stream.Dispose()
        }
        $pendingRelative = [IO.Path]::GetRelativePath($Repository, $pending).Replace('\', '/')
        $null = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $pendingRelative -MustExist
        Assert-EngineeringNoReparseChain -Root $Repository -Path $target
        if ($null -ne (Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue)) { throw 'TARGET_ALREADY_EXISTS' }
        [IO.File]::Move($pending, $target, $false)
        $CreatedFiles.Add($target)
        $null = Resolve-EngineeringRelativeFile -Repository $Repository -RelativePath $canonicalRelativePath -MustExist
    }
    finally {
        Remove-EngineeringPendingFileSafely -Repository $Repository -Path $pending
    }
}

function Undo-EngineeringCreatedPaths {
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$CreatedFiles,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$CreatedDirectories
    )
    $rollbackIncomplete = $false
    foreach ($path in @($CreatedFiles) | Sort-Object Length -Descending) {
        try {
            Assert-EngineeringNoReparseChain -Root $Repository -Path $path
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($null -ne $item -and -not $item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            }
            elseif ($null -ne $item) {
                $rollbackIncomplete = $true
            }
        }
        catch { $rollbackIncomplete = $true }
    }
    foreach ($path in @($CreatedDirectories) | Sort-Object Length -Descending) {
        try {
            Assert-EngineeringNoReparseChain -Root $Repository -Path $path
            $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($null -ne $item -and $item.PSIsContainer -and -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
                @(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop).Count -eq 0) {
                [IO.Directory]::Delete($path, $false)
            }
            elseif ($null -ne $item) {
                $rollbackIncomplete = $true
            }
        }
        catch { $rollbackIncomplete = $true }
    }
    if ($rollbackIncomplete) { throw 'ROLLBACK_INCOMPLETE' }
}
