# mac-cleanup-skill — 项目长期约定

## 版本控制
- 仓库：`git@github.com:v2camp/mac-cleanup-skill.git`（private，分支 main）。
  2026-10-18 之前本目录**不是 git 仓库**，skill 由 `userImport` 上传安装、无上游可参照。
- 本机 `gh` 需加 `env -u GITHUB_TOKEN -u GH_TOKEN` 才能用（该环境变量是失效 token，会遮蔽 keyring 凭据）。

## 部署与同步
- `~/.workbuddy/skills/mac-cleanup` 自 2026-10-18 17:19 起是**指向本仓库的符号链接**，改仓库即生效。
- 历史教训：此前它是**实目录副本**（inode 不同），导致「引擎 dry-run 删除 bug 已在仓库修复、
  用户侧仍跑旧版」的静默不一致。文档旧写的 `~/.agents/skills/mac-cleanup` 软链在本机从未存在过。
- 软链也会断，且平台对断链**静默忽略**（技能直接消失、无报错）。改完仍要
  `readlink` + `cd` 进去 `pwd -P` 确认解析到开发目录。
- 原实目录副本备份在 `~/.workbuddy/skills/.backup-mac-cleanup-20261018-1719`（含 `_user_meta.json`；
  符号链接型技能不需要该文件）。确认稳定后可删。

## 架构约定
- 三层职责不可混：数据轮（scripts/cleanup-data.sh = Tier1，~/.mac-cleanup/data.txt = Tier2）、
  代码轮（mac-cleanup.sh 引擎，19 模块）、发现层（三个通道）。
- 发现层三通道：A `scan-discover.sh` 是 pattern-first，可 `--apply` 写数据；
  B `disk-8020.sh` 是 size-first，**严格只读，永不写 data.txt**；
  C `app-orphans.sh` 是 identity-first（v1.4），只读，仅 `--emit-rules` 写 A 级规则。
- 铁律：尺寸 ≠ 可删。判定依据是「是否可重建」，不是「占多大」。
- 第二铁律（通道 C）：声明集不完整时必须输出零结果，不能给猜出来的清单。

## 孤儿判定（v1.4）
- 判据是 bundle id 是否有主，不是目录名也不是显示名。
- 声明集 = LaunchServices 存活记录 ∪ /Applications 的 CFBundleIdentifier ∪ com.apple.*。
  `lsregister -dump` 中带 `Bundle node not found on disk` 的块即「失效记录」，是唯一的卸载证据。
- 分级：A 有失效证据 / B 仅目录残留 / C 系统身份·相关 bundle·helper 组件·同 TeamID 共享容器·静默期内改写。
- 静默期 A 级 7 天、B 级 30 天；证据强度不同，闸门不能一刀切（曾因统一 30 天漏掉 1.8 GB）。
- Group Containers 必须按 TeamID 归因：`<10 位 TeamID>.xxx` 且该 Team 有存活 bundle → C，
  有证据也只在标 `stale-shared`、不 emit（曾把 Microsoft To Do 的共享容器报成孤儿）。
- `--emit-rules` 只能 `+=`，绝不能写 `ORPHAN_ID_RULES=()`（那是重置，会静默清空上次的规则）。

## 引擎安全约定
- `confirm()` 在 DRY_RUN 下恒返回 0，**不能**用它决定外部 CLI 是否执行。
  不可逆 CLI（brew / pnpm / simctl / docker）必须走 `run_cli "描述" cmd...`。
- 新增模块的检查清单：语法 + 回归测试 + PATH 探针 + 同步 + 在已安装副本上跑 dry-run。
- 引擎 `-y` 无单模块开关。要排除个别模块时走**临时副本**（勿改 skill 目录）：把 `mac-cleanup.sh`
  与整个 `scripts/` 目录复制到 `~/.mac-cleanup/.run-<date>/`，**保持 `scripts/` 子目录**——引擎按
  `$SCRIPT_DIR/scripts/` 定位辅助脚本，平铺复制会找不到数据层；在副本上改 MAIN 与 CLI 分支，
  再用副本 dry-run 与原预览 diff 目标清单，确认「只少被排除项」才 `-y`，用完删副本。
  漏复制 `scripts/app-orphans.sh` 会让 `cleanup_orphan_ids` 二次核验失效。
- WorkBuddy 的 `BASH_ENV` 会 `export -f rm unlink rmdir`，改 PATH 绕不过 shell 函数；
  副本内需自行定义 `rm() { /bin/rm "$@"; }`。批量阈值 50，缓存目录普遍超限。
- **`safe_remove` 的「可恢复」在本机不成立**：`FXRemoveOldTrashItems=1`，
  `mv` 进 `~/.Trash` 后文件被 Finder 自动清空（2026-11-21 实测 4.1GB 全部消失）。
  需保留可恢复性时应改投 `~/.Trash` 之外的隔离目录，或提前如实声明等同不可恢复。

## 测试
- `./tests/disk-8020.test.sh`（12 项断言）。覆盖两类历史缺陷：
  递归状态污染（awk 局部变量漏声明）、根层被 80% 截断。
- `./tests/app-orphans.test.sh`（18 项断言）。纯 fixture，靠
  `ORPHAN_LIBRARY_OVERRIDE` / `ORPHAN_LS_DUMP` / `ORPHAN_SKIP_APP_SCAN` / `ORPHAN_DATA_FILE`
  隔离真实环境；覆盖 A/B/C 分级、TeamID 共享容器、emit 去重、声明集为空报零。
- BWK awk 无真正的局部变量，**多余形参才是局部变量**；任何临时变量漏声明都会在递归返回时
  污染父层（`show` 改写过父层循环上界、`show_direct` 导致父层误报直属文件）。

## 数据层写作规范
- `~/.mac-cleanup/data.txt` 里用 `\$HOME/...`（转义），与 Tier1 保持一致。
- 新增 `DEDUP_*` 时注意 `set -u`：该变量由 Tier1 预声明，data.txt 里只能 `+=` 式拼接。

## 受保护资源与兜底备份（v1.5.1）
- `cleanup_docker` 检测到 `PROTECT_DOCKER_IMAGES` / `PROTECT_DOCKER_VOLUMES` 命中时，
  不再执行 `docker system prune -af --volumes`，只清悬空镜像 + 按 `DOCKER_ROLLBACK_KEEP`（默认 2）
  回收超期回滚镜像；构建缓存不清理。原因是 `-af --volumes` 会删掉 kunpeng-agent 的基础镜像、
  回滚标签、构建镜像与数据卷（`ydisks-xianyu-helper_*`）。
- `PROTECT_DOCKER_PAUSED_IMAGES=true` 保护独立（非备份）暂停镜像：强制走保护分支，不执行
  `system prune` 也不执行 `image prune`，只回收 `*:rollback-*` 中超过 KEEP 的旧回滚备份；
  磁盘上的兜底备份（SQL / tar）仍由 `RETENTION_RULES` 保留最近 N 份、旧的可清。
  原则：**旧备份可清，独立暂停镜像不删**。
- kunpeng-agent 受保护项：`kunpeng-agent:local`、`kunpeng-agent-base:*`、`*:rollback-*`、
  `*node:24-trixie-slim`、`*golang:1.26-trixie`、`*docker/dockerfile:1.7`、`*postgres:17-trixie`；
  卷 `ydisks-xianyu-helper_postgres_data/app_data/browser_data`。
- 兜底备份只保留最近 1 份：`/tmp/xianyu-db-backup-*.sql`、
  `~/Library/Application Support/kunpeng-agent/base-image/kunpeng-agent-base-*.tar`（保留 `.fingerprint` 标记）；
  旧文件由 `cleanup_retention_backups` 按 `RETENTION_RULES` 清理。
- `STALE_PROJECT_EXCLUDE` 排除 `~/Code/personal/kunpeng-agent`，避免不活跃项目模块误删前端依赖。

## 清理例外（禁止清理的在用工具链缓存）
- `~/Library/Application Support/playwright-browsers`：Playwright 浏览器二进制，约 539MB。
  2026-09-27 曾以「15d 未动」为由把它加进 data.txt 的 `APP_CACHE_RULES`，2026-12-12 已移除。
  理由已过期：Ydisks-Xianyu-Helper 的 e2e-local 是日常门禁，每次都要它；`cache_remove` 是
  `rm -rf`，删掉即整份重下（Playwright 安装幂等，但重下量约 539MB）。
- 位置由 `~/.zshenv` 的 `PLAYWRIGHT_BROWSERS_PATH` 机器级指定，所有前端项目与 worktree 共用。
- 该目录不在任何发现通道的扫描面内：`scan-discover.sh` 只扫 Containers / Application Support /
  home dotfiles / `~/.cache`，`app-orphans.sh` 只认 bundle id 形状，`disk-8020.sh` 只读。
  所以不会被自动追加回来，但**人工审计时要主动跳过**。
- 回收空间只删单个旧版本子目录（`chromium-<旧构建号>`），禁止整目录删除。
