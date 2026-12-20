# FsGuard: protect against catastrophic recursive rm in Git Bash
if [ "${__FS_GUARD_SH_LOADED:-0}" = "1" ] && declare -F rm >/dev/null 2>&1; then
  return 0 2>/dev/null || exit 0
fi
__FS_GUARD_SH_LOADED=1

_FS_GUARD_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
_FS_GUARD_HOOKS_DIR="${FSGUARD_HOOKS_DIR:-$_FS_GUARD_SELF_DIR}"
_FS_GUARD_DATA_DIR="${FOLDERGUARD_DATA_DIR:-$(cd "$_FS_GUARD_SELF_DIR/../FolderGuard" 2>/dev/null && pwd || printf '%s' "$_FS_GUARD_SELF_DIR/../FolderGuard")}"

_fs_guard_audit_log() {
  local decision="$1"
  local target_path="$2"
  (
    local log_file="${_FS_GUARD_HOOKS_DIR}/audit.log"
    local rot_file="${_FS_GUARD_HOOKS_DIR}/audit.log.1"
    if [ -f "$log_file" ]; then
      local sz
      sz="$(stat -c%s "$log_file" 2>/dev/null || echo 0)"
      if [ "${sz:-0}" -gt 5242880 ] 2>/dev/null; then
        mv -f "$log_file" "$rot_file" 2>/dev/null || true
      fi
    fi
    local ts t_clean c_clean
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')"
    t_clean="${target_path//$'\r'/ }"
    t_clean="${t_clean//$'\n'/ }"
    t_clean="${t_clean//\"/\\\"}"
    c_clean="${PWD//$'\r'/ }"
    c_clean="${c_clean//$'\n'/ }"
    c_clean="${c_clean//\"/\\\"}"
    printf '%s hook=bash pid=%s decision=%s target="%s" cwd="%s"\n' "$ts" "$$" "$decision" "$t_clean" "$c_clean" >> "$log_file"
  ) 2>/dev/null || true
}

_fs_guard_popup_timeout_ms() {
  local raw="${FS_GUARD_POPUP_TIMEOUT_MS:-}"
  if [[ "$raw" =~ ^[0-9]+$ ]] && [ "$raw" -gt 0 ]; then
    if [ "$raw" -lt 500 ]; then echo 500
    elif [ "$raw" -gt 300000 ]; then echo 300000
    else echo "$raw"
    fi
  else
    echo 60000
  fi
}

_fs_guard_classify_target() {
  local win_path="$1"
  local tmp_win="$2"
  local data_win
  data_win="$(cygpath -w "$_FS_GUARD_DATA_DIR" 2>/dev/null || printf '%s' "$_FS_GUARD_DATA_DIR")"
  if ! command -v node >/dev/null 2>&1; then
    echo "[FsGuard] 未找到 node，无法校验 FolderGuard 受保护目录，已安全拦截递归删除: $win_path" >&2
    return 1
  fi

  NODE_OPTIONS="" node -e '
    const fs = require("fs"), os = require("os"), path = require("path");
    const raw = process.argv[1] || "";
    const extraTmp = process.argv[2] || "";
    const dataDir = process.argv[3] || "";
    const norm = (p) => {
      let r = path.resolve(String(p));
      try { r = fs.realpathSync.native(r); } catch {}
      const rt = path.parse(r).root;
      const trimmed = r.length > rt.length ? r.replace(/[\\/]+$/, "") : r;
      return trimmed.toLowerCase();
    };
    const isFsRoot = (p) => norm(path.resolve(p)) === norm(path.parse(path.resolve(p)).root);
    const isAncestorOrSame = (a, d) => {
      const rel = path.relative(norm(a), norm(d));
      return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
    };
    const isStrictlyInside = (p, c) => {
      const rel = path.relative(norm(p), norm(c));
      return rel !== "" && !rel.startsWith("..") && !path.isAbsolute(rel);
    };

    const trimmed = raw.trim();
    if (!trimmed) { console.error("[FsGuard] 空路径"); process.exit(1); }
    if (trimmed === "/" || trimmed === "\\") { console.error("[FsGuard] 禁止递归删除根目录: " + raw); process.exit(1); }

    const resolved = path.resolve(trimmed);
    if (isFsRoot(resolved)) { console.error("[FsGuard] 禁止递归删除磁盘/系统根目录: " + resolved); process.exit(1); }

    const home = os.homedir();
    const tmp = os.tmpdir();
    const protectedDirs = [
      home, tmp, extraTmp, path.dirname(home),
      process.env.SystemRoot || "C:\\Windows",
      process.env.ProgramFiles || "C:\\Program Files",
      process.env["ProgramFiles(x86)"] || "C:\\Program Files (x86)",
      process.env.ProgramData || "C:\\ProgramData",
    ].filter(Boolean);

    for (const d of protectedDirs) {
      if (norm(resolved) === norm(d)) {
        console.error("[FsGuard] 禁止递归删除受保护目录: " + resolved);
        process.exit(1);
      }
    }

    if (isAncestorOrSame(resolved, home) || isAncestorOrSame(resolved, tmp) || (extraTmp && isAncestorOrSame(resolved, extraTmp)) || isAncestorOrSame(resolved, process.cwd())) {
      console.error("[FsGuard] 禁止递归删除包含系统/用户/工作目录的祖先路径: " + resolved);
      process.exit(1);
    }

    const cfgPath = path.join(dataDir, "paths.json");
    if (fs.existsSync(cfgPath)) {
      const list = JSON.parse(fs.readFileSync(cfgPath, "utf8").replace(/^\uFEFF/, ""));
      if (!Array.isArray(list)) {
        console.error("[FsGuard] paths.json 格式异常，已安全拦截");
        process.exit(1);
      }
      for (const x of list) {
        if (!x || x.enabled !== true || !x.path) continue;
        if (isAncestorOrSame(resolved, String(x.path))) {
          console.error("[FsGuard] 禁止递归删除 FolderGuard 受保护目录或其祖先路径: " + resolved);
          process.exit(1);
        }
      }
    }

    if (isStrictlyInside(tmp, resolved) || (extraTmp && isStrictlyInside(extraTmp, resolved))) {
      process.exit(0);
    }

    const trustedPath = path.join(dataDir, "trusted.json");
    try {
      if (fs.existsSync(trustedPath)) {
        const tList = JSON.parse(fs.readFileSync(trustedPath, "utf8").replace(/^\uFEFF/, ""));
        if (Array.isArray(tList)) {
          for (const x of tList) {
            if (!x || x.enabled !== true || !x.path) continue;
            if (isStrictlyInside(String(x.path), resolved)) {
              process.exit(3);
            }
          }
        }
      }
    } catch {}

    const SAFE = new Set([
      "node_modules", ".next", ".nuxt", ".turbo", ".vite", ".cache",
      "dist", "build", "coverage", "__pycache__", ".pytest_cache",
      "tmp", ".tmp", ".parcel-cache", ".rollup.cache",
      "target", "out", "bin", "obj", ".gradle",
    ]);
    if (SAFE.has(path.basename(resolved).toLowerCase()) && isStrictlyInside(process.cwd(), resolved)) {
      process.exit(0);
    }
    process.exit(2);
  ' "$win_path" "$tmp_win" "$data_win"
  return $?
}

rm() {
  local is_recursive=0
  local targets=()
  local end_of_opts=0

  for arg in "$@"; do
    if [ "$end_of_opts" -eq 0 ] && [ "$arg" = "--" ]; then
      end_of_opts=1
      continue
    fi
    if [ "$end_of_opts" -eq 0 ] && [[ "$arg" == -* ]]; then
      case "$arg" in
        --recursive) is_recursive=1 ;;
        -*r*|-*R*) is_recursive=1 ;;
      esac
      continue
    fi
    targets+=("$arg")
  done

  local anchor_pids=()
  local anchor_ready_files=()
  local anchor_hold_files=()

  if [ "$is_recursive" -eq 1 ]; then
    local tmp_win popup_win anchor_win fg_script_win
    tmp_win="$(cygpath -w "${TMPDIR:-${TEMP:-/tmp}}" 2>/dev/null || printf '%s' "${TMPDIR:-${TEMP:-/tmp}}")"
    popup_win="$(cygpath -w "${_FS_GUARD_HOOKS_DIR}/popup.ps1" 2>/dev/null || printf '%s' "${_FS_GUARD_HOOKS_DIR}/popup.ps1")"
    anchor_win="$(cygpath -w "${_FS_GUARD_HOOKS_DIR}/anchor-hold.ps1" 2>/dev/null || printf '%s' "${_FS_GUARD_HOOKS_DIR}/anchor-hold.ps1")"
    fg_script_win="$(cygpath -w "${_FS_GUARD_DATA_DIR}/fs-guard.ps1" 2>/dev/null || printf '%s' "${_FS_GUARD_DATA_DIR}/fs-guard.ps1")"
    for t in "${targets[@]}"; do
      if [ "$t" = "/" ] || [ "$t" = "\\" ] || [ "$t" = "/*" ] || [ "$t" = "~" ]; then
        _fs_guard_audit_log "HARD_BLOCK" "$t"
        echo "[FsGuard] 禁止递归删除根目录或主目录: $t" >&2
        return 1
      fi
      local win_path
      win_path="$(cygpath -w "$t" 2>/dev/null || printf '%s' "$t")"

      _fs_guard_classify_target "$win_path" "$tmp_win"
      local cls=$?
      if [ "$cls" -eq 0 ]; then
        _fs_guard_audit_log "AUTO_ALLOW" "$win_path"
        continue
      elif [ "$cls" -eq 3 ]; then
        _fs_guard_audit_log "TRUST_ALLOW" "$win_path"
        continue
      elif [ "$cls" -ne 2 ]; then
        _fs_guard_audit_log "HARD_BLOCK" "$win_path"
        return 1
      fi

      if [ "${FS_GUARD_ALLOW:-0}" = "1" ]; then
        _fs_guard_audit_log "ALLOW_ENV" "$win_path"
        continue
      fi
      if [ "${FS_GUARD_NONINTERACTIVE:-0}" = "1" ]; then
        _fs_guard_audit_log "NONINTERACTIVE_DENY" "$win_path"
        echo "[FsGuard] 非交互模式下已拦截递归删除: $win_path" >&2
        return 1
      fi

      local timeout_ms
      timeout_ms="$(_fs_guard_popup_timeout_ms)"
      local timeout_s_label
      timeout_s_label=$(( (timeout_ms + 500) / 1000 ))

      local msg_b64
      msg_b64="$(printf '检测到 Git Bash 递归删除操作！\n\n目标路径: %s\n工作目录: %s\n进程 PID: %s\n\n是否确认允许永久删除？（%s秒无操作自动拒绝）' "$win_path" "$PWD" "$$" "$timeout_s_label" | base64 -w0 2>/dev/null || printf '检测到 Git Bash 递归删除操作！\n\n目标路径: %s\n\n是否确认允许永久删除？' "$win_path" | base64 | tr -d '\n\r')"

      local popup_out
      popup_out="$(powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$popup_win" -MessageBase64 "$msg_b64" -TimeoutMs "$timeout_ms" -TargetPath "$win_path" -FsGuardScript "$fg_script_win" 2>/dev/null)"
      if [ $? -eq 0 ]; then
        _fs_guard_audit_log "POPUP_ALLOW" "$win_path"
        local anchor_path
        anchor_path="$(NODE_OPTIONS="" node -e '
          const lines = (process.argv[1] || "").split(/\r?\n/);
          for (const l of lines) {
            if (l.startsWith("FSGUARD_POPUP_RESULT:")) {
              try {
                const o = JSON.parse(l.slice(21));
                if (o && o.anchorPath) { process.stdout.write(String(o.anchorPath)); break; }
              } catch {}
            }
          }
        ' "$popup_out" 2>/dev/null || true)"
        if [ -n "$anchor_path" ]; then
          local ready_file ready_win hold_file hold_win
          ready_file="${TMPDIR:-${TEMP:-/tmp}}/fsguard-anchor-$$-$RANDOM.ready"
          hold_file="${TMPDIR:-${TEMP:-/tmp}}/fsguard-hold-$$-$RANDOM.lock"
          : > "$hold_file" 2>/dev/null || true
          ready_win="$(cygpath -w "$ready_file" 2>/dev/null || printf '%s' "$ready_file")"
          hold_win="$(cygpath -w "$hold_file" 2>/dev/null || printf '%s' "$hold_file")"
          powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "$anchor_win" -Path "$anchor_path" -ReadyFile "$ready_win" -HoldFile "$hold_win" </dev/null >/dev/null 2>&1 &
          local apid=$!
          anchor_pids+=("$apid")
          anchor_ready_files+=("$ready_file")
          anchor_hold_files+=("$hold_file")
          local tries=0
          while [ ! -f "$ready_file" ] && [ "$tries" -lt 300 ]; do
            sleep 0.02 2>/dev/null || break
            tries=$((tries + 1))
          done
          command rm -f "$ready_file" 2>/dev/null || true
        fi
      else
        _fs_guard_audit_log "POPUP_DENY" "$win_path"
        for hf in "${anchor_hold_files[@]}"; do command rm -f "$hf" 2>/dev/null || true; done
        for apid in "${anchor_pids[@]}"; do kill "$apid" 2>/dev/null || true; done
        for rf in "${anchor_ready_files[@]}"; do command rm -f "$rf" 2>/dev/null || true; done
        echo "[FsGuard] 递归删除已被拦截或用户取消: $win_path" >&2
        return 1
      fi
    done
  fi

  command rm "$@"
  local rc=$?
  for hf in "${anchor_hold_files[@]}"; do
    command rm -f "$hf" 2>/dev/null || true
  done
  for apid in "${anchor_pids[@]}"; do
    wait "$apid" 2>/dev/null || true
  done
  for rf in "${anchor_ready_files[@]}"; do
    command rm -f "$rf" 2>/dev/null || true
  done
  return $rc
}
