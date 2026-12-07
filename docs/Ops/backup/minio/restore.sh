#!/usr/bin/env bash
############################################################
# MinIO 恢复脚本（在【目标机器】上执行）
#
# 用法:
#   ./restore.sh list               仅查看可用备份，不执行恢复
#   ./restore.sh                    恢复最新全量 + 其后所有增量（自动检测最新增量）
#   ./restore.sh 20261030_030000    恢复指定全量 + 其后所有增量
#   CONFIRM=1 ./restore.sh          跳过交互确认
#
# 恢复原理:
#   备份包内是相对路径（./contract/xxx...），解压到数据目录即还原文件布局。
#   恢复 = 解压全量（整体文件布局）+ 按时间顺序解压其后所有增量（覆盖同名文件）。
#
# 流程:
#   ① 收集备份 -> ② 选择全量 -> ③ 筛选其后增量 -> ④ gzip 完整性预检
#   -> ⑤ 交互确认 -> ⑥ 停止 MinIO 容器 -> ⑦ 旧数据目录改名留作回退
#   -> ⑧ 解压全量 + 增量 -> ⑨ 启动容器
#
# 安全设计:
#   - 恢复前把现有数据目录整体改名成 *.bak.<时间戳>，而不是删除——
#     恢复结果不满意可随时切回去
#   - 自动操作容器（停止/启动），避免"边恢复边被 MinIO 写入"造成损坏
#
# 配置: 同目录 .env.restore
############################################################
set -euo pipefail

# 脚本所在目录转绝对路径
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 加载配置 ----------
ENV_FILE="$SCRIPT_DIR/.env.restore"
[ -f "$ENV_FILE" ] || { echo "[ERROR] 配置文件不存在: $ENV_FILE"; exit 1; }
set -a; source "$ENV_FILE"; set +a

: "${BACKUP_DIR:?请在 .env.restore 中配置 BACKUP_DIR}"            # 备份文件所在目录（必填）
: "${MINIO_DATA_DIR:?请在 .env.restore 中配置 MINIO_DATA_DIR}"    # 数据目录（恢复目标位置，必填）
MINIO_COMPOSE_DIR="${MINIO_COMPOSE_DIR:-}"   # compose 目录；留空=不操作容器

log() { echo "[$(date '+%F %T')] $*"; }
die() { log "[ERROR] $*"; exit 1; }

[ -d "$BACKUP_DIR" ] || die "备份目录不存在: $BACKUP_DIR"

# ---------- 防重入锁 ----------
# 防止两个恢复任务并发（原理同 backup.sh）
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
# find 完整路径排序 = 时间先后排序（日期目录 + 文件名时间戳都是字典序）
mapfile -t FULLS < <(find "$BACKUP_DIR" -name 'full_*.tar.gz' 2>/dev/null | sort)
[ "${#FULLS[@]}" -gt 0 ] || die "未找到全量备份（$BACKUP_DIR/*/full_*.tar.gz）"

# ---------- list 模式：只列不恢复 ----------
if [ "${1:-}" = "list" ]; then
    echo "== 可用全量 =="
    printf '%s\n' "${FULLS[@]}"
    echo "== 可用增量 =="
    find "$BACKUP_DIR" -name 'incr_*.tar.gz' 2>/dev/null | sort
    exit 0
fi

# ---------- 选择全量 ----------
FULL=""
if [ -n "${1:-}" ]; then
    # 带参数 = 指定恢复某个全量（参数是时间戳）
    for f in "${FULLS[@]}"; do
        if [ "$(basename "$f")" = "full_$1.tar.gz" ]; then FULL="$f"; fi
    done
    [ -n "$FULL" ] || die "未找到全量备份: full_$1.tar.gz（用 ./restore.sh list 查看）"
else
    # 不带参数 = 自动选最新全量（排序后的最后一个）
    FULL="${FULLS[${#FULLS[@]}-1]}"
fi
# 提取全量的时间戳，用于和增量比较先后
FULL_TS="$(basename "$FULL" .tar.gz)"
FULL_TS="${FULL_TS#full_}"

# ---------- 筛选该全量之后的所有增量（按时间升序） ----------
# 时间戳格式固定，字符串比较 = 时间比较
APPLY=()
while IFS= read -r g; do
    ts="$(basename "$g" .tar.gz)"
    ts="${ts#incr_}"
    if [[ "$ts" > "$FULL_TS" ]]; then APPLY+=("$g"); fi
done < <(find "$BACKUP_DIR" -name 'incr_*.tar.gz' 2>/dev/null | sort)

# ---------- 展示恢复计划 ----------
log "恢复计划:"
log "  全量: $FULL"
if [ "${#APPLY[@]}" -gt 0 ]; then
    for g in "${APPLY[@]}"; do log "  增量: $g"; done
else
    log "  增量: 无"
fi

# ---------- 完整性预检 ----------
# gzip -t 测试压缩流，损坏文件在动数据之前就被拦下
gzip -t "$FULL" || die "备份文件损坏: $FULL"
if [ "${#APPLY[@]}" -gt 0 ]; then
    for g in "${APPLY[@]}"; do gzip -t "$g" || die "备份文件损坏: $g"; done
fi

# ---------- 交互确认 ----------
log "目标数据目录: $MINIO_DATA_DIR（现有数据将改名为 ${MINIO_DATA_DIR}.bak.<时间戳> 留作回退）"
if [ "${CONFIRM:-0}" = "1" ]; then
    log "CONFIRM=1, 自动确认"
else
    printf '确认恢复? 输入 yes 继续: '
    read -r ANS || true
    [ "$ANS" = "yes" ] || die "已取消"
fi

# ---------- 停止容器 ----------
# 先检测 docker 命令形态: docker compose(v2 插件) 还是 docker-compose(v1 独立命令)
# 只检测一次，存进 DC 字符串备用
WAS_STOPPED=0        # 记录"容器是否由本脚本停的"，最后只有它停的才由本脚本启动
DC=""
if [ -n "$MINIO_COMPOSE_DIR" ] && [ -f "$MINIO_COMPOSE_DIR/docker-compose.yml" ]; then
    if docker compose version >/dev/null 2>&1; then
        DC="docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then
        DC="docker-compose"
    fi
fi
if [ -n "$DC" ]; then
    log "停止 MinIO 容器 ..."
    # 在 compose 目录下执行 stop（该目录才有 docker-compose.yml）
    # 停容器是为了: 恢复期间没有进程向数据目录写入，文件不会被覆盖破坏
    if (cd "$MINIO_COMPOSE_DIR" && $DC stop); then
        WAS_STOPPED=1
    else
        log "[WARN] 停止容器失败，继续恢复（请自行确认容器已停止）"
    fi
else
    log "[WARN] 未配置 MINIO_COMPOSE_DIR 或未找到 docker，跳过容器操作（请自行确保 MinIO 已停止）"
fi

# ---------- 恢复 ----------
TS_RESTORE="$(date +%Y%m%d_%H%M%S)"
if [ -d "$MINIO_DATA_DIR" ]; then
    # 旧数据改名留作回退（改名在同一文件系统内瞬时完成，不复制数据）
    # 确认业务正常后手动删除 .bak 目录即可
    log "现有数据目录改名留作回退: $MINIO_DATA_DIR -> ${MINIO_DATA_DIR}.bak.$TS_RESTORE"
    mv "$MINIO_DATA_DIR" "${MINIO_DATA_DIR}.bak.$TS_RESTORE"
fi
mkdir -p "$MINIO_DATA_DIR"   # 全新空目录作为恢复落点

# 解压全量: 包内是 ./contract/xxx 相对路径，-C 指定解压到数据目录即还原布局
log "解压全量 ..."
tar -xzf "$FULL" -C "$MINIO_DATA_DIR"
if [ "${#APPLY[@]}" -gt 0 ]; then
    # 依次解压增量: 包内相对路径与全量一致，同名文件被覆盖成增量版本
    # 顺序必须严格按时间升序，后面的增量覆盖前面的，最终=最新状态
    for g in "${APPLY[@]}"; do
        log "应用增量: $(basename "$g")"
        tar -xzf "$g" -C "$MINIO_DATA_DIR"
    done
fi
log "恢复后数据大小: $(du -sh "$MINIO_DATA_DIR" | cut -f1)"

# ---------- 启动容器 ----------
# 只启动"本脚本停掉的"容器；本来就没停的不动
if [ "$WAS_STOPPED" = "1" ]; then
    log "启动 MinIO 容器 ..."
    (cd "$MINIO_COMPOSE_DIR" && $DC start) || log "[WARN] 启动容器失败，请手动检查"
fi

log "恢复完成（确认业务正常后可删除 ${MINIO_DATA_DIR}.bak.$TS_RESTORE）"
