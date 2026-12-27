# The default launcher is read-only. Preparation has a separate entry point.
param([switch]$Prepare)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
[Windows.Forms.Application]::EnableVisualStyles()
function Show-Notice([string]$Message) {
    [void][Windows.Forms.MessageBox]::Show($Message,'Omarchy 4.6.3 | Staged dual boot','OK','Information')
}
function Confirm-Stage([string]$Message) {
    [Windows.Forms.MessageBox]::Show($Message,'Omarchy 4.6.3 | Review before proceeding',
        'YesNo','Warning','Button2') -eq [Windows.Forms.DialogResult]::Yes
}
$break = [Environment]::NewLine + [Environment]::NewLine
$work = $null
try {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $action = if ($Prepare) { 'Open the experimental setup wizard?' } else { 'Run a read-only readiness check?' }
        if (Confirm-Stage ($action + $break + 'Windows will request administrator approval. Use only on the destination PC. Any partition changes require separate confirmation.')) {
            $argsList = '-NoProfile -STA -ExecutionPolicy RemoteSigned -File "' + $PSCommandPath + '"'
            if ($Prepare) { $argsList += ' -Prepare' }
            Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $argsList -Verb RunAs -Wait
        }
        return
    }
    . (Join-Path $PSScriptRoot 'Stage-Files.ps1')
    $expected = & (Join-Path $PSScriptRoot 'Inspect-Stage.ps1')
    $reserve = $expected.SuggestedShrinkMiB -in @(1056768,925696)
    if ($reserve) {
        . (Join-Path $PSScriptRoot 'Reserve-Stage.ps1')
        $expected = Get-StageReservationPlan -Expected $expected
    }
    if (!$Prepare -or !($reserve -or $expected.Ready)) {
        $note = "Check only on $env:COMPUTERNAME. No disk changes." + $break + $expected.Message
        if ($expected.Ready -or $reserve) {
            $note += $break + "Review the Windows guide and backups before opening Prepare. This experimental path does not guarantee your firmware can boot the new partition."
        }
        Show-Notice $note
        return
    }
    $disk = $expected.DiskNumber
    if ($reserve) {
        $model = $expected.StageDiskModel
        $size = [math]::Round($expected.StageDiskBytes / 1GB)
        $shrinkGiB = $expected.SuggestedShrinkMiB / 1024
        $linuxGiB = $shrinkGiB - 8
        $proposal = "Disk $disk | $model | $size GiB on $env:COMPUTERNAME" + $break +
            "Shrink Windows C: by $shrinkGiB GiB plus less than 1 MiB for alignment. Format only a new 8 GiB FAT32 installer volume and leave about $linuxGiB GiB unallocated for Omarchy."
    } else {
        $proposal = "Disk $disk on $env:COMPUTERNAME. Empty OMASTAGE at $($expected.Drive), about $($expected.FreeGiB) GiB unallocated immediately after it. No resizing needed."
    }
    if (!(Confirm-Stage ($proposal + $break + 'Experimental. Is this the right PC, and have you verified your independent backup and Windows recovery option? No stops here. Yes only starts media preparation.'))) { return }
    if ([IO.DriveInfo]::new($env:SystemDrive).AvailableFreeSpace -lt 18GB) { throw 'Need 18 GiB free on Windows to prepare the installer.' }
    $temp = [IO.Path]::GetTempPath()
    if ([IO.Path]::GetPathRoot($temp) -ne 'C:\') { throw 'Use a local Windows temporary folder on C:.' }
    $work = Join-Path $temp ('omarchy-files-' + [guid]::NewGuid().ToString('N'))
    $localImage = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) $IsoName
    if ($localImage -match '^C:\\' -and (Test-Path -LiteralPath $localImage -PathType Leaf)) {
        $choice = 'Local'
    } else {
        $choice = [string][Windows.Forms.MessageBox]::Show('Download the official 6 GB image from iso.omarchy.org now?' + $break +
            'Yes downloads it. No opens a file picker for a local copy. Cancel exits.', 'Installation media', 'YesNoCancel', 'Question')
    }
    if ($choice -eq 'Cancel') { return }
    if ($choice -eq 'Local') {
        $image = $localImage
        [void](New-Item -ItemType Directory -Path $work -ErrorAction Stop)
    } elseif ($choice -eq 'Yes') {
        $download = New-Item -ItemType Directory -Path $work -ErrorAction Stop
        $image = Join-Path $download.FullName $IsoName
        Write-Host 'Downloading Omarchy. Leave this window open...'
        & "$env:SystemRoot\System32\curl.exe" --disable --fail --proto '=https' --output $image "https://iso.omarchy.org/$IsoName"
        if ($LASTEXITCODE -ne 0) { throw 'Download failed. No partitions changed.' }
    } else {
        $pick = [Windows.Forms.OpenFileDialog]::new()
        $pick.Filter = 'Official Omarchy 4.6.3 image (*.iso)|*.iso'
        $pick.Title = 'Select ' + $IsoName + ' or cancel'
        if ($pick.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return }
        $image = $pick.FileName
        if ($image -notmatch '^[a-zA-Z]:\\' -or (!$reserve -and $image.StartsWith($expected.Drive,[StringComparison]::OrdinalIgnoreCase))) {
            throw 'Select the original ISO on a separate local volume.'
        }
        [void](New-Item -ItemType Directory -Path $work -ErrorAction Stop)
    }
    $media = Join-Path $work 'media'
    Write-Host 'Checking the official ISO, extracting and hashing its contents...'
    Expand-StageMedia $image $media
    if ($reserve) {
        # Prove that the downloaded fork contains the complete overlay before
        # asking to shrink C:. Build again using the real partition GUID later.
        $testId = [guid]::NewGuid().ToString('D')
        New-StageMenu $testId (Join-Path $work 'check.cfg')
        New-StageArchive $testId (Join-Path $work 'check.cpio')
        if (!(Confirm-Stage ($proposal + $break + 'Apply these partition changes NOW? There is a risk of data loss. Keep power connected. A failure can leave Windows shrunk or the new partition unformatted. No cancels without changing partitions.'))) { return }
        Write-Host 'Reserving space. Do not interrupt...'
        $expected = New-StageReservation -Expected $expected
    }
    if (!$expected.Ready) { throw 'A verified staging volume is required. Review Disk Management.' }
    $drive = $expected.Drive
    if (!(Confirm-Stage ("Copy installer files to OMASTAGE ($drive) on disk $disk? This will leave Windows running." + $break +
        'Cancelling here leaves any newly reserved space in place.'))) { return }
    Write-Host 'Building RAM loader and free-space safeguards...'
    [void][IO.Directory]::CreateDirectory((Join-Path $media 'boot\grub'))
    New-StageMenu $expected.PartUUID (Join-Path $media 'boot\grub\grub.cfg')
    New-StageArchive $expected.PartUUID (Join-Path $media 'boot\omarchy-stage.cpio')
    Write-Host 'Checking the target again. Copying files and verifying them...'
    Publish-StageMedia $media $expected
    $notice = "Installer files verified on $drive. No firmware settings were changed."
    if ($expected.SecureBoot) {
        $notice += $break + 'Secure Boot is on. Review the instructions before changing it. Leave TPM enabled and keep all keys.'
    }
    Show-Notice ($notice + $break + 'Use your firmware boot menu to select the staged volume. If unavailable, stop. Keep Windows Boot Manager intact. At the Omarchy welcome screen, press Space to try it first.')
} catch {
    Show-Notice ("Stopped. Do not boot any incomplete staging volume." + $break + $_.Exception.Message)
    exit 1
} finally {
    if ($work -and (Test-Path -LiteralPath $work)) {
        $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
        $item = Get-Item -LiteralPath $work -Force
        if ($item.Parent.FullName -eq $tempRoot -and $item.Name -cmatch '^omarchy-files-[a-f0-9]{32}$' -and
            !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            Remove-Item -LiteralPath $item.FullName -Recurse -Force
        }
    }
}
