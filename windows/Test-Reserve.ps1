# Synthetic storage only. Never import the Windows Storage module. Mock all
# write verbs before loading the definitions. No drives are queried.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$null = Get-Command ConvertTo-Json,Sort-Object,Add-Member,Join-Path
$PSModuleAutoLoadingPreference = 'None'
function Resize-Partition($InputObject,$Size,[switch]$Confirm) {
    if ($InputObject.Guid -ne $c.Guid -or $Size -ne (1502GB-$requested)) { throw 'Wrong shrink target' }
    $track.Writes += 'R'
    $c.Size=$Size
    $disk.LargestFreeExtent=$requested
    if ($case -eq 'moved') { $recovery.Offset+=1MB }
}
function New-Partition($InputObject,$Offset,$Size,$GptType) {
    if ($InputObject.Guid -ne $disk.Guid -or $Offset -ne (1503GB-$requested) -or $Size -ne 8GB -or $GptType -ne $basic) {
        throw 'Wrong partition parameters'
    }
    $track.Writes += 'N'
    $disk.LargestFreeExtent=$requested-8GB
    if ($case -eq 'wrong-id') { $stage.Guid=$c.Guid }
    if ($case -eq 'wrong-offset') { $stage.Offset+=1MB }
    $stage
}
function Format-Volume($InputObject,$FileSystem,$NewFileSystemLabel,[switch]$Confirm) {
    if ($InputObject.UniqueId -ne 'fresh' -or $NewFileSystemLabel -ne 'OMASTAGE' -or $FileSystem -ne 'FAT32') {
        throw 'Wrong format target'
    }
    $track.Writes += 'F'
    if ($case -ne 'format-failure') {
        $InputObject.FileSystem='FAT32'
        $InputObject.FileSystemLabel='OMASTAGE'
    }
}
function Add-PartitionAccessPath($InputObject,[switch]$AssignDriveLetter,[switch]$Confirm) {
    if ($InputObject.Guid -ne $stage.Guid -or !$AssignDriveLetter) { throw 'Wrong assignment' }
    $track.Writes += 'A'
    $stage.DriveLetter='D'
}
function Get-Disk($Number) { $disk }
function Get-Partition($DiskNumber,$Volume) {
    if ($Volume) {
        if ($case -eq 'mapped-wrong') { return $c }
        return $stage
    }
    $esp
    $c
    if ($track.Writes.Contains('N')) { $stage }
    $recovery
}
function Get-Volume($Partition) {
    if ($Partition.Guid -eq $c.Guid) { return $ntfs }
    if ($case -eq 'delayed' -and $track.Probes++ -eq 0) { return }
    $rawFixture
}
function Start-Sleep($Milliseconds) { if ($Milliseconds -ne 400) { throw 'Unexpected retry' } }
function Get-PartitionSupportedSize($InputObject) {
    [pscustomobject]@{SizeMin=$min;SizeMax=1503GB}
}
foreach ($name in @('Resize-Partition','New-Partition','Format-Volume','Add-PartitionAccessPath','Get-Disk','Get-Volume','Get-Partition','Get-PartitionSupportedSize')) {
    if ((Get-Command $name).CommandType -ne 'Function' -or (Get-Command $name).ModuleName) { throw 'Mock missing' }
}
. (Join-Path $PSScriptRoot 'Reserve-Stage.ps1')
function Get-ReservationInspection {
    $done = $track.Writes.Contains('A')
    $suggestion = if (!$done -and $case -ne 'encrypted') {$requested/1MB}
    [pscustomobject]@{Ready=$done;DiskNumber=0;SuggestedShrinkMiB=$suggestion;PartUUID=$stage.Guid}
}
$basic='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'
function Test-Reservation($case,$writes) {
    $track=@{Writes='';Probes=0}
    $requested=1032GB
    if ($case -in @('fallback','fallback-limited','fallback-swap')) { $requested=904GB }
    if ($case -eq 'unexpected-preset') { $requested=900GB }
    $disk=[pscustomobject]@{
        UniqueId='system';Number=0;Guid=[guid]::NewGuid();Size=1505GB;BusType='NVMe';FriendlyName='Synthetic'
        IsBoot=$true;IsSystem=$true;IsOffline=$false;IsReadOnly=$false;PartitionStyle='GPT'
        LargestFreeExtent=0;HealthStatus='Healthy'
    }
    $esp=[pscustomobject]@{
        Guid=[guid]::NewGuid();DiskNumber=0;Offset=1MB;Size=(1GB-1MB)
        GptType='ESP';DriveLetter=[char]0;IsBoot=$false;IsSystem=$true
    }
    $c=[pscustomobject]@{
        Guid=[guid]::NewGuid();DiskNumber=0;Offset=1GB;Size=1502GB
        GptType=$basic;DriveLetter='C';IsBoot=$true;IsSystem=$false;IsReadOnly=$false;IsOffline=$false
    }
    $recovery=[pscustomobject]@{
        Guid=[guid]::NewGuid();DiskNumber=0;Offset=1503GB;Size=(2GB-1MB)
        GptType='Recovery';DriveLetter=[char]0;IsBoot=$false;IsSystem=$false
    }
    $stage=[pscustomobject]@{
        Guid=[guid]::NewGuid();DiskNumber=0;Offset=(1503GB-$requested);Size=8GB;PartitionNumber=5;UniqueId='stage'
        GptType=$basic;DriveLetter=[char]0;IsBoot=$false;IsSystem=$false;IsHidden=$false;IsOffline=$false;IsReadOnly=$false
    }
    $rawFixture=[pscustomobject]@{
        FileSystemType='Unknown';FileSystem='';FileSystemLabel='';DriveType='Fixed';Size=8GB
        DriveLetter=[char]0;UniqueId='fresh';HealthStatus='Healthy'
    }
    $ntfs=[pscustomobject]@{
        UniqueId='windows';DriveLetter='C';DriveType='Fixed';FileSystem='NTFS'
        HealthStatus='Healthy';SizeRemaining=1200GB
    }
    $min=300GB
    if ($requested -eq 904GB) { $min=590GB }
    if ($case -in @('unaligned','fallback','fallback-limited')) {
        $c.Size+=844288
        $recovery.Offset+=844288
    }
    $finished=$false
    try {
        $plan=Get-StageReservationPlan -Expected (Get-ReservationInspection)
        switch ($case) {
            'swapped' { $disk.Guid=[guid]::NewGuid() }
            'limited' { $min=480GB }
            'fallback-limited' { $min=599GB }
            'fallback-swap' { $requested=1032GB; $min=300GB }
            'preset-swap' { $requested=904GB }
            'existing-gap' { $disk.LargestFreeExtent=128MB }
            'signature' { $rawFixture.FileSystem='NTFS' }
            'empty-size' { $rawFixture.Size=0 }
            'low-space' { $ntfs.SizeRemaining=1032GB }
        }
        $result=New-StageReservation -Expected $plan
        $finished=$result.Ready
    } catch {
        if ($case -in @('success','unaligned','fallback','delayed')) { throw }
    }
    if ($track.Writes -ne $writes -or $finished -ne ($case -in @('success','unaligned','fallback','delayed'))) {
        throw "Unexpected result for $case. Writes $($track.Writes)"
    }
}
Test-Reservation 'success' 'RNFA'
Test-Reservation 'unaligned' 'RNFA'
Test-Reservation 'fallback' 'RNFA'
Test-Reservation 'delayed' 'RNFA'
Test-Reservation 'empty-size' 'RN'
foreach ($bad in @('fallback-limited','fallback-swap','preset-swap','unexpected-preset')) { Test-Reservation $bad '' }
foreach ($bad in @('encrypted','low-space','swapped','existing-gap','limited')) { Test-Reservation $bad '' }
Test-Reservation 'moved' 'R'
foreach ($bad in @('wrong-id','wrong-offset','signature','mapped-wrong')) { Test-Reservation $bad 'RN' }
Test-Reservation 'format-failure' 'RNF'
Write-Output 'Reservation tests passed using mocked devices only.'
