$ErrorActionPreference = 'Stop'

$repoRoot    = Split-Path -Parent $PSScriptRoot
$installPs1  = Join-Path $repoRoot 'installer\install.ps1'
$uninstallPs1 = Join-Path $repoRoot 'installer\uninstall.ps1'

function Assert-True([bool]$cond, [string]$msg) {
  if (-not $cond) { throw "ASSERTION FAILED: $msg" }
}

$baseTmp  = [System.IO.Path]::GetTempPath().TrimEnd('\')
$testRoot = Join-Path $baseTmp ("FsGuardInstTest-" + (Get-Date -Format 'yyyyMMddHHmmss'))
$suiteDir = Join-Path $testRoot 'Suite'
$snapDir  = Join-Path $testRoot 'LiveSnapshot'
$uninstBak = Join-Path $testRoot 'UninstallBackup'
New-Item -ItemType Directory -Force -Path $snapDir | Out-Null

# Snapshot live user env vars, git profile.d, and registry menus before test
$liveEnv = @{
  NODE_OPTIONS = [Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User')
  PYTHONPATH   = [Environment]::GetEnvironmentVariable('PYTHONPATH', 'User')
  BASH_ENV     = [Environment]::GetEnvironmentVariable('BASH_ENV', 'User')
  PATH         = [Environment]::GetEnvironmentVariable('PATH', 'User')
}

$gitCmd = Get-Command git -ErrorAction SilentlyContinue
$liveProfileDPath = $null
$liveProfileDBak  = Join-Path $snapDir 'profile.d_fs-guard.sh'
$hadProfileD      = $false
if ($gitCmd) {
  $gitRoot = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
  $liveProfileDPath = Join-Path $gitRoot 'etc\profile.d\fs-guard.sh'
  if (Test-Path -LiteralPath $liveProfileDPath) {
    $hadProfileD = $true
    Copy-Item -LiteralPath $liveProfileDPath -Destination $liveProfileDBak -Force
  }
}

$regDirSnap = Join-Path $snapDir 'dir.reg'
$regBgSnap  = Join-Path $snapDir 'bg.reg'
$hadRegDir  = Test-Path 'HKCU:\Software\Classes\Directory\shell\FolderGuard'
$hadRegBg   = Test-Path 'HKCU:\Software\Classes\Directory\Background\shell\FolderGuard'
if ($hadRegDir) { reg export 'HKCU\Software\Classes\Directory\shell\FolderGuard' $regDirSnap /y | Out-Null }
if ($hadRegBg)  { reg export 'HKCU\Software\Classes\Directory\Background\shell\FolderGuard' $regBgSnap /y | Out-Null }

$fakeDaemon = 'FsGuardTest-Daemon'
$fakeVss    = 'FsGuardTest-VSS'

try {
  Write-Host "=== 0. Safety Validation Tests (InstallDir & Uninstall Markers) ==="
  $unmarkedDir = Join-Path $testRoot 'unmarked_dir'
  $unmarkedKeep = Join-Path $unmarkedDir 'keep.txt'
  New-Item -ItemType Directory -Force -Path $unmarkedDir | Out-Null
  [System.IO.File]::WriteAllText($unmarkedKeep, 'keep')

  $partialDir = Join-Path $testRoot 'partial_dir'
  $partialFg  = Join-Path $partialDir 'FolderGuard'
  New-Item -ItemType Directory -Force -Path $partialFg | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $partialFg 'daemon.ps1'), '# dummy')
  [System.IO.File]::WriteAllText((Join-Path $partialFg 'paths.json'), '[]')

  foreach ($badInst in @('C:\', $env:USERPROFILE, 'C:\FsGuardShallow')) {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$installPs1`"",'-InstallDir',"`"$badInst`"",'-DaemonTaskName',"`"$fakeDaemon`"",'-NoVss','-SkipElevation' -Wait -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $testRoot 'neg_out.txt') -RedirectStandardError (Join-Path $testRoot 'neg_err.txt')
    Assert-True ($p.ExitCode -ne 0) "install.ps1 should reject unsafe InstallDir: $badInst"
  }

  foreach ($badUninst in @('C:\', $env:USERPROFILE, $unmarkedDir, $partialDir)) {
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$uninstallPs1`"",'-InstallDir',"`"$badUninst`"",'-DaemonTaskName',"`"$fakeDaemon`"",'-Purge','-SkipElevation' -Wait -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $testRoot 'neg_out.txt') -RedirectStandardError (Join-Path $testRoot 'neg_err.txt')
    Assert-True ($p.ExitCode -ne 0) "uninstall.ps1 should reject unsafe/unmarked InstallDir: $badUninst"
  }
  Assert-True (Test-Path -LiteralPath $unmarkedKeep) "unmarked_dir keep.txt was deleted!"
  Assert-True (Test-Path -LiteralPath (Join-Path $partialFg 'daemon.ps1')) "partial_dir daemon.ps1 was deleted!"
  Write-Host "Safety validation checks PASSED."

  Write-Host "=== 0b. Pre-existing profile.d Restore Setup ==="
  if ($liveProfileDPath) {
    [System.IO.File]::WriteAllText($liveProfileDPath, "# user-custom-preexisting-profile`n", (New-Object System.Text.UTF8Encoding($false)))
  }

  Write-Host "=== 1. Fresh Install #1 ==="
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -InstallDir $suiteDir -DaemonTaskName $fakeDaemon -VssTaskName $fakeVss -NoVss -SkipElevation
  Assert-True ($LASTEXITCODE -eq 0) "Install #1 failed"
  Assert-True (Test-Path (Join-Path $suiteDir 'FolderGuard\paths.json')) "paths.json not created"
  Assert-True (Test-Path (Join-Path $suiteDir 'FolderGuard\trusted.json')) "trusted.json not created"
  Assert-True ($null -ne (Get-ScheduledTask -TaskName $fakeDaemon -ErrorAction SilentlyContinue)) "Fake daemon task missing"

  # Mark custom entry in trusted.json to verify upgrade preserves it
  $tPath = Join-Path $suiteDir 'FolderGuard\trusted.json'
  [System.IO.File]::WriteAllText($tPath, '[{"path":"C:\\DummyUpgradeCheck","enabled":false}]', (New-Object System.Text.UTF8Encoding($true)))

  Write-Host "=== 2. Repeat Install #2 (Idempotency + Upgrade Config Preservation) ==="
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -InstallDir $suiteDir -DaemonTaskName $fakeDaemon -VssTaskName $fakeVss -NoVss -SkipElevation
  Assert-True ($LASTEXITCODE -eq 0) "Install #2 failed"

  $pyCount = @([Environment]::GetEnvironmentVariable('PYTHONPATH', 'User') -split ';' | Where-Object { $_ -ieq (Join-Path $suiteDir 'FsGuard\python') }).Count
  $pathCount = @([Environment]::GetEnvironmentVariable('PATH', 'User') -split ';' | Where-Object { $_ -ieq (Join-Path $suiteDir 'FolderGuard') }).Count
  $nodeMatches = ([regex]::Matches(([Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User') + ''), 'node-guard\.mjs')).Count
  Assert-True ($pyCount -eq 1) "Duplicate PYTHONPATH entries ($pyCount)"
  Assert-True ($pathCount -eq 1) "Duplicate PATH entries ($pathCount)"
  Assert-True ($nodeMatches -eq 1) "Duplicate NODE_OPTIONS entries ($nodeMatches)"
  $tAfterUpgrade = [System.IO.File]::ReadAllText($tPath)
  Assert-True ($tAfterUpgrade -like '*DummyUpgradeCheck*') "Upgrade overwrote trusted.json"
  Write-Host "Idempotency checks PASSED (pyCount=$pyCount, pathCount=$pathCount, nodeMatches=$nodeMatches)."

  Write-Host "=== 3. Uninstall #1 (Default Backup) ==="
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $uninstallPs1 -InstallDir $suiteDir -DaemonTaskName $fakeDaemon -VssTaskName $fakeVss -BackupRoot $uninstBak -SkipElevation
  Assert-True ($LASTEXITCODE -eq 0) "Uninstall #1 failed"
  Assert-True (-not (Test-Path $suiteDir)) "InstallDir still exists after uninstall"
  Assert-True ($null -eq (Get-ScheduledTask -TaskName $fakeDaemon -ErrorAction SilentlyContinue)) "Fake daemon task still exists"
  Assert-True (-not (Test-Path 'HKCU:\Software\Classes\Directory\shell\FolderGuard')) "Directory menu still exists"
  Assert-True (-not (Test-Path 'HKCU:\Software\Classes\Directory\Background\shell\FolderGuard')) "Background menu still exists"
  Assert-True (Test-Path (Join-Path $uninstBak 'paths.json')) "Uninstall backup missing paths.json"
  Assert-True (Test-Path (Join-Path $uninstBak 'trusted.json')) "Uninstall backup missing trusted.json"

  $pyAfterUn = [Environment]::GetEnvironmentVariable('PYTHONPATH', 'User')
  $pathAfterUn = [Environment]::GetEnvironmentVariable('PATH', 'User')
  $nodeAfterUn = [Environment]::GetEnvironmentVariable('NODE_OPTIONS', 'User')
  $bashAfterUn = [Environment]::GetEnvironmentVariable('BASH_ENV', 'User')
  Assert-True ($pyAfterUn -notlike "*$suiteDir*") "PYTHONPATH still contains suiteDir"
  Assert-True ($pathAfterUn -notlike "*$suiteDir*") "PATH still contains suiteDir"
  Assert-True ($nodeAfterUn -notlike '*node-guard.mjs*') "NODE_OPTIONS still contains node-guard.mjs"
  Assert-True ([string]::IsNullOrEmpty($bashAfterUn) -or $bashAfterUn -notlike '*fs-guard.sh*') "BASH_ENV still contains fs-guard.sh"
  if ($liveProfileDPath) {
    Assert-True (Test-Path -LiteralPath $liveProfileDPath) "Pre-existing profile.d file was deleted instead of restored"
    $restoredContent = [System.IO.File]::ReadAllText($liveProfileDPath)
    Assert-True ($restoredContent -like '*user-custom-preexisting-profile*') "Pre-existing profile.d content not restored"
    Write-Host "Pre-existing profile.d restore check PASSED."
  }
  Write-Host "Uninstall cleanup checks PASSED."

  Write-Host "=== 4. Re-install #3 + Purge Uninstall #2 ==="
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -InstallDir $suiteDir -DaemonTaskName $fakeDaemon -VssTaskName $fakeVss -NoVss -SkipElevation
  Assert-True ($LASTEXITCODE -eq 0) "Re-install #3 failed"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $uninstallPs1 -InstallDir $suiteDir -DaemonTaskName $fakeDaemon -VssTaskName $fakeVss -Purge -SkipElevation
  Assert-True ($LASTEXITCODE -eq 0) "Purge uninstall #2 failed"
  Assert-True (-not (Test-Path $suiteDir)) "InstallDir still exists after purge"
  Write-Host "ALL INSTALL / UPGRADE / UNINSTALL / RE-INSTALL TESTS PASSED."
} finally {
  # Ensure fake task is removed
  $ft = Get-ScheduledTask -TaskName $fakeDaemon -ErrorAction SilentlyContinue
  if ($ft) {
    Stop-ScheduledTask -TaskName $fakeDaemon -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $fakeDaemon -Confirm:$false -ErrorAction SilentlyContinue
  }

  # Restore live user env vars exactly
  foreach ($k in $liveEnv.Keys) {
    [Environment]::SetEnvironmentVariable($k, $liveEnv[$k], 'User')
  }
  # Restore live git profile.d
  if ($liveProfileDPath) {
    if ($hadProfileD -and (Test-Path -LiteralPath $liveProfileDBak)) {
      Copy-Item -LiteralPath $liveProfileDBak -Destination $liveProfileDPath -Force
    } elseif (-not $hadProfileD -and (Test-Path -LiteralPath $liveProfileDPath)) {
      Remove-Item -LiteralPath $liveProfileDPath -Force -ErrorAction SilentlyContinue
    }
  }
  # Restore live registry menus
  Remove-Item -Path 'HKCU:\Software\Classes\Directory\shell\FolderGuard' -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item -Path 'HKCU:\Software\Classes\Directory\Background\shell\FolderGuard' -Recurse -Force -ErrorAction SilentlyContinue
  if ($hadRegDir -and (Test-Path -LiteralPath $regDirSnap)) { reg import $regDirSnap | Out-Null }
  if ($hadRegBg  -and (Test-Path -LiteralPath $regBgSnap))  { reg import $regBgSnap  | Out-Null }

  # Verify live env vars restored identically
  foreach ($k in $liveEnv.Keys) {
    $cur = [Environment]::GetEnvironmentVariable($k, 'User')
    if ($cur -ne $liveEnv[$k]) {
      Write-Warning "ENV RESTORE MISMATCH for $k"
    }
  }
  Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
