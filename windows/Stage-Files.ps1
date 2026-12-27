# Runtime files for the official 4.6.3 x86 release. No partition or firmware operations.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$IsoName = 'omarchy-4.6.3-x86.iso'
$IsoHash = 'c96912857727a267c074d984a5a6c86a3aa0665dd790a410ac64c2bc88472272'
$assets = Join-Path $PSScriptRoot 'initcpio'
$liveTree = Join-Path (Split-Path -Parent $PSScriptRoot) 'configs\airootfs'
$LiveFiles = @(
    'root/configurator', 'root/.automated_script.sh',
    'usr/share/omarchy-iso/orchestrator/free_space.py',
    'usr/share/omarchy-iso/orchestrator/phases_impl.py',
    'usr/share/omarchy-iso/orchestrator/staged.py'
)
$encoding = [Text.UTF8Encoding]::new($false, $true)
function Get-ReleaseFiles {
    $list = [ordered]@{}
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $assets 'release.sha256'))) {
        if ($line -cnotmatch '^([a-f0-9]{64})  ((?:arch|boot|EFI)/[a-zA-Z0-9_./-]+)$' -or $line.Contains('..')) {
            throw 'Damaged release manifest.'
        }
        $list.Add($Matches[2],$Matches[1])
    }
    if (!$list.Contains('EFI/BOOT/BOOTx64.EFI') -or !$list.Contains('arch/x86_64/omarchy-root.sfs')) {
        throw 'Incomplete manifest.'
    }
    return $list
}

function Add-NewcEntry([IO.MemoryStream]$Archive, [string]$Name, [int]$Mode, [byte[]]$Bytes) {
    $n = [Text.Encoding]::ASCII.GetBytes($Name + [char]0)
    $header = '070701'
    foreach ($field in @(($Archive.Length+1),$Mode,0,0,1,0,$Bytes.Length,0,0,0,0,$n.Length,0)) {
        $header += $field.ToString('x8')
    }
    $meta = [Text.Encoding]::ASCII.GetBytes($header)
    $Archive.Write($meta,0,$meta.Length)
    $Archive.Write($n,0,$n.Length)
    while ($Archive.Length % 4) { $Archive.WriteByte(0) }
    $Archive.Write($Bytes,0,$Bytes.Length)
    while ($Archive.Length % 4) { $Archive.WriteByte(0) }
}

function New-StageArchive([string]$PartUUID, [string]$OutFile) {
    if ($PartUUID -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or
        [guid]$PartUUID -eq [guid]::Empty) { throw 'Invalid GPT partition identifier.' }
    $stream = [IO.MemoryStream]::new()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($d in @('stage','stage/live','stage/live/root','stage/live/usr','stage/live/usr/share',
                         'stage/live/usr/share/omarchy-iso','stage/live/usr/share/omarchy-iso/orchestrator')) {
            Add-NewcEntry $stream $d 0x41ED ([byte[]]@())
        }
        $lf = [char]10
        Add-NewcEntry $stream 'stage/partuuid' 0x81A4 $encoding.GetBytes($PartUUID + $lf)
        foreach($name in @('config','omarchy_stage')) {
            $bytes = $encoding.GetBytes([IO.File]::ReadAllText((Join-Path $assets $name)).Replace([string][char]13,''))
            if ($name -eq 'config') { Add-NewcEntry $stream 'config' 0x81A4 $bytes }
            else { Add-NewcEntry $stream 'hooks/omarchy_stage' 0x81ED $bytes }
        }
        $guards = ''
        foreach ($name in $LiveFiles) {
            $bytes = $encoding.GetBytes([IO.File]::ReadAllText((Join-Path $liveTree $name)).Replace([string][char]13,''))
            $digest = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','').ToLowerInvariant()
            $guards += "$digest  $name$lf"
            Add-NewcEntry $stream "stage/live/$name" 0x81A4 $bytes
        }
        Add-NewcEntry $stream 'stage/guards.sha256' 0x81A4 $encoding.GetBytes($guards)
        $ram = ''
        foreach ($pair in (Get-ReleaseFiles).GetEnumerator()) {
            if ($pair.Key.StartsWith('arch/x86_64/')) { $ram += $pair.Value + '  ' + $pair.Key + $lf }
        }
        Add-NewcEntry $stream 'stage/media.sha256' 0x81A4 $encoding.GetBytes($ram)
        Add-NewcEntry $stream 'TRAILER!!!' 0 ([byte[]]@())
        while ($stream.Length % 512) { $stream.WriteByte(0) }
        [IO.File]::WriteAllBytes($OutFile,$stream.ToArray())
    } finally {
        $sha.Dispose()
        $stream.Dispose()
    }
}

function New-StageMenu([string]$PartUUID, [string]$OutFile) {
    if ($PartUUID -cnotmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$' -or
        [guid]$PartUUID -eq [guid]::Empty) { throw 'Invalid staging ID.' }
    $menu = [IO.File]::ReadAllText((Join-Path $assets 'grub.cfg'))
    [IO.File]::WriteAllText($OutFile,$menu.Replace('@STAGE@',$PartUUID).Replace([string][char]13,''),$encoding)
}

function Expand-StageMedia([string]$Image,[string]$Work) {
    if (!(Test-Path -LiteralPath $Image -PathType Leaf) -or (Get-FileHash -LiteralPath $Image -Algorithm SHA256).Hash -ne $IsoHash) {
        throw "Select the official $IsoName image. SHA-256 did not match."
    }
    if (Test-Path -LiteralPath $Work) { throw 'Temporary destination already exists.' }
    [void][IO.Directory]::CreateDirectory($Work)
    $files = Get-ReleaseFiles
    $names = @($files.Keys)
    & "$env:SystemRoot\System32\tar.exe" -xf $Image -C $Work @names
    if ($LASTEXITCODE -ne 0) { throw 'Unable to extract required files. Check local free space.' }
    foreach ($entry in $files.GetEnumerator()) {
        if ((Get-FileHash -LiteralPath (Join-Path $Work $entry.Key)).Hash -ne $entry.Value) {
            throw ("Unexpected ISO contents: " + $entry.Key)
        }
    }
}

function Publish-StageMedia([string]$Work, $Expected) {
    # This function never formats a disk. Publish the firmware entry point last.
    $files = Get-ReleaseFiles
    foreach ($name in @('boot/omarchy-stage.cpio','boot/grub/grub.cfg')) {
        $files.Add($name,(Get-FileHash -LiteralPath (Join-Path $Work $name)).Hash)
    }
    $current = & (Join-Path $PSScriptRoot 'Inspect-Stage.ps1')
    if (!$current.Ready -or $current.PartUUID -ne $Expected.PartUUID -or $current.Drive -ne $Expected.Drive -or
        $current.DiskNumber -ne $Expected.DiskNumber -or $current.Drive -cnotmatch '^[D-Z]:$') {
        throw "Staging volume unavailable or changed. $($current.Message)"
    }
    $target = $current.Drive + '\'
    $loader = 'EFI/BOOT/BOOTx64.EFI'
    $names = @($files.Keys | Where-Object { $_ -ne $loader }) + $loader
    foreach ($name in $names) {
        $source = Join-Path $Work $name
        $item = Get-Partition -DriveLetter $target[0]
        if ($item.DiskNumber -ne $Expected.DiskNumber -or [guid]$item.Guid -ne [guid]$Expected.PartUUID) {
            throw 'Stage disk changed.'
        }
        $dest = Join-Path $target $name
        [void][IO.Directory]::CreateDirectory((Split-Path $dest -Parent))
        [IO.File]::Copy($source, $dest, $false)
        if ((Get-FileHash -LiteralPath $dest).Hash -ne $files[$name]) {
            throw "Read-back failed for $name. Do not boot this volume."
        }
    }
}
