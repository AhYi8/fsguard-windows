try:
    import base64
    import datetime
    import importlib.util
    import json
    import os
    import shutil
    import subprocess
    import sys
    import tempfile

    if not getattr(sys, "_fs_guard_loaded", False):
        sys._fs_guard_loaded = True

        _SELF_DIR = os.path.dirname(os.path.abspath(__file__))
        _HOOKS_DIR = os.environ.get("FSGUARD_HOOKS_DIR") or os.path.dirname(_SELF_DIR)
        _DATA_DIR = os.environ.get("FOLDERGUARD_DATA_DIR") or os.path.join(os.path.dirname(_HOOKS_DIR), "FolderGuard")

        _FOLDER_GUARD_CONFIG = os.path.join(_DATA_DIR, "paths.json")
        _FOLDER_GUARD_TRUSTED = os.path.join(_DATA_DIR, "trusted.json")
        _POPUP_SCRIPT_PATH = os.path.join(_HOOKS_DIR, "popup.ps1")
        _FSGUARD_SCRIPT_PATH = os.path.join(_DATA_DIR, "fs-guard.ps1")
        _AUDIT_LOG_PATH = os.path.join(_HOOKS_DIR, "audit.log")
        _AUDIT_LOG_MAX_BYTES = 5 * 1024 * 1024

        _SAFE_CACHE_NAMES = {
            "node_modules", ".next", ".nuxt", ".turbo", ".vite", ".cache",
            "dist", "build", "coverage", "__pycache__", ".pytest_cache",
            "tmp", ".tmp", ".parcel-cache", ".rollup.cache",
            "target", "out", "bin", "obj", ".gradle",
        }

        def _get_popup_timeout_ms() -> int:
            raw = os.environ.get("FS_GUARD_POPUP_TIMEOUT_MS", "").strip()
            if not raw:
                return 60000
            try:
                val = int(float(raw))
            except Exception:
                return 60000
            if val <= 0:
                return 60000
            return max(500, min(300000, val))

        def _norm(p: str) -> str:
            resolved = os.path.realpath(os.path.abspath(os.fspath(p)))
            drive, tail = os.path.splitdrive(resolved)
            root = drive + os.sep if drive else os.sep
            if len(resolved) > len(root):
                resolved = resolved.rstrip("\\/")
            return os.path.normcase(resolved)

        def _is_fs_root(p: str) -> bool:
            resolved = os.path.abspath(os.fspath(p))
            drive, tail = os.path.splitdrive(resolved)
            return tail in ("", "\\", "/")

        def _is_ancestor_or_same(ancestor: str, descendant: str) -> bool:
            try:
                rel = os.path.relpath(_norm(descendant), _norm(ancestor))
                return rel == "." or (not rel.startswith("..") and not os.path.isabs(rel))
            except ValueError:
                return False

        def _is_strictly_inside(parent_dir: str, child_path: str) -> bool:
            try:
                rel = os.path.relpath(_norm(child_path), _norm(parent_dir))
                return rel != "." and not rel.startswith("..") and not os.path.isabs(rel)
            except ValueError:
                return False

        def _get_folder_guard_paths():
            try:
                if not os.path.exists(_FOLDER_GUARD_CONFIG):
                    return []
                with open(_FOLDER_GUARD_CONFIG, "r", encoding="utf-8-sig") as f:
                    data = json.load(f)
                if not isinstance(data, list):
                    return []
                return [x["path"] for x in data if isinstance(x, dict) and x.get("enabled") is True and x.get("path")]
            except Exception:
                return []

        def _check_hard_block(raw_path):
            raw = os.fspath(raw_path).strip()
            if not raw:
                return "空路径"
            if raw in ("/", "\\"):
                return f"禁止递归删除根目录 ({raw})"

            resolved = os.path.abspath(raw)
            if _is_fs_root(resolved):
                return f"禁止递归删除磁盘/系统根目录: {resolved}"

            home = os.path.expanduser("~")
            tmp = tempfile.gettempdir()
            protected = [
                home,
                tmp,
                os.path.dirname(home),
                os.environ.get("SystemRoot", r"C:\Windows"),
                os.environ.get("ProgramFiles", r"C:\Program Files"),
                os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"),
                os.environ.get("ProgramData", r"C:\ProgramData"),
            ]
            for d in protected:
                if d and _norm(resolved) == _norm(d):
                    return f"禁止递归删除受保护目录: {resolved}"

            if (
                _is_ancestor_or_same(resolved, home)
                or _is_ancestor_or_same(resolved, tmp)
                or _is_ancestor_or_same(resolved, os.getcwd())
            ):
                return f"禁止递归删除包含系统/用户/工作目录的祖先路径: {resolved}"

            for fg in _get_folder_guard_paths():
                if _is_ancestor_or_same(resolved, fg):
                    return f"禁止递归删除 FolderGuard 受保护目录或其祖先路径: {resolved}"

            return None

        def _get_trusted_paths():
            try:
                if not os.path.exists(_FOLDER_GUARD_TRUSTED):
                    return []
                with open(_FOLDER_GUARD_TRUSTED, "r", encoding="utf-8-sig") as f:
                    data = json.load(f)
                if not isinstance(data, list):
                    return []
                return [x["path"] for x in data if isinstance(x, dict) and x.get("enabled") is True and x.get("path")]
            except Exception:
                return []

        def _classify_auto_allow(resolved: str):
            if _is_strictly_inside(tempfile.gettempdir(), resolved):
                return "AUTO_ALLOW"
            for tp in _get_trusted_paths():
                if _is_strictly_inside(tp, resolved):
                    return "TRUST_ALLOW"
            base = os.path.basename(resolved).lower()
            if (base in _SAFE_CACHE_NAMES) and _is_strictly_inside(os.getcwd(), resolved):
                return "AUTO_ALLOW"
            return None

        def _sanitize_log_field(val: str) -> str:
            return str(val).replace("\r", " ").replace("\n", " ").replace('"', '\\"')

        def _write_audit_log(decision: str, target_path: str) -> None:
            try:
                try:
                    if os.path.getsize(_AUDIT_LOG_PATH) > _AUDIT_LOG_MAX_BYTES:
                        os.replace(_AUDIT_LOG_PATH, _AUDIT_LOG_PATH + ".1")
                except Exception:
                    pass
                ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
                line = (
                    f'{ts} hook=python pid={os.getpid()} decision={decision} '
                    f'target="{_sanitize_log_field(target_path)}" '
                    f'cwd="{_sanitize_log_field(os.getcwd())}"\n'
                )
                with open(_AUDIT_LOG_PATH, "a", encoding="utf-8") as fh:
                    fh.write(line)
            except Exception:
                pass

        def _acquire_dir_anchor(anchor_path: str):
            if not anchor_path or os.name != "nt":
                return None
            try:
                import ctypes
                from ctypes import wintypes
                k32 = ctypes.windll.kernel32
                k32.CreateFileW.argtypes = [
                    wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
                    wintypes.LPVOID, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE,
                ]
                k32.CreateFileW.restype = wintypes.HANDLE
                k32.CloseHandle.argtypes = [wintypes.HANDLE]
                k32.CloseHandle.restype = wintypes.BOOL
                h = k32.CreateFileW(anchor_path, 0x80000000, 3, None, 3, 0x02000000, None)
                invalid = wintypes.HANDLE(-1).value
                if h and h != invalid:
                    return h
            except Exception:
                pass
            return None

        def _release_dir_anchor(handle) -> None:
            if not handle or os.name != "nt":
                return
            try:
                import ctypes
                ctypes.windll.kernel32.CloseHandle(handle)
            except Exception:
                pass

        def _confirm_popup(resolved: str):
            if os.environ.get("FS_GUARD_ALLOW") == "1":
                return True, "ALLOW_ENV", ""
            if os.environ.get("FS_GUARD_NONINTERACTIVE") == "1":
                return False, "NONINTERACTIVE_DENY", ""
            timeout_ms = _get_popup_timeout_ms()
            msg = (
                "检测到 Python shutil.rmtree 递归删除操作！\n\n"
                f"目标路径: {resolved}\n"
                f"工作目录: {os.getcwd()}\n"
                f"进程 PID: {os.getpid()}\n\n"
                f"是否确认允许永久删除？（{round(timeout_ms / 1000)}秒无操作自动拒绝）"
            )
            msg_b64 = base64.b64encode(msg.encode("utf-8")).decode("ascii")
            try:
                proc = subprocess.run(
                    [
                        "powershell.exe",
                        "-NoProfile",
                        "-NonInteractive",
                        "-WindowStyle",
                        "Hidden",
                        "-ExecutionPolicy",
                        "Bypass",
                        "-File",
                        _POPUP_SCRIPT_PATH,
                        "-MessageBase64",
                        msg_b64,
                        "-TimeoutMs",
                        str(timeout_ms),
                        "-TargetPath",
                        resolved,
                        "-FsGuardScript",
                        _FSGUARD_SCRIPT_PATH,
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=(timeout_ms + 10000) / 1000.0,
                )
                if proc.returncode == 0:
                    anchor_path = ""
                    for line in (proc.stdout or "").splitlines():
                        if line.startswith("FSGUARD_POPUP_RESULT:"):
                            try:
                                parsed = json.loads(line[len("FSGUARD_POPUP_RESULT:"):])
                                if isinstance(parsed, dict) and parsed.get("anchorPath"):
                                    anchor_path = str(parsed["anchorPath"])
                            except Exception:
                                pass
                    return True, "POPUP_ALLOW", anchor_path
                return False, "POPUP_DENY", ""
            except Exception:
                return False, "POPUP_DENY", ""

        if not getattr(shutil.rmtree, "_fs_guard_patched", False):
            _orig_rmtree = shutil.rmtree

            def _guarded_rmtree(path, *args, **kwargs):
                resolved = os.path.abspath(os.fspath(path))
                hard_err = _check_hard_block(path)
                if hard_err:
                    _write_audit_log("HARD_BLOCK", resolved)
                    raise PermissionError(f"[FsGuard] {hard_err}")
                auto_decision = _classify_auto_allow(resolved)
                anchor_handle = None
                if auto_decision:
                    _write_audit_log(auto_decision, resolved)
                else:
                    allowed, decision, anchor_path = _confirm_popup(resolved)
                    _write_audit_log(decision, resolved)
                    if not allowed:
                        raise PermissionError(f"[FsGuard] 递归删除已被拦截或用户取消: {resolved}")
                    anchor_handle = _acquire_dir_anchor(anchor_path)
                try:
                    return _orig_rmtree(path, *args, **kwargs)
                finally:
                    _release_dir_anchor(anchor_handle)

            _guarded_rmtree._fs_guard_patched = True
            shutil.rmtree = _guarded_rmtree

        if not getattr(sys, "_fs_guard_chaining", False):
            sys._fs_guard_chaining = True
            try:
                _self_real = os.path.normcase(os.path.realpath(__file__))
                _seen = {_self_real}
                for _entry in list(sys.path):
                    _dir = _entry if _entry else os.getcwd()
                    _cand = os.path.join(_dir, "sitecustomize.py")
                    if os.path.isfile(_cand):
                        _cand_real = os.path.normcase(os.path.realpath(_cand))
                        if _cand_real not in _seen:
                            _seen.add(_cand_real)
                            try:
                                with open(_cand, "r", encoding="utf-8-sig") as _cf:
                                    _head = _cf.read(512)
                                if "# FsGuard-Shim" in _head:
                                    continue
                                _spec = importlib.util.spec_from_file_location("_fs_guard_chained_sitecustomize", _cand)
                                if _spec and _spec.loader:
                                    _mod = importlib.util.module_from_spec(_spec)
                                    _spec.loader.exec_module(_mod)
                            except Exception as _ce:
                                sys.stderr.write(f"[FsGuard] 链式加载 {_cand} 失败: {_ce}\n")
            finally:
                sys._fs_guard_chaining = False
except Exception as _fg_err:
    try:
        import sys as _sys
        if not getattr(_sys, "_fs_guard_warned", False):
            _sys._fs_guard_warned = True
            _sys.stderr.write(f"[FsGuard] sitecustomize 初始化异常（已跳过防护）: {_fg_err}\n")
    except Exception:
        pass
