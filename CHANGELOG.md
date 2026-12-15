# Changelog

## [0.1.0] - 2026-12-15

### Added
- **FolderGuard 句柄锁守护进程** (`daemon.ps1`)：基于无删除共享读写句柄的目录/文件防删锁、原子状态写入、`FileSystemWatcher` 热重载与缺失目录自动补锁。
- **三端递归删除拦截钩子**：覆盖 Node.js (`node-guard.mjs`)、Python (`sitecustomize.py`) 与 Git Bash (`fs-guard.sh`)，统一分类顺序（硬拦截 → 临时目录 → 信任区 → 工作目录缓存名 → 置顶超时拒批弹窗）。
- **独立弹窗脚本** (`popup.ps1`)：采用 `-File` 调用替代内联 `-Command`，避免触发安全软件隐藏命令行拦截规则。
- **信任文件夹与审计日志** (`trusted.json` / `audit.log`)：支持 `trust` / `untrust` 子命令与右键菜单，记录 `HARD_BLOCK` / `AUTO_ALLOW` / `TRUST_ALLOW` / `POPUP_ALLOW` / `POPUP_DENY` / `NONINTERACTIVE_DENY`。
- **批量 CLI 与右键菜单队列** (`fs-guard.ps1` / `menu-action.vbs`)：支持多路径批量操作及 Explorer 多选框选队列聚合。
- **VSS 每小时快照与健康体检** (`vss-snapshot.ps1` / `fs-guard doctor`)。
