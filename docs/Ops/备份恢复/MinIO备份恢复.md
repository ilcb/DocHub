---
title: MinIO 备份恢复
description: "MinIO 备份恢复实战（数据目录文件级备份）：cp 快照 + mtime 增量、双机架构、crontab 部署、恢复流程与回退机制"
slug: "/ops/minio-backup-restore"
hide_table_of_contents: false
keywords: ["MinIO", "备份", "恢复", "Docker", "数据目录"]
tags: ["Docker", "MinIO", "CloudNative"]
date: 2026-10-30
categories: ["Ops"]
---

## MinIO 备份恢复（数据目录文件级备份）

一套 MinIO 备份恢复工具，与 [Docker 构建 MinIO](../../CloudNative/Docker/Docker构建MinIO/Docker构建MinIO.md) 配套，直接备份 docker-compose 挂载的 `./data` 数据目录（所有桶和 `.minio.sys` 元数据都在里面），不需要 MinIO 账号密码。全量先把数据目录复制成静止快照再打包上传；增量按文件 mtime 只捞上次备份之后新增或修改的文件。备份文件按日期分目录，自动传到另一台机器。

因为直接读数据目录，备份期间 MinIO 照常跑；增量每 30 分钟一次，出问题最多丢约 30 分钟的文件变更；备份放在另一台机器，单机磁盘损坏不至于连备份一起丢。脚本和配置在同一个目录，换项目只需要改 `.env`。

> 与 [MySQL 备份恢复](./MySQL备份恢复.md) 是同一套双机架构：源机器跑 `backup.sh`，目标机器跑 `restore.sh`，可靠性设计（原子上传、防重入锁、保留策略）完全一致。

## 1. 整体架构与备份原理

> 注：本文所有 IP、路径均为示例——目标机器 `192.168.10.20`，MinIO 部署目录 `/home/app/minio`（其下 `data/` 为数据目录），远端备份目录 `/home/backup/minio`，请按实际环境替换。

```
源机器（运行 MinIO）                              目标机器（192.168.10.20）
────────────────────────                        ────────────────────────
backup.sh full   每天 03:00   ─────scp────►      .../minio/20261030/full_20261030_030000.tar.gz
backup.sh incr   每 30 分钟   ─────scp────►      .../minio/20261030/incr_20261030_100000.tar.gz
                                                          │
                                                     restore.sh（故障时恢复）
```

| 类型 | 方式                                                                   | 频率            |
| ---- | ---------------------------------------------------------------------- | --------------- |
| 全量 | 第 1 步 `cp -a` 复制数据目录生成快照 → `tar czf` 打包 → 上传            | 每天 1 次（低峰）|
| 增量 | `cp` 上次备份后新增/修改的文件（基于 mtime）→ 打包 → 上传 → 推进基线    | 30 分钟 ~ 1 小时 |

恢复就是解压某个全量（还原整体文件布局），再按时间顺序解压其后的所有增量（同名文件被新版本覆盖），数据即回到最近一次增量备份的时间点。

> 有两点要知道：增量只捕获新增和修改，不记录删除，被删掉的对象要等下次全量才会从备份中消失；另外只备份 `data` 数据目录，`config/`（证书等）不在范围内，需要另行同步。

备份文件结构（本机暂存目录与远端一致），包内为 `./bucket/...` 相对路径：

```
/backup/minio/backups/minio/          （远端: /home/backup/minio/）
  20261030/
    full_20261030_030000.tar.gz       # 全量（包内 ./contract/xxx 相对路径）
    incr_20261030_100000.tar.gz       # 增量
  20261031/
    ...
```

> 文件名里的时间戳 `YYYYMMDD_HHMMSS` 就是备份的先后顺序，恢复脚本靠它挑选全量、排序增量。

## 2. 脚本与配置

| 文件           | 所在机器 | 作用                                             |
| -------------- | -------- | ------------------------------------------------ |
| `backup.sh`    | 源机器   | 执行全量（`full`）或增量（`incr`）备份并上传     |
| `restore.sh`   | 目标机器 | 列出/执行恢复（自动停止/启动容器）               |
| `.env.backup`  | 源机器   | 数据目录、目标机器、保留策略                     |
| `.env.restore` | 目标机器 | 备份文件目录、恢复目标数据目录、compose 目录     |

`.env.backup` 关键配置项：

| 配置项                    | 必填 | 说明                                                                 |
| ------------------------- | ---- | -------------------------------------------------------------------- |
| `MINIO_DATA_DIR`          | 是   | MinIO 数据目录，即 docker-compose.yml 中 volumes 映射的 `./data`     |
| `REMOTE_HOST/PORT/USER/DIR` | 是 | 目标机器 SSH 信息与备份存放根目录                                    |
| `SSH_KEY`                 | 否   | SSH 私钥路径，留空用默认 `~/.ssh/id_rsa`                             |
| `LOCAL_BACKUP_DIR`        | 否   | 本机暂存目录，留空用脚本目录下的 `backups/minio`；全量需约 2 倍数据目录空间 |
| `FULL_KEEP_DAYS`          | 否   | 全量保留天数，默认 7，本地与远端按此自动清理                         |
| `INCR_KEEP_DAYS`          | 否   | 增量保留天数，默认 3                                                 |

`.env.restore` 配置项：

| 配置项              | 必填 | 说明                                                                 |
| ------------------- | ---- | -------------------------------------------------------------------- |
| `BACKUP_DIR`        | 是   | 备份文件所在目录，与源机器 `.env.backup` 的 `REMOTE_DIR` 一致        |
| `MINIO_DATA_DIR`    | 是   | 目标机器 MinIO 的数据目录，恢复的文件解压到这里                      |
| `MINIO_COMPOSE_DIR` | 否   | 含 docker-compose.yml 的目录；配置后恢复时自动停/启容器，留空则需手动停止 |

> 四个文件的完整内容见文末「第 8 节 附录」，可直接复制为脚本与 `.env` 文件使用。

## 3. 源机器部署

```bash
# 1. 配置免密（增量频率高，必须免密；脚本使用 BatchMode，密码登录会直接失败）
ssh-keygen -t rsa -N "" -f ~/.ssh/id_rsa        # 已有可跳过
ssh-copy-id -p 22 root@192.168.10.20

# 2. 部署并配置
chmod +x backup.sh restore.sh
vi .env.backup          # 核对 MINIO_DATA_DIR 与实际挂载目录一致

# 3. 手动首跑验证
./backup.sh full        # 全量（同时建立增量基线）
./backup.sh incr        # 增量
```

两次手动执行都成功、目标机器上能看到 `full_*.tar.gz` 与 `incr_*.tar.gz` 后，接入定时任务（`crontab -e`）：

```cron
# 全量：每天 03:00（低峰）
0 3 * * * cd /backup/minio && ./backup.sh full >> /var/log/minio_backup_full.log 2>&1
# 增量：每 30 分钟
*/30 * * * * cd /backup/minio && ./backup.sh incr >> /var/log/minio_backup_incr.log 2>&1
```

> 脚本自带防重入锁，cron 重叠触发时后到的进程会自动退出，不会并发执行。

## 4. 备份机制详解

### 4.1 全量：先复制快照，再打包

全量分三步：

1. cp 快照：`cp -a` 把数据目录复制成一份"静止快照"。数据目录是 MinIO 正在写的地方，直接对线上目录 tar 打包属于边写边读，可能读到半截文件；先 `cp` 出快照，打包的就是静止副本，结果可控。`cp -a` 保留权限/时间戳/软链接等属性；
2. 打包：`tar -C 快照目录 -czf` 打包，包内是相对路径，恢复时解压到数据目录即可对齐；
3. 上传：scp 传输，成功后本地 `.part` 转正、远端改名落位。

两个实现细节：

- 临时快照目录建在本机暂存目录下（与备份包同盘），避免跨盘搬运；**全量需要约 2 倍数据目录的磁盘空间**（快照 + 压缩包），注意暂存目录所在盘容量；
- 快照用完即删，无论成败都由 `trap ... EXIT` 清理，不占磁盘。

### 4.2 增量：基于 mtime 的变更捕获

每次增量按固定顺序执行：

1. 读取基线 marker 文件 `.state/last_backup`，它的 mtime 就是"上次备份完成时刻"；
2. `find . -type f -newer "$MARKER"` 扫描 mtime 比 marker 新的所有文件（`-print0` 用 NUL 分隔，含空格/换行的文件名也安全）；
3. `cp -a --parents` 把变更文件按源路径结构复制到临时目录（保持 `./bucket/xxx` 层级，与全量包路径一致）；
4. tar 打包 → 上传 → 推进基线。

没有任何变更时直接推进基线，不生成空备份包。

### 4.3 基线时间窗口

增量覆盖窗口是 `[上次开始时刻, 本次开始时刻]`，两个端点都取本轮的**开始时刻**：

- 扫描开始前先把 `NOW=$(date +%s)` 取好，本轮窗口与上轮窗口首尾相接，不会出现"上次备份结束后、本次扫描前"被漏掉的时间段；
- 推进基线时用 `touch -d "@$NOW"` 把 marker 的 mtime 设回开始时刻。要是写成结束时刻，备份运行期间（开始到结束之间）被修改的文件，下轮就扫不到了，数据窗口就有了缝；
- 顺序上先上传成功，再更新基线。上传失败时基线不动，下轮增量会重新扫到这批文件，相当于自带重试；若先更新基线，失败批次就被当成"已备份"，永远丢失。

### 4.4 传输完整性与防重入

做法和 MySQL 版相同：

- 本地先写 `*.part` 临时文件，上传成功才转正；远端先传 `.uploading` 隐藏临时名，传完 `mv` 改名落位（改名在同一文件系统内是原子操作）——远端任何时刻只出现完整文件；
- `mkdir` 原子锁 + PID 探活防重入，残留死锁自动清除；
- 遗留的 `*.part`、远端 `.uploading` 按"超过 60 分钟"自动清理。

### 4.5 保留策略与自动清理

每次备份结束后，本地与远端同步清理：日期目录按 `FULL_KEEP_DAYS`（默认 7 天）、增量文件按 `INCR_KEEP_DAYS`（默认 3 天）删除过期文件；远端清理失败不影响备份本身（备份优先）。

## 5. 目标机器部署

```bash
chmod +x backup.sh restore.sh
vi .env.restore         # 核对 MINIO_DATA_DIR / MINIO_COMPOSE_DIR 与目标机实际部署一致
./restore.sh list       # 验证能看到源机器传来的备份文件
```

> 目标机器的 MinIO 建议与源机器使用**相同镜像版本**（数据目录元数据格式需兼容）。

## 6. 恢复操作

### 6.1 用法

```bash
./restore.sh list               # 查看可用备份（不执行恢复）
./restore.sh                    # 恢复最新全量 + 其后所有增量（自动检测）
./restore.sh 20261030_030000    # 指定从某个全量开始恢复
CONFIRM=1 ./restore.sh          # 跳过交互确认（无人值守/演练脚本）
```

### 6.2 恢复流程

脚本按以下步骤执行：

1. 收集备份文件，按路径排序选择全量，筛选时间戳晚于它的所有增量；
2. 对全量与每个增量做 `gzip -t` 完整性预检，损坏文件在动数据之前就拦下；
3. 交互确认（默认要求输入 `yes`）；
4. 自动停止 MinIO 容器（自动探测 `docker compose` v2 插件或 `docker-compose` v1 命令）——恢复期间不能有进程向数据目录写入，否则文件会被覆盖损坏；停止失败会警告并继续，由操作者自行确认容器已停；
5. 现有数据目录整体改名留作回退：`data` → `data.bak.<时间戳>`（同文件系统改名瞬时完成，不复制数据），再创建全新空目录作为恢复落点；
6. 解压全量 + 按时间升序依次解压增量（后面的覆盖前面的，最终即最新状态）；
7. 启动容器，只启动被本脚本停掉的那些，本来就没停的不动。

```
gzip 预检 → 交互确认 → 停止容器 → 数据目录改名 .bak.<时间戳>
         → 解压全量 → 依次解压增量 → 启动容器
```

### 6.3 回退机制

恢复会整体替换目标数据目录，原目录会自动改名为 `*.bak.<时间戳>` 留作回退，不会丢：

- 恢复结果不满意：删除新目录，把 `.bak.<时间戳>` 改回原名，启动容器即可切回；
- 确认业务正常后：手动删除 `.bak.<时间戳>` 目录释放磁盘。

若 `.env.restore` 未配置 `MINIO_COMPOSE_DIR`，脚本不操作容器，此时请先手动 `docker compose stop` 再恢复。

## 7. 要求与注意事项

| 事项 | 说明 |
| ---- | ---- |
| 磁盘空间 | 全量备份需要约 **2 倍数据目录**的本地磁盘空间（cp 快照 + 压缩包），注意暂存目录所在盘容量 |
| 备份期间业务 | MinIO 正常运行不受影响；全量 cp 期间正在写入的对象可能在本次备份中不完整，重要批量写入后建议手动跑一次全量 |
| 增量不记录删除 | 被删除的对象在下次全量中体现；恢复 = 全量 + 其后增量，最终状态不含"已删除文件"之外的信息差异 |
| 备份范围 | 仅 `data` 数据目录；`config/`（证书等）不在备份范围，需另行同步 |
| 版本一致 | 目标机器 MinIO 建议与源机器使用相同镜像版本（数据目录元数据格式需兼容） |
| 上传临时失败 | 基线不推进，下次增量自动重扫这批文件，无需人工干预 |
| 备份运行日志 | 由 crontab 重定向保留在 `/var/log/minio_backup_*.log`，按时间戳排查 |
| 恢复演练 | 首次使用或演练后核对：桶数量、关键对象可访问，再确认业务正常 |

## 8. 附录：完整脚本与配置

以下四个文件放在同一目录（即第 2 节的脚本目录），`chmod +x backup.sh restore.sh` 后按第 3 节（源机器）、第 5 节（目标机器）部署。`.env` 文件按实际环境修改，必填项留空会在脚本启动时报错提示。

### 8.1 backup.sh（源机器执行）

```bash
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
```

### 8.2 .env.backup（源机器配置模板）

```bash
##################################################
# MinIO 备份配置（【源机器】使用，配合 backup.sh）
#
# 用法: 修改本文件后执行 ./backup.sh full / ./backup.sh incr
# 说明: 文件级备份，直接备份数据目录，不需要 MinIO 账号密码
##################################################

# ============ MinIO 数据目录 ============
# docker-compose.yml 中 volumes 映射的 ./data 目录（容器内是 /data）
# 即源机器上 MinIO 的实际数据存放位置，含所有桶 + .minio.sys 元数据
MINIO_DATA_DIR=/home/app/minio/data

# ============ 本机暂存目录 ============
# 备份文件先落本机、上传成功后再按保留策略清理
# 留空则使用脚本所在目录下的 backups/minio
# ⚠️ 全量备份需要约 2 倍数据目录的磁盘空间（cp 快照 + 压缩包）
LOCAL_BACKUP_DIR=

# ============ 目标机器（备份存放地） ============
# 备份文件上传到这里，其下按日期分目录: REMOTE_DIR/20261030/full_xxx.tar.gz
REMOTE_HOST=192.168.10.20
REMOTE_PORT=22
REMOTE_USER=root
REMOTE_DIR=/home/backup/minio
# SSH 私钥路径；留空使用默认 ~/.ssh/id_rsa。
# 必须先配置免密登录（ssh-copy-id），脚本用 BatchMode 强制免密，密码登录会直接失败
SSH_KEY=

# ============ 保留策略 ============
# 全量备份保留天数：日期目录超过该天数后，本地与远端自动删除
FULL_KEEP_DAYS=7
# 增量备份保留天数：增量文件超过该天数后自动删除
INCR_KEEP_DAYS=3
```

### 8.3 restore.sh（目标机器执行）

```bash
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
```

### 8.4 .env.restore（目标机器配置模板）

```bash
##################################################
# MinIO 恢复配置（【目标机器】使用，配合 restore.sh）
#
# 用法: 修改本文件后执行 ./restore.sh list / ./restore.sh
# 说明: 恢复 = 解压备份包到 MINIO_DATA_DIR（目标机器 MinIO 的数据目录），
#       期间自动停止/启动容器（取决于 MINIO_COMPOSE_DIR 是否配置）
##################################################

# ============ 备份文件目录 ============
# 备份文件所在目录（其下按日期分目录），与源机器 .env.backup 的 REMOTE_DIR 一致
BACKUP_DIR=/home/backup/minio

# ============ 恢复目标（数据目录） ============
# 目标机器 MinIO 的数据目录（docker-compose 挂载的 ./data），恢复的文件解压到这里
# ⚠️ 恢复会整体替换该目录，原内容自动改名为 *.bak.<时间戳> 留作回退
MINIO_DATA_DIR=/home/app/minio/data

# ============ MinIO docker compose 目录 ============
# 含 docker-compose.yml 的目录；配置后恢复时自动: 停止容器 -> 恢复文件 -> 启动容器
# 留空则不操作容器（此时请先手动 docker compose stop 再恢复）
MINIO_COMPOSE_DIR=/home/app/minio
```
