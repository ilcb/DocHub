#!/usr/bin/env bash
############################################################
# MySQL 恢复脚本（在【目标机器】上执行）
#
# 用法:
#   ./restore.sh list               仅查看可用备份，不执行恢复
#   ./restore.sh                    恢复最新全量 + 其后所有增量（自动检测）
#   ./restore.sh 20261030_023000    恢复指定全量 + 其后所有增量
#   CONFIRM=1 ./restore.sh          跳过交互确认（用于无人值守场景）
#
# 恢复原理:
#   备份文件按"日期/类型_时间戳"命名（如 20261030/full_20261030_023000.sql.gz），
#   文件名里的时间戳就是备份的先后顺序。恢复 = 选一个全量，再把"时间戳晚于它"
#   的所有增量按时间顺序依次应用，等价于把数据还原到最近一次增量的时刻。
#
# 流程:
#   ① 收集备份文件 -> ② 选择全量 -> ③ 筛选其后增量
#   -> ④ gzip 完整性预检 -> ⑤ 交互确认 -> ⑥ 导入全量 -> ⑦ 依次应用增量
#
# ⚠️ dump 内含 DROP TABLE，恢复会覆盖目标实例的同名库表，不可撤销!
# 配置: 同目录下 .env.restore（恢复目标 MySQL 的连接信息）
############################################################
set -euo pipefail

# 脚本所在目录转绝对路径（保证无论从哪里调用都能找到 .env.restore）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 加载配置 ----------
ENV_FILE="$SCRIPT_DIR/.env.restore"
[ -f "$ENV_FILE" ] || { echo "[ERROR] 配置文件不存在: $ENV_FILE"; exit 1; }
set -a; source "$ENV_FILE"; set +a

# 必填项校验：BACKUP_DIR 为空直接报错退出，防止把数据恢复到错误/缺失的位置
: "${BACKUP_DIR:?请在 .env.restore 中配置 BACKUP_DIR}"
: "${MYSQL_HOST:=127.0.0.1}"                       # 恢复目标 MySQL 地址
: "${MYSQL_PORT:=3306}"                            # 恢复目标 MySQL 端口
: "${MYSQL_USER:?请在 .env.restore 中配置 MYSQL_USER}"  # 恢复账号（必填）
: "${MYSQL_PASSWORD:=}"                            # 恢复密码
MYSQL_BIN="${MYSQL_BIN:-mysql}"

log() { echo "[$(date '+%F %T')] $*"; }
die() { log "[ERROR] $*"; exit 1; }

# 备份目录必须真实存在（防止路径填错后"找不到备份"被误认为"没有备份"）
[ -d "$BACKUP_DIR" ] || die "备份目录不存在: $BACKUP_DIR"

# ---------- 防重入锁 ----------
# 防止两个恢复任务同时跑（原理同 backup.sh：mkdir 原子性 + pid 存活探测）
LOCK_DIR="$SCRIPT_DIR/.restore.lock"
if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ > "$LOCK_DIR/pid"
else
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "${OLD_PID:-}" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        die "已有恢复进程在运行 (pid=$OLD_PID), 本次退出"
    fi
    log "[WARN] 检测到残留锁(进程已不存在), 自动清除后继续"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR"
    echo $$ > "$LOCK_DIR/pid"
fi
trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT

# ---------- 收集备份文件 ----------
# 找出所有全量备份。find 输出的完整路径里天然包含日期目录和时间戳，
# 按路径 sort 就等于按"时间先后"排序（20261029 < 20261030，同日内 023000 < 100000）
mapfile -t FULLS < <(find "$BACKUP_DIR" -name 'full_*.sql.gz' 2>/dev/null | sort)
[ "${#FULLS[@]}" -gt 0 ] || die "未找到全量备份（$BACKUP_DIR/*/full_*.sql.gz）"

# ---------- list 模式：只列不恢复 ----------
if [ "${1:-}" = "list" ]; then
    echo "== 可用全量 =="
    printf '%s\n' "${FULLS[@]}"
    echo "== 可用增量 =="
    find "$BACKUP_DIR" -name 'incr_*.sql.gz' 2>/dev/null | sort
    exit 0
fi

# ---------- 选择全量 ----------
FULL=""
if [ -n "${1:-}" ]; then
    # 带参数 = 指定恢复某个全量（参数是时间戳，如 20261030_023000）
    # 遍历已排序列表，按文件名精确匹配
    for f in "${FULLS[@]}"; do
        if [ "$(basename "$f")" = "full_$1.sql.gz" ]; then FULL="$f"; fi
    done
    [ -n "$FULL" ] || die "未找到全量备份: full_$1.sql.gz（用 ./restore.sh list 查看）"
else
    # 不带参数 = 自动选最新全量（排序后的最后一个元素）
    FULL="${FULLS[${#FULLS[@]}-1]}"
fi
# 从文件名提取时间戳部分: full_20261030_023000.sql.gz -> 20261030_023000
# 用它和每个增量的时间戳比较，决定"该增量属于哪个全量之后"
FULL_TS="$(basename "$FULL" .sql.gz)"
FULL_TS="${FULL_TS#full_}"

# ---------- 筛选该全量之后的所有增量（按时间升序） ----------
# 时间戳格式固定为 YYYYMMDD_HHMMSS，字符串比较（字典序）就等于时间先后比较
APPLY=()
while IFS= read -r g; do
    ts="$(basename "$g" .sql.gz)"
    ts="${ts#incr_}"
    if [[ "$ts" > "$FULL_TS" ]]; then APPLY+=("$g"); fi   # 时间戳晚于全量的才需要应用
done < <(find "$BACKUP_DIR" -name 'incr_*.sql.gz' 2>/dev/null | sort)

# ---------- 展示恢复计划 ----------
# 先给用户看清楚"将要做什么"，确认后再动手
log "恢复计划:"
log "  全量: $FULL"
if [ "${#APPLY[@]}" -gt 0 ]; then
    for g in "${APPLY[@]}"; do log "  增量: $g"; done
else
    log "  增量: 无"
fi

# ---------- 完整性预检 ----------
# gzip -t 解压测试整个压缩流，损坏/截断的文件在这里就拦下，
# 避免导入到一半才发现文件坏了，目标库处于半恢复状态
gzip -t "$FULL" || die "备份文件损坏: $FULL"
if [ "${#APPLY[@]}" -gt 0 ]; then
    for g in "${APPLY[@]}"; do gzip -t "$g" || die "备份文件损坏: $g"; done
fi

# ---------- 交互确认 ----------
# 恢复是破坏性操作，默认必须人工输入 yes 才继续
# 需要无人值守时用 CONFIRM=1 跳过（如演练脚本里）
log "恢复目标: $MYSQL_HOST:$MYSQL_PORT（将覆盖同名数据库数据!）"
if [ "${CONFIRM:-0}" = "1" ]; then
    log "CONFIRM=1, 自动确认"
else
    printf '确认恢复? 输入 yes 继续: '
    read -r ANS || true
    [ "$ANS" = "yes" ] || die "已取消"
fi

# ---------- 恢复 ----------
# 凭据走临时配置文件（同 backup.sh，避免密码出现在命令行/进程列表）
CNF="$(mktemp)"
trap 'rm -f "$CNF"; rm -rf "$LOCK_DIR" 2>/dev/null' EXIT
cat > "$CNF" <<EOF
[client]
host=$MYSQL_HOST
port=$MYSQL_PORT
user=$MYSQL_USER
password=$MYSQL_PASSWORD
EOF
chmod 600 "$CNF"
MYSQL=("$MYSQL_BIN" --defaults-extra-file="$CNF")

# 恢复前再次确认目标 MySQL 连得上（避免确认后才发现连不上，白等）
"${MYSQL[@]}" -N -e "SELECT 1" >/dev/null 2>&1 \
    || die "无法连接 MySQL $MYSQL_HOST:$MYSQL_PORT（检查 .env.restore 账号密码）"

# 导入全量: gunzip 解压 -> 管道喂给 mysql 客户端
# dump 里自带 CREATE DATABASE / DROP TABLE，所以不需要手动建库
# 任一步失败立即停止（pipefail），避免带着错误继续应用增量
log "导入全量 ..."
if ! gzip -dc "$FULL" | "${MYSQL[@]}"; then
    die "全量导入失败（目标库可能处于不完整状态, 排查后可重跑本脚本）"
fi

# 依次应用增量: 每个增量文件都是一段可独立执行的 SQL
# 顺序必须严格按时间戳升序，乱序会导致外键/状态错乱
if [ "${#APPLY[@]}" -gt 0 ]; then
    for g in "${APPLY[@]}"; do
        log "应用增量: $(basename "$g")"
        if ! gzip -dc "$g" | "${MYSQL[@]}"; then
            die "增量应用失败: $g"
        fi
    done
fi

log "恢复完成: $FULL + ${#APPLY[@]} 个增量"
