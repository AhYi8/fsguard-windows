# 威胁模型与已知绕过 (Threat Model & Known Bypasses)

## 1. 定位与保护目标

FsGuard 旨在降低 Windows 开发环境中**非恶意误删**（例如路径拼接/解析 bug、工作目录偏移、AI Coding Agent 执行错误清理脚本）造成的损失。它**不是**权限隔离或强制访问控制（MAC）沙箱。

## 2. 防护层级与分类优先级

三端运行时钩子（Node.js / Python / Git Bash）严格按以下顺序判定：

1. **硬拦截 (`HARD_BLOCK`)**
   - 磁盘根目录（`/`、`\`、`C:\` 等）
   - 用户主目录（`~` / `USERPROFILE`）及其父目录
   - 系统关键目录（`SystemRoot`、`ProgramFiles`、`ProgramFiles(x86)`、`ProgramData`、`tmpdir`）
   - `cwd` / `home` / `tmp` 的祖先路径
   - `paths.json` 中所有 `enabled=true` 的受保护目录及其祖先路径
   - **不可覆盖**：即使同时加入 `trusted.json` 或传入缓存目录名，仍触发硬拦截；即使在 `FS_GUARD_ALLOW=1` 下也不会跳过硬拦截。
2. **临时目录放行 (`AUTO_ALLOW`)**
   - 严格位于系统临时目录之内（`realpath` 归一化后判定）。
3. **信任区放行 (`TRUST_ALLOW`)**
   - 严格位于 `trusted.json` 中某个 `enabled=true` 目录之内；信任目录本身不放行。
4. **工作目录缓存名放行 (`AUTO_ALLOW`)**
   - 严格位于当前工作目录 `cwd` 之内，且目录名为常见缓存/产物名（`node_modules`、`dist`、`build`、`target`、`out`、`bin`、`obj`、`.gradle`、`__pycache__` 等）。
5. **交互确认 / 非交互拒绝**
   - 调用 `popup.ps1` 弹出置顶确认框（默认 60 秒超时自动拒绝）；
   - 设置 `FS_GUARD_NONINTERACTIVE=1` 时直接拒绝（`NONINTERACTIVE_DENY`）。

## 3. 已知绕过清单

| 绕过方式 | 原因 | 缓解建议 |
| --- | --- | --- |
| `cmd.exe` `rd /s /q` | `cmd.exe` 内置命令不走脚本钩子 | 依赖 FolderGuard 句柄锁 + VSS 快照 |
| WSL (`wsl.exe`) | Linux 子系统直接通过 9P/DrvFs 操作宿主机文件 | 在 WSL 内单独配置防护或限制自动挂载写权限 |
| `python -I` | 隔离模式禁止加载 `PYTHONPATH` 与 `sitecustomize.py` | 依赖 FolderGuard 句柄锁 + VSS 快照 |
| 清空 `NODE_OPTIONS` / `PYTHONPATH` / `BASH_ENV` | 子进程显式重置环境变量 | 依赖 FolderGuard 句柄锁 + VSS 快照 |
| `command rm -rf` / `/usr/bin/rm -rf` | 绕过 Bash `rm()` 函数覆盖 | 依赖 FolderGuard 句柄锁 + VSS 快照 |
| `FS_GUARD_ALLOW=1` | 显式确认跳过弹窗的逃生开关 | 审计日志记录 `ALLOW_ENV` |
| PowerShell `Remove-Item -Recurse` | 当前默认不注入用户 PowerShell Profile | 依赖 FolderGuard 句柄锁 + VSS 快照 |
| 直接调用 Win32 `DeleteFileW` / `RemoveDirectoryW` | 绕过脚本层钩子 | 受 FolderGuard 句柄锁（无 `FileShare.Delete`）阻挡 |

## 4. 手动验证清单（Explorer 框选与交互）

1. 在文件资源管理器中框选 **3 个测试文件夹**，右键打开菜单，确认出现 `FolderGuard 防删保护` 子菜单且包含 01~05 五个动作。
2. 点击 `启用防删保护 (锁定)`：确认 3 个文件夹均变为锁定状态（出现锁形角标），且只弹出 **1 个**汇总提示框（`成功 3 项，失败 0 项`）。
3. 点击 `取消防删保护 (解锁)`：确认 3 个文件夹解锁。
4. 右键单个测试文件夹点击 `信任此文件夹（免递归删除警告）`：通过 Node/Python/Git Bash 删除其子目录应无弹窗直接成功，且 `audit.log` 记录 `decision=TRUST_ALLOW`；删除该信任目录本身仍触发弹窗拦截。
5. **Explorer 限制说明**：Windows 资源管理器对多选右键动词存在约 **15 项**的默认上限，超过该数量时系统可能不再批量下发右键动作，建议改用 `fs-guard` CLI 批量命令。
