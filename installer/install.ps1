param(
  [string]$InstallDir = 'C:\ProgramData\FsGuardSuite',
  [switch]$NoVss,
  [switch]$NoHooks,
  [string]$DaemonTaskName = 'FolderGuard-Daemon',
  [string]$VssTaskName = 'Hourly-VSS-Snapshot',
  [switch]$SkipElevation,
  [switch]$SkipDoctor
)

$ErrorActionPreference = 'Stop'

function Test-SafeInstallDir([string]$dirPath) {
  if ([string]::IsNullOrWhiteSpace($dirPath)) { throw "InstallDir 不能为空" }
  $full = [System.IO.Path]::GetFullPath($dirPath.Trim()).TrimEnd('\', '/')
  $root = [System.IO.Path]::GetPathRoot($full).TrimEnd('\', '/')
  if ($full -ieq $root -or [string]::IsNullOrWhiteSpace($root)) {
    throw "拒绝使用磁盘根目录作为 InstallDir: $dirPath"
  }
  $rel = $full.Substring($root.Length).TrimStart('\', '/')
  $segments = @($rel -split '[\\/]' | Where-Object { $_ -ne '' })
  if ($segments.Count -lt 2) {
    throw "拒绝路径深度少于 2 级的 InstallDir: $full"
  }

  $norm = $full.ToLowerInvariant()
  $homeDir = [System.IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\', '/').ToLowerInvariant()
  if ($homeDir) {
    $homeNorm = $homeDir
    if ($norm -eq $homeNorm -or $homeNorm.StartsWith($norm + '\')) {
      throw "拒绝使用用户主目录或其祖先作为 InstallDir: $full"
    }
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
    throw "拒绝使用系统受保护目录本身作为 InstallDir: $full"
  }
  return $full
}

$InstallDir = Test-SafeInstallDir $InstallDir

if (-not $SkipElevation) {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = New-Object Security.Principal.WindowsPrincipal($id)
  if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-InstallDir', "`"$InstallDir`"", '-DaemonTaskName', "`"$DaemonTaskName`"", '-VssTaskName', "`"$VssTaskName`"")
    if ($NoVss) { $argList += '-NoVss' }
    if ($NoHooks) { $argList += '-NoHooks' }
    if ($SkipDoctor) { $argList += '-SkipDoctor' }
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait
    exit $LASTEXITCODE
  }
}

$RepoRoot       = Split-Path -Parent $PSScriptRoot
$FolderGuardDir = Join-Path $InstallDir 'FolderGuard'
$HooksDir       = Join-Path $InstallDir 'FsGuard'
$PyHooksDir     = Join-Path $HooksDir 'python'
  $BackupDir      = Join-Path $InstallDir 'backup'
$MarkerFile     = Join-Path $InstallDir '.fsguard-install'

# Warn if elevated user differs from interactive Explorer session user
try {
  $curUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $expProc = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($expProc) {
    $owner = Invoke-CimMethod -InputObject $expProc -MethodName GetOwner -ErrorAction SilentlyContinue
    if ($owner -and $owner.ReturnValue -eq 0 -and $owner.User) {
      $expUser = if ($owner.Domain) { "$($owner.Domain)\$($owner.User)" } else { $owner.User }
      if ($curUser -ine $expUser) {
        Write-Warning "[FsGuard] 当前提权账户 ($curUser) 与桌面会话账户 ($expUser) 不一致！用户级环境变量与右键菜单将写入 $curUser。"
      }
    }
  }
} catch {}

$utf8Bom   = New-Object System.Text.UTF8Encoding($true)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf16Le   = New-Object System.Text.UnicodeEncoding($false, $true)

function To-PosixPath([string]$p) {
  $u = $p -replace '\\', '/'
  if ($u -match '^([A-Za-z]):(.*)$') {
    return '/' + $matches[1].ToLower() + $matches[2]
  }
  return $u
}

function Expand-ConfigTemplate([string]$raw, [string]$suiteDir) {
  $out = $raw -replace '%ProgramData%\\\\FsGuardSuite', ($suiteDir -replace '\\', '\\')
  $out = $out -replace '%USERPROFILE%', ($env:USERPROFILE -replace '\\', '\\')
  $out = $out -replace '%ProgramData%', ($env:ProgramData -replace '\\', '\\')
  return $out
}

# Pre-flight backup of existing user environment & registry before any change
$origState = @{
  NODE_OPTIONS = [Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User')
  PYTHONPATH   = [Environment]::GetEnvironmentVariable('PYTHONPATH', 'User')
  BASH_ENV     = [Environment]::GetEnvironmentVariable('BASH_ENV', 'User')
  PATH         = [Environment]::GetEnvironmentVariable('PATH', 'User')
  CreatedTasks = @()
  TouchedReg   = $false
  TouchedProfileD = $false
  ProfileDBak  = $null
}

New-Item -ItemType Directory -Force -Path $FolderGuardDir, $PyHooksDir, $BackupDir | Out-Null

$backupManifest = Join-Path $BackupDir 'install-backup.json'
[System.IO.File]::WriteAllText($backupManifest, ($origState | ConvertTo-Json -Depth 4), $utf8Bom)

$regDirBak = Join-Path $BackupDir 'Directory_shell_FolderGuard.reg'
$regBgBak  = Join-Path $BackupDir 'Directory_Background_shell_FolderGuard.reg'
if (Test-Path 'HKCU:\Software\Classes\Directory\shell\FolderGuard') {
  reg export 'HKCU\Software\Classes\Directory\shell\FolderGuard' $regDirBak /y | Out-Null
}
if (Test-Path 'HKCU:\Software\Classes\Directory\Background\shell\FolderGuard') {
  reg export 'HKCU\Software\Classes\Directory\Background\shell\FolderGuard' $regBgBak /y | Out-Null
}

function Invoke-Rollback {
  Write-Warning "[FsGuard] 安装失败，正在回滚已执行步骤..."
  foreach ($tn in $origState.CreatedTasks) {
    try {
      Stop-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
      Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
    } catch {}
  }
  foreach ($v in @('NODE_OPTIONS', 'PYTHONPATH', 'BASH_ENV', 'PATH')) {
    try { [Environment]::SetEnvironmentVariable($v, $origState[$v], 'User') } catch {}
  }
  if ($origState.TouchedProfileD) {
    if ($origState.ProfileDBak -and (Test-Path -LiteralPath $origState.ProfileDBak)) {
      Copy-Item -LiteralPath $origState.ProfileDBak -Destination $origState.ProfileDPath -Force -ErrorAction SilentlyContinue
    } elseif ($origState.ProfileDPath -and (Test-Path -LiteralPath $origState.ProfileDPath)) {
      Remove-Item -LiteralPath $origState.ProfileDPath -Force -ErrorAction SilentlyContinue
    }
  }
  if ($origState.TouchedReg) {
    Remove-Item -Path 'HKCU:\Software\Classes\Directory\shell\FolderGuard' -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path 'HKCU:\Software\Classes\Directory\Background\shell\FolderGuard' -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $regDirBak) { reg import $regDirBak | Out-Null }
    if (Test-Path -LiteralPath $regBgBak) { reg import $regBgBak | Out-Null }
  }
}

try {
  Write-Host "[1/6] 复制程序文件到 $InstallDir ..."
  $srcFg = Join-Path $RepoRoot 'src\folderguard'
  foreach ($ps in @('daemon.ps1', 'fs-guard.ps1', 'popup.ps1', 'anchor-hold.ps1', 'vss-snapshot.ps1')) {
    $txt = [System.IO.File]::ReadAllText((Join-Path $srcFg $ps), $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $FolderGuardDir $ps), $txt, $utf8Bom)
  }
  [System.IO.File]::WriteAllText((Join-Path $HooksDir 'popup.ps1'), [System.IO.File]::ReadAllText((Join-Path $srcFg 'popup.ps1'), $utf8NoBom), $utf8Bom)
  [System.IO.File]::WriteAllText((Join-Path $HooksDir 'anchor-hold.ps1'), [System.IO.File]::ReadAllText((Join-Path $srcFg 'anchor-hold.ps1'), $utf8NoBom), $utf8Bom)
  Copy-Item -LiteralPath (Join-Path $srcFg 'fs-guard.cmd') -Destination (Join-Path $FolderGuardDir 'fs-guard.cmd') -Force

  $vbsTxt = [System.IO.File]::ReadAllText((Join-Path $srcFg 'menu-action.vbs'), $utf8NoBom)
  [System.IO.File]::WriteAllText((Join-Path $FolderGuardDir 'menu-action.vbs'), $vbsTxt, $utf16Le)

  $srcHooks = Join-Path $RepoRoot 'src\hooks'
  $mjs = [System.IO.File]::ReadAllText((Join-Path $srcHooks 'node-guard.mjs'), $utf8NoBom) -replace "`r`n", "`n"
  [System.IO.File]::WriteAllText((Join-Path $HooksDir 'node-guard.mjs'), $mjs, $utf8NoBom)

  $sh = [System.IO.File]::ReadAllText((Join-Path $srcHooks 'fs-guard.sh'), $utf8NoBom) -replace "`r`n", "`n"
  [System.IO.File]::WriteAllText((Join-Path $HooksDir 'fs-guard.sh'), $sh, $utf8NoBom)

  $py = [System.IO.File]::ReadAllText((Join-Path $srcHooks 'python\sitecustomize.py'), $utf8NoBom) -replace "`r`n", "`n"
  [System.IO.File]::WriteAllText((Join-Path $PyHooksDir 'sitecustomize.py'), $py, $utf8NoBom)

  $markerObj = @{
    product     = 'FsGuard for Windows'
    version     = '0.1.0'
    installedAt = (Get-Date).ToString('o')
  }
  [System.IO.File]::WriteAllText($MarkerFile, ($markerObj | ConvertTo-Json -Depth 2), $utf8Bom)

  Write-Host "[2/6] 初始化配置文件（升级保留已有配置）..."
  $pathsFile = Join-Path $FolderGuardDir 'paths.json'
  if (-not (Test-Path -LiteralPath $pathsFile)) {
    $rawTpl = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'config\paths.example.json'), $utf8NoBom)
    $expanded = Expand-ConfigTemplate $rawTpl $InstallDir
    $parsed = $expanded | ConvertFrom-Json
    $valid = @($parsed | Where-Object { $_.path -and (Test-Path -LiteralPath $_.path) })
    [System.IO.File]::WriteAllText($pathsFile, (ConvertTo-Json -InputObject @($valid) -Depth 4), $utf8Bom)
  }

  $trustedFile = Join-Path $FolderGuardDir 'trusted.json'
  if (-not (Test-Path -LiteralPath $trustedFile)) {
    [System.IO.File]::WriteAllText($trustedFile, '[]', $utf8Bom)
  }

  Write-Host "[3/6] 注册计划任务..."
  $daemonArg = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $FolderGuardDir 'daemon.ps1')`""
  $dAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $daemonArg
  $dTrigger = New-ScheduledTaskTrigger -AtStartup
  $dPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $dSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
  if (Get-ScheduledTask -TaskName $DaemonTaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $DaemonTaskName -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
  }
  Register-ScheduledTask -TaskName $DaemonTaskName -Action $dAction -Trigger $dTrigger -Principal $dPrincipal -Settings $dSettings -Force | Out-Null
  $origState.CreatedTasks += $DaemonTaskName
  Start-ScheduledTask -TaskName $DaemonTaskName

  # Wait briefly for daemon state.json
  $stateFile = Join-Path $FolderGuardDir 'state.json'
  $dl = (Get-Date).AddSeconds(6)
  while ((Get-Date) -lt $dl -and -not (Test-Path -LiteralPath $stateFile)) {
    Start-Sleep -Milliseconds 150
  }

  if (-not $NoVss) {
    $vssArg = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $FolderGuardDir 'vss-snapshot.ps1')`""
    $vAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $vssArg
    $vTriggers = @(
      (New-ScheduledTaskTrigger -AtStartup),
      (New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Hours 1))
    )
    $vPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $vSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $VssTaskName -Action $vAction -Trigger $vTriggers -Principal $vPrincipal -Settings $vSettings -Force | Out-Null
    $origState.CreatedTasks += $VssTaskName
  }

  Write-Host "[4/6] 配置多语言钩子与用户环境变量（幂等追加）..."
  if (-not $NoHooks) {
    # Node.js
    if (Get-Command node -ErrorAction SilentlyContinue) {
      $nodeUrl = "file:///$((Join-Path $HooksDir 'node-guard.mjs') -replace '\\', '/')"
      $curNode = [Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User')
      if ([string]::IsNullOrWhiteSpace($curNode)) {
        [Environment]::SetEnvironmentVariable('NODE_OPTIONS', "--import `"$nodeUrl`"", 'User')
      } elseif ($curNode -notlike '*node-guard.mjs*') {
        [Environment]::SetEnvironmentVariable('NODE_OPTIONS', ($curNode.TrimEnd() + " --import `"$nodeUrl`""), 'User')
      }
    } else {
      Write-Host "  [跳过] 未探测到 node，跳过 NODE_OPTIONS 配置"
    }

    # Python
    if (Get-Command python -ErrorAction SilentlyContinue) {
      $curPy = [Environment]::GetEnvironmentVariable('PYTHONPATH', 'User')
      $parts = @($curPy -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      if (-not ($parts | Where-Object { $_ -ieq $PyHooksDir })) {
        $parts += $PyHooksDir
        [Environment]::SetEnvironmentVariable('PYTHONPATH', ($parts -join ';'), 'User')
      }
    } else {
      Write-Host "  [跳过] 未探测到 python，跳过 PYTHONPATH 配置"
    }

    # Git Bash
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if ($gitCmd) {
      $shPosix = To-PosixPath (Join-Path $HooksDir 'fs-guard.sh')
      $curBash = [Environment]::GetEnvironmentVariable('BASH_ENV', 'User')
      if ([string]::IsNullOrWhiteSpace($curBash) -or ($curBash -like '*fs-guard.sh*')) {
        [Environment]::SetEnvironmentVariable('BASH_ENV', $shPosix, 'User')
      }
      $gitRoot = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
      $profileDDir = Join-Path $gitRoot 'etc\profile.d'
      if (Test-Path -LiteralPath $profileDDir) {
        $profileD = Join-Path $profileDDir 'fs-guard.sh'
        $origState.ProfileDPath = $profileD
        if (Test-Path -LiteralPath $profileD) {
          $pBak = Join-Path $BackupDir 'profile.d_fs-guard.sh.bak'
          $pHead = Get-Content -LiteralPath $profileD -Raw -ErrorAction SilentlyContinue
          if ($pHead -and ($pHead -notlike '*FsGuard-ProfileD-Shim*')) {
            Copy-Item -LiteralPath $profileD -Destination $pBak -Force
            $origState.ProfileDBak = $pBak
          } elseif (Test-Path -LiteralPath $pBak) {
            $origState.ProfileDBak = $pBak
          }
        }
        $origState.TouchedProfileD = $true
        $shim = "# FsGuard-ProfileD-Shim`nif [ -f `"$shPosix`" ]; then`n  . `"$shPosix`"`nfi`n"
        [System.IO.File]::WriteAllText($profileD, $shim, $utf8NoBom)
      }
    } else {
      Write-Host "  [跳过] 未探测到 git，跳过 BASH_ENV 与 Git Bash profile.d 配置"
    }
  }

  # Add FolderGuardDir to User PATH idempotently
  $curPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
  $pathParts = @($curPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if (-not ($pathParts | Where-Object { $_ -ieq $FolderGuardDir })) {
    $pathParts += $FolderGuardDir
    [Environment]::SetEnvironmentVariable('PATH', ($pathParts -join ';'), 'User')
  }

  Write-Host "[5/6] 注册 Explorer 右键菜单..."
  $origState.TouchedReg = $true
  $vbsPath = Join-Path $FolderGuardDir 'menu-action.vbs'
  $menuDefs = @(
    @{ Key = '01_Enable';  Label = '启用防删保护 (锁定)'; Action = 'add' },
    @{ Key = '02_Disable'; Label = '取消防删保护 (解锁)'; Action = 'disable' },
    @{ Key = '03_Remove';  Label = '从保护列表移除';       Action = 'remove' },
    @{ Key = '04_Trust';   Label = '信任此文件夹（免递归删除警告）'; Action = 'trust' },
    @{ Key = '05_Untrust'; Label = '取消信任';             Action = 'untrust' }
  )

  foreach ($scope in @('Directory\shell\FolderGuard', 'Directory\Background\shell\FolderGuard')) {
    $baseKey = "HKCU:\Software\Classes\$scope"
    New-Item -Path $baseKey -Force | Out-Null
    Set-ItemProperty -LiteralPath $baseKey -Name 'MUIVerb' -Value 'FolderGuard 防删保护' -Type String
    Set-ItemProperty -LiteralPath $baseKey -Name 'Icon' -Value 'shell32.dll,47' -Type String
    Set-ItemProperty -LiteralPath $baseKey -Name 'SubCommands' -Value '' -Type String

    $isBg = ($scope -like '*Background*')
    $argVar = if ($isBg) { '%V' } else { '%1' }
    foreach ($md in $menuDefs) {
      $subKey = Join-Path $baseKey ("shell\" + $md.Key)
      $cmdKey = Join-Path $subKey 'command'
      New-Item -Path $cmdKey -Force | Out-Null
      Set-Item -LiteralPath $subKey -Value $md.Label
      if (-not $isBg) {
        Set-ItemProperty -LiteralPath $subKey -Name 'MultiSelectModel' -Value 'Player' -Type String
      }
      Set-Item -LiteralPath $cmdKey -Value "wscript.exe `"$vbsPath`" $($md.Action) `"$argVar`""
    }
  }

  Write-Host "[6/6] 安装完成，运行 doctor 体检..."
  if (-not $SkipDoctor) {
    $env:FOLDERGUARD_TASK_NAME = $DaemonTaskName
    $env:FSGUARD_VSS_TASK_NAME = $VssTaskName
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $FolderGuardDir 'fs-guard.ps1') doctor
    if ($LASTEXITCODE -ne 0) {
      throw "fs-guard doctor 报告存在 FAIL 项 (exit=$LASTEXITCODE)"
    }
  }
  Write-Host "`n[FsGuard] 安装成功！安装目录: $InstallDir" -ForegroundColor Green
  exit 0
} catch {
  Write-Error "[FsGuard] 安装出错: $($_.Exception.Message)"
  Invoke-Rollback
  exit 1
}
