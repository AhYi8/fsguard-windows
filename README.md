# FsGuard for Windows

面向 Windows 的**防误操作 / 防 AI Agent 误删**多层防护套件（句柄锁 + 多语言递归删除拦截 + 信任区 + 卷影副本定时快照）。

> **说明**：本项目（GitHub 仓库 `fsguard-windows`）与 `linux-immutability-tools` 的 `FsGuard` 以及 WinAbility 的商业软件 `Folder Guard` **无任何关联**。内部组件与 CLI 沿用 `FolderGuard` / `fs-guard` 命名。

> **English Summary**: FsGuard for Windows is a multi-layered accidental-deletion safeguard for Windows (not a security sandbox). It combines an OS file-handle lock daemon (`FolderGuard`), runtime recursive-delete hooks for **Node.js**, **Python**, and **Git Bash**, a trusted-directory allowlist (`trusted.json`), audit logging, Explorer context-menu batch actions, and scheduled VSS snapshots. (Unrelated to `linux-immutability-tools/FsGuard` or WinAbility `Folder Guard`.)

---

## 定位与边界

- **核心定位**：防止人工误操作或 AI Coding Agent（测试脚本、CLI 工具、自动化流程）因路径解析缺陷或工作目录失误导致的灾难性递归删盘。
- **不是安全沙箱**：本套件运行在当前用户信任边界内，用于防“意外”而非防“恶意攻击”。所有已知绕过方式详见 [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md)。

## 防护架构与分类顺序

1. **FolderGuard 句柄锁守护进程 (`daemon.ps1`)**
   - 对 `paths.json` 中启用的目录/文件持有无 `FileShare.Delete` 的只读句柄，阻止 Windows 资源管理器、命令行及多数进程直接删除或重命名受保护顶层目录，并为锁定目录设置锁形角标。
   - 支持 `FileSystemWatcher` 热重载、原子文件写入与缺失目录自动补锁。
2. **三端递归删除钩子 (`node-guard.mjs` / `sitecustomize.py` / `fs-guard.sh`)**
   - 统一分类顺序：
     1. **硬拦截 (`HARD_BLOCK`)**：受保护目录及其祖先、磁盘根目录、用户主目录、系统关键目录（任何情况下不可覆盖）。
     2. **临时目录内放行 (`AUTO_ALLOW`)**：严格位于系统临时目录之内。
     3. **信任区放行 (`TRUST_ALLOW`)**：严格位于 `trusted.json` 中已启用信任目录之内（信任目录本身仍弹窗）。
     4. **工作目录缓存名放行 (`AUTO_ALLOW`)**：严格位于 `cwd` 内的常见构建/依赖缓存目录（如 `node_modules`、`dist`、`build`、`target`、`__pycache__` 等）。
     5. **弹窗确认 / 非交互拒绝**：通过独立脚本 `popup.ps1` 弹出置顶确认框（默认 60 秒超时自动拒绝）。
3. **信任文件夹与右键菜单批量操作**
   - `fs-guard trust <路径...>` / `untrust <路径...>` 管理免弹窗信任区。
   - `fs-guard add/enable/disable/remove/trust/untrust` 均支持多路径批量参数，Explorer 框选多文件夹右键通过 `menu-action.vbs` 队列聚合并只弹一次汇总框。
4. **VSS 每小时快照 (`vss-snapshot.ps1`)**
   - 通过独立 `-File` 脚本为本地固定 NTFS 卷创建 `ClientAccessible` 卷影副本快照，作为最后一道数据恢复兜底。

---

## 安装 / 卸载 / 升级

### 一键安装
双击 `installer\install.cmd`（自动触发 UAC 提权），或在管理员 PowerShell 中运行：

> **UAC 提权提示**：请使用**当前登录的本人账户**通过 UAC 提权。若在 UAC 中切换为其他管理员账户，用户级环境变量（`NODE_OPTIONS`、`PYTHONPATH`、`BASH_ENV`、`PATH`）与 `HKCU` 右键菜单会写入到该提权账户下。

```powershell
.\installer\install.ps1                          # 默认安装到 C:\ProgramData\FsGuardSuite
.\installer\install.ps1 -InstallDir D:\FsGuard   # 自定义安装目录
.\installer\install.ps1 -NoVss                   # 不注册每小时 VSS 快照任务
.\installer\install.ps1 -NoHooks                 # 仅安装 FolderGuard 句柄锁，不改语言环境变量
```

### 升级（保留已有配置）
直接再次运行 `install.cmd` 或 `install.ps1`：
- 已存在的 `paths.json` 与 `trusted.json` **不会被覆盖**；
- 环境变量与 `PATH` 仅幂等追加，不产生重复条目。

### 一键卸载
双击 `installer\uninstall.cmd`，或在管理员 PowerShell 中运行：

```powershell
.\installer\uninstall.ps1         # 默认将 paths.json / trusted.json / audit.log 备份至 %USERPROFILE%\FsGuard-backup-<日期>\
.\installer\uninstall.ps1 -Purge  # 彻底清理全部文件，不保留配置备份
```

### 截图占位
<!-- TODO: 在发布阶段补充 Explorer 右键菜单与弹窗拦截截图 -->
- `[Screenshot Placeholder: Explorer 锁形角标与多选右键菜单]`
- `[Screenshot Placeholder: FsGuard 递归删除置顶确认弹窗]`

---

## 常用命令 (`fs-guard`)

```powershell
fs-guard list                   # 查看受保护目录、实时锁定状态及信任列表
fs-guard doctor                 # 只读全量体检（任务/进程/配置/VSS/三端钩子/审计目录）
fs-guard add <路径...>          # 批量添加并立即锁定保护目录
fs-guard disable <路径...>      # 批量临时解锁（保留条目）
fs-guard enable <路径...>       # 批量重新锁定
fs-guard remove <路径...>       # 批量移除保护并释放锁
fs-guard trust <路径...>        # 批量加入信任区（子目录免递归删除弹窗）
fs-guard untrust <路径...>      # 批量取消信任（保留条目，enabled=false）
```

---

## 已知绕过方式与杀软说明

### 已知绕过（非安全沙箱）
- `cmd.exe` 原生 `rd /s /q`、`rmdir /s`
- WSL / Linux 子系统直接访问 `/mnt/c`、`/mnt/d`
- `python -I`（隔离模式跳过 `sitecustomize.py`）
- 主动清空或覆盖 `NODE_OPTIONS`、`PYTHONPATH`、`BASH_ENV`
- Git Bash 下使用 `command rm -rf` 或直接调用 `/usr/bin/rm`
- 显式设置环境变量 `FS_GUARD_ALLOW=1`
- 其他未挂钩语言或直接调用 Win32/NTFS 删除 API 的二进制程序

### 安全软件拦截说明
- 部分终端安全软件（如火绒系统加固「隐藏执行 PowerShell」）会拦截 `powershell.exe -WindowStyle Hidden -Command "..."` 内联命令形态。
- 因此 FsGuard 的定时快照（`vss-snapshot.ps1`）与三端确认弹窗（`popup.ps1`）均采用 `-File` 脚本文件调用且不使用 `timeout.exe` 包裹，无需在杀软中添加全局信任区。

### 可选互补层
- 如果你使用 Claude Code 等命令行 Agent，可搭配开源的 [cc-safety-net](https://github.com/kenryu42/claude-code-safety-net) 作为命令前置拦截互补层（本项目仅作链接推荐，不打包其代码）。

---

## 目录结构

```text
fsguard/
├── README.md
├── LICENSE
├── CHANGELOG.md
├── .gitignore
├── config/
│   ├── paths.example.json
│   └── trusted.example.json
├── docs/
│   └── THREAT_MODEL.md
├── installer/
│   ├── install.cmd
│   ├── install.ps1
│   ├── uninstall.cmd
│   └── uninstall.ps1
├── src/
│   ├── folderguard/
│   │   ├── daemon.ps1
│   │   ├── fs-guard.cmd
│   │   ├── fs-guard.ps1
│   │   ├── menu-action.vbs
│   │   ├── popup.ps1
│   │   └── vss-snapshot.ps1
│   └── hooks/
│       ├── fs-guard.sh
│       ├── node-guard.mjs
│       └── python/
│           └── sitecustomize.py
└── tests/
    └── test-classification.ps1
```

---

## Roadmap

- [ ] **Inno Setup 安装器**：提供图形化 `.exe` 安装向导与标准添加/删除程序入口。
- [ ] **winget 上架**：提交清单至 `microsoft/winget-pkgs`，支持 `winget install FsGuard`。
- [ ] **代码签名**：为 `.ps1`、`.vbs`、`.cmd` 与打包安装器引入代码签名证书，降低 SmartScreen 与杀软误报。
