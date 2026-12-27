# Dot-source only. Stage.ps1 obtains a fresh plan before showing confirmations.
# Operations are deliberately not retried or rolled back after any failure.
function Get-ReservationInspection {
    & (Join-Path $PSScriptRoot 'Inspect-Stage.ps1')
}

function Get-ReservationLayout($Number, [int64]$Delta = 0, $NewGuid = $null) {
    $disk = @(Get-Disk -Number $Number)
    if ($disk.Count -ne 1) { throw 'No unique target disk.' }
    $disk = $disk[0]
    if (!$disk.UniqueId -or [guid]$disk.Guid -eq [guid]::Empty -or $disk.Number -ne $Number -or
        $disk.PartitionStyle -ne 'GPT' -or $disk.HealthStatus -ne 'Healthy' -or
        !$disk.IsBoot -or !$disk.IsSystem -or $disk.IsReadOnly -or $disk.IsOffline -or
        $disk.BusType -notin @('NVMe','SATA','ATA','SAS')) { throw 'Unsupported Windows disk.' }
    $parts = @(Get-Partition -DiskNumber $Number | Sort-Object Offset)
    $windows = @($parts | Where-Object { $_.DriveLetter -eq 'C' })
    if ($windows.Count -ne 1) { throw 'No unique C: partition.' }
    $windows = $windows[0]
    $basic = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
    if (!$windows.IsBoot -or $windows.IsSystem -or $windows.IsReadOnly -or $windows.IsOffline -or
        $windows.GptType -ne $basic -or ($windows.Offset % 1MB) -or ($Delta -and ($windows.Offset + $windows.Size) % 1MB)) {
        throw 'C: is not a supported Windows partition.'
    }
    $os = @(Get-Volume -Partition $windows)
    if ($os.Count -ne 1 -or !$os[0].UniqueId -or $os[0].DriveLetter -ne 'C' -or
        $os[0].FileSystem -ne 'NTFS' -or $os[0].HealthStatus -ne 'Healthy' -or
        $os[0].DriveType -ne 'Fixed' -or $os[0].SizeRemaining -lt 64GB) {
        throw 'C: must be healthy NTFS with room to spare.'
    }
    # Normalize only the approved size change. Any change to a pre-existing
    # entry or volume identity invalidates the exact plan the user reviewed.
    $identity = @($disk.UniqueId,$disk.Guid,$disk.Number,$disk.Size,$disk.BusType,$disk.FriendlyName,$os[0].UniqueId)
    $extra = $null
    $seen = @{}
    $end = [int64]0
    foreach ($part in $parts) {
        $guid = ([guid]$part.Guid).ToString('D')
        $start = [int64]$part.Offset
        if ($part.DiskNumber -ne $Number -or $seen.ContainsKey($guid) -or [guid]$guid -eq [guid]::Empty -or
            $part.Size -le 0) { throw 'Partition geometry or identity changed.' }
        $seen[$guid] = $true
        if ($NewGuid -and $guid -eq $NewGuid) {
            if ($part.GptType -ne $basic -or $part.IsBoot -or $part.IsSystem -or $part.IsHidden -or
                $part.IsReadOnly -or $part.IsOffline -or $part.Size -ne 8GB -or
                $start -ne ($windows.Offset + $windows.Size)) { throw 'Unexpected new partition.' }
            $extra = $part
            continue
        }
        if ($start -lt $end -or $start - $end -gt 16MB) { throw 'Unexpected partition overlap or gap.' }
        $size = [int64]$part.Size
        if ($part.DriveLetter -eq 'C') { $size += $Delta }
        $end = $start + $size
        $identity += @($guid,$part.GptType,$start,$size,[string]$part.DriveLetter,$part.IsBoot,$part.IsSystem)
    }
    if ($end -gt $disk.Size -or $disk.Size - $end -gt 16MB -or ($NewGuid -and !$extra)) {
        throw 'Unexpected space or missing partition.'
    }
    $available = $Delta
    if ($extra) { $available -= 8GB }
    if ($disk.LargestFreeExtent -lt ([math]::Floor($available / 1MB) * 1MB) -or $disk.LargestFreeExtent -gt ($available + 16MB)) {
        throw 'Free extent differs from the approved reservation.'
    }
    [pscustomobject]@{Disk=$disk; Windows=$windows; Extra=$extra; Identity=($identity | ConvertTo-Json -Compress)}
}

function Get-StageReservationPlan {
    param([Parameter(Mandatory)]$Expected)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $now = Get-ReservationInspection
    if ($now.SuggestedShrinkMiB -notin @(1056768,925696) -or
        $Expected.SuggestedShrinkMiB -ne $now.SuggestedShrinkMiB -or
        $now.Ready -or $Expected.Ready -or $null -eq $now.DiskNumber -or $Expected.DiskNumber -ne $now.DiskNumber) {
        throw 'Reservation is unavailable. Run the inspection again.'
    }
    $before = Get-ReservationLayout $now.DiskNumber
    $delta = [int64]$now.SuggestedShrinkMiB * 1MB + (($before.Windows.Offset + $before.Windows.Size) % 1MB)
    $limits = Get-PartitionSupportedSize -InputObject $before.Windows
    $os = Get-Volume -Partition $before.Windows
    $target = [int64]$before.Windows.Size - $delta
    if ($limits.SizeMin -le 0 -or $target -lt 64GB -or $target -lt $limits.SizeMin -or $target -gt $limits.SizeMax -or
        $os.SizeRemaining -lt ($delta + 64GB)) { throw 'Insufficient room to align the new partition.' }
    $now | Add-Member NoteProperty StageShrinkBytes $delta
    $now | Add-Member NoteProperty StageDiskModel $before.Disk.FriendlyName
    $now | Add-Member NoteProperty StageDiskBytes $before.Disk.Size
    $now | Add-Member NoteProperty ReservationIdentity $before.Identity
    return $now
}

function New-StageReservation {
    param([Parameter(Mandatory)]$Expected)
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $step = 'Checking before shrink'
    try {
        $plan = Get-StageReservationPlan -Expected $Expected
        $num = $plan.DiskNumber
        $id = $Expected.ReservationIdentity
        $before = Get-ReservationLayout $num
        if (!$id -or $plan.ReservationIdentity -cne $id -or $before.Identity -cne $id) { throw 'Target changed.' }
        $delta = $plan.StageShrinkBytes
        $approved = [int64]$Expected.SuggestedShrinkMiB * 1MB
        if ($approved -notin @(1032GB,904GB) -or $delta -ne $Expected.StageShrinkBytes -or
            $delta -lt $approved -or $delta -ge ($approved + 1MB)) { throw 'Shrink amount changed.' }
        $size = [int64]$before.Windows.Size - $delta
        $limits = Get-PartitionSupportedSize -InputObject $before.Windows
        if ($size -lt 64GB -or $limits.SizeMin -le 0 -or $size -lt $limits.SizeMin -or
            $size -gt $limits.SizeMax -or (Get-Volume -Partition $before.Windows).SizeRemaining -lt ($delta + 64GB)) {
            throw 'Windows cannot safely shrink by this amount.'
        }
        $step = 'Shrinking C:'
        $null = Resize-Partition -InputObject $before.Windows -Size $size -Confirm:$false
        $step = 'Checking the new unallocated space'
        $after = Get-ReservationLayout $num $delta
        if ($after.Identity -cne $id) { throw 'The Windows layout changed unexpectedly.' }
        $step = 'Creating the new staging partition'
        $basic = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
        $new = @(New-Partition -InputObject $after.Disk -Offset ($after.Windows.Offset + $size) -Size 8GB -GptType $basic)
        if ($new.Count -ne 1) { throw 'No unique new partition.' }
        return Complete-StageReservation $num $delta $id $new[0]
    } catch {
        throw "$step stopped. $($_.Exception.Message) Review Disk Management before continuing. No automatic rollback or retry."
    }
}

# A resume always requires an independent record of the pre-shrink size
# and the exact identities seen at the interrupted reservation. Never find
# a candidate by scanning for an arbitrary unformatted volume.
function Get-InterruptedStagePlan {
    param(
        [Parameter(Mandatory)][uint32]$DiskNumber,
        [Parameter(Mandatory)][uint32]$PartitionNumber,
        [Parameter(Mandatory)][int64]$OriginalWindowsBytes,
        [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$IdentityHash
    )
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $c = @(Get-Partition -DriveLetter C)
    $parts = @(Get-Partition -DiskNumber $DiskNumber)
    $candidate = @($parts | Where-Object { $_.PartitionNumber -eq $PartitionNumber })
    if ($c.Count -ne 1 -or $c[0].DiskNumber -ne $DiskNumber -or $candidate.Count -ne 1 -or
        $OriginalWindowsBytes -le $c[0].Size -or $candidate[0].Offset -ne ($c[0].Offset + $c[0].Size) -or
        @(Get-Volume | Where-Object { $_.FileSystemLabel -eq 'OMASTAGE' }).Count) {
        throw 'The original Windows layout or unused installer area cannot be verified.'
    }
    $delta = $OriginalWindowsBytes - [int64]$c[0].Size
    $aligned = $delta - (($OriginalWindowsBytes + $c[0].Offset) % 1MB)
    if ($aligned -notin @(904GB,1032GB)) { throw 'Unexpected reservation size.' }
    $guid = ([guid]$candidate[0].Guid).ToString('D')
    $layout = Get-ReservationLayout $DiskNumber $delta $guid
    if ($layout.Extra.PartitionNumber -ne $PartitionNumber -or
        $layout.Extra.UniqueId -ne $candidate[0].UniqueId -or $layout.Windows.Guid -ne $c[0].Guid -or
        $layout.Windows.Size -ne $c[0].Size -or $layout.Windows.Offset -ne $c[0].Offset) {
        throw 'Partition identity changed.'
    }
    $volume = Get-VerifiedStageRawVolume $layout.Extra
    $key = @(([guid]$layout.Disk.Guid).ToString('D'), ([guid]$layout.Windows.Guid).ToString('D'),
             $guid, $layout.Extra.UniqueId, $volume.UniqueId) -join '|'
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $found = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Replace('-','')
    } finally { $sha.Dispose() }
    if ($found -ne $IdentityHash) { throw 'Previously verified disk or volume not found.' }
    [pscustomobject]@{
        PartUUID=$guid; Layout=$layout; Delta=$delta; VolumeId=$volume.UniqueId
        LinuxGiB=($aligned / 1GB - 8)
    }
}

# Only for the freshly created partition or an independently identified
# interrupted reservation. Never select a target by label or RAW status.
function Get-VerifiedStageRawVolume($Part) {
    $guid = ([guid]$Part.Guid).ToString('D')
    if (!$Part.UniqueId -or [guid]$guid -eq [guid]::Empty -or $Part.Size -ne 8GB -or
        $Part.GptType -ne '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' -or
        $Part.IsBoot -or $Part.IsSystem -or $Part.IsHidden -or $Part.IsOffline -or
        $Part.IsReadOnly -or $Part.IsShadowCopy -or $Part.NoDefaultDriveLetter -or
        $Part.OperationalStatus -ne 'Online') { throw 'Invalid staging partition.' }
    # Windows can take a moment to enumerate a new volume. Retry only
    # the read-only lookup. An ambiguous or unexpected identity stops.
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        $raw = @(Get-Volume -Partition $Part)
        if ($raw.Count -ne 0) { break }
        if ($attempt -lt 5) { Start-Sleep -Milliseconds 400 }
    }
    if ($raw.Count -ne 1 -or !$raw[0].UniqueId -or $raw[0].FileSystemLabel -or
        $raw[0].FileSystemType -notin @('RAW','Unknown') -or $raw[0].FileSystem -notin @('RAW','',$null) -or
        $raw[0].DriveType -ne 'Fixed' -or $null -eq $raw[0].Size -or $raw[0].Size -notin @(0,8GB) -or
        [int][char]$raw[0].DriveLetter -ne 0 -or [int][char]$Part.DriveLetter -ne 0) {
        throw 'New volume lacks a unique, unmounted RAW identity.'
    }
    $mapped = @(Get-Partition -Volume $raw[0])
    if ($mapped.Count -ne 1 -or $mapped[0].UniqueId -ne $Part.UniqueId -or
        [guid]$mapped[0].Guid -ne [guid]$guid -or $mapped[0].DiskNumber -ne $Part.DiskNumber -or
        $mapped[0].PartitionNumber -ne $Part.PartitionNumber -or $mapped[0].Size -ne $Part.Size -or
        $mapped[0].Offset -ne $Part.Offset) {
        throw 'Volume mapping changed.'
    }
    # MSFT_Volume can report zero capacity until a filesystem exists.
    # Only the physical partition supplies geometry. Prove a one-to-one
    # volume GUID path, with no mounted directories or drive letters.
    if ($raw[0].HealthStatus -ne 'Healthy' -or !$raw[0].Path -or
        $raw[0].UniqueId -cne $raw[0].Path -or @($Part.AccessPaths).Count -ne 1 -or
        $Part.AccessPaths -notcontains $raw[0].Path -or
        ($raw[0].Size -eq 0 -and ($raw[0].SizeRemaining -ne 0 -or
            $raw[0].FileSystemType -ne 'Unknown' -or $raw[0].FileSystem))) {
        throw 'Cannot verify the new volume path or unformatted state.'
    }
    return $raw[0]
}

function Complete-StageReservation($num, $delta, $id, $NewPart, $ExpectedVolume = $null) {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $step = 'Confirming the new staging partition'
    try {
        $guid = ([guid]$NewPart.Guid).ToString('D')
        $step = 'Verifying the new partition before formatting'
        $created = Get-ReservationLayout $num $delta $guid
        if ($created.Identity -cne $id -or $created.Extra.UniqueId -ne $NewPart.UniqueId -or
            !$created.Extra.UniqueId -or $created.Extra.PartitionNumber -ne $NewPart.PartitionNumber) {
            throw 'The new partition cannot be identified.'
        }
        $raw = Get-VerifiedStageRawVolume $created.Extra
        if ($ExpectedVolume -and $raw.UniqueId -cne $ExpectedVolume) {
            throw 'The new volume identity changed.'
        }
        $fresh = Get-ReservationLayout $num $delta $guid
        if ($fresh.Identity -cne $id -or $fresh.Extra.UniqueId -ne $created.Extra.UniqueId -or
            [int][char]$fresh.Extra.DriveLetter -ne 0) { throw 'Layout changed during the volume check.' }
        $step = 'Formatting only the new partition'
        $null = Format-Volume -InputObject $raw -FileSystem FAT32 -NewFileSystemLabel OMASTAGE -Confirm:$false
        $step = 'Verifying FAT32 and assigning a drive letter'
        $formatted = Get-ReservationLayout $num $delta $guid
        $fat = @(Get-Volume -Partition $formatted.Extra)
        if ($formatted.Identity -cne $id -or $fat.Count -ne 1 -or $fat[0].FileSystem -ne 'FAT32' -or
            $fat[0].FileSystemLabel -cne 'OMASTAGE' -or $fat[0].HealthStatus -ne 'Healthy') {
            throw 'Cannot confirm the formatted volume.'
        }
        if ([int][char]$formatted.Extra.DriveLetter -eq 0) {
            $null = Add-PartitionAccessPath -InputObject $formatted.Extra -AssignDriveLetter -Confirm:$false
        }
        $step = 'Checking the completed reservation'
        $final = Get-ReservationInspection
        if (!$final.Ready -or $final.DiskNumber -ne $num -or $final.PartUUID -ne $guid -or
            (Get-ReservationLayout $num $delta $guid).Identity -cne $id) {
            throw "Final checks failed. Do not repeat the shrink. $($final.Message)"
        }
        return $final
    } catch {
        throw "$step stopped. $($_.Exception.Message) Review Disk Management before continuing. No automatic rollback or retry."
    }
}
