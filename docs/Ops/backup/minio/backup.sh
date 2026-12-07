#!/usr/bin/env bash
############################################################
# MinIO 备份脚本（在【源机器】上执行，文件级备份）
#
# 用法:
#   ./backup.sh full   全量备份（建议每天 1 次，低峰期执行）
#   ./backup.sh incr   增量备份（建议 30 分钟 ~ 1 小时 1 次）
#
# 备份对象: MinIO 的整个数据目录（docker-compose 挂载的 ./data，
#           内含所有桶 + .minio.sys 元数据），不需要 MinIO 账号密码。
#
# 全量流程（严格三步，每步一个动作）:
#   第 1 步  cp -a 把数据目录复制成一份"静止快照"
#            为什么要先 cp 再打包？数据目录是 MinIO 正在写的地方，
#            直接 tar 打包线上目录，边写边读可能读到半截文件；
#            cp 出快照后打包的是静止副本，结果可控。
#   第 2 步  把快照 tar+gzip 成 1 个文件
#   第 3 步  上传到目标机器（按日期分目录）
#
# 增量流程:
#   ① 找上次备份后"新增/修改"的文件（基于文件 mtime 与基线 marker 比较）
#   -> ② 同样先 cp 到临时目录 -> ③ 打包 -> ④ 上传 -> ⑤ 更新基线
#   注意: 增量只捕获新增/修改，不记录删除；被删除的对象在下次全量中体现。
#
# 上传: scp 传 .uploading 临时名后远端改名，保证远端只出现完整文件
# 配置: 同目录 .env.backup
############################################################
set -euo pipefail

# 脚本所在目录转绝对路径
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 加载配置 ----------
ENV_FILE="$SCRIPT_DIR/.env.backup"
[ -f "$ENV_FILE" ] || { echo "[ERROR] 配置文件不存在: $ENV_FILE"; exit 1; }
set -a; source "$ENV_FILE"; set +a

# ---------- 参数校验 ----------
MODE="${1:-}"
case "$MODE" in
    full|incr) ;;
    *) echo "用法: $0 full|incr"; exit 1 ;;
esac

# ---------- 参数与默认值 ----------
: "${MINIO_DATA_DIR:?请在 .env.backup 中配置 MINIO_DATA_DIR}"  # MinIO 数据目录（必填）
: "${REMOTE_HOST:?请在 .env.backup 中配置 REMOTE_HOST}"        # 目标机器 IP（必填）
: "${REMOTE_USER:?请在 .env.backup 中配置 REMOTE_USER}"        # 目标机器 SSH 用户（必填）
: "${REMOTE_DIR:?请在 .env.backup 中配置 REMOTE_DIR}"          # 目标机器存放根目录（必填）
REMOTE_PORT="${REMOTE_PORT:-22}"
SSH_KEY="${SSH_KEY:-}"
LOCAL_BACKUP_DIR="${LOCAL_BACKUP_DIR:-$SCRIPT_DIR/backups/minio}"  # 本机暂存目录
FULL_KEEP_DAYS="${FULL_KEEP_DAYS:-7}"
INCR_KEEP_DAYS="${INCR_KEEP_DAYS:-3}"

log() { echo "[$(date '+%F %T')] $*"; }
die() { log "[ERROR] $*"; exit 1; }

# 数据目录必须存在（防止路径填错后 cp 一个空目录，把"空"备份传上去）
[ -d "$MINIO_DATA_DIR" ] || die "MinIO 数据目录不存在: $MINIO_DATA_DIR"
# 转绝对路径：后续会 cd 进数据目录，相对路径会失效
MINIO_DATA_DIR="$(cd "$MINIO_DATA_DIR" && pwd)"
mkdir -p "$LOCAL_BACKUP_DIR"
LOCAL_BACKUP_DIR="$(cd "$LOCAL_BACKUP_DIR" && pwd)"

TS="$(date +%Y%m%d_%H%M%S)"                    # 本次时间戳（文件名用）
DAY="$(date +%Y%m%d)"                          # 日期（分目录用）
DEST_DIR="$LOCAL_BACKUP_DIR/$DAY"              # 本机今日备份目录: backups/minio/20261030/
STATE_DIR="$LOCAL_BACKUP_DIR/.state"
# 增量基线 marker 文件，两个作用:
#   1) 它的 mtime 是"上次备份完成时刻"，增量靠 find -newer 与它比较
#   2) 它的内容是上次备份开始时刻的时间戳（给人看/排障用）
MARKER="$STATE_DIR/last_backup"
mkdir -p "$DEST_DIR" "$STATE_DIR"

# ---------- 防重入锁 ----------
# 防止 full 与 incr 并发（原理同 mysql 版：mkdir 原子性 + pid 存活探测）
LOCK_DIR="$LOCAL_BACKUP_DIR/.lock"
if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ > "$LOCK_DIR/pid"
else
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "${OLD_PID:-}" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        die "已有备份进程在运行 (pid=$OLD_PID), 本次退出"
    fi
    log "[WARN] 检测到残留锁(进程已不存在), 自动清除后继续"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR"
    echo $$ > "$LOCK_DIR/pid"
fi
trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT

# 清理上次中断/上传失败遗留的未完成文件（只删 1 小时前的，避免误删进行中的任务）
find "$LOCAL_BACKUP_DIR" -name '*.part' -mmin +60 -delete 2>/dev/null || true

# ---------- SSH / 上传 ----------
# ssh 用 -p(小写) 指定端口，scp 用 -P(大写)，所以分开两个数组
# BatchMode=yes: 禁止交互输入，强制免密；StrictHostKeyChecking=no: 首次连接不询问指纹
SSH_OPTS=(-p "$REMOTE_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10)
SCP_OPTS=(-P "$REMOTE_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10)
if [ -n "$SSH_KEY" ]; then
    SSH_OPTS+=(-i "$SSH_KEY")
    SCP_OPTS+=(-i "$SSH_KEY")
fi

ssh_cmd() { ssh "${SSH_OPTS[@]}" "$REMOTE_USER@$REMOTE_HOST" "$@"; }

# 上传并保证远端只出现"完整文件"（先传 .uploading 临时名，传完再改名为最终名；
# 传输中途远端只有临时名，restore.sh 不会选中残缺文件）
upload_final() {
    ssh_cmd "mkdir -p '$REMOTE_DIR'" || die "无法连接目标机器 $REMOTE_HOST（检查网络与 SSH 免密配置）"
    scp -q "${SCP_OPTS[@]}" "$1" "$REMOTE_USER@$REMOTE_HOST:$REMOTE_DIR/.$2.uploading" \
        || die "上传失败: $2"
    ssh_cmd "mv '$REMOTE_DIR/.$2.uploading' '$REMOTE_DIR/$2'" || die "远端改名失败: $2"
}

# ---------- 清理过期备份（本地 + 远端） ----------
# 日期目录按 FULL_KEEP_DAYS、增量文件按 INCR_KEEP_DAYS 清理（原理同 mysql 版）
cleanup() {
    find "$LOCAL_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +"$FULL_KEEP_DAYS" -print0 2>/dev/null | xargs -0 -r rm -rf
    find "$LOCAL_BACKUP_DIR" -name 'incr_*.tar.gz' -mtime +"$INCR_KEEP_DAYS" -delete 2>/dev/null || true
    ssh_cmd "find '$REMOTE_DIR' -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +$FULL_KEEP_DAYS -print0 | xargs -0 -r rm -rf" >/dev/null 2>&1 || true
    ssh_cmd "find '$REMOTE_DIR' -name 'incr_*.tar.gz' -mtime +$INCR_KEEP_DAYS -delete" >/dev/null 2>&1 || true
    ssh_cmd "find '$REMOTE_DIR' -name '.*.uploading' -mmin +60 -delete" >/dev/null 2>&1 || true
}

if [ "$MODE" = "full" ]; then
    ############################################################
    # 全量备份：第 1 步 cp 快照, 第 2 步打包, 第 3 步上传
    ############################################################
    # 临时快照目录建在 LOCAL_BACKUP_DIR 下:
    #   - 与备份包同盘，后续不用跨盘搬运
    #   - 全量需要约 2 倍数据目录的磁盘空间（快照 + 压缩包），注意留足
    TMP="$(mktemp -d "$LOCAL_BACKUP_DIR/tmp.XXXXXX")"
    trap 'rm -rf "$TMP" "$LOCK_DIR" 2>/dev/null' EXIT   # 无论成败都清掉快照目录
    mkdir -p "$TMP/data"

    log "第 1 步: cp 快照数据目录 $MINIO_DATA_DIR ..."
    # cp -a 保留权限/时间戳/软链接等属性；源路径末尾的 "/." 表示复制"目录内容"本身
    cp -a "$MINIO_DATA_DIR"/. "$TMP/data/" || die "cp 快照失败（检查磁盘空间）"
    log "cp 完成: $(du -sh "$TMP/data" | cut -f1)"

    log "第 2 步: 打包 ..."
    OUT="$DEST_DIR/full_$TS.tar.gz"
    # tar -C 先切到快照目录，打包 "." 即快照全部内容
    # 包内路径形如 ./contract/xxx —— 相对路径，恢复时解压到数据目录即可对齐
    tar -C "$TMP/data" -czf "$OUT.part" . || { log "[ERROR] 打包失败（磁盘空间不足?）"; exit 1; }
    [ -s "$OUT.part" ] || die "打包结果为空"
    rm -rf "$TMP"                          # 快照用完即删，腾出磁盘
    trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT

    log "第 3 步: 上传 ..."
    upload_final "$OUT.part" "full_$TS.tar.gz"   # 先传临时名，成功才转正
    mv "$OUT.part" "$OUT"
    # 更新增量基线 marker（内容=当前时间戳；mtime=此刻，作为下次增量的比较基准）
    printf '%s\n' "$(date +%s)" > "$MARKER"
    log "全量备份完成并已上传: $(du -h "$OUT" | cut -f1)"
else
    ############################################################
    # 增量备份：cp 变更文件快照, 再打包, 再上传
    ############################################################
    [ -f "$MARKER" ] || die "无全量备份基线，请先执行: $0 full"
    # 基线时间在"一开始"就取好，关键点:
    #   本次增量的覆盖窗口 = [上次NOW, 本次NOW]，两个端点都取"开始时刻"，
    #   窗口首尾相接没有缝隙——不会出现"上次备份结束后、本次扫描前"被漏掉的
    NOW="$(date +%s)"

    TMP="$(mktemp -d "$LOCAL_BACKUP_DIR/tmp.XXXXXX")"
    trap 'rm -rf "$TMP" "$LOCK_DIR" 2>/dev/null' EXIT

    # 扫描自上次备份以来 新增/修改 的文件:
    #   find -newer "$MARKER" = mtime 比 marker 新
    #   -print0 / read -d '' = 文件名用 NUL 分隔，含空格/换行的文件名也安全
    N=0
    while IFS= read -r -d '' f; do
        # 同样先 cp 出副本再打包（与全量一致的"先复制后打包"原则）
        # --parents 按源路径结构复制: ./contract/xxx -> TMP/contract/xxx
        # 复制失败多半是文件在扫描后被删了，跳过即可（不算错误）
        cp -a --parents "$f" "$TMP/" 2>/dev/null \
            || { log "[WARN] 复制失败(文件可能已被删除), 跳过: $f"; continue; }
        N=$((N + 1))
    done < <(cd "$MINIO_DATA_DIR" && find . -type f -newer "$MARKER" -print0)

    if [ "$N" -eq 0 ]; then
        # 没有变更文件：不需要打包上传，直接推进基线即可
        log "无新增/修改文件，本次跳过"
        rm -rf "$TMP"
        trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT
    else
        log "发现 $N 个变更文件，打包 ..."
        OUT="$DEST_DIR/incr_$TS.tar.gz"
        # 包内相对路径 ./contract/xxx 与全量包一致，恢复时统一解压到数据目录
        tar -C "$TMP" -czf "$OUT.part" . || { log "[ERROR] 打包失败（磁盘空间不足?）"; exit 1; }
        [ -s "$OUT.part" ] || die "打包结果为空"
        rm -rf "$TMP"
        trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT
        # 关键顺序: 先上传成功、再更新基线
        #   如果先更新基线再上传，上传失败时这些文件就被当成"已备份"，永远丢了；
        #   基线不动，下次增量会重新扫描到这批文件，天然重试
        upload_final "$OUT.part" "incr_$TS.tar.gz"
        mv "$OUT.part" "$OUT"
        log "增量备份完成并已上传: $(du -h "$OUT" | cut -f1)"
    fi

    # 更新基线:
    #   内容写 NOW（排障用）
    #   touch -d "@$NOW" 把 mtime 设回"本轮开始时刻"——如果写成"结束时刻"，
    #   开始~结束之间被修改的文件下次就扫不到了（数据窗口缝隙）
    echo "$NOW" > "$MARKER"
    touch -d "@$NOW" "$MARKER"
fi

# 每次备份结束后清理过期备份（本地 + 远端）
cleanup
log "备份结束"
