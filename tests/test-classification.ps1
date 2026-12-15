$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$fgDir    = Join-Path $repoRoot 'src\folderguard'
$hooksDir = Join-Path $repoRoot 'src\hooks'

function To-Posix([string]$p) {
  $u = $p -replace '\\', '/'
  if ($u -match '^([A-Za-z]):(.*)$') {
    return '/' + $matches[1].ToLower() + $matches[2]
  }
  return $u
}

function Assert-True([bool]$cond, [string]$msg) {
  if (-not $cond) { throw "ASSERTION FAILED: $msg" }
}

Write-Host "=== 1. Syntax Checks ==="
$nodeMjs = Join-Path $hooksDir 'node-guard.mjs'
$pySite  = Join-Path $hooksDir 'python\sitecustomize.py'
$bashSh  = Join-Path $hooksDir 'fs-guard.sh'

node --check $nodeMjs
Assert-True ($LASTEXITCODE -eq 0) "node --check failed"

$pyCmd = Get-Command python -ErrorAction SilentlyContinue
if ($pyCmd) {
  $tmpPyc = Join-Path ([System.IO.Path]::GetTempPath()) "fsguard_test_sitecustomize_$PID.pyc"
  python -c "import py_compile,sys; py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)" $pySite $tmpPyc
  $rcPy = $LASTEXITCODE
  Remove-Item -LiteralPath $tmpPyc -Force -ErrorAction SilentlyContinue
  Assert-True ($rcPy -eq 0) "py_compile failed"
}

$gitCmd = Get-Command git -ErrorAction SilentlyContinue
$bashExe = $null
if ($gitCmd) {
  $gitRoot = Split-Path -Parent (Split-Path -Parent $gitCmd.Source)
  $cand = Join-Path $gitRoot 'bin\bash.exe'
  if (Test-Path -LiteralPath $cand) { $bashExe = $cand }
}
if ($bashExe) {
  & $bashExe -n (To-Posix $bashSh)
  Assert-True ($LASTEXITCODE -eq 0) "bash -n failed"
}

foreach ($ps in @(
  (Join-Path $fgDir 'daemon.ps1'),
  (Join-Path $fgDir 'fs-guard.ps1'),
  (Join-Path $fgDir 'popup.ps1'),
  (Join-Path $fgDir 'vss-snapshot.ps1')
)) {
  $errs = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($ps, [ref]$null, [ref]$errs)
  Assert-True ($null -eq $errs -or $errs.Count -eq 0) "PS parse failed: $ps"
}
Write-Host "Syntax checks PASSED."

Write-Host "=== 2. Isolated Classification & CLI Tests ==="
$baseTmp  = [System.IO.Path]::GetTempPath().TrimEnd('\')
$testRoot = Join-Path $baseTmp ("FsGuardRepoTest-" + (Get-Date -Format 'yyyyMMddHHmmss'))
$dataDir  = Join-Path $testRoot 'FolderGuard'
$isoHooks = Join-Path $testRoot 'FsGuard'
$fakeTmp  = Join-Path $testRoot 'fake_tmp'
$cwdDir   = Join-Path $testRoot 'cwd'
$otherDir = Join-Path $testRoot 'other'
$protDir  = Join-Path $testRoot 'protected_dir'
$trustDir = Join-Path $testRoot 'trusted_dir'

New-Item -ItemType Directory -Force -Path $dataDir, (Join-Path $isoHooks 'python'), $fakeTmp, $cwdDir, $otherDir, $protDir, $trustDir | Out-Null
Copy-Item -LiteralPath (Join-Path $fgDir 'popup.ps1') -Destination $isoHooks -Force
Copy-Item -LiteralPath $nodeMjs -Destination $isoHooks -Force
Copy-Item -LiteralPath $bashSh -Destination $isoHooks -Force
Copy-Item -LiteralPath $pySite -Destination (Join-Path $isoHooks 'python\sitecustomize.py') -Force

$utf8Bom = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText((Join-Path $dataDir 'paths.json'), (ConvertTo-Json -InputObject @(@{ path = $protDir; enabled = $true }) -Depth 4), $utf8Bom)
[System.IO.File]::WriteAllText((Join-Path $dataDir 'trusted.json'), (ConvertTo-Json -InputObject @(@{ path = $trustDir; enabled = $true }, @{ path = $protDir; enabled = $true }) -Depth 4), $utf8Bom)

$origEnv = @{
  FOLDERGUARD_DATA_DIR = $env:FOLDERGUARD_DATA_DIR
  FSGUARD_HOOKS_DIR    = $env:FSGUARD_HOOKS_DIR
  NODE_OPTIONS         = $env:NODE_OPTIONS
  PYTHONPATH           = $env:PYTHONPATH
  BASH_ENV             = $env:BASH_ENV
  TEMP                 = $env:TEMP
  TMP                  = $env:TMP
  TMPDIR               = $env:TMPDIR
  FS_GUARD_NONINTERACTIVE = $env:FS_GUARD_NONINTERACTIVE
  FS_GUARD_ALLOW       = $env:FS_GUARD_ALLOW
  FS_GUARD_POPUP_TIMEOUT_MS = $env:FS_GUARD_POPUP_TIMEOUT_MS
}

try {
  $env:FOLDERGUARD_DATA_DIR = $dataDir
  $env:FSGUARD_HOOKS_DIR    = $isoHooks
  $env:NODE_OPTIONS         = "--import `"file:///$((Join-Path $isoHooks 'node-guard.mjs') -replace '\\', '/')`""
  $env:PYTHONPATH           = (Join-Path $isoHooks 'python')
  $env:BASH_ENV             = To-Posix (Join-Path $isoHooks 'fs-guard.sh')
  $env:TEMP                 = $fakeTmp
  $env:TMP                  = $fakeTmp
  $env:TMPDIR               = $fakeTmp
  Remove-Item Env:FS_GUARD_ALLOW -ErrorAction SilentlyContinue
  $env:FS_GUARD_NONINTERACTIVE = '1'

  Push-Location $cwdDir
  try {
    # 2a. Hard block (protected + also in trusted.json -> HARD_BLOCK wins)
    $out = node -e "const fs=require('fs'); try{fs.rmSync(process.argv[1],{recursive:true,force:true}); process.exit(2);}catch(e){process.exit(0);}" $protDir
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $protDir)) "Node HARD_BLOCK failed"

    # 2b. Temp auto allow
    $tmpSub = Join-Path $fakeTmp 't1'
    New-Item -ItemType Directory -Force -Path $tmpSub | Out-Null
    node -e "const fs=require('fs'); fs.rmSync(process.argv[1],{recursive:true,force:true});" $tmpSub
    Assert-True (-not (Test-Path $tmpSub)) "Node temp AUTO_ALLOW failed"

    # 2c. Trust allow (strictly inside trustedDir) across all 3 hooks
    $trNode = Join-Path $trustDir 's_node'
    $trPy   = Join-Path $trustDir 's_py'
    $trBash = Join-Path $trustDir 's_bash'
    New-Item -ItemType Directory -Force -Path $trNode, $trPy, $trBash | Out-Null

    node -e "const fs=require('fs'); fs.rmSync(process.argv[1],{recursive:true,force:true});" $trNode
    Assert-True (-not (Test-Path $trNode)) "Node TRUST_ALLOW failed"

    if ($pyCmd) {
      python -c "import shutil,sys; shutil.rmtree(sys.argv[1])" $trPy
      Assert-True (-not (Test-Path $trPy)) "Python TRUST_ALLOW failed"
    }
    if ($bashExe) {
      & $bashExe -c "rm -rf '$(To-Posix $trBash)'"
      Assert-True ($LASTEXITCODE -eq 0 -and -not (Test-Path $trBash)) "Bash TRUST_ALLOW failed"
    }

    # 2d. Trusted dir itself must NOT auto-allow
    $null = node -e "const fs=require('fs'); try{fs.rmSync(process.argv[1],{recursive:true,force:true}); process.exit(2);}catch(e){process.exit(0);}" $trustDir
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $trustDir)) "Trusted self must be blocked"

    # 2e. cwd\dist allowed vs other\dist blocked
    $cwdDist = Join-Path $cwdDir 'dist'
    $othDist = Join-Path $otherDir 'dist'
    New-Item -ItemType Directory -Force -Path $cwdDist, $othDist | Out-Null
    node -e "const fs=require('fs'); fs.rmSync(process.argv[1],{recursive:true,force:true});" $cwdDist
    Assert-True (-not (Test-Path $cwdDist)) "cwd\dist AUTO_ALLOW failed"

    $null = node -e "const fs=require('fs'); try{fs.rmSync(process.argv[1],{recursive:true,force:true}); process.exit(2);}catch(e){process.exit(0);}" $othDist
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $othDist)) "other\dist should be blocked"

    # 2f. Malformed trusted.json must not crash or block
    [System.IO.File]::WriteAllText((Join-Path $dataDir 'trusted.json'), '{bad json', $utf8Bom)
    $null = node -e "const fs=require('fs'); try{fs.rmSync(process.argv[1],{recursive:true,force:true}); process.exit(2);}catch(e){process.exit(0);}" $othDist
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $othDist)) "Malformed trusted.json handling failed"

    # 2g. Popup timeout via popup.ps1
    Remove-Item Env:FS_GUARD_NONINTERACTIVE -ErrorAction SilentlyContinue
    $env:FS_GUARD_POPUP_TIMEOUT_MS = '1500'
    $popDir = Join-Path $otherDir 'pop_test'
    New-Item -ItemType Directory -Force -Path $popDir | Out-Null
    $null = node -e "const fs=require('fs'); try{fs.rmSync(process.argv[1],{recursive:true,force:true}); process.exit(2);}catch(e){process.exit(0);}" $popDir
    Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path $popDir)) "Popup timeout deny failed"

    # 2h. Isolated fs-guard.ps1 trust/untrust batch CLI
    [System.IO.File]::WriteAllText((Join-Path $dataDir 'trusted.json'), '[]', $utf8Bom)
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fgDir 'fs-guard.ps1') trust $trustDir $otherDir | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "fs-guard batch trust failed"
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $fgDir 'fs-guard.ps1') untrust $otherDir | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "fs-guard untrust failed"
    $tJson = [System.IO.File]::ReadAllText((Join-Path $dataDir 'trusted.json')) | ConvertFrom-Json
    Assert-True ($tJson.Count -eq 2) "trusted.json count mismatch"

    # 2i. Verify audit.log entries exist
    $auditFile = Join-Path $isoHooks 'audit.log'
    Assert-True (Test-Path -LiteralPath $auditFile) "audit.log not created"
    $auditContent = [System.IO.File]::ReadAllText($auditFile)
    Assert-True ($auditContent -match 'decision=TRUST_ALLOW') "audit.log missing TRUST_ALLOW"
    Assert-True ($auditContent -match 'decision=HARD_BLOCK') "audit.log missing HARD_BLOCK"
    Assert-True ($auditContent -match 'decision=POPUP_DENY') "audit.log missing POPUP_DENY"
  } finally {
    Pop-Location
  }

  Write-Host "ALL CLASSIFICATION & CLI TESTS PASSED."
} finally {
  foreach ($k in $origEnv.Keys) {
    if ($null -ne $origEnv[$k]) {
      [Environment]::SetEnvironmentVariable($k, $origEnv[$k], 'Process')
    } else {
      Remove-Item "Env:$k" -ErrorAction SilentlyContinue
    }
  }
  Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
