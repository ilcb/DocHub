#!/usr/bin/env bash
############################################################
# MySQL 备份脚本（在【源机器】上执行）
#
# 用法:
#   ./backup.sh full   全量备份（建议每天 1 次，低峰期执行）
#   ./backup.sh incr   增量备份（建议 30 分钟 ~ 1 小时 1 次）
#
# 备份流程（full）:
#   ① 连接 MySQL 检查 -> ② mysqldump 导出一致性快照(不锁表)
#   -> ③ gzip 压缩 -> ④ 上传到目标机器(按日期分目录) -> ⑤ 解析并记录 binlog 位点
#
# 备份流程（incr）:
#   ① 读取上次记录的 binlog 位点 -> ② FLUSH BINARY LOGS 滚动日志
#   -> ③ mysqlbinlog 导出位点之后的新增事件(SQL) -> ④ 压缩上传 -> ⑤ 推进位点
#
# 全量与增量的衔接关系:
#   全量导出的是"某一时刻的数据快照"，同时记录那一刻的 binlog 位点；
#   增量导出的是"该位点之后的所有数据库变更"。
#   恢复时 = 全量快照 + 依次应用所有增量 = 完整还原到最新状态。
#
# 依赖工具: bash / mysqldump / mysql / mysqlbinlog / gzip / ssh / scp
# 配置: 同目录下 .env.backup（所有连接信息、目标机器、保留策略都在那里）
############################################################

# -e: 任何一条命令失败立即退出脚本（配合下方逻辑避免"失败后继续执行"）
# -u: 使用未定义变量时报错退出（防止变量名拼错导致静默错误）
# -o pipefail: 管道中任意一环失败，整个管道就算失败（否则只认最后一条命令的退出码）
set -euo pipefail

# BASH_SOURCE[0] 是脚本自身的路径，dirname 取所在目录，cd + pwd 转成绝对路径
# 这样无论从哪个目录调用本脚本，后续引用的相对路径都不会错
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------- 加载配置 ----------
# .env.backup 与脚本放在同一目录（源机器上）
ENV_FILE="$SCRIPT_DIR/.env.backup"
[ -f "$ENV_FILE" ] || { echo "[ERROR] 配置文件不存在: $ENV_FILE"; exit 1; }
# set -a 让 source 进来的所有变量自动 export；set +a 恢复原状
# 即：把 .env.backup 里的 KEY=VALUE 全部读入当前环境
set -a; source "$ENV_FILE"; set +a

# ---------- 参数校验 ----------
# 第一个参数必须是 full 或 incr，否则打印用法并退出
MODE="${1:-}"
case "$MODE" in
    full|incr) ;;
    *) echo "用法: $0 full|incr"; exit 1 ;;
esac

# ---------- 参数与默认值 ----------
# ${VAR:=默认值}  = 变量为空则赋予默认值（可选的配置项）
# ${VAR:?提示语}   = 变量为空则报错退出（必填的配置项，防止漏配后脚本"带病"运行）
: "${MYSQL_HOST:=127.0.0.1}"          # 源 MySQL 地址（脚本跑在源机上，一般是本机）
: "${MYSQL_PORT:=3306}"               # 源 MySQL 端口
: "${MYSQL_USER:?请在 .env.backup 中配置 MYSQL_USER}"    # MySQL 账号（必填）
: "${MYSQL_PASSWORD:=}"               # MySQL 密码（可以留空，例如用 socket 免密场景）
: "${MYSQL_DATABASES:?请在 .env.backup 中配置 MYSQL_DATABASES}"  # 要备份的库，空格分隔多个（必填）
MYSQL_BIN="${MYSQL_BIN:-mysql}"                     # mysql 客户端路径（不在 PATH 时填绝对路径）
MYSQLDUMP_BIN="${MYSQLDUMP_BIN:-mysqldump}"         # mysqldump 路径
DUMP_EXTRA_OPTS="${DUMP_EXTRA_OPTS:-}"              # 追加给 mysqldump 的额外参数（如 --column-statistics=0）
: "${REMOTE_HOST:?请在 .env.backup 中配置 REMOTE_HOST}"  # 目标机器 IP（必填）
: "${REMOTE_USER:?请在 .env.backup 中配置 REMOTE_USER}"  # 目标机器 SSH 用户（必填）
: "${REMOTE_DIR:?请在 .env.backup 中配置 REMOTE_DIR}"    # 目标机器上备份文件的存放根目录（必填）
REMOTE_PORT="${REMOTE_PORT:-22}"          # 目标机器 SSH 端口
SSH_KEY="${SSH_KEY:-}"                    # SSH 私钥路径，留空用默认 ~/.ssh/id_rsa
LOCAL_BACKUP_DIR="${LOCAL_BACKUP_DIR:-$SCRIPT_DIR/backups/mysql}"  # 本机暂存目录
FULL_KEEP_DAYS="${FULL_KEEP_DAYS:-7}"     # 全量备份保留天数（超期自动清理本地+远端）
INCR_KEEP_DAYS="${INCR_KEEP_DAYS:-3}"     # 增量备份保留天数

# ---------- 日志与错误处理 ----------
# log: 所有输出带时间戳，方便 cron 重定向到日志文件后按时间排查
# die: 打印错误后退出码 1（cron / 监控靠退出码判断成功与否）
log() { echo "[$(date '+%F %T')] $*"; }
die() { log "[ERROR] $*"; exit 1; }

# ---------- 路径与命名准备 ----------
# 转成绝对路径：后续会 cd 到其他目录，相对路径会失效
mkdir -p "$LOCAL_BACKUP_DIR"
LOCAL_BACKUP_DIR="$(cd "$LOCAL_BACKUP_DIR" && pwd)"
TS="$(date +%Y%m%d_%H%M%S)"    # 本次备份时间戳，用于文件名（如 20261030_023000）
DAY="$(date +%Y%m%d)"          # 今天的日期，用于按日期分目录
DEST_DIR="$LOCAL_BACKUP_DIR/$DAY"    # 本机今日备份目录：backups/mysql/20261030/
STATE_FILE="$LOCAL_BACKUP_DIR/.state/position"   # 增量基线文件：记录"备份到哪个 binlog 的哪个位点"
mkdir -p "$DEST_DIR" "$LOCAL_BACKUP_DIR/.state"

# ---------- 防重入锁 ----------
# 目的: 防止 full 与 incr 并发执行（例如 cron 触发重叠），并发会导致位点记录错乱
# 原理: mkdir 是原子操作——目录存在则失败；锁目录里的 pid 用来识别是"正在运行"还是"上次崩溃残留"
LOCK_DIR="$LOCAL_BACKUP_DIR/.lock"
if mkdir "$LOCK_DIR" 2>/dev/null; then
    # 加锁成功：把本进程 PID 写进锁目录
    echo $$ > "$LOCK_DIR/pid"
else
    # 加锁失败：可能别人正在跑，也可能是残留锁
    OLD_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "${OLD_PID:-}" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        # kill -0 只是探测进程是否存在；存在说明确实有人在跑
        die "已有备份进程在运行 (pid=$OLD_PID), 本次退出"
    fi
    # 进程已不存在 = 上次异常退出留下的死锁，自动清除后重抢锁
    log "[WARN] 检测到残留锁(进程已不存在), 自动清除后继续"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR"
    echo $$ > "$LOCK_DIR/pid"
fi
# 脚本无论正常/异常退出，都清理锁目录（rm -rf 连 pid 文件一起删，避免删不干净）
trap 'rm -rf "$LOCK_DIR" 2>/dev/null' EXIT

# 清理残留的未完成文件（上次中断/上传失败遗留的 *.part）
# -mmin +60 = 只删 1 小时前的，避免误删正在进行的备份
find "$LOCAL_BACKUP_DIR" -name '*.part' -mmin +60 -delete 2>/dev/null || true

# ---------- SSH / 上传 ----------
# SSH_OPTS / SCP_OPTS 是两个独立数组，因为:
#   ssh 指定端口用 -p（小写），scp 指定端口用 -P（大写），不能共用
# BatchMode=yes       : 禁止交互输入（密码提示会直接失败）——cron 环境下不会挂起等待；
#                       这也强制要求提前配好 SSH 免密
# StrictHostKeyChecking=no : 首次连接不询问"是否信任主机指纹"，自动写入 known_hosts
# ConnectTimeout=10   : 连不上 10 秒即报错，不无限等待
SSH_OPTS=(-p "$REMOTE_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10)
SCP_OPTS=(-P "$REMOTE_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10)
if [ -n "$SSH_KEY" ]; then
    # .env 里配置了私钥路径则加上 -i 参数
    SSH_OPTS+=(-i "$SSH_KEY")
    SCP_OPTS+=(-i "$SSH_KEY")
fi

# ssh_cmd: 在目标机器上远程执行一条命令（参数透传）
ssh_cmd() { ssh "${SSH_OPTS[@]}" "$REMOTE_USER@$REMOTE_HOST" "$@"; }

# upload_final: 上传并确保远端只出现"完整文件"
# 参数1 = 本地待上传文件（.part 后缀），参数2 = 远端最终文件名
# 为什么先传成 .uploading 临时名、传完再改名为最终名？
#   如果直接传最终名，传输中途远端就出现了这个文件，此时 restore.sh 可能选中
#   一个"传了一半"的残缺文件；改完名再落位，远端任何时刻只有两种状态：
#   临时名文件（restore 不识别）或完整文件（restore 可选）
upload_final() {
    # 先确保远端目录存在（mkdir -p 幂等，不存在才创建）
    ssh_cmd "mkdir -p '$REMOTE_DIR'" || die "无法连接目标机器 $REMOTE_HOST（检查网络与 SSH 免密配置）"
    # scp 上传为隐藏临时名；失败说明网络/磁盘问题，直接退出
    scp -q "${SCP_OPTS[@]}" "$1" "$REMOTE_USER@$REMOTE_HOST:$REMOTE_DIR/.$2.uploading" \
        || die "上传失败: $2"
    # 上传成功后改名落位（改名在同一文件系统内是原子操作）
    ssh_cmd "mv '$REMOTE_DIR/.$2.uploading' '$REMOTE_DIR/$2'" || die "远端改名失败: $2"
}

# ---------- 清理过期备份（本地 + 远端） ----------
# 日期目录按 FULL_KEEP_DAYS 清理，增量文件按 INCR_KEEP_DAYS 清理
# -mtime +N = 修改时间超过 N*24 小时；远端清理通过 ssh 远程执行 find
# 远端清理失败不致命（|| true），网络抖动时备份本身优先
cleanup() {
    # 本地：删除超过保留天数的日期目录
    find "$LOCAL_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +"$FULL_KEEP_DAYS" -print0 2>/dev/null | xargs -0 -r rm -rf
    # 本地：删除超过保留天数的增量文件
    find "$LOCAL_BACKUP_DIR" -name 'incr_*.sql.gz' -mtime +"$INCR_KEEP_DAYS" -delete 2>/dev/null || true
    # 远端：同样的两轮清理，通过 ssh 在目标机器上执行
    ssh_cmd "find '$REMOTE_DIR' -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +$FULL_KEEP_DAYS -print0 | xargs -0 -r rm -rf" >/dev/null 2>&1 || true
    ssh_cmd "find '$REMOTE_DIR' -name 'incr_*.sql.gz' -mtime +$INCR_KEEP_DAYS -delete" >/dev/null 2>&1 || true
    # 远端：清理上次中断残留的 .uploading 临时文件
    ssh_cmd "find '$REMOTE_DIR' -name '.*.uploading' -mmin +60 -delete" >/dev/null 2>&1 || true
}

# ---------- MySQL 客户端 ----------
# 为什么用临时配置文件（defaults-extra-file）而不是 -p"密码"？
#   -p 把密码写在命令行上，会出现在 ps 进程列表 / shell 历史里，等于明文泄露
#   defaults-extra-file 从文件读凭据，命令行干干净净；文件 chmod 600 仅本人可读
# mktemp 生成随机临时文件路径；EXIT trap 保证脚本退出时删除（不留凭据文件）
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
# 所有 mysql 系列命令统一带 --defaults-extra-file 使用
MYSQL=("$MYSQL_BIN" --defaults-extra-file="$CNF")
DUMP=("$MYSQLDUMP_BIN" --defaults-extra-file="$CNF")

# 连接测试：SELECT 1 能通才继续。提前失败能省去后面 mysqldump 白跑一次
"${MYSQL[@]}" -N -e "SELECT 1" >/dev/null 2>&1 \
    || die "无法连接 MySQL $MYSQL_HOST:$MYSQL_PORT（检查 .env.backup 账号密码）"

# 检查是否开启 binlog（增量备份的前提条件）：
#   @@log_bin = 1 说明开启了 binlog，可以做增量
#   @@log_bin = 0 则只能全量（脚本会提示，不会硬来）
LOG_BIN="$("${MYSQL[@]}" -N -e "SELECT @@log_bin" 2>/dev/null || echo 0)"

if [ "$MODE" = "full" ]; then
    ############################################################
    # 全量备份
    ############################################################
    # mysqldump 参数逐个说明:
    #   --single-transaction   : InnoDB 一致性快照。备份期间不加表锁、不阻塞业务读写，
    #                            靠 MVCC 拿到"某一时刻的一致视图"。表必须是 InnoDB 才保证一致。
    #   --hex-blob             : BLOB 字段按十六进制导出，防止二进制内容在传输/编码中损坏
    #   --triggers/--routines/--events : 触发器、存储过程、事件调度器一并导出（默认不导）
    #   --no-tablespaces       : 不导出表空间信息，避免 8.0 版本需要额外的敏感权限
    #   --default-character-set=utf8mb4 : 显式指定字符集，避免中文乱码
    DUMP_OPTS="--single-transaction --hex-blob --triggers --routines --events --no-tablespaces --default-character-set=utf8mb4"
    if [ "$LOG_BIN" = "1" ]; then
        # 开启 binlog 时追加两个关键参数:
        #   --source-data=2 : 在 dump 文件头部写一行注释记录"导出时刻的 binlog 文件名+位点"，
        #                     这就是后续增量备份的起点（脚本稍后从 dump 里解析这行）
        #   --flush-logs    : 导出前先滚动 binlog（当前日志写满封存、开新日志），
        #                     使 dump 记录的位点落在"新"日志里，增量从此处续接
        # 新版本 mysqldump 支持 --source-data，老版本(5.7-)只认 --master-data，自动探测
        if "$MYSQLDUMP_BIN" --help 2>/dev/null | grep -q -- '--source-data'; then
            DUMP_OPTS="$DUMP_OPTS --source-data=2 --flush-logs"
        else
            DUMP_OPTS="$DUMP_OPTS --master-data=2 --flush-logs"
        fi
    else
        log "[WARN] binlog 未开启，仅全量备份（无法增量备份/按时间点恢复）"
    fi
    # 8.0+ 支持 --set-gtid-purged；加 OFF 是防止恢复时把源库的 GTID 信息写入目标库
    # 导致目标库 GTID 状态混乱（仅当源库开了 GTID 时该参数有意义）
    if "$MYSQLDUMP_BIN" --help 2>/dev/null | grep -q -- '--set-gtid-purged'; then
        DUMP_OPTS="$DUMP_OPTS --set-gtid-purged=OFF"
    fi

    # 输出文件：日期目录下 full_时间戳.sql.gz
    # 备份失败时 mysqldump 的报错会写进 .err 文件，便于排查
    OUT="$DEST_DIR/full_$TS.sql.gz"
    ERR="$DEST_DIR/full_$TS.err"
    log "开始全量备份 [$MYSQL_DATABASES] -> $OUT"
    # 管道: mysqldump 导出 -> gzip 压缩 -> 写入 .part 临时文件
    # pipefail 保证 mysqldump 或 gzip 任一失败都会进入 if 分支
    # stderr 单独重定向到 .err，成功删除、失败时 tail 打印给用户看
    if ! "${DUMP[@]}" $DUMP_OPTS $DUMP_EXTRA_OPTS --databases $MYSQL_DATABASES 2>"$ERR" | gzip > "$OUT.part"; then
        log "[ERROR] mysqldump 失败，错误详情:"
        tail -n 5 "$ERR" >&2 || true
        exit 1
    fi
    # 空文件保护：1KB 都没有基本可以断定导出异常（库不存在/权限不足等）
    [ -s "$OUT.part" ] || { log "[ERROR] 全量备份结果为空，详情见 $ERR"; exit 1; }
    [ -s "$ERR" ] || rm -f "$ERR"

    # 上传（先 .part 后 mv，见 upload_final 注释）；上传成功才把本地 .part 转正
    upload_final "$OUT.part" "full_$TS.sql.gz"
    mv "$OUT.part" "$OUT"
    log "全量备份完成并已上传: $(du -h "$OUT" | cut -f1)"

    if [ "$LOG_BIN" = "1" ]; then
        # 解析增量基线：从 dump 文件头部找那行 CHANGE MASTER TO / CHANGE REPLICATION SOURCE TO
        #   8.0 老写法:  -- CHANGE MASTER TO MASTER_LOG_FILE='binlog.000005', MASTER_LOG_POS=157;
        #   8.4 新写法:  -- CHANGE REPLICATION SOURCE TO SOURCE_LOG_FILE='binlog.000005', SOURCE_LOG_POS=157;
        # 两种都兼容。grep -m1 只读第一处匹配即停，不用解压整个大文件
        HEADER="$(gzip -dc "$OUT" | grep -m1 -E "(MASTER_LOG_FILE|SOURCE_LOG_FILE)=" || true)"
        # 用 sed 正则分别抠出 binlog 文件名 和 位点数字
        BFILE="$(printf '%s' "$HEADER" | sed -n -E "s/.*(MASTER_LOG_FILE|SOURCE_LOG_FILE)='([^']+)'.*/\2/p")"
        BPOS="$(printf '%s' "$HEADER" | sed -n -E "s/.*(MASTER_LOG_POS|SOURCE_LOG_POS)=([0-9]+).*/\2/p")"
        if [ -n "$BFILE" ] && [ -n "$BPOS" ]; then
            # 写成 "文件名 位点" 两列，增量备份靠它续接
            printf '%s %s\n' "$BFILE" "$BPOS" > "$STATE_FILE"
            log "增量基线: $BFILE:$BPOS"
        else
            # 解析失败不阻塞全量，但提醒增量可能不可用
            log "[WARN] 未能解析 binlog 位点，增量备份可能不可用"
        fi
    fi
else
    ############################################################
    # 增量备份（基于 binlog）
    ############################################################
    [ "$LOG_BIN" = "1" ] || die "binlog 未开启，无法增量备份"
    [ -f "$STATE_FILE" ] || die "缺少全量备份基线，请先执行: $0 full"

    # 读取基线: 第一列=上次备份到的 binlog 文件名，第二列=位点
    read -r LAST_FILE LAST_POS < "$STATE_FILE"
    [ -n "$LAST_FILE" ] || die "增量基线文件内容异常: $STATE_FILE"
    [[ "$LAST_POS" =~ ^[0-9]+$ ]] || die "增量基线位点异常: $LAST_POS"

    # @@log_bin_basename = binlog 文件的完整路径前缀（如 /var/lib/mysql/binlog）
    # dirname 取目录部分，拼上文件名就能定位磁盘上的 binlog 文件
    BINLOG_BASENAME="$("${MYSQL[@]}" -N -e "SELECT @@log_bin_basename" 2>/dev/null || true)"
    [ -n "$BINLOG_BASENAME" ] || die "无法获取 binlog 路径（@@log_bin_basename）"
    BINLOG_DIR="$(dirname "$BINLOG_BASENAME")"

    # SHOW BINARY LOGS 列出当前所有 binlog 文件名（按序号递增）
    get_binlogs() { "${MYSQL[@]}" -N -e "SHOW BINARY LOGS" | awk '{print $1}'; }
    mapfile -t ALL_FILES < <(get_binlogs)
    [ "${#ALL_FILES[@]}" -gt 0 ] || die "SHOW BINARY LOGS 无结果"

    # 在文件列表里找基线文件名所在的下标
    # 找不到 = 基线 binlog 已被 binlog_expire_logs_seconds 清理掉了
    # 此时"全量之后的数据变更"永远丢了，增量链断裂，必须重新做全量
    START_IDX=-1
    for i in "${!ALL_FILES[@]}"; do
        if [ "${ALL_FILES[$i]}" = "$LAST_FILE" ]; then START_IDX="$i"; break; fi
    done
    [ "$START_IDX" -ge 0 ] || die "基线 binlog $LAST_FILE 已被清理，增量链断裂，请立即执行全量备份"

    # FLUSH BINARY LOGS：滚动日志（当前活跃 binlog 封存，创建新文件）
    # 为什么要先滚动？
    #   正在写入的活跃 binlog 是"边写边读"，可能读到半截事件；
    #   滚动后旧文件不再被写入，变成完整文件，可以安全导出
    #   新文件此刻是空的，下次增量再覆盖它
    "${MYSQL[@]}" -e "FLUSH BINARY LOGS" >/dev/null 2>&1 \
        || die "FLUSH BINARY LOGS 失败（需要 RELOAD 权限）"

    # 滚动后重新取列表（末尾多了一个刚创建的空文件）
    mapfile -t ALL_FILES < <(get_binlogs)
    # 捕获范围: [基线文件 ... 滚动前的活跃文件]，即下标 START_IDX 到倒数第 2 个
    # 最后一个(下标 len-1)是刚滚动出来的空文件，无需备份
    END_IDX=$(( ${#ALL_FILES[@]} - 2 ))
    NEW_ACTIVE="${ALL_FILES[${#ALL_FILES[@]}-1]}"    # 新活跃文件 = 下次增量的新基线
    if [ "$END_IDX" -lt "$START_IDX" ]; then END_IDX="$START_IDX"; fi

    OUT="$DEST_DIR/incr_$TS.sql.gz"
    log "开始增量备份: 基线 $LAST_FILE:$LAST_POS，覆盖至 ${ALL_FILES[$END_IDX]}"
    # mysqlbinlog 把 binlog 二进制翻译成可直接执行的 SQL
    #   --start-position: 从指定位点开始。基线文件里"位点之前的部分"已经包含在全量 dump 里，
    #                      必须跳过，否则恢复时会重复执行造成冲突
    #   位点就是 4（binlog 第一个事件的位置，即从头）时不加参数
    # 每个文件导出的 SQL 顺序拼接，整体 gzip 成 1 个增量文件
    # 注意: 此处的 exit 1 在管道子进程里，会随 pipefail 传播为整个管道失败
    if ! {
        for ((i = START_IDX; i <= END_IDX; i++)); do
            F="$BINLOG_DIR/${ALL_FILES[$i]}"
            if [ ! -f "$F" ]; then
                log "[ERROR] binlog 文件不存在: $F（可能已被清理，请立即执行全量备份）"
                exit 1
            fi
            if [ "$i" -eq "$START_IDX" ] && [ "$LAST_POS" -gt 4 ]; then
                mysqlbinlog --start-position="$LAST_POS" "$F"
            else
                mysqlbinlog "$F"
            fi
        done
    } | gzip > "$OUT.part"; then
        log "[ERROR] 增量导出失败（检查 mysqlbinlog 权限与 binlog 文件）"
        exit 1
    fi

    # 关键顺序: 先上传成功，再推进位点
    #   如果先推进位点再上传，上传失败时这部分数据就被"跳过"了，永远丢数据；
    #   位点不推进，下次增量会重新覆盖同一区间，天然重试
    upload_final "$OUT.part" "incr_$TS.sql.gz"
    mv "$OUT.part" "$OUT"
    # 推进基线: 新活跃文件 + 位点 4（4 = 从头开始，下次增量覆盖它的全部内容）
    printf '%s 4\n' "$NEW_ACTIVE" > "$STATE_FILE"
    log "增量备份完成并已上传: $(du -h "$OUT" | cut -f1)，新基线: $NEW_ACTIVE:4"
fi

# 每次备份结束后清理过期备份（本地 + 远端）
cleanup
log "备份结束"
