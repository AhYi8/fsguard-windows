# Changelog

## [0.1.1] - 2026-12-20

### Added
- **信任目录常驻防向上锚点句柄** (`daemon.ps1`)：监听 `trusted.json`，对 `enabled=true` 的信任目录通过 Win32 `CreateFileW`（无 `FILE_SHARE_DELETE`）直接挂载纯目录句柄（不生成 `.fs-guard-lock` 或 `desktop.ini`），放行内部子目录删除的同时在内核层阻止向上删除信任目录本身及其父目录。
- **弹窗可选临时止损锚点与快捷信任** (`popup.ps1` / `anchor-hold.ps1`)：递归删除确认框新增上 1~5 级非根上级目录选择（默认上一级）及“同时加入信任区”复选框；点允许后三端钩子在删除期间挂载临时目录句柄，删除结束立即释放。

## [0.1.0] - 2026-12-15

### Added
- **FolderGuard 句柄锁守护进程** (`daemon.ps1`)：基于无删除共享读写句柄的目录/文件防删锁、原子状态写入、`FileSystemWatcher` 热重载与缺失目录自动补锁。
- **三端递归删除拦截钩子**：覆盖 Node.js (`node-guard.mjs`)、Python (`sitecustomize.py`) 与 Git Bash (`fs-guard.sh`)，统一分类顺序（硬拦截 → 临时目录 → 信任区 → 工作目录缓存名 → 置顶超时拒批弹窗）。
- **独立弹窗脚本** (`popup.ps1`)：采用 `-File` 调用替代内联 `-Command`，避免触发安全软件隐藏命令行拦截规则。
- **信任文件夹与审计日志** (`trusted.json` / `audit.log`)：支持 `trust` / `untrust` 子命令与右键菜单，记录 `HARD_BLOCK` / `AUTO_ALLOW` / `TRUST_ALLOW` / `POPUP_ALLOW` / `POPUP_DENY` / `NONINTERACTIVE_DENY`。
- **批量 CLI 与右键菜单队列** (`fs-guard.ps1` / `menu-action.vbs`)：支持多路径批量操作及 Explorer 多选框选队列聚合。
- **VSS 每小时快照与健康体检** (`vss-snapshot.ps1` / `fs-guard doctor`)。
