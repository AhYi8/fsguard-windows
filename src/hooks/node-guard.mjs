import fs from 'node:fs'
import fsPromises from 'node:fs/promises'
import os from 'node:os'
import path from 'node:path'
import { execFileSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { syncBuiltinESMExports } from 'node:module'

const IS_WIN = process.platform === 'win32'
const SELF_DIR = path.dirname(fileURLToPath(import.meta.url))
const HOOKS_DIR = process.env.FSGUARD_HOOKS_DIR || SELF_DIR
const DATA_DIR = process.env.FOLDERGUARD_DATA_DIR || path.resolve(SELF_DIR, '..', 'FolderGuard')

const FOLDER_GUARD_CONFIG = path.join(DATA_DIR, 'paths.json')
const FOLDER_GUARD_TRUSTED = path.join(DATA_DIR, 'trusted.json')
const POPUP_SCRIPT_PATH = path.join(HOOKS_DIR, 'popup.ps1')
const AUDIT_LOG_PATH = path.join(HOOKS_DIR, 'audit.log')
const AUDIT_LOG_MAX_BYTES = 5 * 1024 * 1024

const SAFE_CACHE_NAMES = new Set([
  'node_modules', '.next', '.nuxt', '.turbo', '.vite', '.cache',
  'dist', 'build', 'coverage', '__pycache__', '.pytest_cache',
  'tmp', '.tmp', '.parcel-cache', '.rollup.cache',
  'target', 'out', 'bin', 'obj', '.gradle',
])

function getPopupTimeoutMs() {
  const raw = process.env.FS_GUARD_POPUP_TIMEOUT_MS
  if (!raw) return 60000
  const n = Number(raw)
  if (!Number.isFinite(n) || n <= 0) return 60000
  return Math.max(500, Math.min(300000, Math.floor(n)))
}

function norm(p) {
  let resolved = path.resolve(String(p))
  try { resolved = fs.realpathSync.native(resolved) } catch {}
  const root = path.parse(resolved).root
  const trimmed = resolved.length > root.length ? resolved.replace(/[\\/]+$/, '') : resolved
  return IS_WIN ? trimmed.toLowerCase() : trimmed
}

function isFsRoot(p) {
  const resolved = path.resolve(String(p))
  const root = path.parse(resolved).root
  return norm(resolved) === norm(root)
}

function isAncestorOrSame(ancestor, descendant) {
  const rel = path.relative(norm(ancestor), norm(descendant))
  return rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel))
}

function isStrictlyInside(parentDir, childPath) {
  const rel = path.relative(norm(parentDir), norm(childPath))
  return rel !== '' && !rel.startsWith('..') && !path.isAbsolute(rel)
}

function getFolderGuardPaths() {
  try {
    if (!fs.existsSync(FOLDER_GUARD_CONFIG)) return []
    const raw = fs.readFileSync(FOLDER_GUARD_CONFIG, 'utf8').replace(/^\uFEFF/, '')
    const parsed = JSON.parse(raw)
    if (!Array.isArray(parsed)) return []
    return parsed.filter(x => x && x.enabled === true && x.path).map(x => String(x.path))
  } catch {
    return []
  }
}

function checkHardBlock(rawPath) {
  const raw = String(rawPath ?? '').trim()
  if (!raw) return '空路径'
  if (raw === '/' || raw === '\\') return `禁止递归删除根目录 (${raw})`

  const resolved = path.resolve(raw)
  if (isFsRoot(resolved)) return `禁止递归删除磁盘/系统根目录: ${resolved}`

  const home = os.homedir()
  const tmp = os.tmpdir()
  const protectedDirs = [
    home,
    tmp,
    path.dirname(home),
    ...(IS_WIN ? [
      process.env.SystemRoot || 'C:\\Windows',
      process.env.ProgramFiles || 'C:\\Program Files',
      process.env['ProgramFiles(x86)'] || 'C:\\Program Files (x86)',
      process.env.ProgramData || 'C:\\ProgramData',
    ] : ['/bin', '/boot', '/dev', '/etc', '/home', '/lib', '/opt', '/root', '/sbin', '/usr', '/var', '/Users', '/System']),
  ]

  for (const d of protectedDirs) {
    if (d && norm(resolved) === norm(d)) {
      return `禁止递归删除受保护目录: ${resolved}`
    }
  }

  if (isAncestorOrSame(resolved, home) || isAncestorOrSame(resolved, tmp) || isAncestorOrSame(resolved, process.cwd())) {
    return `禁止递归删除包含系统/用户/工作目录的祖先路径: ${resolved}`
  }

  for (const fg of getFolderGuardPaths()) {
    if (isAncestorOrSame(resolved, fg)) {
      return `禁止递归删除 FolderGuard 受保护目录或其祖先路径: ${resolved}`
    }
  }

  return null
}

function getTrustedPaths() {
  try {
    if (!fs.existsSync(FOLDER_GUARD_TRUSTED)) return []
    const raw = fs.readFileSync(FOLDER_GUARD_TRUSTED, 'utf8').replace(/^\uFEFF/, '')
    const parsed = JSON.parse(raw)
    if (!Array.isArray(parsed)) return []
    return parsed.filter(x => x && x.enabled === true && x.path).map(x => String(x.path))
  } catch {
    return []
  }
}

function classifyAutoAllow(resolved) {
  if (isStrictlyInside(os.tmpdir(), resolved)) return 'AUTO_ALLOW'
  for (const tp of getTrustedPaths()) {
    if (isStrictlyInside(tp, resolved)) return 'TRUST_ALLOW'
  }
  const base = path.basename(resolved).toLowerCase()
  if (SAFE_CACHE_NAMES.has(base) && isStrictlyInside(process.cwd(), resolved)) return 'AUTO_ALLOW'
  return null
}

function sanitizeLogField(val) {
  return String(val ?? '').replace(/[\r\n]+/g, ' ').replace(/"/g, '\\"')
}

function writeAuditLog(decision, targetPath) {
  try {
    try {
      const st = fs.statSync(AUDIT_LOG_PATH)
      if (st.size > AUDIT_LOG_MAX_BYTES) {
        fs.renameSync(AUDIT_LOG_PATH, `${AUDIT_LOG_PATH}.1`)
      }
    } catch {}
    const line = `${new Date().toISOString()} hook=node pid=${process.pid} decision=${decision} target="${sanitizeLogField(targetPath)}" cwd="${sanitizeLogField(process.cwd())}"\n`
    fs.appendFileSync(AUDIT_LOG_PATH, line, 'utf8')
  } catch {}
}

function promptConfirmSync(resolved) {
  if (process.env.FS_GUARD_ALLOW === '1') return { allowed: true, decision: 'ALLOW_ENV' }
  if (process.env.FS_GUARD_NONINTERACTIVE === '1' || !IS_WIN) return { allowed: false, decision: 'NONINTERACTIVE_DENY' }

  const timeoutMs = getPopupTimeoutMs()
  const msg = [
    '检测到 Node.js 递归删除操作！',
    '',
    `目标路径: ${resolved}`,
    `工作目录: ${process.cwd()}`,
    `进程 PID: ${process.pid}`,
    '',
    `是否确认允许永久删除？（${Math.round(timeoutMs / 1000)}秒无操作自动拒绝）`,
  ].join('\n')

  const msgB64 = Buffer.from(msg, 'utf8').toString('base64')
  try {
    execFileSync(
      'powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        POPUP_SCRIPT_PATH,
        '-MessageBase64',
        msgB64,
        '-TimeoutMs',
        String(timeoutMs),
      ],
      {
        stdio: 'ignore',
        timeout: timeoutMs + 10000,
      },
    )
    return { allowed: true, decision: 'POPUP_ALLOW' }
  } catch {
    return { allowed: false, decision: 'POPUP_DENY' }
  }
}

function enforceGuard(rawPath, options) {
  if (!options || !options.recursive) return
  const resolved = path.resolve(String(rawPath))
  const hardErr = checkHardBlock(rawPath)
  if (hardErr) {
    writeAuditLog('HARD_BLOCK', resolved)
    const err = new Error(`[FsGuard] ${hardErr}`)
    err.code = 'EPERM'
    throw err
  }
  const autoDecision = classifyAutoAllow(resolved)
  if (autoDecision) {
    writeAuditLog(autoDecision, resolved)
    return
  }
  const res = promptConfirmSync(resolved)
  writeAuditLog(res.decision, resolved)
  if (!res.allowed) {
    const err = new Error(`[FsGuard] 递归删除已被拦截或用户取消: ${resolved}`)
    err.code = 'EPERM'
    throw err
  }
}

try {
  const origRmSync = fs.rmSync.bind(fs)
  const origRm = fs.rm.bind(fs)
  const origPromisesRm = fsPromises.rm.bind(fsPromises)

  fs.rmSync = function guardedRmSync(targetPath, options) {
    enforceGuard(targetPath, options)
    return origRmSync(targetPath, options)
  }

  fs.rm = function guardedRm(targetPath, options, callback) {
    let opts = options
    let cb = callback
    if (typeof options === 'function') {
      cb = options
      opts = undefined
    }
    try {
      enforceGuard(targetPath, opts)
    } catch (err) {
      if (typeof cb === 'function') {
        queueMicrotask(() => cb(err))
        return
      }
      throw err
    }
    return origRm(targetPath, opts, cb)
  }

  fsPromises.rm = async function guardedPromisesRm(targetPath, options) {
    enforceGuard(targetPath, options)
    return origPromisesRm(targetPath, options)
  }

  syncBuiltinESMExports()
} catch {
  // Never break Node startup
}
