param(
  [Parameter(Position = 0)]
  [ValidateSet('list', 'status', 'doctor', 'add', 'remove', 'enable', 'disable', 'trust', 'untrust', 'help')]
  [string]$Command = 'list',

  [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
  [string[]]$TargetArgs
)

$BaseDir        = if ($env:FOLDERGUARD_DATA_DIR) { $env:FOLDERGUARD_DATA_DIR } else { $PSScriptRoot }
$HooksDir       = if ($env:FSGUARD_HOOKS_DIR) { $env:FSGUARD_HOOKS_DIR } else { Join-Path (Split-Path -Parent $BaseDir) 'FsGuard' }
$DaemonTaskName = if ($env:FOLDERGUARD_TASK_NAME) { $env:FOLDERGUARD_TASK_NAME } else { 'FolderGuard-Daemon' }
$VssTaskName    = if ($env:FSGUARD_VSS_TASK_NAME) { $env:FSGUARD_VSS_TASK_NAME } else { 'Hourly-VSS-Snapshot' }

$ConfigPath     = Join-Path $BaseDir 'paths.json'
$TrustedPath    = Join-Path $BaseDir 'trusted.json'
$StatePath      = Join-Path $BaseDir 'state.json'
$Shell32Dll     = if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\shell32.dll' } else { 'C:\Windows\System32\shell32.dll' }

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
public struct SHFOLDERCUSTOMSETTINGS {
  public uint dwSize;
  public uint dwMask;
  public IntPtr pvid;
  public string pszWebViewTemplate;
  public uint cchWebViewTemplate;
  public string pszWebViewTemplateVersion;
  public string pszInfoTip;
  public uint cchInfoTip;
  public IntPtr pclsid;
  public uint dwFlags;
  public string pszIconFile;
  public uint cchIconFile;
  public int iIconIndex;
  public string pszLogo;
  public uint cchLogo;
}
public static class FsGuardShellNotify {
  [DllImport("shell32.dll")]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
  [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
  public static extern int SHGetSetFolderCustomSettings(ref SHFOLDERCUSTOMSETTINGS pfcs, string pszPath, uint dwReadWrite);
}
"@ -ErrorAction SilentlyContinue

function Set-LockFolderIcon([string]$p) {
  try {
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { return }
    $iniPath = Join-Path $p 'desktop.ini'
    if (Test-Path -LiteralPath $iniPath) {
      $content = Get-Content -LiteralPath $iniPath -Raw -ErrorAction SilentlyContinue
      if ($content -and -not $content.Contains('; FolderGuard') -and -not $content.Contains('shell32.dll,47')) {
        return
      }
      try { [System.IO.File]::SetAttributes($iniPath, [System.IO.FileAttributes]::Normal) } catch {}
    }
    $fcs = New-Object SHFOLDERCUSTOMSETTINGS
    $fcs.dwSize = [System.Runtime.InteropServices.Marshal]::SizeOf($fcs)
    $fcs.dwMask = 0x10
    $fcs.pszIconFile = $Shell32Dll
    $fcs.iIconIndex = 47
    [void][FsGuardShellNotify]::SHGetSetFolderCustomSettings([ref]$fcs, $p, 2)
    if (Test-Path -LiteralPath $iniPath) {
      $c = Get-Content -LiteralPath $iniPath -Raw -ErrorAction SilentlyContinue
      if ($c -and -not $c.Contains('; FolderGuard')) {
        [System.IO.File]::WriteAllText($iniPath, ($c.TrimEnd() + "`r`n; FolderGuard`r`n"), [System.Text.Encoding]::Unicode)
      }
      [System.IO.File]::SetAttributes($iniPath, ([System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System))
    }
  } catch {}
}

function Notify-ExplorerPath([string]$p) {
  try {
    $ptr = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($p)
    [FsGuardShellNotify]::SHChangeNotify(0x00002000, 0x1005, $ptr, [IntPtr]::Zero)
    [System.Runtime.InteropServices.Marshal]::FreeHGlobal($ptr)
    $parent = [System.IO.Path]::GetDirectoryName($p)
    if ($parent) {
      $pPtr = [System.Runtime.InteropServices.Marshal]::StringToHGlobalUni($parent)
      [FsGuardShellNotify]::SHChangeNotify(0x00001000, 0x1005, $pPtr, [IntPtr]::Zero)
      [System.Runtime.InteropServices.Marshal]::FreeHGlobal($pPtr)
    }
  } catch {}
}

function Normalize-TargetPath([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  return [System.IO.Path]::GetFullPath($p.Trim()).TrimEnd('\', '/')
}

function Load-JsonArray([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return @() }
  $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
  if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
  $parsed = $raw | ConvertFrom-Json
  if ($parsed -is [System.Array]) { return @($parsed) }
  return @($parsed)
}

function Save-JsonArray([string]$path, $items) {
  $json = ConvertTo-Json -InputObject @($items) -Depth 4
  $stamp = "$PID." + [Guid]::NewGuid().ToString('N').Substring(0, 8)
  $dir = Split-Path -Parent $path
  if (-not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
  }
  $name = Split-Path -Leaf $path
  $tmpPath = Join-Path $dir ("$name.tmp.$stamp")
  $bakPath = "$tmpPath.bak"
  $utf8Bom = New-Object System.Text.UTF8Encoding($true)
  try {
    $fs = New-Object System.IO.FileStream($tmpPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $sw = New-Object System.IO.StreamWriter($fs, $utf8Bom)
    try {
      $sw.Write($json)
      $sw.Flush()
      $fs.Flush($true)
    } finally {
      $sw.Dispose()
      $fs.Dispose()
    }
    if (Test-Path -LiteralPath $path) {
      [System.IO.File]::Replace($tmpPath, $path, $bakPath, $true)
    } else {
      [System.IO.File]::Move($tmpPath, $path)
    }
  } finally {
    if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $bakPath) { Remove-Item -LiteralPath $bakPath -Force -ErrorAction SilentlyContinue }
  }
}

function Load-Config { return @(Load-JsonArray $ConfigPath) }
function Save-Config($items) { Save-JsonArray $ConfigPath $items }
function Load-Trusted { return @(Load-JsonArray $TrustedPath) }
function Save-Trusted($items) { Save-JsonArray $TrustedPath $items }

function Get-DaemonState {
  if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
  try { return (Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Test-DaemonProcess([object]$state) {
  if (-not $state -or -not $state.pid) { return @{ Alive = $false; Reason = 'state.json 缺少 PID' } }
  $proc = Get-Process -Id ([int]$state.pid) -ErrorAction SilentlyContinue
  if (-not $proc) { return @{ Alive = $false; Reason = "进程 PID $($state.pid) 不存在" } }
  if ($proc.ProcessName -notlike 'powershell*') {
    return @{ Alive = $false; Reason = "PID $($state.pid) 进程名为 $($proc.ProcessName)，疑似 PID 复用" }
  }
  if ($state.pidStartTimeUtc) {
    try {
      $expected = [DateTimeOffset]::Parse($state.pidStartTimeUtc).UtcDateTime
      $actual = $proc.StartTime.ToUniversalTime()
      if ([Math]::Abs(($actual - $expected).TotalSeconds) -gt 2) {
        return @{ Alive = $false; Reason = "PID $($state.pid) 启动时间不匹配，疑似 PID 复用" }
      }
    } catch {}
  }
  return @{ Alive = $true; Reason = 'OK' }
}

function Wait-DaemonSyncBatch([string]$mode, [string[]]$targets, [DateTime]$afterUtc) {
  $result = @{}
  foreach ($t in $targets) {
    $result[$t] = @{ Ok = $false; Reason = '等待守护进程同步超时（5秒）' }
  }
  if ($targets.Count -eq 0) { return $result }

  $deadline = (Get-Date).AddMilliseconds(5000)
  $lastState = $null
  $deadChecks = 0

  while ((Get-Date) -lt $deadline) {
    $task = Get-ScheduledTask -TaskName $DaemonTaskName -ErrorAction SilentlyContinue
    $state = Get-DaemonState
    $lastState = $state
    $procCheck = Test-DaemonProcess $state

    if (-not $procCheck.Alive -and ($null -eq $task -or $task.State -ne 'Running')) {
      $deadChecks++
      if ($deadChecks -ge 3) {
        $reason = "$DaemonTaskName 未运行（$($procCheck.Reason)），无法同步状态"
        foreach ($t in $targets) {
          if (-not $result[$t].Ok) { $result[$t].Reason = $reason }
        }
        return $result
      }
    } else {
      $deadChecks = 0
    }

    if ($state -and $state.updatedAt) {
      try {
        $updUtc = [DateTimeOffset]::Parse($state.updatedAt).UtcDateTime
        if ($updUtc -ge $afterUtc.AddSeconds(-1)) {
          $allDone = $true
          foreach ($t in $targets) {
            if ($result[$t].Ok) { continue }
            $prop = if ($state.locks) { $state.locks.PSObject.Properties[$t] } else { $null }
            switch ($mode) {
              'LOCKED' {
                if ($prop -and $prop.Value -eq 'LOCKED') {
                  $result[$t] = @{ Ok = $true; Reason = '' }
                } elseif ($prop -and $prop.Value -eq 'MISSING_OR_UNAVAILABLE') {
                  $result[$t] = @{ Ok = $false; Reason = '守护进程未能锁定目标（状态: MISSING_OR_UNAVAILABLE）' }
                } else {
                  $allDone = $false
                }
              }
              'DISABLED' {
                if ($prop -and $prop.Value -eq 'DISABLED') {
                  $result[$t] = @{ Ok = $true; Reason = '' }
                } else {
                  $allDone = $false
                }
              }
              'REMOVED' {
                if (-not $prop) {
                  $result[$t] = @{ Ok = $true; Reason = '' }
                } else {
                  $allDone = $false
                }
              }
            }
          }
          if ($allDone) { return $result }
        }
      } catch {}
    }
    Start-Sleep -Milliseconds 80
  }

  foreach ($t in $targets) {
    if (-not $result[$t].Ok -and $result[$t].Reason -like '等待守护进程同步超时*') {
      $curStatus = 'UNKNOWN'
      if ($lastState -and $lastState.locks -and $lastState.locks.PSObject.Properties[$t]) {
        $curStatus = $lastState.locks.PSObject.Properties[$t].Value
      }
      $result[$t].Reason = "等待守护进程同步超时（5秒），目标当前状态: $curStatus"
    }
  }
  return $result
}

function Invoke-WithMutex([string]$mutexName, [string]$label, [scriptblock]$action) {
  $mtx = New-Object System.Threading.Mutex($false, $mutexName)
  $acquired = $false
  try {
    try {
      $acquired = $mtx.WaitOne(5000)
    } catch [System.Threading.AbandonedMutexException] {
      $acquired = $true
    }
    if (-not $acquired) {
      Write-Error "获取 $label 互斥锁超时（5秒），可能有另一个 fs-guard 实例正在执行"
      exit 1
    }
    & $action
  } finally {
    if ($acquired) {
      try { $mtx.ReleaseMutex() } catch {}
    }
    $mtx.Dispose()
  }
}

function Invoke-WithPathsMutex([scriptblock]$action) {
  Invoke-WithMutex 'Local\FolderGuardPathsJson' 'paths.json' $action
}

function Invoke-WithTrustedMutex([scriptblock]$action) {
  Invoke-WithMutex 'Local\FolderGuardTrustedJson' 'trusted.json' $action
}

function Invoke-Doctor {
  $counts = @{ Pass = 0; Info = 0; Warn = 0; Fail = 0 }
  function Report-Item([string]$level, [string]$name, [string]$detail) {
    switch ($level) {
      'PASS' { $counts.Pass++; Write-Host "[PASS] $name - $detail" -ForegroundColor Green }
      'INFO' { $counts.Info++; Write-Host "[INFO] $name - $detail" -ForegroundColor Cyan }
      'WARN' { $counts.Warn++; Write-Host "[WARN] $name - $detail" -ForegroundColor Yellow }
      'FAIL' { $counts.Fail++; Write-Host "[FAIL] $name - $detail" -ForegroundColor Red }
    }
  }

  # 1. Scheduled Tasks
  $fgTask = Get-ScheduledTask -TaskName $DaemonTaskName -ErrorAction SilentlyContinue
  if (-not $fgTask) {
    Report-Item 'FAIL' "Task: $DaemonTaskName" '未注册'
  } else {
    $fgInfo = Get-ScheduledTaskInfo -TaskName $DaemonTaskName -ErrorAction SilentlyContinue
    $resCode = if ($fgInfo) { $fgInfo.LastTaskResult } else { 'N/A' }
    if ($fgTask.State -eq 'Running') {
      Report-Item 'PASS' "Task: $DaemonTaskName" "State=Running, LastTaskResult=$resCode"
    } else {
      Report-Item 'FAIL' "Task: $DaemonTaskName" "State=$($fgTask.State), LastTaskResult=$resCode"
    }
  }

  $vssTask = Get-ScheduledTask -TaskName $VssTaskName -ErrorAction SilentlyContinue
  if (-not $vssTask) {
    Report-Item 'INFO' "Task: $VssTaskName" '未注册（如安装时使用 -NoVss 则属预期）'
  } else {
    $vssInfo = Get-ScheduledTaskInfo -TaskName $VssTaskName -ErrorAction SilentlyContinue
    $resCode = if ($vssInfo) { $vssInfo.LastTaskResult } else { 'N/A' }
    $lastRun = if ($vssInfo -and $vssInfo.LastRunTime) { $vssInfo.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss') } else { 'N/A' }
    if (($vssTask.State -eq 'Ready' -or $vssTask.State -eq 'Running') -and ($resCode -eq 0)) {
      Report-Item 'PASS' "Task: $VssTaskName" "State=$($vssTask.State), LastRun=$lastRun, LastResult=$resCode"
    } else {
      Report-Item 'WARN' "Task: $VssTaskName" "State=$($vssTask.State), LastRun=$lastRun, LastResult=$resCode"
    }
  }

  # 2. Daemon process vs state.json
  $state = Get-DaemonState
  $procCheck = Test-DaemonProcess $state
  if ($procCheck.Alive) {
    $startStr = if ($state.pidStartTimeUtc) { $state.pidStartTimeUtc } else { '未记录' }
    Report-Item 'PASS' 'Daemon Process' "PID=$($state.pid) 存活且匹配, StartUtc=$startStr"
  } else {
    Report-Item 'FAIL' 'Daemon Process' $procCheck.Reason
  }

  # 3. paths.json vs state.json consistency
  if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Report-Item 'FAIL' 'Config: paths.json' '配置文件不存在'
  } else {
    try {
      $items = Load-Config
      $mismatch = @()
      $expectedKeys = @{}
      foreach ($it in $items) {
        $norm = Normalize-TargetPath $it.path
        if (-not $norm) { continue }
        $expectedKeys[$norm] = $true
        $want = if ($it.enabled -eq $true) { 'LOCKED' } else { 'DISABLED' }
        $got = if ($state -and $state.locks -and $state.locks.PSObject.Properties[$norm]) { $state.locks.PSObject.Properties[$norm].Value } else { 'MISSING' }
        if ($got -ne $want) {
          $mismatch += "$norm (want=$want, got=$got)"
        }
      }
      if ($mismatch.Count -eq 0) {
        Report-Item 'PASS' 'Config/State Consistency' "共 $($expectedKeys.Count) 项全部一致"
      } else {
        Report-Item 'FAIL' 'Config/State Consistency' ("不一致 $($mismatch.Count) 项: " + ($mismatch -join '; '))
      }
    } catch {
      Report-Item 'FAIL' 'Config: paths.json' "JSON 解析失败: $($_.Exception.Message)"
    }
  }

  # 3b. trusted.json check
  if (-not (Test-Path -LiteralPath $TrustedPath)) {
    Report-Item 'INFO' 'Config: trusted.json' '未配置 (trusted.json 不存在，属正常)'
  } else {
    try {
      $tItems = Load-Trusted
      $tEnabled = @($tItems | Where-Object { $_.enabled -eq $true }).Count
      Report-Item 'PASS' 'Config: trusted.json' "解析正常，共 $($tItems.Count) 项（enabled=$tEnabled）"
    } catch {
      Report-Item 'FAIL' 'Config: trusted.json' "JSON 解析失败: $($_.Exception.Message)"
    }
  }

  # 4. VSS latest snapshot time
  try {
    $shadows = @(Get-CimInstance Win32_ShadowCopy -ErrorAction Stop)
    if ($shadows.Count -eq 0) {
      Report-Item 'INFO' 'VSS Snapshots' '未检测到卷影副本快照'
    } else {
      $latest = ($shadows | Sort-Object InstallDate -Descending | Select-Object -First 1).InstallDate
      $ageHours = [Math]::Round(((Get-Date) - $latest).TotalHours, 2)
      $lvl = if ($ageHours -le 1.5) { 'PASS' } else { 'WARN' }
      Report-Item $lvl 'VSS Snapshots' "共 $($shadows.Count) 个快照, 最新时间=$($latest.ToString('yyyy-MM-dd HH:mm:ss')) (${ageHours}h 前)"
    }
  } catch {
    Report-Item 'WARN' 'VSS Snapshots' "无法查询 Win32_ShadowCopy: $($_.Exception.Message)"
  }

  # 5. Dynamic runtime probes + User Env Vars (never print raw values)
  $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
  $nodeOpts = [Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User')
  if (-not $nodeCmd) {
    Report-Item 'INFO' 'Runtime: Node.js' '未检测到 node，跳过 Node 钩子检查'
  } elseif ([string]::IsNullOrEmpty($nodeOpts)) {
    Report-Item 'WARN' 'Env: NODE_OPTIONS (User)' '未设置'
  } elseif ($nodeOpts -like '*node-guard.mjs*') {
    Report-Item 'PASS' 'Env: NODE_OPTIONS (User)' '已设置且指向 node-guard.mjs'
  } else {
    Report-Item 'WARN' 'Env: NODE_OPTIONS (User)' '已设置但未包含 node-guard.mjs'
  }

  $pyCmd = Get-Command python -ErrorAction SilentlyContinue
  $pyPath = [Environment]::GetEnvironmentVariable('PYTHONPATH', 'User')
  $expectedPyDir = Join-Path $HooksDir 'python'
  if (-not $pyCmd) {
    Report-Item 'INFO' 'Runtime: Python' '未检测到 python，跳过 Python 钩子检查'
  } elseif ([string]::IsNullOrEmpty($pyPath)) {
    Report-Item 'WARN' 'Env: PYTHONPATH (User)' '未设置'
  } elseif ($pyPath -like "*$expectedPyDir*") {
    Report-Item 'PASS' 'Env: PYTHONPATH (User)' "已设置且包含 $expectedPyDir"
  } else {
    Report-Item 'WARN' 'Env: PYTHONPATH (User)' "已设置但未包含 $expectedPyDir"
  }

  $gitCmd = Get-Command git -ErrorAction SilentlyContinue
  $bashEnv = [Environment]::GetEnvironmentVariable('BASH_ENV', 'User')
  if (-not $gitCmd) {
    Report-Item 'INFO' 'Runtime: Git Bash' '未检测到 git，跳过 Git Bash 钩子检查'
  } else {
    if ([string]::IsNullOrEmpty($bashEnv)) {
      Report-Item 'WARN' 'Env: BASH_ENV (User)' '未设置'
    } elseif ($bashEnv -like '*fs-guard.sh*') {
      Report-Item 'PASS' 'Env: BASH_ENV (User)' '已设置且指向 fs-guard.sh'
    } else {
      Report-Item 'WARN' 'Env: BASH_ENV (User)' '已设置但未指向 fs-guard.sh'
    }
    $gitRoot = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
    $profileD = Join-Path $gitRoot 'etc\profile.d\fs-guard.sh'
    if (Test-Path -LiteralPath $profileD) {
      Report-Item 'PASS' 'File: Git Bash profile.d' "存在 ($profileD)"
    } else {
      Report-Item 'INFO' 'File: Git Bash profile.d' "未部署 ($profileD)"
    }
  }

  # 6. Hook files
  $popupCandidate = Join-Path $HooksDir 'popup.ps1'
  if (-not (Test-Path -LiteralPath $popupCandidate)) {
    $popupCandidate = Join-Path $BaseDir 'popup.ps1'
  }
  $hookFiles = @(
    @{ Name = 'File: node-guard.mjs'; Path = (Join-Path $HooksDir 'node-guard.mjs'); Req = 'FAIL' },
    @{ Name = 'File: fs-guard.sh'; Path = (Join-Path $HooksDir 'fs-guard.sh'); Req = 'FAIL' },
    @{ Name = 'File: sitecustomize.py'; Path = (Join-Path $HooksDir 'python\sitecustomize.py'); Req = 'FAIL' },
    @{ Name = 'File: popup.ps1'; Path = $popupCandidate; Req = 'FAIL' }
  )
  foreach ($hf in $hookFiles) {
    if (Test-Path -LiteralPath $hf.Path) {
      Report-Item 'PASS' $hf.Name "存在 ($($hf.Path))"
    } else {
      Report-Item $hf.Req $hf.Name "不存在 ($($hf.Path))"
    }
  }

  # 7. Audit log directory writable
  $probePath = Join-Path $HooksDir (".doctor-write-probe-$PID")
  try {
    if (-not (Test-Path -LiteralPath $HooksDir)) {
      New-Item -ItemType Directory -Force -Path $HooksDir | Out-Null
    }
    [System.IO.File]::WriteAllText($probePath, '')
    Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
    Report-Item 'PASS' 'Audit Log Dir' "可写 ($HooksDir)"
  } catch {
    Report-Item 'WARN' 'Audit Log Dir' "不可写 ($HooksDir): $($_.Exception.Message)"
  }

  Write-Host "`n汇总: PASS=$($counts.Pass), INFO=$($counts.Info), WARN=$($counts.Warn), FAIL=$($counts.Fail)"
  if ($counts.Fail -gt 0) { exit 1 } else { exit 0 }
}

function Show-Help {
  Write-Host @"
FolderGuard (fs-guard) - 精细化文件/目录防删句柄锁与信任区管理工具

用法:
  fs-guard list                 查看所有受保护路径、锁定状态及信任目录
  fs-guard status               查看后台守护进程状态
  fs-guard doctor               只读全量体检（任务/进程/配置/VSS/多语言钩子）
  fs-guard add <路径...>        新增并立即启用对指定文件夹或文件的防护（支持多路径）
  fs-guard enable <路径...>     启用列表中路径的防护（支持多路径）
  fs-guard disable <路径...>    临时取消防护（立即释放锁，保留在列表中，支持多路径）
  fs-guard remove <路径...>     从列表中移除并立即释放锁（支持多路径）
  fs-guard trust <路径...>      信任指定目录（其子目录递归删除免弹窗，支持多路径）
  fs-guard untrust <路径...>    取消对指定目录的信任（保留条目，enabled=false，支持多路径）

配置文件: $ConfigPath
信任配置: $TrustedPath
"@
}

if ($Command -eq 'help') {
  Show-Help
  exit 0
}

if ($Command -eq 'doctor') {
  Invoke-Doctor
  exit 0
}

if ($Command -eq 'status') {
  $task = Get-ScheduledTask -TaskName $DaemonTaskName -ErrorAction SilentlyContinue
  $state = Get-DaemonState
  $procCheck = Test-DaemonProcess $state
  Write-Host "Task:       $(if ($task) { $task.State } else { 'NOT_REGISTERED' })"
  Write-Host "Daemon PID: $(if ($state) { $state.pid } else { 'N/A' }) (Alive: $($procCheck.Alive))"
  Write-Host "UpdatedAt:  $(if ($state) { $state.updatedAt } else { 'N/A' })"
  exit 0
}

if ($Command -eq 'list') {
  $items = Load-Config
  $state = Get-DaemonState
  $trustedItems = @()
  try { $trustedItems = Load-Trusted } catch {}
  $trustedMap = @{}
  foreach ($ti in $trustedItems) {
    $tn = Normalize-TargetPath $ti.path
    if ($tn) { $trustedMap[$tn.ToLowerInvariant()] = [bool]$ti.enabled }
  }

  $rows = foreach ($item in $items) {
    $norm = Normalize-TargetPath $item.path
    $live = 'UNKNOWN'
    if ($state -and $state.locks -and $state.locks.PSObject.Properties[$norm]) {
      $live = $state.locks.PSObject.Properties[$norm].Value
    } elseif ($item.enabled -ne $true) {
      $live = 'DISABLED'
    }
    $tKey = $norm.ToLowerInvariant()
    $tMark = if ($trustedMap.ContainsKey($tKey)) { if ($trustedMap[$tKey]) { 'YES' } else { 'DISABLED' } } else { '-' }
    [PSCustomObject]@{
      Enabled = [bool]$item.enabled
      Status  = $live
      Trusted = $tMark
      Path    = $norm
    }
  }
  $rows | Format-Table -AutoSize

  Write-Host "[信任目录列表 (trusted.json)]"
  if ($trustedItems.Count -eq 0) {
    Write-Host "  (无)"
  } else {
    $tRows = foreach ($ti in $trustedItems) {
      [PSCustomObject]@{
        Enabled = [bool]$ti.enabled
        Path    = (Normalize-TargetPath $ti.path)
      }
    }
    $tRows | Format-Table -AutoSize
  }
  exit 0
}

$targets = [System.Collections.ArrayList]::new()
$seenTargets = @{}
foreach ($arg in $TargetArgs) {
  if ([string]::IsNullOrWhiteSpace($arg)) { continue }
  $norm = Normalize-TargetPath $arg
  if (-not $norm) { continue }
  $k = $norm.ToLowerInvariant()
  if (-not $seenTargets.ContainsKey($k)) {
    $seenTargets[$k] = $true
    [void]$targets.Add($norm)
  }
}
if ($targets.Count -eq 0) {
  Write-Error "请提供至少一个目标路径，例如: fs-guard $Command `"C:\path\to\dir`""
  exit 1
}

$succeeded = [System.Collections.ArrayList]::new()
$failed = [System.Collections.ArrayList]::new()

switch ($Command) {
  { $_ -in @('add', 'enable', 'disable', 'remove') } {
    $syncMode = switch ($Command) {
      'add'     { 'LOCKED' }
      'enable'  { 'LOCKED' }
      'disable' { 'DISABLED' }
      'remove'  { 'REMOVED' }
    }
    $beforeUtc = (Get-Date).ToUniversalTime()
    $toSync = [System.Collections.ArrayList]::new()

    Invoke-WithPathsMutex {
      $items = [System.Collections.ArrayList]@(Load-Config)
      $dirty = $false
      foreach ($t in $targets) {
        if ($Command -eq 'add') {
          if (-not (Test-Path -LiteralPath $t)) {
            [void]$failed.Add([PSCustomObject]@{ Path = $t; Reason = '路径不存在' })
            continue
          }
          $found = $false
          foreach ($it in $items) {
            if ((Normalize-TargetPath $it.path) -ieq $t) {
              $it.enabled = $true
              $found = $true
            }
          }
          if (-not $found) {
            [void]$items.Add([PSCustomObject]@{ path = $t; enabled = $true })
          }
          $dirty = $true
          [void]$toSync.Add($t)
        } elseif ($Command -eq 'enable' -or $Command -eq 'disable') {
          $wantEnabled = ($Command -eq 'enable')
          $found = $false
          foreach ($it in $items) {
            if ((Normalize-TargetPath $it.path) -ieq $t) {
              $it.enabled = $wantEnabled
              $found = $true
            }
          }
          if (-not $found) {
            [void]$failed.Add([PSCustomObject]@{ Path = $t; Reason = '未在保护列表中找到路径' })
            continue
          }
          $dirty = $true
          [void]$toSync.Add($t)
        } elseif ($Command -eq 'remove') {
          $kept = @($items | Where-Object { (Normalize-TargetPath $_.path) -ine $t })
          if ($kept.Count -eq $items.Count) {
            [void]$failed.Add([PSCustomObject]@{ Path = $t; Reason = '未在保护列表中找到路径' })
            continue
          }
          $items = [System.Collections.ArrayList]@($kept)
          $dirty = $true
          [void]$toSync.Add($t)
        }
      }
      if ($dirty) {
        Save-Config $items
      }
    }

    if ($toSync.Count -gt 0) {
      $syncRes = Wait-DaemonSyncBatch $syncMode @($toSync) $beforeUtc
      foreach ($t in $toSync) {
        $r = $syncRes[$t]
        if ($r.Ok) {
          if ($syncMode -eq 'LOCKED') {
            Set-LockFolderIcon $t
          }
          Notify-ExplorerPath $t
          [void]$succeeded.Add($t)
          Write-Host "成功 ($Command): $t"
        } else {
          [void]$failed.Add([PSCustomObject]@{ Path = $t; Reason = $r.Reason })
        }
      }
    }
  }
  'trust' {
    Invoke-WithTrustedMutex {
      $items = [System.Collections.ArrayList]@(Load-Trusted)
      $dirty = $false
      foreach ($t in $targets) {
        if (-not (Test-Path -LiteralPath $t)) {
          [void]$failed.Add([PSCustomObject]@{ Path = $t; Reason = '路径不存在' })
          continue
        }
        $found = $false
        foreach ($it in $items) {
          if ((Normalize-TargetPath $it.path) -ieq $t) {
            $it.enabled = $true
            $found = $true
          }
        }
        if (-not $found) {
          [void]$items.Add([PSCustomObject]@{ path = $t; enabled = $true })
        }
        $dirty = $true
        [void]$succeeded.Add($t)
        Write-Host "成功 (trust): $t"
      }
      if ($dirty) {
        Save-Trusted $items
      }
    }
  }
  'untrust' {
    Invoke-WithTrustedMutex {
      $items = [System.Collections.ArrayList]@(Load-Trusted)
      $dirty = $false
      foreach ($t in $targets) {
        $found = $false
        foreach ($it in $items) {
          if ((Normalize-TargetPath $it.path) -ieq $t) {
            $it.enabled = $false
            $found = $true
          }
        }
        if (-not $found) {
          [void]$failed.Add([PSCustomObject]@{ Path = $t; Reason = '未在信任列表中找到路径' })
          continue
        }
        $dirty = $true
        [void]$succeeded.Add($t)
        Write-Host "成功 (untrust): $t"
      }
      if ($dirty) {
        Save-Trusted $items
      }
    }
  }
}

foreach ($f in $failed) {
  Write-Host "失败 ($Command): $($f.Path) - $($f.Reason)" -ForegroundColor Red
}
Write-Host "批量结果: 成功 $($succeeded.Count) 项, 失败 $($failed.Count) 项"
if ($failed.Count -gt 0) { exit 1 } else { exit 0 }
