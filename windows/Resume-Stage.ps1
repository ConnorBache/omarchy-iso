# For an interrupted reservation whose creation and identity were verified.
# The default checks only. No resize, partition creation or automatic retry.
param(
    [Parameter(Mandatory)][uint32]$DiskNumber,
    [Parameter(Mandatory)][uint32]$PartitionNumber,
    [Parameter(Mandatory)][int64]$OriginalWindowsBytes,
    [Parameter(Mandatory)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$IdentityHash,
    [Parameter(Mandatory)][string]$Media,
    [switch]$Review
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Stage-Files.ps1')
. (Join-Path $PSScriptRoot 'Reserve-Stage.ps1')
$inputs = @{DiskNumber=$DiskNumber;PartitionNumber=$PartitionNumber
            OriginalWindowsBytes=$OriginalWindowsBytes;IdentityHash=$IdentityHash}
$log = $null
function Write-Step([string]$Message) {
    Write-Host $Message
    if ($log) { $log.WriteLine($Message); $log.Flush() }
}
function Assert-WindowsDecrypted {
    $c = @(Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='C:'")
    if ($c.Count -ne 1 -or $c[0].ProtectionStatus -ne 0) { throw 'Check device encryption.' }
    $state = Invoke-CimMethod -InputObject $c[0] -MethodName GetConversionStatus
    if ($state.ReturnValue -ne 0 -or $state.ConversionStatus -ne 0 -or $state.EncryptionPercentage -ne 0) {
        throw 'Cannot confirm Windows is fully decrypted.'
    }
}
try {
    if ($Review) {
        Add-Type -AssemblyName System.Windows.Forms
        $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Administrator approval required for review.'
        }
        Assert-WindowsDecrypted
    }
    $target = Get-InterruptedStagePlan @inputs
    $source = Get-Item -LiteralPath $Media -Force
    if (!$source.PSIsContainer -or $source.FullName -ne $Media -or $Media -notmatch '^C:\\' -or
        $source.Name -ne 'CheckedMedia' -or ($source.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Get-Volume -FilePath $Media).UniqueId -ne (Get-Volume -DriveLetter C).UniqueId) {
        throw 'Use a verified CheckedMedia folder on the Windows volume.'
    }
    if ($Review) {
        $logName = Join-Path $source.Parent.FullName ('Stage-result-' + [guid]::NewGuid().ToString('N') + '.txt')
        $log = [IO.StreamWriter]::new([IO.File]::Open($logName,'CreateNew','Write','Read'))
    }
    Write-Step 'Verifying the installer files before any partition operation...'
    $files = Get-ReleaseFiles
    if ($files.Count -ne 13) { throw 'Unexpected manifest.' }
    foreach ($entry in $files.GetEnumerator()) {
        $file = Get-Item -LiteralPath (Join-Path $Media $entry.Key) -Force
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $file.FullName).Hash -ne $entry.Value) { throw "Cannot verify $($entry.Key)" }
    }
    $boot = Get-Item -LiteralPath (Join-Path $Media 'boot') -Force
    if (($boot.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Test-Path -LiteralPath (Join-Path $Media 'boot\grub')) -or
        (Test-Path -LiteralPath (Join-Path $Media 'boot\omarchy-stage.cpio'))) {
        throw 'Need fresh media. Do not repeat an interrupted write.'
    }
    $model = $target.Layout.Disk.FriendlyName
    $size = $target.LinuxGiB
    Write-Step "Checked disk $DiskNumber ($model), partition $PartitionNumber, 8 GiB unformatted. $size GiB reserved for Linux."
    if (!$Review) { Write-Step 'Inspection only. No changes.'; return }

    $message = "On $env:COMPUTERNAME, format ONLY the new 8 GiB partition $PartitionNumber on disk $DiskNumber ($model) as FAT32 and copy the verified installer to it?" +
        [Environment]::NewLine + [Environment]::NewLine +
        "This erases that partition. Windows will not shrink again. The $size GiB gap and recovery partitions will stay in place. No reboot." +
        [Environment]::NewLine + [Environment]::NewLine +
        "Choose Yes only if you verified a separate backup and this is the new empty installer partition. Choose No to stop."
    Write-Step 'Waiting for the local format and copy decision.'
    if ([Windows.Forms.MessageBox]::Show($message,'Omarchy | Finish installer media','YesNo','Warning','Button2') -ne [Windows.Forms.DialogResult]::Yes) {
        Write-Step 'Cancelled before formatting.'
        return
    }
    [void](New-Item -ItemType Directory -Path (Join-Path $Media 'boot\grub') -ErrorAction Stop)
    New-StageMenu $target.PartUUID (Join-Path $Media 'boot\grub\grub.cfg')
    New-StageArchive $target.PartUUID (Join-Path $Media 'boot\omarchy-stage.cpio')
    Assert-WindowsDecrypted
    $now = Get-InterruptedStagePlan @inputs
    if ($target.Layout.Identity -cne $now.Layout.Identity -or $target.PartUUID -ne $now.PartUUID -or
        $target.VolumeId -cne $now.VolumeId -or $target.Delta -ne $now.Delta) { throw 'Target changed during review.' }
    Write-Step 'Checking and formatting the confirmed new installer partition.'
    $ready = Complete-StageReservation $DiskNumber $now.Delta $now.Layout.Identity $now.Layout.Extra $now.VolumeId
    if (!$ready.Ready -or $ready.PartUUID -ne $target.PartUUID) { throw 'Unexpected target. Stop.' }
    Write-Step 'Copying and verifying the installer. Leave Windows running.'
    Publish-StageMedia $Media $ready
    Write-Step 'Installer verified. No firmware changes or reboot.'
    [void][Windows.Forms.MessageBox]::Show('Installer ready. Keep Windows running until you have reviewed your boot options.','Omarchy | Verified')
} catch {
    Write-Step ("Stopped. " + $_.Exception.Message)
    if ($Review) {
        [void][Windows.Forms.MessageBox]::Show(("Stopped. Leave Windows running. Do not retry." + [Environment]::NewLine + $_.Exception.Message),'Omarchy | Stopped')
    }
    exit 1
} finally {
    if ($log) { $log.Dispose() }
}
