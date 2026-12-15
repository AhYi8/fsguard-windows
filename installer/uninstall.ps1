param(
  [string]$InstallDir = 'C:\ProgramData\FsGuardSuite',
  [switch]$Purge,
  [string]$DaemonTaskName = 'FolderGuard-Daemon',
  [string]$VssTaskName = 'Hourly-VSS-Snapshot',
  [string]$BackupRoot = '',
  [switch]$SkipElevation
)

$ErrorActionPreference = 'Continue'

function Assert-SafeUninstallDir([string]$dirPath) {
  if ([string]::IsNullOrWhiteSpace($dirPath)) { throw "InstallDir 不能为空" }
  $full = [System.IO.Path]::GetFullPath($dirPath.Trim()).TrimEnd('\', '/')
  $root = [System.IO.Path]::GetPathRoot($full).TrimEnd('\', '/')
  if ($full -ieq $root -or [string]::IsNullOrWhiteSpace($root)) {
    throw "拒绝卸载磁盘根目录: $dirPath"
  }
  $rel = $full.Substring($root.Length).TrimStart('\', '/')
  $segments = @($rel -split '[\\/]' | Where-Object { $_ -ne '' })
  if ($segments.Count -lt 2) {
    throw "拒绝卸载路径深度少于 2 级的目录: $full"
  }

  $norm = $full.ToLowerInvariant()
  $homeDir = [System.IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\', '/').ToLowerInvariant()
  if ($homeDir -and ($norm -eq $homeDir -or $homeDir.StartsWith($norm + '\'))) {
    throw "拒绝卸载用户主目录或其祖先: $full"
  }

  $forbiddenExact = @(
    $env:SystemRoot,
    $env:ProgramFiles,
    ${env:ProgramFiles(x86)},
    $env:ProgramData
  ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object {
    [System.IO.Path]::GetFullPath($_).TrimEnd('\', '/').ToLowerInvariant()
  }
  if ($forbiddenExact -contains $norm) {
    throw "拒绝卸载系统受保护目录本身: $full"
  }

  $markerFile = Join-Path $full '.fsguard-install'
  $daemonFile = Join-Path $full 'FolderGuard\daemon.ps1'
  $pathsFile  = Join-Path $full 'FolderGuard\paths.json'
  if (-not (Test-Path -LiteralPath $markerFile) -or -not (Test-Path -LiteralPath $daemonFile) -or -not (Test-Path -LiteralPath $pathsFile)) {
    throw "目标目录缺少 FsGuard 安装标记 (.fsguard-install / FolderGuard\daemon.ps1 / FolderGuard\paths.json)，拒绝执行卸载: $full"
  }
  return $full
}

try {
  $InstallDir = Assert-SafeUninstallDir $InstallDir
} catch {
  Write-Error "[FsGuard] 安全校验未通过: $($_.Exception.Message)"
  exit 1
}

if (-not $SkipElevation) {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = New-Object Security.Principal.WindowsPrincipal($id)
  if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-InstallDir', "`"$InstallDir`"", '-DaemonTaskName', "`"$DaemonTaskName`"", '-VssTaskName', "`"$VssTaskName`"")
    if ($Purge) { $argList += '-Purge' }
    if ($BackupRoot) { $argList += @('-BackupRoot', "`"$BackupRoot`"") }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait
    exit $LASTEXITCODE
  }
}

$FolderGuardDir = Join-Path $InstallDir 'FolderGuard'
$HooksDir       = Join-Path $InstallDir 'FsGuard'
$PyHooksDir     = Join-Path $HooksDir 'python'
$StatePath      = Join-Path $FolderGuardDir 'state.json'
$PathsFile      = Join-Path $FolderGuardDir 'paths.json'
$TrustedFile    = Join-Path $FolderGuardDir 'trusted.json'
$AuditFile      = Join-Path $HooksDir 'audit.log'

if ([string]::IsNullOrWhiteSpace($BackupRoot)) {
  $BackupRoot = Join-Path $env:USERPROFILE ("FsGuard-backup-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

Write-Host "[1/6] 停止并移除计划任务..."
$daemonPid = $null
if (Test-Path -LiteralPath $StatePath) {
  try {
    $st = Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($st -and $st.pid) { $daemonPid = [int]$st.pid }
  } catch {}
}

foreach ($tn in @($DaemonTaskName, $VssTaskName)) {
  $t = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
  if ($t) {
    Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
    Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
  }
}

if ($daemonPid) {
  $dl = (Get-Date).AddSeconds(3)
  while ((Get-Date) -lt $dl) {
    $p = Get-Process -Id $daemonPid -ErrorAction SilentlyContinue
    if (-not $p) { break }
    Start-Sleep -Milliseconds 150
  }
  $p = Get-Process -Id $daemonPid -ErrorAction SilentlyContinue
  if ($p -and $p.ProcessName -like 'powershell*') {
    Stop-Process -Id $daemonPid -Force -ErrorAction SilentlyContinue
  }
}

Write-Host "[2/6] 清理锁标记文件..."
if (Test-Path -LiteralPath $PathsFile) {
  try {
    $items = Get-Content -LiteralPath $PathsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($it in $items) {
      if (-not $it.path) { continue }
      $lockSentinel = Join-Path $it.path '.fs-guard-lock'
      if (Test-Path -LiteralPath $lockSentinel) {
        try {
          [System.IO.File]::SetAttributes($lockSentinel, [System.IO.FileAttributes]::Normal)
          Remove-Item -LiteralPath $lockSentinel -Force -ErrorAction SilentlyContinue
        } catch {}
      }
      $iniPath = Join-Path $it.path 'desktop.ini'
      if (Test-Path -LiteralPath $iniPath) {
        try {
          $c = Get-Content -LiteralPath $iniPath -Raw -ErrorAction SilentlyContinue
          if ($c -and $c.Contains('; FolderGuard')) {
            [System.IO.File]::SetAttributes($iniPath, [System.IO.FileAttributes]::Normal)
            Remove-Item -LiteralPath $iniPath -Force -ErrorAction SilentlyContinue
          }
        } catch {}
      }
    }
  } catch {}
}

Write-Host "[3/6] 清理用户环境变量与 PATH（仅移除 FsGuard 条目）..."
# NODE_OPTIONS
$curNode = [Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User')
if (-not [string]::IsNullOrWhiteSpace($curNode)) {
  $cleanedNode = ($curNode -replace '--import\s+"?(?:file:///)?[^"\s]*node-guard\.mjs"?', '').Trim()
  $cleanedNode = ($cleanedNode -replace '\s{2,}', ' ').Trim()
  [Environment]::SetEnvironmentVariable('NODE_OPTIONS', $(if ($cleanedNode) { $cleanedNode } else { $null }), 'User')
}

# PYTHONPATH
$curPy = [Environment]::GetEnvironmentVariable('PYTHONPATH', 'User')
if (-not [string]::IsNullOrWhiteSpace($curPy)) {
  $pyParts = @($curPy -split ';' | Where-Object {
    -not [string]::IsNullOrWhiteSpace($_) -and ($_ -ine $PyHooksDir)
  })
  [Environment]::SetEnvironmentVariable('PYTHONPATH', $(if ($pyParts.Count -gt 0) { $pyParts -join ';' } else { $null }), 'User')
}

# BASH_ENV
$curBash = [Environment]::GetEnvironmentVariable('BASH_ENV', 'User')
if (-not [string]::IsNullOrWhiteSpace($curBash) -and ($curBash -like '*fs-guard.sh*')) {
  [Environment]::SetEnvironmentVariable('BASH_ENV', $null, 'User')
}

# Git Bash profile.d shim (restore backup if present, otherwise remove only our shim)
$gitCmd = Get-Command git -ErrorAction SilentlyContinue
if ($gitCmd) {
  $gitRoot = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
  $profileD = Join-Path $gitRoot 'etc\profile.d\fs-guard.sh'
  $profileDBak = Join-Path $InstallDir 'backup\profile.d_fs-guard.sh.bak'
  if (Test-Path -LiteralPath $profileDBak) {
    Copy-Item -LiteralPath $profileDBak -Destination $profileD -Force -ErrorAction SilentlyContinue
    Write-Host "  已恢复原 Git Bash profile.d 文件: $profileD"
  } elseif (Test-Path -LiteralPath $profileD) {
    $head = Get-Content -LiteralPath $profileD -Raw -ErrorAction SilentlyContinue
    if ($head -and ($head -like '*FsGuard-ProfileD-Shim*' -or $head -like '*fs-guard.sh*')) {
      Remove-Item -LiteralPath $profileD -Force -ErrorAction SilentlyContinue
    }
  }
}

# User PATH
$curPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
if (-not [string]::IsNullOrWhiteSpace($curPath)) {
  $pathParts = @($curPath -split ';' | Where-Object {
    -not [string]::IsNullOrWhiteSpace($_) -and ($_ -ine $FolderGuardDir)
  })
  [Environment]::SetEnvironmentVariable('PATH', $(if ($pathParts.Count -gt 0) { $pathParts -join ';' } else { $null }), 'User')
}

Write-Host "[4/6] 移除 Explorer 右键菜单..."
foreach ($scope in @('Directory\shell\FolderGuard', 'Directory\Background\shell\FolderGuard')) {
  $regPath = "HKCU:\Software\Classes\$scope"
  if (Test-Path -LiteralPath $regPath) {
    Remove-Item -LiteralPath $regPath -Recurse -Force -ErrorAction SilentlyContinue
  }
}

Write-Host "[5/6] 备份配置与审计日志..."
if (-not $Purge) {
  $hasBackupFiles = $false
  foreach ($bf in @($PathsFile, $TrustedFile, $AuditFile)) {
    if (Test-Path -LiteralPath $bf) {
      if (-not $hasBackupFiles) {
        New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null
        $hasBackupFiles = $true
      }
      Copy-Item -LiteralPath $bf -Destination $BackupRoot -Force -ErrorAction SilentlyContinue
    }
  }
  if ($hasBackupFiles) {
    Write-Host "  已备份用户配置与审计日志至: $BackupRoot"
  }
} else {
  Write-Host "  已启用 -Purge，跳过配置备份，彻底清理。"
}

Write-Host "[6/6] 删除安装目录 $InstallDir ..."
if (Test-Path -LiteralPath $InstallDir) {
  Remove-Item -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n[FsGuard] 卸载完成。" -ForegroundColor Green
exit 0
