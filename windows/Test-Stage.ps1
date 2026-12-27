# No admin, storage cmdlets, firmware or physical targets needed.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Stage-Files.ps1')
foreach ($script in (Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1')) {
    [void][ScriptBlock]::Create([IO.File]::ReadAllText($script.FullName))
}
$read = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Start Here.cmd'))
$prepare = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Prepare.cmd'))
if (!$read.Contains('Stage.ps1"') -or $read.Contains('-Prepare') -or
    !$prepare.Contains('Stage.ps1" -Prepare') -or $prepare.Replace(' -Prepare','') -cne $read) {
    throw 'The inspection launcher must be separate from preparation.'
}
$here = Join-Path ([IO.Path]::GetTempPath()) ('omarchy-test-' + [guid]::NewGuid().ToString('N'))
$dir = New-Item -ItemType Directory -Path $here -ErrorAction Stop
try {
    $id = '11112222-bbbb-4aaa-8ccc-111111111111'
    $menu = Join-Path $here 'grub.cfg'
    $archive = Join-Path $here 'extra.cpio'
    New-StageMenu $id $menu
    New-StageArchive $id $archive
    $cfg = [IO.File]::ReadAllText($menu)
    if (!$cfg.Contains("omarchy_stage=$id") -or !$cfg.Contains("archisodevice=PARTUUID=$id") -or
        !$cfg.Contains('init=/omarchy-stage-init') -or !$cfg.Contains('.img /boot/omarchy-stage.cpio') -or
        $cfg.Contains('@STAGE@')) { throw 'Invalid boot arguments' }
    $bad = $false
    try { New-StageArchive '../bad' $archive } catch { $bad = $true }
    if (!$bad) { throw 'Invalid partition GUID accepted' }
    $bad = $false
    try { Expand-StageMedia $menu (Join-Path $here 'invalid') } catch { $bad = $true }
    if (!$bad -or (Test-Path -LiteralPath (Join-Path $here 'invalid'))) { throw 'Invalid ISO accepted' }
    $unpacked = New-Item -ItemType Directory -Path (Join-Path $here 'contents')
    & "$env:SystemRoot\System32\tar.exe" -xf $archive -C $unpacked.FullName
    if ($LASTEXITCODE -ne 0) { throw 'Invalid supplemental archive' }
    $data = Join-Path $unpacked.FullName 'stage'
    if ([IO.File]::ReadAllText((Join-Path $data 'partuuid')).Trim() -cne $id) { throw 'Incorrect stage ID' }
    $manifest = [IO.File]::ReadAllLines((Join-Path $data 'guards.sha256'))
    if ($manifest.Count -ne 5) { throw 'Missing guards' }
    foreach ($entry in $manifest) {
        $hash,$path = $entry -split '  ',2
        $path = Join-Path (Join-Path $data 'live') $path
        if ((Get-FileHash -LiteralPath $path).Hash -ne $hash -or [IO.File]::ReadAllText($path).Contains([char]13)) {
            throw 'Invalid live overlay contents'
        }
    }
    $files = Get-ReleaseFiles
    $images = [IO.File]::ReadAllLines((Join-Path $data 'media.sha256'))
    if ($files.Count -ne 13 -or $images.Count -ne 9) { throw 'Incorrect media file list' }
    foreach ($entry in $images) {
        $hash,$path = $entry -split '  ',2
        if ($files[$path] -ne $hash) { throw 'Invalid media hash reference' }
    }
    Write-Output 'Staging archive, guard checksums, ISO refusal and partition arguments passed.'
} finally {
    if ($dir.FullName -eq [IO.Path]::GetFullPath($here) -and $dir.Name -cmatch '^omarchy-test-[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
