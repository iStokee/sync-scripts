# RiD Script Sync

`Sync-Scripts.ps1` synchronizes RiD Genesis script assets between a VM's local
script directory and a shared folder provided by VMware Workstation.

The default locations are resolved for the Windows user running the script:

- RiD installation: `C:\Users\<user>\AppData\Local\RiD`
- Synchronized RS3 scripts:
  `C:\Users\<user>\AppData\Local\RiD\Environment\RS3-Retro`
- VMware share: `G:\VM_Share\RiD Scripts`

The username is not hardcoded. The script asks Windows for the current user's
Local Application Data directory.

The script copies unique and newer files in both directions. Generated `.rid`
and `.ridf` files are excluded. Deletions are intentionally not propagated.

## Run it

```powershell
.\Sync-Scripts.ps1
```

Preview changes without writing:

```powershell
.\Sync-Scripts.ps1 -WhatIf
```

Use different locations or show each copy operation:

```powershell
.\Sync-Scripts.ps1 `
    -RidDirectoryPath 'D:\Apps\RiD' `
    -SharedFolderPath 'G:\VM_Share\RiD Scripts' `
    -Verbose
```

For OSRS or another environment, override the exact script directory:

```powershell
.\Sync-Scripts.ps1 `
    -VmDirectoryPath "$env:LOCALAPPDATA\RiD\Environment\OSRS" `
    -SharedFolderPath 'G:\VM_Share\RiD Scripts'
```

The shared directory must already be available. A missing VM directory is
created automatically, but a missing share causes a terminating error so a
disconnected VMware drive cannot be mistaken for an empty folder.

## Conflict and safety behavior

- A newer file replaces the older copy.
- Files that exist on only one side are copied to the other side.
- If timestamps match but contents differ, the shared version wins at the
  original path. The VM version is retained on both sides as
  `name.sync-conflict-vm-<hash>.ext`.
- A lock file in the shared root prevents two VMs from writing concurrently.
- Copies are staged in the destination directory and renamed into place.
- The returned summary object reports scanned, excluded, copied, unchanged,
  conflict, and planned-action counts.

The script is part of the
[Create a VM Share workflow](https://sites.google.com/view/stokee-rid-guides/setup-guides/create-vm-share?authuser=0#h.cv2e3zafdm23).
