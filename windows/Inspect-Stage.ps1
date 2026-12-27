# Read-only. Run with elevated 64-bit Windows PowerShell 5.1.
# No keys or protectors are requested. Do not persist the returned drive
# letter across prompts or downloads. Inspect again immediately before writing.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$result = [pscustomobject]@{
    Ready = $false
    Message = ''
    Drive = ''
    PartUUID = ''
    DiskNumber = $null
    FreeGiB = $null
    SecureBoot = $null
    SuggestedShrinkMiB = $null
}

function Assert-StageDecrypted([string]$Letter) {
    $volume = @(Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='$Letter'")
    if ($volume.Count -ne 1) { throw 'No unique encryption provider result' }
    $conversion = Invoke-CimMethod -InputObject $volume[0] -MethodName GetConversionStatus
    if ($conversion.ReturnValue -ne 0 -or $conversion.ConversionStatus -ne 0 -or
        $conversion.EncryptionPercentage -ne 0 -or $volume[0].ProtectionStatus -ne 0) {
        throw 'Not confirmed fully decrypted'
    }
}

function Get-StageReadiness {
    $result.Message = 'Use 64-bit Windows PowerShell on a UEFI x64 Windows PC with at least 16 GiB installed RAM.'
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $cpu = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
    $memory = (Get-CimInstance -ClassName Win32_PhysicalMemory | Measure-Object -Property Capacity -Sum).Sum
    if ($os.SystemDrive -ne 'C:' -or $cpu.Architecture -ne 9 -or
        -not [Environment]::Is64BitProcess -or $memory -lt 16GB) { return }
    $result.Message = 'UEFI status unavailable. Run as administrator and confirm this PC uses UEFI.'
    $secure = Confirm-SecureBootUEFI
    if ($secure -isnot [bool]) { return }
    $result.SecureBoot = $secure

    $result.Message = 'C: must be Windows on a healthy, internal GPT boot disk with one EFI system partition.'
    $windows = @(Get-Partition -DriveLetter C)
    if ($windows.Count -ne 1 -or $windows[0].IsBoot -ne $true) { return }
    $disk = Get-Disk -Number $windows[0].DiskNumber
    if ($disk.PartitionStyle -ne 'GPT' -or $disk.HealthStatus -ne 'Healthy' -or
        $disk.BusType -notin @('NVMe','SATA','ATA','SAS') -or
        $disk.IsBoot -ne $true -or $disk.IsSystem -ne $true -or
        $disk.IsOffline -ne $false -or $disk.IsReadOnly -ne $false) { return }
    $parts = @(Get-Partition -DiskNumber $disk.Number | Sort-Object Offset)
    $esp = @($parts | Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' })
    $data = @($parts | Where-Object { $_.GptType -eq '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' })
    if ($esp.Count -ne 1 -or $esp[0].IsSystem -ne $true -or
        @($data | Where-Object { $_.DriveLetter -eq 'C' }).Count -ne 1) { return }
    $result.DiskNumber = $disk.Number
    $result.FreeGiB = [math]::Floor($disk.LargestFreeExtent / 1GB)
    $result.Message = 'An unfamiliar partition was found. Stop and review Disk Management before staging.'
    $supported = @(
        '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' # EFI
        '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' # Microsoft reserved
        '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' # Microsoft basic data
        '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' # Windows recovery
    )
    if (@($parts | Where-Object { $_.GptType -notin $supported }).Count) { return }

    # Match the Linux layout check. Reserve a conservative MiB at the
    # physical end for backup GPT metadata if the final gap reaches it.
    $gaps = @()
    $windowsIndex = -1
    $afterWindows = 0
    for ($i=0; $i -lt $parts.Count; $i++) {
        $start = [int64]$parts[$i].Offset
        $first = $start + [int64]$parts[$i].Size
        if ($first -gt [int64]$disk.Size) { return }
        $last = [math]::Max($first, ([int64]$disk.Size - 1MB))
        if ($i+1 -lt $parts.Count) { $last = [int64]$parts[$i+1].Offset }
        if ($start -le 0 -or $first -le $start -or $first -gt $last) { return }
        $aligned = ([math]::Floor($last/1MB) - [math]::Ceiling($first/1MB)) * 1MB
        if ($parts[$i].DriveLetter -eq 'C') {
            $windowsIndex = $i
            $afterWindows = $aligned
        }
        if ($last - $first -ge 64GB) { $gaps += [pscustomobject]@{Index=$i;Size=$aligned} }
    }
    if ($windowsIndex -lt 0) { return }

    $result.Message = 'Cannot confirm C: is fully decrypted. Check Device encryption as administrator. Back up your recovery key first. Suspended protection is insufficient.'
    Assert-StageDecrypted 'C:'

    $result.Message = 'Check Disk Management. Only Windows, recovery, system partitions and one OMASTAGE volume are supported.'
    $labels = @(Get-Volume | Where-Object { $_.FileSystemLabel -eq 'OMASTAGE' })
    if ($labels.Count -eq 0) {
        if ($data.Count -ne 1) { return }
        if ($gaps.Count -gt 1 -or ($gaps.Count -and $gaps[0].Index -ne $windowsIndex)) { return }
        $result.Message = 'There is already unallocated space after C:. Do not shrink again. Review Disk Management and the Windows guide before continuing.'
        if ($afterWindows -lt 72GB) {
            $result.Message = 'Windows has not confirmed enough space for automatic setup. Stop here. Do not remove any partitions.'
            $size = Get-PartitionSupportedSize -DriveLetter C
            $systemVolume = Get-Volume -DriveLetter C
            $alignment = ($windows[0].Offset + $windows[0].Size) % 1MB
            foreach ($linuxGiB in @(1024,896)) {
                $amount = ($linuxGiB + 8) * 1GB
                $target = [int64]$windows[0].Size - $amount - $alignment
                if ($size.SizeMin -le 0 -or $target -lt 64GB -or $target -lt $size.SizeMin -or
                    $target -gt $size.SizeMax -or
                    $systemVolume.SizeRemaining -lt ($amount + $alignment + 64GB)) { continue }
                $result.SuggestedShrinkMiB = $amount / 1MB
                $result.Message = "Windows reports room for an 8 GiB installer partition and about $linuxGiB GiB for Omarchy. No manual partitioning is needed."
                if ($secure) { $result.Message += ' Secure Boot is on. Review the boot instructions first.' }
                break
            }
        }
        return
    }
    $result.Message = 'Use exactly one new empty 8 to 16 GiB FAT32 volume named OMASTAGE with its own drive letter on the Windows disk. Never repurpose an existing volume.'
    if ($labels.Count -ne 1 -or $data.Count -ne 2) { return }
    $stage = $labels[0]
    $letter = [string]$stage.DriveLetter
    if ($stage.FileSystem -ne 'FAT32' -or $stage.DriveType -ne 'Fixed' -or
        $stage.SizeRemaining -lt 7GB -or
        $stage.HealthStatus -ne 'Healthy' -or $letter -cnotmatch '^[D-Z]$') { return }
    $candidate = @($data | Where-Object { $_.DriveLetter -eq $letter })
    if ($candidate.Count -ne 1) { return }
    $part = $candidate[0]
    if ($part.DiskNumber -ne $disk.Number -or $part.Size -lt 8GB -or $part.Size -gt 16GB -or
        $part.IsBoot -ne $false -or $part.IsSystem -ne $false -or $part.IsHidden -ne $false -or
        $part.IsReadOnly -ne $false -or $part.IsOffline -ne $false) { return }
    $result.Message = 'OMASTAGE must immediately follow C: with one unallocated region of at least 64 GiB directly after OMASTAGE. Never delete existing volumes to make room.'
    $endWindows = [int64]$windows[0].Offset + [int64]$windows[0].Size
    if ($gaps.Count -ne 1 -or $gaps[0].Index -ne ($windowsIndex+1) -or
        $gaps[0].Size -lt 64GB -or $parts[$windowsIndex+1].DriveLetter -ne $letter -or
        $part.Offset -lt $endWindows -or $part.Offset -ge ($endWindows + 1MB)) { return }
    $uuid = ([guid]$part.Guid).ToString('D')
    if ($uuid -eq [guid]::Empty.ToString('D') -or
        @(Get-Partition | Where-Object { $_.Guid -and ([guid]$_.Guid) -eq [guid]$uuid }).Count -ne 1) { return }

    $result.Message = 'OMASTAGE must be a normal physical volume. Remove any virtual drives or path redirections and recheck.'
    $path = $letter + ':\'
    $drive = Get-PSDrive -Name $letter -PSProvider FileSystem
    $root = Get-Item -LiteralPath $path -Force
    $mapped = Get-Volume -FilePath $path
    $backing = Get-Volume -Partition $part
    if ($drive.Root -ne $path -or $drive.DisplayRoot -or $root.FullName -ne $path -or
        ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        $part.AccessPaths -notcontains $path -or $part.AccessPaths -notcontains $stage.Path -or
        -not $stage.UniqueId -or $mapped.UniqueId -ne $stage.UniqueId -or
        $backing.UniqueId -ne $stage.UniqueId) { return }
    $result.Message = 'OMASTAGE must be fully decrypted. Check Device encryption and verify the new volume in Disk Management.'
    Assert-StageDecrypted ($letter + ':')
    $result.Message = 'OMASTAGE must be empty. Check for hidden files. Do not delete any personal data.'
    foreach ($child in (Get-ChildItem -LiteralPath $path -Force)) {
        if (-not $child.PSIsContainer -or ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $child.Name -ne 'System Volume Information' -or
            -not ($child.Attributes -band [IO.FileAttributes]::System)) { return }
    }
    $result.Message = 'Leave at least 64 GiB in one unallocated region on the Windows disk for Linux. Allow more for your files.'
    if ($disk.LargestFreeExtent -lt 64GB) { return }

    $result.Message = 'OMASTAGE is ready for staging only. Check your backup before continuing.'
    if ($secure) { $result.Message += ' Secure Boot is on. The installer requires it off to boot.' }
    $result.Drive = $letter + ':'
    $result.PartUUID = $uuid
    $result.Ready = $true
}

try {
    Get-StageReadiness
} catch {
    $result.Message += ' Windows could not verify this check. Stop and review as administrator.'
}
$result
