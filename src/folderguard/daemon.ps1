$ErrorActionPreference = 'SilentlyContinue'

$BaseDir    = if ($env:FOLDERGUARD_DATA_DIR) { $env:FOLDERGUARD_DATA_DIR } else { $PSScriptRoot }
$ConfigPath = Join-Path $BaseDir 'paths.json'
$StatePath  = Join-Path $BaseDir 'state.json'
$Sentinel   = '.fs-guard-lock'
$DesktopIni = 'desktop.ini'
$Marker     = '; FolderGuard'
$Shell32Dll = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\shell32.dll' } else { 'C:\Windows\System32\shell32.dll' }

$script:LastLocksSignature = $null
$script:HasIncompleteLocks = $false
$script:ProcStartTimeUtc   = ''
try {
  $script:ProcStartTimeUtc = (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().ToString('o')
} catch {}

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class ShellNotify {
  [DllImport("shell32.dll")]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
}
"@ -ErrorAction SilentlyContinue

function Write-AtomicUtf8File([string]$targetPath, [string]$content) {
  $dir = [System.IO.Path]::GetDirectoryName($targetPath)
  if (-not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  $stamp = "$PID." + [Guid]::NewGuid().ToString('N').Substring(0, 8)
  $tmpPath = Join-Path $dir ([System.IO.Path]::GetFileName($targetPath) + ".tmp.$stamp")
  $bakPath = "$tmpPath.bak"
  $utf8Bom = New-Object System.Text.UTF8Encoding($true)
  try {
    $fs = New-Object System.IO.FileStream($tmpPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $sw = New-Object System.IO.StreamWriter($fs, $utf8Bom)
    try {
      $sw.Write($content)
      $sw.Flush()
      $fs.Flush($true)
    } finally {
      $sw.Dispose()
      $fs.Dispose()
    }
    if (Test-Path -LiteralPath $targetPath) {
      [System.IO.File]::Replace($tmpPath, $targetPath, $bakPath, $true)
    } else {
      [System.IO.File]::Move($tmpPath, $targetPath)
    }
  } finally {
    if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $bakPath) { Remove-Item -LiteralPath $bakPath -Force -ErrorAction SilentlyContinue }
  }
}

function Notify-ExplorerPath([string]$p) {
  try {
    $ptr = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($p)
    [ShellNotify]::SHChangeNotify(0x00002000, 0x1005, $ptr, [IntPtr]::Zero)
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($ptr)

    $parent = [System.IO.Path]::GetDirectoryName($p)
    if ($parent) {
      $pPtr = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($parent)
      [ShellNotify]::SHChangeNotify(0x00001000, 0x1005, $pPtr, [IntPtr]::Zero)
      [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pPtr)
    }
  } catch {}
}

$Handles = @{}

function Normalize-TargetPath([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  try {
    return [System.IO.Path]::GetFullPath($p.Trim()).TrimEnd('\', '/')
  } catch {
    return $p.Trim()
  }
}

function Release-Lock([string]$key) {
  if (-not $Handles.ContainsKey($key)) { return }
  $entry = $Handles[$key]
  try { $entry.Stream.Close(); $entry.Stream.Dispose() } catch {}
  if ($entry.IsDir -and (Test-Path -LiteralPath $entry.SentinelPath)) {
    try {
      [System.IO.File]::SetAttributes($entry.SentinelPath, [System.IO.FileAttributes]::Normal)
      Remove-Item -LiteralPath $entry.SentinelPath -Force -ErrorAction SilentlyContinue
    } catch {}
  }
  if ($entry.IsDir) {
    $iniPath = Join-Path $key $DesktopIni
    if (Test-Path -LiteralPath $iniPath) {
      try {
        $iniContent = Get-Content -LiteralPath $iniPath -Raw -ErrorAction SilentlyContinue
        if ($iniContent -and $iniContent.Contains($Marker)) {
          [System.IO.File]::SetAttributes($iniPath, [System.IO.FileAttributes]::Normal)
          Remove-Item -LiteralPath $iniPath -Force -ErrorAction SilentlyContinue
          $dirInfo = Get-Item -LiteralPath $key -Force -ErrorAction SilentlyContinue
          if ($dirInfo -and ($dirInfo.Attributes -band [System.IO.FileAttributes]::ReadOnly)) {
            $dirInfo.Attributes = $dirInfo.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly)
          }
          Notify-ExplorerPath $key
        }
      } catch {}
    }
  }
  $Handles.Remove($key)
}

function Acquire-Lock([string]$key) {
  if ($Handles.ContainsKey($key)) { return $true }
  if (-not (Test-Path -LiteralPath $key)) { return $false }

  $item = Get-Item -LiteralPath $key -Force -ErrorAction SilentlyContinue
  if (-not $item) { return $false }

  $isDir = $item.PSIsContainer
  $lockFile = if ($isDir) { Join-Path $key $Sentinel } else { $key }

  try {
    if ($isDir -and -not (Test-Path -LiteralPath $lockFile)) {
      $fs = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
      $fs.Close()
      $fs.Dispose()
      [System.IO.File]::SetAttributes($lockFile, ([System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System))
    }
    if ($isDir) {
      $iniPath = Join-Path $key $DesktopIni
      if (-not (Test-Path -LiteralPath $iniPath)) {
        try {
          $iniBody = "[.ShellClassInfo]`r`nIconResource=$Shell32Dll,47`r`n$Marker`r`n"
          [System.IO.File]::WriteAllText($iniPath, $iniBody, [System.Text.Encoding]::Unicode)
          [System.IO.File]::SetAttributes($iniPath, ([System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System))
          $dirInfo = Get-Item -LiteralPath $key -Force
          if (-not ($dirInfo.Attributes -band [System.IO.FileAttributes]::ReadOnly)) {
            $dirInfo.Attributes = $dirInfo.Attributes -bor [System.IO.FileAttributes]::ReadOnly
          }
          Notify-ExplorerPath $key
        } catch {}
      }
    }
    $stream = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    $Handles[$key] = @{
      Stream       = $stream
      SentinelPath = $lockFile
      IsDir        = $isDir
    }
    return $true
  } catch {
    return $false
  }
}

function Sync-Locks([bool]$forceWriteState = $false) {
  if (-not (Test-Path -LiteralPath $ConfigPath)) { return }
  $cfg = $null
  for ($retry = 0; $retry -lt 3; $retry++) {
    try {
      $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8
      if ([string]::IsNullOrWhiteSpace($raw)) { return }
      $cfg = $raw | ConvertFrom-Json
      break
    } catch {
      Start-Sleep -Milliseconds 40
    }
  }
  if ($null -eq $cfg) { return }

  $desired = @{}
  foreach ($entry in $cfg) {
    $norm = Normalize-TargetPath $entry.path
    if ($norm -and $entry.enabled -eq $true) {
      $desired[$norm] = $true
    }
  }

  foreach ($existing in @($Handles.Keys)) {
    if (-not $desired.ContainsKey($existing)) {
      Release-Lock $existing
    }
  }

  $statusMap = @{}
  $incomplete = $false
  foreach ($entry in $cfg) {
    $norm = Normalize-TargetPath $entry.path
    if (-not $norm) { continue }
    if ($entry.enabled -eq $true) {
      $ok = Acquire-Lock $norm
      if ($ok) {
        $statusMap[$norm] = 'LOCKED'
      } else {
        $statusMap[$norm] = 'MISSING_OR_UNAVAILABLE'
        $incomplete = $true
      }
    } else {
      $statusMap[$norm] = 'DISABLED'
    }
  }
  $script:HasIncompleteLocks = $incomplete

  $sigParts = foreach ($k in ($statusMap.Keys | Sort-Object)) { "$k=$($statusMap[$k])" }
  $sig = ($sigParts -join '|')

  if ($forceWriteState -or ($sig -ne $script:LastLocksSignature)) {
    $state = @{
      pid             = $PID
      pidStartTimeUtc = $script:ProcStartTimeUtc
      updatedAt       = (Get-Date).ToString('o')
      locks           = $statusMap
    }
    try {
      $json = $state | ConvertTo-Json -Depth 4
      Write-AtomicUtf8File $StatePath $json
      $script:LastLocksSignature = $sig
    } catch {}
  }
}

Sync-Locks $true

$watcher = New-Object System.IO.FileSystemWatcher
$watcher.Path = $BaseDir
$watcher.Filter = 'paths.json'
$watcher.NotifyFilter = [System.IO.NotifyFilters]::LastWrite -bor [System.IO.NotifyFilters]::FileName -bor [System.IO.NotifyFilters]::Size
$watcher.EnableRaisingEvents = $true

try {
  while ($true) {
    $res = $watcher.WaitForChanged([System.IO.WatcherChangeTypes]::All, 60000)
    if (-not $res.TimedOut) {
      Start-Sleep -Milliseconds 80
      Sync-Locks $true
    } elseif ($script:HasIncompleteLocks) {
      Sync-Locks $false
    }
  }
} finally {
  $watcher.Dispose()
  foreach ($k in @($Handles.Keys)) { Release-Lock $k }
}
