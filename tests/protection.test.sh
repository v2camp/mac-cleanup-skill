#!/usr/bin/env bash
# protection.test.sh — 受保护 Docker 资源与兜底备份保留回归测试
#
# 覆盖：
#   1. 数据层登记了 kunpeng-agent 的受保护镜像/卷与备份保留规则
#   2. 命中受保护资源时 cleanup_docker 不调用 docker system prune -af --volumes
#   3. 回滚镜像只保留最近 DOCKER_ROLLBACK_KEEP 个，更旧的通过 docker rmi 清理
#   4. 无受保护资源时保持原有 docker system prune -af --volumes 行为
#   5. RETENTION_RULES 保留最新 N 份、删除旧文件；dry-run 不删除
#   6. STALE_PROJECT_EXCLUDE 前缀匹配生效
#   7. PROTECT_DOCKER_PAUSED_IMAGES=true 时，不删独立（非备份）暂停镜像，仅回收超期回滚备份
#
# 用法: ./tests/protection.test.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT_DIR="$(cd "$HERE/.." && pwd)"
ENGINE="$ROOT_DIR/mac-cleanup.sh"

FX="$(mktemp -d "${TMPDIR:-/tmp}/protection-test.XXXXXX")"
trap 'rm -rf "$FX"' EXIT

PASS=0
FAIL=0

check() {
  local desc="$1" expect="$2" actual="$3"
  if [ "$expect" = "$actual" ]; then
    PASS=$((PASS + 1))
    printf "  \033[0;32m✓\033[0m %s\n" "$desc"
  else
    FAIL=$((FAIL + 1))
    printf "  \033[0;31m✗\033[0m %s (期望 %s，实际 %s)\n" "$desc" "$expect" "$actual"
  fi
}

check_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -Fq "$needle"; then
    PASS=$((PASS + 1))
    printf "  \033[0;32m✓\033[0m %s\n" "$desc"
  else
    FAIL=$((FAIL + 1))
    printf "  \033[0;31m✗\033[0m %s (未找到 %s)\n" "$desc" "$needle"
  fi
}

check_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -Fq "$needle"; then
    FAIL=$((FAIL + 1))
    printf "  \033[0;31m✗\033[0m %s (不应出现 %s)\n" "$desc" "$needle"
  else
    PASS=$((PASS + 1))
    printf "  \033[0;32m✓\033[0m %s\n" "$desc"
  fi
}

# ── 夹具：截取引擎函数区（MAIN 之前），通过软链复用 Tier 1 数据层 ─────────
ENG_DIR="$FX/engine"
mkdir -p "$ENG_DIR/scripts" "$FX/home"
ln -s "$ROOT_DIR/scripts/cleanup-data.sh" "$ENG_DIR/scripts/cleanup-data.sh"
awk '/^#  MAIN/{exit} {print}' "$ENGINE" > "$ENG_DIR/engine-funcs.sh"

# ── 夹具：假 docker CLI，只记录调用参数并返回固定清单 ─────────────────────
FAKE_BIN="$FX/bin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${DOCKER_LOG:-/dev/null}"
case "$1" in
  info) exit 0 ;;
  system)
    if [ "${2:-}" = "df" ]; then
      echo "TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE"
    fi
    exit 0 ;;
  images)
    case "$*" in
      *'{{.CreatedAt}}|{{.Repository}}:{{.Tag}}'*) cat "${FAKE_DOCKER_DIR}/entries.txt" 2>/dev/null ;;
      *) cat "${FAKE_DOCKER_DIR}/images.txt" 2>/dev/null ;;
    esac
    exit 0 ;;
  volume)
    if [ "${2:-}" = "ls" ]; then cat "${FAKE_DOCKER_DIR}/volumes.txt" 2>/dev/null; fi
    exit 0 ;;
  rmi|image) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$FAKE_BIN/docker"

PROT_DIR="$FX/docker-protected"
mkdir -p "$PROT_DIR"
cat > "$PROT_DIR/images.txt" <<'EOF'
kunpeng-agent:local
kunpeng-agent-base:local
kunpeng-agent:rollback-20261219-1
kunpeng-agent:rollback-20261220-2
kunpeng-agent:rollback-20261221-3
node:24-trixie-slim
unrelated-app:latest
dify-api:paused-20261101
agent-course:v2-paused
EOF
cat > "$PROT_DIR/volumes.txt" <<'EOF'
ydisks-xianyu-helper_postgres_data
ydisks-xianyu-helper_app_data
unrelated-volume
EOF
cat > "$PROT_DIR/entries.txt" <<'EOF'
2026-12-21 12:00:00 +0800 CST|kunpeng-agent:rollback-20261221-3
2026-12-20 12:00:00 +0800 CST|kunpeng-agent:rollback-20261220-2
2026-12-19 12:00:00 +0800 CST|kunpeng-agent:rollback-20261219-1
2026-12-18 12:00:00 +0800 CST|kunpeng-agent:local
2026-11-01 12:00:00 +0800 CST|dify-api:paused-20261101
EOF

OPEN_DIR="$FX/docker-open"
mkdir -p "$OPEN_DIR"
cat > "$OPEN_DIR/images.txt" <<'EOF'
unrelated-app:latest
EOF
: > "$OPEN_DIR/volumes.txt"
: > "$OPEN_DIR/entries.txt"

run_cleanup_docker() {
  local fixture_dir="$1" log_file="$2" out_file="$3" protect_paused="${4:-true}"
  # Tier 2 覆盖 Tier 1（引擎先 source cleanup-data.sh，再 source ~/.mac-cleanup/data.txt）
  mkdir -p "$FX/home/.mac-cleanup"
  printf 'PROTECT_DOCKER_PAUSED_IMAGES=%s\n' "$protect_paused" > "$FX/home/.mac-cleanup/data.txt"
  (
    set --
    export HOME="$FX/home"
    export PATH="$FAKE_BIN:$PATH"
    export DOCKER_LOG="$log_file"
    export FAKE_DOCKER_DIR="$fixture_dir"
    set -euo pipefail
    source "$ENG_DIR/engine-funcs.sh"
    DRY_RUN=false
    AUTO_YES=true
    cleanup_docker
  ) > "$out_file" 2>&1
}

run_retention() {
  local dry="$1" out_file="$2"
  (
    set --
    export HOME="$FX/home"
    set -euo pipefail
    source "$ENG_DIR/engine-funcs.sh"
    RETENTION_RULES=(
      "$BACKUP_DIR|xianyu-db-backup-*.sql|1|测试数据库备份|0|清理旧数据库备份?"
      "$IMG_DIR|kunpeng-agent-base-*.tar|1|测试基础镜像归档|0|清理旧归档?"
    )
    if [ "$dry" = "1" ]; then DRY_RUN=true; else DRY_RUN=false; fi
    AUTO_YES=true
    cleanup_retention_backups
  ) > "$out_file" 2>&1
}

echo "== 数据层登记 =="
(
  set --
  export HOME="$FX/home"
  source "$ROOT_DIR/scripts/cleanup-data.sh"
  echo "data-version=$DATA_VERSION"
  echo "img-count=${#PROTECT_DOCKER_IMAGES[@]}"
  echo "vol-count=${#PROTECT_DOCKER_VOLUMES[@]}"
  echo "ret-count=${#RETENTION_RULES[@]}"
  echo "exclude-count=${#STALE_PROJECT_EXCLUDE[@]}"
  echo "protect-paused=${PROTECT_DOCKER_PAUSED_IMAGES:-false}"
) > "$FX/data-out.txt" 2>&1
check "数据版本 1.5.1" "data-version=1.5.1" "$(grep '^data-version=' "$FX/data-out.txt")"
check "独立暂停镜像保护已开启" "protect-paused=true" "$(grep '^protect-paused=' "$FX/data-out.txt")"
check "受保护镜像规则已登记" "img-count=7" "$(grep '^img-count=' "$FX/data-out.txt")"
check "受保护卷规则已登记" "vol-count=3" "$(grep '^vol-count=' "$FX/data-out.txt")"
check "备份保留规则已登记" "ret-count=2" "$(grep '^ret-count=' "$FX/data-out.txt")"
check "排除路径已登记" "exclude-count=1" "$(grep '^exclude-count=' "$FX/data-out.txt")"

echo "== 模式匹配与排除路径 =="
(
  set --
  export HOME="$FX/home"
  set -euo pipefail
  source "$ENG_DIR/engine-funcs.sh"
  matches_any_pattern "kunpeng-agent:local" "${PROTECT_DOCKER_IMAGES[@]}" && echo "protect-local=yes" || echo "protect-local=no"
  matches_any_pattern "hub.rat.dev/library/node:24-trixie-slim" "${PROTECT_DOCKER_IMAGES[@]}" && echo "protect-mirror-node=yes" || echo "protect-mirror-node=no"
  matches_any_pattern "unrelated-app:latest" "${PROTECT_DOCKER_IMAGES[@]}" && echo "protect-other=yes" || echo "protect-other=no"
  is_excluded_path "$FX/home/Code/personal/kunpeng-agent/frontend/node_modules" && echo "exclude-kp=yes" || echo "exclude-kp=no"
  is_excluded_path "$FX/home/Code/other/node_modules" && echo "exclude-other=yes" || echo "exclude-other=no"
) > "$FX/match-out.txt" 2>&1
check "精确匹配生产镜像" "protect-local=yes" "$(grep '^protect-local=' "$FX/match-out.txt")"
check "通配匹配镜像源副本" "protect-mirror-node=yes" "$(grep '^protect-mirror-node=' "$FX/match-out.txt")"
check "不误伤无关镜像" "protect-other=no" "$(grep '^protect-other=' "$FX/match-out.txt")"
check "排除 kunpeng-agent 子路径" "exclude-kp=yes" "$(grep '^exclude-kp=' "$FX/match-out.txt")"
check "不排除其他项目" "exclude-other=no" "$(grep '^exclude-other=' "$FX/match-out.txt")"

echo "== Docker 受保护分支 =="
DOCKER_LOG="$FX/docker-protected.log"
: > "$DOCKER_LOG"
run_cleanup_docker "$PROT_DIR" "$DOCKER_LOG" "$FX/docker-protected-out.txt"
PROT_OUT="$(cat "$FX/docker-protected-out.txt")"
PROT_LOG="$(cat "$DOCKER_LOG")"
check_contains "输出受保护提示" "检测到受保护资源" "$PROT_OUT"
check_contains "输出独立暂停镜像保护提示" "独立（非备份）暂停镜像不删除" "$PROT_OUT"
check_not_contains "未调用 docker system prune" "system prune" "$PROT_LOG"
check_not_contains "不调用 image prune（避免误删独立暂停镜像）" "image prune -f" "$PROT_LOG"
check_not_contains "不删除独立暂停镜像" "rmi dify-api:paused-20261101" "$PROT_LOG"
check_contains "回收最旧的回滚镜像" "rmi kunpeng-agent:rollback-20261219-1" "$PROT_LOG"
check_not_contains "保留最近两个回滚镜像" "rmi kunpeng-agent:rollback-20261220-2" "$PROT_LOG"
check_not_contains "不删除生产镜像" "rmi kunpeng-agent:local" "$PROT_LOG"
check_not_contains "不清理数据卷" "volume prune" "$PROT_LOG"

echo "== Docker 仅独立暂停镜像保护（无其他受保护资源）=="
DOCKER_LOG3="$FX/docker-paused.log"
: > "$DOCKER_LOG3"
run_cleanup_docker "$OPEN_DIR" "$DOCKER_LOG3" "$FX/docker-paused-out.txt" true
PAUSED_OUT="$(cat "$FX/docker-paused-out.txt")"
PAUSED_LOG="$(cat "$DOCKER_LOG3")"
check_contains "仅开启暂停镜像保护即进入保护分支" "检测到受保护资源" "$PAUSED_OUT"
check_not_contains "仅开启暂停镜像保护也不做 system prune" "system prune" "$PAUSED_LOG"
check_not_contains "仅开启暂停镜像保护也不做 image prune" "image prune -f" "$PAUSED_LOG"
check_contains "仍执行超期回滚备份回收" "无回滚镜像需要回收" "$PAUSED_OUT"

echo "== Docker 关闭保护时的原行为 =="
DOCKER_LOG2="$FX/docker-open.log"
: > "$DOCKER_LOG2"
run_cleanup_docker "$OPEN_DIR" "$DOCKER_LOG2" "$FX/docker-open-out.txt" false
OPEN_OUT="$(cat "$FX/docker-open-out.txt")"
OPEN_LOG="$(cat "$DOCKER_LOG2")"
check_contains "无受保护资源时保留原 system prune" "system prune -af --volumes" "$OPEN_LOG"
check_not_contains "无受保护资源时不打印保护提示" "检测到受保护资源" "$OPEN_OUT"

echo "== 兜底备份保留策略 =="
BACKUP_DIR="$FX/backups"
IMG_DIR="$FX/base image"
mkdir -p "$BACKUP_DIR" "$IMG_DIR"
touch -t 202612190101 "$BACKUP_DIR/xianyu-db-backup-20261219-010101.sql"
touch -t 202612200101 "$BACKUP_DIR/xianyu-db-backup-20261220-010101.sql"
touch -t 202612210101 "$BACKUP_DIR/xianyu-db-backup-20261221-010101.sql"
touch -t 202612190101 "$IMG_DIR/kunpeng-agent-base-old.tar"
touch -t 202612210101 "$IMG_DIR/kunpeng-agent-base-local.tar"
touch -t 202612210102 "$IMG_DIR/kunpeng-agent-base-local.tar.fingerprint"

run_retention 1 "$FX/ret-dry-out.txt"
check "dry-run 保留全部数据库备份" "3" "$(ls "$BACKUP_DIR"/xianyu-db-backup-*.sql 2>/dev/null | wc -l | tr -d ' ')"
check "dry-run 保留全部基础镜像归档" "2" "$(ls "$IMG_DIR"/kunpeng-agent-base-*.tar 2>/dev/null | wc -l | tr -d ' ')"
check_contains "dry-run 输出保留策略" "保留最近 1 份" "$(cat "$FX/ret-dry-out.txt")"

run_retention 0 "$FX/ret-real-out.txt"
check "数据库备份只留最新 1 份" "1" "$(ls "$BACKUP_DIR"/xianyu-db-backup-*.sql 2>/dev/null | wc -l | tr -d ' ')"
check "最新数据库备份保留" "yes" "$([ -f "$BACKUP_DIR/xianyu-db-backup-20261221-010101.sql" ] && echo yes || echo no)"
check "旧数据库备份已删除" "no" "$([ -f "$BACKUP_DIR/xianyu-db-backup-20261219-010101.sql" ] && echo yes || echo no)"
check "基础镜像归档只留最新 1 份" "1" "$(ls "$IMG_DIR"/kunpeng-agent-base-*.tar 2>/dev/null | wc -l | tr -d ' ')"
check "指纹标记保留" "yes" "$([ -f "$IMG_DIR/kunpeng-agent-base-local.tar.fingerprint" ] && echo yes || echo no)"

echo ""
if [ "$FAIL" -eq 0 ]; then
  printf "\033[0;32m全部通过: %d 项\033[0m\n" "$PASS"
  exit 0
else
  printf "\033[0;31m失败 %d 项 / 通过 %d 项\033[0m\n" "$FAIL" "$PASS"
  exit 1
fi
