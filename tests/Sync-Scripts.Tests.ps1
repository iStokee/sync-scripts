Describe 'Sync-Scripts.ps1' {
    BeforeAll {
        $scriptPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Sync-Scripts.ps1'
    }

    BeforeEach {
        $caseRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $vmRoot = Join-Path $caseRoot 'vm'
        $sharedRoot = Join-Path $caseRoot 'share'
        [void](New-Item -ItemType Directory -Path $sharedRoot -Force)
    }

    It 'fails clearly when the VMware share is unavailable' {
        $missingShare = Join-Path $TestDrive 'missing-share'

        {
            & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $missingShare
        } | Should -Throw '*Shared folder*is unavailable*'
    }

    It 'creates a missing VM root and copies eligible shared files' {
        [void](New-Item -ItemType Directory -Path (Join-Path $sharedRoot 'Script\map') -Force)
        Set-Content -LiteralPath (Join-Path $sharedRoot 'Script\map\0.png') -Value 'map'
        Set-Content -LiteralPath (Join-Path $sharedRoot 'Script\compiled.rid') -Value 'generated'

        $result = & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot

        (Test-Path -LiteralPath (Join-Path $vmRoot 'Script\map\0.png')) | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $vmRoot 'Script\compiled.rid')) | Should -BeFalse
        $result.CopiedToVm | Should -Be 1
        $result.ExcludedFiles | Should -Be 1
    }

    It 'derives the RS3 script root from the RiD installation directory' {
        $ridRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $expectedVmRoot = Join-Path $ridRoot 'Environment\RS3-Retro'
        Set-Content -LiteralPath (Join-Path $sharedRoot 'default.png') -Value 'default'

        $result = & $scriptPath -RidDirectoryPath $ridRoot -SharedFolderPath $sharedRoot

        $result.RidRoot | Should -Be $ridRoot
        $result.VmRoot | Should -Be $expectedVmRoot
        (Test-Path -LiteralPath (Join-Path $expectedVmRoot 'default.png')) | Should -BeTrue
    }

    It 'copies unique nested and root-level files in both directions' {
        [void](New-Item -ItemType Directory -Path (Join-Path $vmRoot 'VmScript') -Force)
        Set-Content -LiteralPath (Join-Path $vmRoot 'root-vm.png') -Value 'vm-root'
        Set-Content -LiteralPath (Join-Path $vmRoot 'VmScript\vm.png') -Value 'vm'
        Set-Content -LiteralPath (Join-Path $sharedRoot 'root-share.png') -Value 'share-root'

        $result = & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot

        (Test-Path -LiteralPath (Join-Path $sharedRoot 'root-vm.png')) | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $sharedRoot 'VmScript\vm.png')) | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $vmRoot 'root-share.png')) | Should -BeTrue
        $result.CopiedToVm | Should -Be 1
        $result.CopiedToShare | Should -Be 2
    }

    It 'consistently excludes generated files on both sides' {
        [void](New-Item -ItemType Directory -Path $vmRoot -Force)
        Set-Content -LiteralPath (Join-Path $vmRoot 'vm.rid') -Value 'vm'
        Set-Content -LiteralPath (Join-Path $sharedRoot 'share.ridf') -Value 'share'

        $result = & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot

        (Test-Path -LiteralPath (Join-Path $sharedRoot 'vm.rid')) | Should -BeFalse
        (Test-Path -LiteralPath (Join-Path $vmRoot 'share.ridf')) | Should -BeFalse
        $result.ExcludedFiles | Should -Be 2
    }

    It 'copies the newer content over the older copy' {
        [void](New-Item -ItemType Directory -Path $vmRoot -Force)
        $vmFile = Join-Path $vmRoot 'asset.png'
        $sharedFile = Join-Path $sharedRoot 'asset.png'
        Set-Content -LiteralPath $vmFile -Value 'new-vm'
        Set-Content -LiteralPath $sharedFile -Value 'old-share'
        (Get-Item -LiteralPath $sharedFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(-5)
        (Get-Item -LiteralPath $vmFile).LastWriteTimeUtc = [DateTime]::UtcNow

        $result = & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot

        (Get-Content -Raw -LiteralPath $sharedFile).Trim() | Should -Be 'new-vm'
        $result.CopiedToShare | Should -Be 1
    }

    It 'preserves the VM copy when equal timestamps contain different content' {
        [void](New-Item -ItemType Directory -Path $vmRoot -Force)
        $vmFile = Join-Path $vmRoot 'asset.png'
        $sharedFile = Join-Path $sharedRoot 'asset.png'
        Set-Content -LiteralPath $vmFile -Value 'vm-version'
        Set-Content -LiteralPath $sharedFile -Value 'shared-version'
        $timestamp = [DateTime]::UtcNow.AddMinutes(-2)
        (Get-Item -LiteralPath $vmFile).LastWriteTimeUtc = $timestamp
        (Get-Item -LiteralPath $sharedFile).LastWriteTimeUtc = $timestamp

        $result = & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot
        $vmConflict = Get-ChildItem -LiteralPath $vmRoot -Filter 'asset.sync-conflict-vm-*.png'
        $sharedConflict = Get-ChildItem -LiteralPath $sharedRoot -Filter 'asset.sync-conflict-vm-*.png'

        (Get-Content -Raw -LiteralPath $vmFile).Trim() | Should -Be 'shared-version'
        $vmConflict.Count | Should -Be 1
        $sharedConflict.Count | Should -Be 1
        (Get-Content -Raw -LiteralPath $vmConflict.FullName).Trim() | Should -Be 'vm-version'
        $result.ConflictsPreserved | Should -Be 1
    }

    It 'does not propagate deletions' {
        [void](New-Item -ItemType Directory -Path $vmRoot -Force)
        Set-Content -LiteralPath (Join-Path $sharedRoot 'retained.png') -Value 'retained'

        & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot | Out-Null
        Remove-Item -LiteralPath (Join-Path $vmRoot 'retained.png')
        & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot | Out-Null

        (Test-Path -LiteralPath (Join-Path $vmRoot 'retained.png')) | Should -BeTrue
    }

    It 'performs no writes in WhatIf mode' {
        [void](New-Item -ItemType Directory -Path $vmRoot -Force)
        Set-Content -LiteralPath (Join-Path $vmRoot 'preview.png') -Value 'preview'

        $result = & $scriptPath -VmDirectoryPath $vmRoot -SharedFolderPath $sharedRoot -WhatIf

        (Test-Path -LiteralPath (Join-Path $sharedRoot 'preview.png')) | Should -BeFalse
        (Test-Path -LiteralPath (Join-Path $sharedRoot '.rid-sync.lock')) | Should -BeFalse
        $result.PlannedActions | Should -Be 1
    }
}
