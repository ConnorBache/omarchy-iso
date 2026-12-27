# Execute with Windows PowerShell or pwsh. All hardware and file probes are mocked.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$check = Join-Path $PSScriptRoot 'Inspect-Stage.ps1'

function Get-CimInstance($Namespace,$ClassName,$Filter) {
    switch ($ClassName) {
        Win32_OperatingSystem { [pscustomobject]@{SystemDrive='C:'} }
        Win32_Processor { [pscustomobject]@{Architecture=9} }
        Win32_PhysicalMemory { [pscustomobject]@{Capacity=$ram} }
        Win32_EncryptableVolume {
            if ($Namespace -ne 'root/CIMV2/Security/MicrosoftVolumeEncryption') { throw 'Unknown provider' }
            [pscustomobject]@{ProtectionStatus=0; Requested=$Filter}
        }
        default { throw 'Unexpected class' }
    }
}
function Invoke-CimMethod($InputObject,$MethodName) {
    if ($MethodName -ne 'GetConversionStatus') { throw 'Unexpected method' }
    $state = if ($InputObject.Requested -eq "DriveLetter='C:'") { $cState } else { $stageState }
    [pscustomobject]@{ReturnValue=0;ConversionStatus=$state;EncryptionPercentage=0}
}
function Confirm-SecureBootUEFI { $secure }
function Get-Disk($Number) { $physical }
function Get-Partition($DiskNumber,$DriveLetter) {
    if ($DriveLetter -eq 'C') { return $c }
    $esp
    $c
    if ($present) { $fat }
    if ($extra) { $extra }
}
function Get-PartitionSupportedSize($DriveLetter) { [pscustomobject]@{SizeMin=$minimum;SizeMax=$maximum} }
function Get-Volume($DriveLetter,$FilePath,$Partition) {
    if ($DriveLetter -eq 'C') { return [pscustomobject]@{SizeRemaining=1500GB} }
    if ($FilePath -and $redirect) { return [pscustomobject]@{UniqueId='another'} }
    if ($present) { $vol }
    if ($duplicate) { $vol }
}
function Get-PSDrive($Name,$PSProvider) { [pscustomobject]@{Root='D:\';DisplayRoot=$null} }
function Get-Item($LiteralPath,[switch]$Force) { [pscustomobject]@{FullName='D:\';Attributes=$attr} }
function Get-ChildItem($LiteralPath,[switch]$Force) { $entry }

function Assert-Inspection($Case,[bool]$Ready=$false) {
    $all = @(& $check)
    if ($all.Count -ne 1) { throw "$Case unexpected output count" }
    $r = $all[0]
    if ($r.Ready -ne $Ready -or -not $r.Message) { throw "$Case rejected or accepted unexpectedly. $($r.Message)" }
    if ($Ready) {
        if ($r.Drive -ne 'D:' -or $r.PartUUID -cne 'aaaa0000-bbbb-cccc-dddd-eeeeeeeeeeee' -or
            $r.FreeGiB -ne 1100 -or $r.DiskNumber -ne 0 -or $r.SecureBoot -ne $secure) { throw "$Case bad output" }
    } elseif ($r.Drive -or $r.PartUUID) { throw "$Case exposed a write target on failure" }
    return $r
}

$ram=32GB
$cState=0
$stageState=0
$secure=$true
$redirect=$false
$present=$true
$duplicate=$false
$minimum=200GB
$maximum=1700GB
$extra=$null
$physical=[pscustomobject]@{
    Number=0;PartitionStyle='GPT';HealthStatus='Healthy';BusType='NVMe';Size=(2809GB + 1MB)
    IsBoot=$true;IsSystem=$true;IsOffline=$false;IsReadOnly=$false;LargestFreeExtent=1100GB
}
$esp=[pscustomobject]@{GptType='{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}';IsSystem=$true;Guid=[guid]::NewGuid();Offset=1MB;Size=400MB;DriveLetter=''}
$c=[pscustomobject]@{
    GptType='{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}';DiskNumber=0;Size=1700GB
    IsBoot=$true;DriveLetter='C';Guid=[guid]::NewGuid();Offset=1GB
}
$vol=[pscustomobject]@{
    DriveLetter='D';FileSystemLabel='OMASTAGE';FileSystem='FAT32';SizeRemaining=7.9GB
    DriveType='Fixed';HealthStatus='Healthy';UniqueId='stage';Path='\\?\Volume{aaaa0000-bbbb-cccc-dddd-eeeeeeeeeeee}\'
}
$fat=[pscustomobject]@{
    DiskNumber=0;DriveLetter='D';GptType=$c.GptType;Size=8GB;Offset=1701GB
    IsBoot=$false;IsSystem=$false;IsHidden=$false;IsReadOnly=$false;IsOffline=$false
    Guid='{AAAA0000-BBBB-CCCC-DDDD-EEEEEEEEEEEE}';AccessPaths=@('D:\',$vol.Path)
}
$attr=[IO.FileAttributes]::Directory
$entry=[pscustomobject]@{Name='System Volume Information';Attributes=[IO.FileAttributes]::System;PSIsContainer=$true}
$null=Assert-Inspection 'ready' $true
$extra=[pscustomobject]@{GptType='{de94bba4-06d1-4d40-a16a-bfd50179d6ac}';Guid=[guid]::NewGuid();DriveLetter='';Offset=2807GB;Size=2GB}
$null=Assert-Inspection 'MSI recovery' $true
$extra.Size=2GB+512KB
$null=Assert-Inspection 'recovery reaches final MiB' $true
$extra.Offset=1740GB
$null=Assert-Inspection 'large gap after recovery'
$extra.Offset=2400GB
$null=Assert-Inspection 'two large gaps'
$extra.GptType='unknown'
$null=Assert-Inspection 'unknown GPT layout'
$extra=$null
$fat.Offset=1702GB
$null=Assert-Inspection 'misplaced OMASTAGE'
$fat.Offset=1701GB
$vol.SizeRemaining=400MB
$null=Assert-Inspection 'no space'
$vol.SizeRemaining=7.9GB
$secure=$false
$null=Assert-Inspection 'secure off' $true
$cState=1
$null=Assert-Inspection 'suspended with protection off'
$cState=0
$stageState=2
$null=Assert-Inspection 'encrypting stage'
$stageState=0
$duplicate=$true
$null=Assert-Inspection 'duplicate label'
$duplicate=$false
$ram=8GB
$null=Assert-Inspection 'too little RAM'
$ram=32GB
$redirect=$true
$null=Assert-Inspection 'volume mismatch'
$redirect=$false
$physical.BusType='File Backed Virtual'
$null=Assert-Inspection 'virtual'
$physical.BusType='NVMe'
$fat.IsSystem=$true
$null=Assert-Inspection 'system FAT'
$fat.IsSystem=$false
$fat.DiskNumber=1
$null=Assert-Inspection 'wrong disk'
$fat.DiskNumber=0
$fat.Size=6GB
$null=Assert-Inspection 'undersized'
$fat.Size=8GB
$physical.LargestFreeExtent=63GB
$null=Assert-Inspection 'no room'
$physical.LargestFreeExtent=1100GB
$attr=[IO.FileAttributes]::ReparsePoint
$null=Assert-Inspection 'reparse root'
$attr=[IO.FileAttributes]::Directory
$entry.Name='Documents'
$null=Assert-Inspection 'nonempty'
$entry=$null
$null=Assert-Inspection 'empty' $true
$present=$false
$physical.Size=1702GB
$physical.LargestFreeExtent=5MB
if ((Assert-Inspection 'before prep').SuggestedShrinkMiB -ne 1056768) { throw 'Missing shrink estimate' }
$minimum=$c.Size-912GB
if ((Assert-Inspection 'smaller preset').SuggestedShrinkMiB -ne 925696) { throw 'Missing 904 GiB preset' }
$minimum=$c.Size-904GB
$c.Size+=512KB
$minimum+=512KB
if ((Assert-Inspection 'alignment exceeds cap').SuggestedShrinkMiB) { throw 'Alignment allowance missing' }
$minimum-=512KB
if ((Assert-Inspection 'aligned at cap').SuggestedShrinkMiB -ne 925696) { throw 'Wrong aligned estimate' }
$maximum=$minimum-1MB
if ((Assert-Inspection 'inconsistent limits').SuggestedShrinkMiB) { throw 'Maximum size ignored' }
$maximum=1700GB
$minimum=1400GB
if ((Assert-Inspection 'before prep limited').SuggestedShrinkMiB) { throw 'Unsafe shrink estimate' }
Write-Output 'Windows readiness checks passed using synthetic fixtures.'
