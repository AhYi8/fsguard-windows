$ErrorActionPreference = 'Stop'
$BaseDir = if ($env:FOLDERGUARD_DATA_DIR) { $env:FOLDERGUARD_DATA_DIR } else { $PSScriptRoot }
$logPath = Join-Path $BaseDir 'vss-snapshot.log'
$allOk = $true

function Write-VssLog([string]$msg) {
  $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
  $line = "[$ts] $msg"
  Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

# Discover local fixed NTFS volumes dynamically unless overridden via FSGUARD_VSS_VOLUMES (comma-separated, e.g. "C:\,D:\")
if ($env:FSGUARD_VSS_VOLUMES) {
  $volumes = @($env:FSGUARD_VSS_VOLUMES -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
} else {
  $volumes = @(
    Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3 AND FileSystem='NTFS'" -ErrorAction SilentlyContinue |
      Sort-Object DeviceID |
      ForEach-Object { ($_.DeviceID.TrimEnd('\') + '\') }
  )
}

Write-VssLog "START Hourly-VSS-Snapshot (PID=$PID, Volumes=$($volumes -join ','))"

if ($volumes.Count -eq 0) {
  Write-VssLog "END STATUS=SKIPPED No fixed NTFS volumes found"
  exit 0
}

foreach ($vol in $volumes) {
  try {
    $res = Invoke-CimMethod -ClassName Win32_ShadowCopy -MethodName Create -Arguments @{ Volume = $vol; Context = 'ClientAccessible' } -ErrorAction Stop
    $rv = $res.ReturnValue
    $sid = $res.ShadowID
    if ($rv -eq 0) {
      Write-VssLog "VOLUME=$vol ReturnValue=$rv ShadowID=$sid STATUS=OK"
    } else {
      $allOk = $false
      Write-VssLog "VOLUME=$vol ReturnValue=$rv ShadowID=$sid STATUS=FAILED"
    }
  } catch {
    $allOk = $false
    Write-VssLog "VOLUME=$vol EXCEPTION=$($_.Exception.Message)"
  }
}

if ($allOk) {
  Write-VssLog "END STATUS=SUCCESS ExitCode=0"
  exit 0
} else {
  Write-VssLog "END STATUS=FAILED ExitCode=1"
  exit 1
}
