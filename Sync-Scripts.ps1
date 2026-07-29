#Requires -Version 5.1

<#
.SYNOPSIS
Synchronizes RiD Genesis script assets between a VM and a VMware shared folder.

.DESCRIPTION
Copies unique and newer files in both directions. Generated .rid and .ridf files
are excluded by default. Deletions are intentionally not propagated.

When both copies have the same timestamp but different content, the shared copy
remains authoritative and the VM copy is preserved beside it with a deterministic
.sync-conflict-vm-<hash> filename.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param (
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$RidDirectoryPath = [System.IO.Path]::Combine(
        [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData),
        'RiD'
    ),

    [Parameter()]
    [string]$VmDirectoryPath,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$SharedFolderPath = 'G:\VM_Share\RiD Scripts',

    [Parameter()]
    [ValidateNotNull()]
    [string[]]$ExcludedExtension = @('.rid', '.ridf'),

    [Parameter()]
    [ValidateRange(0, 300)]
    [int]$LockTimeoutSeconds = 30
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lockFileName = '.rid-sync.lock'
$temporaryFileMarker = '.rid-sync.'

function Resolve-SyncPath {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Path
    )

    return [System.IO.Path]::GetFullPath(
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    ).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
}

function Test-NestedPath {
    [CmdletBinding()]
    [OutputType([bool])]
    param (
        [Parameter(Mandatory)]
        [string]$Candidate,

        [Parameter(Mandatory)]
        [string]$Parent
    )

    $separator = [System.IO.Path]::DirectorySeparatorChar
    $parentPrefix = $Parent.TrimEnd('\', '/') + $separator

    return $Candidate.Equals($Parent, [System.StringComparison]::OrdinalIgnoreCase) -or
        $Candidate.StartsWith($parentPrefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-NormalizedExtensionSet {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string[]]$Extension
    )

    $extensionSet = New-Object 'System.Collections.Generic.HashSet[string]' (
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($item in $Extension) {
        if ([string]::IsNullOrWhiteSpace($item)) {
            continue
        }

        $normalized = $item.Trim()
        if (-not $normalized.StartsWith('.')) {
            $normalized = ".$normalized"
        }

        [void]$extensionSet.Add($normalized)
    }

    return ,$extensionSet
}

function Get-SyncFileMap {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [System.Collections.Generic.HashSet[string]]$ExcludedExtensionSet,

        [Parameter(Mandatory)]
        [ref]$ExcludedCount
    )

    $map = New-Object 'System.Collections.Generic.Dictionary[string,System.IO.FileInfo]' (
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $rootPrefix = $Root.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar

    foreach ($file in Get-ChildItem -LiteralPath $Root -File -Recurse -Force) {
        if ($file.Name.Equals($lockFileName, [System.StringComparison]::OrdinalIgnoreCase) -or
            $file.Name.Contains($temporaryFileMarker)) {
            continue
        }

        if ($ExcludedExtensionSet.Contains($file.Extension)) {
            $ExcludedCount.Value++
            continue
        }

        if (-not $file.FullName.StartsWith(
                $rootPrefix,
                [System.StringComparison]::OrdinalIgnoreCase
            )) {
            throw "File '$($file.FullName)' is outside synchronization root '$Root'."
        }

        $relativePath = $file.FullName.Substring($rootPrefix.Length)
        if ($map.ContainsKey($relativePath)) {
            throw "The path '$relativePath' appears more than once under '$Root'."
        }

        $map.Add($relativePath, $file)
    }

    return ,$map
}

function Open-SyncLock {
    [CmdletBinding()]
    [OutputType([System.IO.FileStream])]
    param (
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [int]$TimeoutSeconds
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)

    do {
        try {
            return [System.IO.File]::Open(
                $Path,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        }
        catch [System.IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) {
                throw "Another synchronization is using '$Path'. Lock acquisition timed out."
            }

            Start-Sleep -Milliseconds 200
        }
    } while ($true)
}

function Copy-SyncFile {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [Parameter(Mandatory)]
        [System.IO.FileInfo]$Source,

        [Parameter(Mandatory)]
        [string]$Destination,

        [Parameter(Mandatory)]
        [string]$Reason,

        [Parameter(Mandatory)]
        [ref]$PlannedActionCount
    )

    $targetDescription = "$Destination ($Reason)"
    if (-not $PSCmdlet.ShouldProcess($targetDescription, "Copy '$($Source.FullName)'")) {
        $PlannedActionCount.Value++
        return $false
    }

    $destinationDirectory = [System.IO.Path]::GetDirectoryName($Destination)
    if (-not [System.IO.Directory]::Exists($destinationDirectory)) {
        [void][System.IO.Directory]::CreateDirectory($destinationDirectory)
    }

    $temporaryPath = Join-Path $destinationDirectory (
        ".$([System.IO.Path]::GetFileName($Destination))$temporaryFileMarker$(
            [guid]::NewGuid().ToString('N')
        ).tmp"
    )

    try {
        [System.IO.File]::Copy($Source.FullName, $temporaryPath, $false)
        [System.IO.File]::SetLastWriteTimeUtc($temporaryPath, $Source.LastWriteTimeUtc)
        Move-Item -LiteralPath $temporaryPath -Destination $Destination -Force
    }
    finally {
        if ([System.IO.File]::Exists($temporaryPath)) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }

    Write-Verbose "Copied '$($Source.FullName)' to '$Destination' ($Reason)."
    return $true
}

function Get-ConflictRelativePath {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$RelativePath,

        [Parameter(Mandatory)]
        [string]$VmHash
    )

    $directory = [System.IO.Path]::GetDirectoryName($RelativePath)
    $extension = [System.IO.Path]::GetExtension($RelativePath)
    $name = [System.IO.Path]::GetFileNameWithoutExtension($RelativePath)
    $conflictName = "$name.sync-conflict-vm-$($VmHash.Substring(0, 12).ToLowerInvariant())$extension"

    if ([string]::IsNullOrEmpty($directory)) {
        return $conflictName
    }

    return Join-Path $directory $conflictName
}

$ridRoot = Resolve-SyncPath -Path $RidDirectoryPath
if ([string]::IsNullOrWhiteSpace($VmDirectoryPath)) {
    $VmDirectoryPath = Join-Path $ridRoot 'Environment\RS3-Retro'
}

$vmRoot = Resolve-SyncPath -Path $VmDirectoryPath
$sharedRoot = Resolve-SyncPath -Path $SharedFolderPath

if ((Test-NestedPath -Candidate $vmRoot -Parent $sharedRoot) -or
    (Test-NestedPath -Candidate $sharedRoot -Parent $vmRoot)) {
    throw 'The VM and shared synchronization roots must be separate, non-nested directories.'
}

if (-not (Test-Path -LiteralPath $sharedRoot -PathType Container)) {
    throw "Shared folder '$sharedRoot' is unavailable. Verify the VMware share before syncing."
}

if (Test-Path -LiteralPath $vmRoot -PathType Leaf) {
    throw "VM path '$vmRoot' is a file, not a directory."
}

$summary = [ordered]@{
    RidRoot           = $ridRoot
    VmRoot            = $vmRoot
    SharedRoot        = $sharedRoot
    VmFilesScanned    = 0
    SharedFilesScanned = 0
    ExcludedFiles     = 0
    CopiedToVm        = 0
    CopiedToShare     = 0
    ConflictsPreserved = 0
    UnchangedFiles    = 0
    PlannedActions    = 0
}

if (-not (Test-Path -LiteralPath $vmRoot -PathType Container)) {
    if ($PSCmdlet.ShouldProcess($vmRoot, 'Create VM synchronization directory')) {
        [void][System.IO.Directory]::CreateDirectory($vmRoot)
    }
    else {
        $summary.PlannedActions++
        [pscustomobject]$summary
        return
    }
}

$lockStream = $null
$plannedActions = 0

try {
    if (-not $WhatIfPreference) {
        $lockStream = Open-SyncLock -Path (Join-Path $sharedRoot $lockFileName) `
            -TimeoutSeconds $LockTimeoutSeconds
    }

    $excludedExtensionSet = Get-NormalizedExtensionSet -Extension $ExcludedExtension
    $excludedCount = 0
    $vmFiles = Get-SyncFileMap -Root $vmRoot `
        -ExcludedExtensionSet $excludedExtensionSet -ExcludedCount ([ref]$excludedCount)
    $sharedFiles = Get-SyncFileMap -Root $sharedRoot `
        -ExcludedExtensionSet $excludedExtensionSet -ExcludedCount ([ref]$excludedCount)

    $summary.VmFilesScanned = $vmFiles.Count
    $summary.SharedFilesScanned = $sharedFiles.Count
    $summary.ExcludedFiles = $excludedCount

    $relativePaths = New-Object 'System.Collections.Generic.HashSet[string]' (
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($relativePath in $vmFiles.Keys) {
        [void]$relativePaths.Add($relativePath)
    }
    foreach ($relativePath in $sharedFiles.Keys) {
        [void]$relativePaths.Add($relativePath)
    }

    foreach ($relativePath in ($relativePaths | Sort-Object)) {
        $vmFile = $null
        $sharedFile = $null
        $hasVmFile = $vmFiles.TryGetValue($relativePath, [ref]$vmFile)
        $hasSharedFile = $sharedFiles.TryGetValue($relativePath, [ref]$sharedFile)

        if ($hasVmFile -and -not $hasSharedFile) {
            $copied = Copy-SyncFile -Source $vmFile `
                -Destination (Join-Path $sharedRoot $relativePath) `
                -Reason 'file exists only in VM' -PlannedActionCount ([ref]$plannedActions)
            if ($copied) {
                $summary.CopiedToShare++
            }
            continue
        }

        if ($hasSharedFile -and -not $hasVmFile) {
            $copied = Copy-SyncFile -Source $sharedFile `
                -Destination (Join-Path $vmRoot $relativePath) `
                -Reason 'file exists only in share' -PlannedActionCount ([ref]$plannedActions)
            if ($copied) {
                $summary.CopiedToVm++
            }
            continue
        }

        $vmHash = (Get-FileHash -LiteralPath $vmFile.FullName -Algorithm SHA256).Hash
        $sharedHash = (Get-FileHash -LiteralPath $sharedFile.FullName -Algorithm SHA256).Hash

        if ($vmHash -eq $sharedHash) {
            $summary.UnchangedFiles++
            continue
        }

        if ($vmFile.LastWriteTimeUtc -gt $sharedFile.LastWriteTimeUtc) {
            $copied = Copy-SyncFile -Source $vmFile `
                -Destination $sharedFile.FullName -Reason 'VM file is newer' `
                -PlannedActionCount ([ref]$plannedActions)
            if ($copied) {
                $summary.CopiedToShare++
            }
            continue
        }

        if ($sharedFile.LastWriteTimeUtc -gt $vmFile.LastWriteTimeUtc) {
            $copied = Copy-SyncFile -Source $sharedFile `
                -Destination $vmFile.FullName -Reason 'shared file is newer' `
                -PlannedActionCount ([ref]$plannedActions)
            if ($copied) {
                $summary.CopiedToVm++
            }
            continue
        }

        $conflictRelativePath = Get-ConflictRelativePath -RelativePath $relativePath -VmHash $vmHash
        $vmConflictPath = Join-Path $vmRoot $conflictRelativePath
        $sharedConflictPath = Join-Path $sharedRoot $conflictRelativePath

        $vmConflictCopied = Copy-SyncFile -Source $vmFile -Destination $vmConflictPath `
            -Reason 'preserve equal-time VM conflict' `
            -PlannedActionCount ([ref]$plannedActions)
        $sharedConflictCopied = Copy-SyncFile -Source $vmFile -Destination $sharedConflictPath `
            -Reason 'preserve equal-time VM conflict' `
            -PlannedActionCount ([ref]$plannedActions)
        $sharedWinnerCopied = Copy-SyncFile -Source $sharedFile -Destination $vmFile.FullName `
            -Reason 'shared copy wins equal-time conflict' `
            -PlannedActionCount ([ref]$plannedActions)

        if ($vmConflictCopied) {
            $summary.CopiedToVm++
        }
        if ($sharedConflictCopied) {
            $summary.CopiedToShare++
        }
        if ($sharedWinnerCopied) {
            $summary.CopiedToVm++
        }
        if ($vmConflictCopied -or $sharedConflictCopied -or $sharedWinnerCopied) {
            $summary.ConflictsPreserved++
        }
    }
}
finally {
    if ($null -ne $lockStream) {
        $lockStream.Dispose()
    }
}

$summary.PlannedActions = $plannedActions
[pscustomobject]$summary
