Set-StrictMode -Version Latest

function Get-InstallationSha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-BytesSha256 {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function ConvertTo-Utf8Bytes {
    param([Parameter(Mandatory)][string]$Text)
    return [Text.UTF8Encoding]::new($false).GetBytes($Text)
}

function Assert-PathUnderRoot {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Root,
        [switch]$AllowRoot
    )
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $pathFull = [IO.Path]::GetFullPath($Path).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if ($pathFull -eq $rootFull) {
        if (-not $AllowRoot) { throw 'TARGET_SCOPE_INVALID' }
        return $pathFull
    }
    if (-not $pathFull.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'TARGET_SCOPE_INVALID'
    }
    return $pathFull
}

function Assert-NoReparseChain {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$StopRoot
    )
    $stop = [IO.Path]::GetFullPath($StopRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $cursor = [IO.Path]::GetFullPath($Path).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    [void](Assert-PathUnderRoot -Path $cursor -Root $stop -AllowRoot)
    while ($cursor.StartsWith($stop, [StringComparison]::OrdinalIgnoreCase)) {
        if (Test-Path -LiteralPath $cursor) {
            $item = Get-Item -LiteralPath $cursor -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
        }
        if ($cursor -eq $stop) { break }
        $cursor = Split-Path -Parent $cursor
    }
}

function Get-InstallationTreeInventory {
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return @() }
    Assert-NoReparseChain -Path $Root -StopRoot $Root
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    return @(
        foreach ($item in Get-ChildItem -LiteralPath $rootFull -Recurse -Force | Sort-Object FullName) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
            if ($item.PSIsContainer) { continue }
            $relative = $item.FullName.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
            "$relative|$(Get-InstallationSha256 $item.FullName)"
        }
    )
}

function Test-InstallationTreesEqual {
    param([Parameter(Mandatory)][string]$Left, [Parameter(Mandatory)][string]$Right)
    if (-not (Test-Path -LiteralPath $Left -PathType Container) -or -not (Test-Path -LiteralPath $Right -PathType Container)) { return $false }
    return ((Get-InstallationTreeInventory $Left) -join "`n") -ceq ((Get-InstallationTreeInventory $Right) -join "`n")
}

function Get-InstallationTreeDigest {
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw 'SOURCE_DIRECTORY_MISSING' }
    Assert-NoReparseChain -Path $Root -StopRoot $Root
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $rows = @(
        foreach ($item in Get-ChildItem -LiteralPath $rootFull -Recurse -Force | Sort-Object FullName) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
            $relative = $item.FullName.Substring($rootFull.Length).TrimStart('\', '/').Replace('\', '/')
            if ($item.PSIsContainer) { "D|$relative" }
            else { "F|$relative|$(Get-InstallationSha256 $item.FullName)" }
        }
    )
    return Get-BytesSha256 (ConvertTo-Utf8Bytes (($rows -join "`n") + "`n"))
}

function Copy-InstallationTree {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { throw 'SOURCE_DIRECTORY_MISSING' }
    $sourceFull = [IO.Path]::GetFullPath($Source).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $sourceFull -Recurse -Force | Sort-Object FullName) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'REPARSE_POINT_REJECTED' }
        $relative = $item.FullName.Substring($sourceFull.Length).TrimStart('\', '/')
        $target = Join-Path $Destination $relative
        if ($item.PSIsContainer) {
            New-Item -ItemType Directory -Path $target -Force | Out-Null
        }
        else {
            $parent = Split-Path -Parent $target
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
            [IO.File]::WriteAllBytes($target, [IO.File]::ReadAllBytes($item.FullName))
        }
    }
}

function Remove-InstallationTarget {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$AllowedRoot
    )
    $target = Assert-PathUnderRoot -Path $Path -Root $AllowedRoot
    Assert-NoReparseChain -Path $target -StopRoot $AllowedRoot
    if (Test-Path -LiteralPath $target) {
        $targetItem = Get-Item -LiteralPath $target -Force
        if ($targetItem.PSIsContainer) {
            $nestedLinks = @(Get-ChildItem -LiteralPath $target -Recurse -Force -Attributes ReparsePoint -ErrorAction Stop)
            if ($nestedLinks.Count -gt 0) { throw 'REPARSE_POINT_REJECTED' }
        }
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}

function Write-AtomicInstallationBytes {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][byte[]]$Bytes,
        [Parameter(Mandatory)][string]$AllowedRoot
    )
    $target = Assert-PathUnderRoot -Path $Path -Root $AllowedRoot
    $parent = Split-Path -Parent $target
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    Assert-NoReparseChain -Path $parent -StopRoot $AllowedRoot
    $pending = Join-Path $parent ('.engineering-install.pending-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllBytes($pending, $Bytes)
        Assert-NoReparseChain -Path $parent -StopRoot $AllowedRoot
        Move-Item -LiteralPath $pending -Destination $target -Force
    }
    finally {
        if (Test-Path -LiteralPath $pending) { Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue }
    }
}

function Set-ObjectProperty {
    param([Parameter(Mandatory)]$Object, [Parameter(Mandatory)][string]$Name, $Value)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
    else { $property.Value = $Value }
}

function Get-MarkedInstallationText {
    param(
        [Parameter(Mandatory)][string]$Existing,
        [Parameter(Mandatory)][string]$Block
    )
    $start = '<!-- ENGINEERING_PROJECT_BOOTSTRAP:START -->'
    $end = '<!-- ENGINEERING_PROJECT_BOOTSTRAP:END -->'
    $startCount = [regex]::Matches($Existing, [regex]::Escape($start)).Count
    $endCount = [regex]::Matches($Existing, [regex]::Escape($end)).Count
    if ($startCount -ne $endCount -or $startCount -gt 1) { throw 'GLOBAL_MARKER_INVALID' }
    $newline = if ($Existing.Contains("`r`n")) { "`r`n" } else { "`n" }
    $normalizedBlock = $Block.Replace("`r`n", "`n").Replace("`n", $newline)
    if ($startCount -eq 1) {
        return [regex]::Replace($Existing, '(?s)' + [regex]::Escape($start) + '.*?' + [regex]::Escape($end), [Text.RegularExpressions.MatchEvaluator]{ param($match) $normalizedBlock }, 1)
    }
    $separator = if ([string]::IsNullOrEmpty($Existing) -or $Existing.EndsWith($newline)) { $newline } else { $newline + $newline }
    return $Existing + $separator + $normalizedBlock + $newline
}

function Merge-EngineeringSessionHooks {
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][string]$Command
    )
    if ($null -eq $Document.PSObject.Properties['hooks']) { Set-ObjectProperty $Document 'hooks' ([pscustomobject][ordered]@{}) }
    if ($null -eq $Document.hooks -or $Document.hooks -is [string]) { throw 'HOOKS_DOCUMENT_INVALID' }
    $entries = @()
    if ($null -ne $Document.hooks.PSObject.Properties['SessionStart']) { $entries = @($Document.hooks.SessionStart) }
    foreach ($entry in $entries) {
        if ($null -eq $entry.PSObject.Properties['hooks']) { Set-ObjectProperty $entry 'hooks' @() }
        $kept = @($entry.hooks | Where-Object { -not (Test-OwnedEngineeringHook -Command ([string]$_.command)) })
        Set-ObjectProperty $entry 'hooks' $kept
    }
    foreach ($event in @('startup', 'resume', 'clear', 'compact')) {
        $matching = @($entries | Where-Object { [string]$_.matcher -eq $event })
        if ($matching.Count -eq 0) {
            $entry = [pscustomobject][ordered]@{ matcher = $event; hooks = @() }
            $entries += $entry
        }
        else { $entry = $matching[0] }
        $newHook = [pscustomobject][ordered]@{ type = 'command'; command = $Command; timeout = 15 }
        $updatedHooks = @($entry.hooks)
        $updatedHooks += $newHook
        Set-ObjectProperty $entry 'hooks' $updatedHooks
    }
    Set-ObjectProperty $Document.hooks 'SessionStart' $entries
    return $Document
}

function Test-OwnedEngineeringHook {
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command) -or
        $Command -notmatch '^pwsh -NoProfile -EncodedCommand ([A-Za-z0-9+/]+={0,2})$') {
        return $false
    }
    try { $decoded = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) }
    catch { return $false }
    return $decoded.Contains("ENGINEERING_PROJECT_BOOTSTRAP_HOOK_V1", [StringComparison]::Ordinal)
}
