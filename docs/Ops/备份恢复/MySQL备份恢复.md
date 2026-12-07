---
title: MySQL 备份恢复
description: "MySQL 备份恢复实战（mysqldump 全量 + binlog 增量）：双机架构、备份原理、crontab 部署、恢复流程与常见问题"
slug: "/ops/mysql-backup-restore"
hide_table_of_contents: false
keywords: ["MySQL", "mysqldump", "binlog", "备份", "恢复"]
tags: ["Docker", "MySQL", "CloudNative"]
date: 2026-10-30
categories: ["Ops"]
---

## MySQL 备份恢复（mysqldump 全量 + binlog 增量）

一套 MySQL 备份恢复工具，与 [Docker 构建 MySQL](../../CloudNative/Docker/Docker构建MySQL/Docker构建MySQL.md) 配套，物理机直接安装的 MySQL 也能用。思路不复杂：全量用 `mysqldump` 导出 InnoDB 一致性快照，增量基于 binlog 记录上次备份点之后的变更，文件按日期分目录，通过 scp 自动传到另一台机器保管。

备份期间业务读写不受影响（靠 MVCC 快照，不锁表）；增量每 30 分钟跑一次，出问题最多丢约 30 分钟的数据；备份放在另一台机器上，单机磁盘损坏不至于连备份一起丢。脚本和配置都在同一个目录，换项目只需要改 `.env`。

## 1. 整体架构

备份体系由两台机器、两个脚本、两份配置构成，同一套脚本目录复制到两台机器上即可：

> 注：本文所有 IP、路径、库名均为示例——目标机器 `192.168.10.20`、远端备份目录 `/home/backup/mysql`、示例库 `app_db`，部署时请替换为实际环境。

```
源机器（运行 MySQL）                              目标机器（192.168.10.20）
────────────────────────                        ────────────────────────
backup.sh full   每天 02:30   ─────scp────►      .../mysql/20261030/full_20261030_023000.sql.gz
backup.sh incr   每 30 分钟   ─────scp────►      .../mysql/20261030/incr_20261030_100000.sql.gz
                                                          │
                                                     restore.sh（故障时恢复）
```

| 角色     | 部署内容                     | 职责                                   |
| -------- | ---------------------------- | -------------------------------------- |
| 源机器   | `backup.sh` + `.env.backup`  | 运行 MySQL，定时执行全量/增量并上传    |
| 目标机器 | `restore.sh` + `.env.restore`| 存放备份文件，故障时执行恢复           |

## 2. 备份原理：全量与增量如何衔接

| 类型 | 方式                                                                                              | 频率            |
| ---- | ------------------------------------------------------------------------------------------------- | --------------- |
| 全量 | `mysqldump --single-transaction --source-data=2 --flush-logs`（InnoDB 一致性快照，并记录 binlog 位点） | 每天 1 次       |
| 增量 | `FLUSH BINARY LOGS` 滚动后，用 `mysqlbinlog` 导出上次位点之后的所有事件（可直接执行的 SQL）          | 30 分钟 ~ 1 小时 |

全量和增量是这样衔接的：全量导出某一时刻的数据快照，dump 文件头部以注释记录那一刻的 binlog 文件名和位点（`--source-data=2`）；位点记在 `.state/position` 基线文件里，增量从上次的位置续接，导出之后的全部变更；恢复时导入某个全量，再按时间顺序应用其后所有增量，数据即回到最近一次增量备份的时间点。

备份文件结构（本机暂存目录与远端一致）：

```
/backup/mysql/backups/mysql/          （远端: /home/backup/mysql/）
  20261030/
    full_20261030_023000.sql.gz       # 全量
    incr_20261030_100000.sql.gz       # 增量（binlog 导出的 SQL）
    incr_20261030_103000.sql.gz
  20261031/
    ...
```

> 文件名里的时间戳 `YYYYMMDD_HHMMSS` 就是备份的先后顺序，恢复脚本靠它挑选全量、排序增量。

## 3. 脚本与配置

| 文件          | 所在机器 | 作用                                             |
| ------------- | -------- | ------------------------------------------------ |
| `backup.sh`   | 源机器   | 执行全量（`full`）或增量（`incr`）备份并上传     |
| `restore.sh`  | 目标机器 | 列出/执行恢复                                    |
| `.env.backup` | 源机器   | 源 MySQL 连接、要备份的库、目标机器、保留策略    |
| `.env.restore`| 目标机器 | 备份文件目录、恢复目标 MySQL 连接                |

`.env.backup` 关键配置项：

| 配置项              | 必填 | 说明                                                                 |
| ------------------- | ---- | -------------------------------------------------------------------- |
| `MYSQL_HOST/PORT`   | 否   | 源 MySQL 地址，脚本跑在源机上，默认 `127.0.0.1:3306`                 |
| `MYSQL_USER/PASSWORD` | 是 | 备份账号，建议直接用 root（增量需要 FLUSH LOGS 等权限）              |
| `MYSQL_DATABASES`   | 是   | 要备份的库，空格分隔多个                                             |
| `MYSQL_BIN/MYSQLDUMP_BIN` | 否 | 客户端命令路径，不在 PATH 时填绝对路径                          |
| `DUMP_EXTRA_OPTS`   | 否   | 追加给 mysqldump 的额外参数，如 `--column-statistics=0`              |
| `REMOTE_HOST/PORT/USER/DIR` | 是 | 目标机器 SSH 信息与备份存放根目录                              |
| `SSH_KEY`           | 否   | SSH 私钥路径，留空用默认 `~/.ssh/id_rsa`                             |
| `LOCAL_BACKUP_DIR`  | 否   | 本机暂存目录，留空用脚本目录下的 `backups/mysql`                     |
| `FULL_KEEP_DAYS`    | 否   | 全量保留天数，默认 7，本地与远端按此自动清理                         |
| `INCR_KEEP_DAYS`    | 否   | 增量保留天数，默认 3                                                 |

`.env.restore` 只需要三样：`BACKUP_DIR`（备份文件目录，与源机器的 `REMOTE_DIR` 一致）、`MYSQL_USER/PASSWORD`（恢复目标实例的账号）。

> 四个文件的完整内容见文末「第 9 节 附录」，可直接复制为脚本与 `.env` 文件使用。

## 4. 源机器部署

### 4.1 前置条件：binlog 与账号权限

增量备份依赖 binlog，部署前先确认两项：

```bash
# binlog 必须开启，结果为 1
mysql -N -e "SELECT @@log_bin;"

# binlog 保留时间必须大于增量保留周期，否则增量链会断
# MySQL 8.0 看 binlog_expire_logs_seconds，5.7 看 expire_logs_days
mysql -e "SHOW VARIABLES LIKE 'binlog_expire_logs_seconds';"
```

备份账号需要 `RELOAD`（FLUSH LOGS）、`REPLICATION CLIENT`、`SELECT` 权限，建议直接用 root。

### 4.2 配置 SSH 免密

增量频率高，必须免密。脚本使用 `BatchMode=yes`，密码登录会直接失败：

```bash
ssh-keygen -t rsa -N "" -f ~/.ssh/id_rsa        # 已有可跳过
ssh-copy-id -p 22 root@192.168.10.20
```

### 4.3 部署脚本并手动首跑

```bash
chmod +x backup.sh restore.sh
vi .env.backup          # 填 MYSQL_PASSWORD、MYSQL_DATABASES 等

./backup.sh full        # 全量（同时记录增量基线位点）
./backup.sh incr        # 增量（验证位点续接正常）
```

两次手动执行都成功、目标机器上能看到 `full_*.sql.gz` 与 `incr_*.sql.gz` 后，再接入定时任务。

### 4.4 配置定时任务

`crontab -e`：

```cron
# 全量：每天 02:30（低峰期）
30 2 * * * cd /backup/mysql && ./backup.sh full >> /var/log/mysql_backup_full.log 2>&1
# 增量：每 30 分钟
*/30 * * * * cd /backup/mysql && ./backup.sh incr >> /var/log/mysql_backup_incr.log 2>&1
```

> 脚本自带防重入锁，cron 重叠触发时后到的进程会自动退出，不会并发执行。

## 5. 备份机制详解

排查问题或想改造脚本之前，可以先了解几个关键设计。

### 5.1 全量备份的关键参数

```
--single-transaction             InnoDB 一致性快照，靠 MVCC 拿到某一时刻的一致视图，不加表锁
--source-data=2                  在 dump 头部注释记录 binlog 文件名+位点（增量备份的起点）
--flush-logs                     导出前滚动 binlog，使位点落在新日志里，增量从此处续接
--hex-blob                       BLOB 字段按十六进制导出，防止二进制内容损坏
--triggers --routines --events   触发器、存储过程、事件一并导出（默认不导）
--no-tablespaces                 避免 MySQL 8.0 需要额外的 PROCESS 权限
--default-character-set=utf8mb4  显式字符集，避免中文乱码
--set-gtid-purged=OFF            防止源库 GTID 信息写入目标库造成 GTID 状态混乱
```

脚本会自动探测 mysqldump 版本：新版本用 `--source-data`，5.7 及更早只认 `--master-data`，无需手工区分。

### 5.2 增量备份的实现

每次增量按固定顺序执行：

1. 读取基线文件 `.state/position`，得到"上次备份到的 binlog 文件名与位点"；
2. 执行 `FLUSH BINARY LOGS` 滚动日志。正在写入的活跃 binlog 边写边读，可能读到半截事件，滚动后旧文件封存为完整文件，可以安全导出；
3. 用 `mysqlbinlog --start-position=位点` 从基线文件指定位点开始，把 `[基线文件 ... 滚动前的活跃文件]` 逐个导出为 SQL，拼接后 gzip 成一个增量文件。

位点之前的变更已经包含在全量 dump 里，`--start-position` 保证不会重复应用。滚动出的新空 binlog 成为下次增量的新基线（位点 4，即从头开始）。

### 5.3 位点管理与失败重试

位点推进有一个讲究：必须先上传成功，再推进位点。反过来做的话，上传失败时这段数据就被当成"已备份"跳过了，永远丢失；位点不动，下次增量会重新覆盖同一区间，相当于自带重试。

同理，基线 binlog 若已被 MySQL 按保留策略清掉（增量链断裂），脚本会直接报错要求重新全量，不会静默生成缺数据的增量。

### 5.4 传输完整性：.part 与 .uploading

- 本地落盘先写 `*.part` 临时文件，上传成功后才改名转正，避免留下"导出了一半"的文件；
- 上传到远端先传 `.uploading` 隐藏临时名，传完后远端 `mv` 改名落位（同一文件系统内改名是原子操作）；
- 这样远端任何时刻只有两种状态：临时名文件（恢复脚本不识别）或完整文件（恢复脚本可选），不会选中残缺备份；
- 上传中断/失败遗留的 `*.part` 与远端 `.uploading`，由脚本按"超过 60 分钟"自动清理，不误删进行中的任务。

### 5.5 防重入锁

用 `mkdir` 的原子性实现锁目录：加锁失败时读取锁内 PID 并用 `kill -0` 探活——进程还在就退出（本次 cron 不执行），进程已不在则视为残留死锁，自动清除后重抢。脚本退出时（无论正常/异常）由 `trap ... EXIT` 清理锁目录。

### 5.6 凭据安全

密码不写 `-p"密码"`（会出现在 `ps` 进程列表与 shell 历史里），而是每次生成 `mktemp` 临时配置文件配合 `--defaults-extra-file` 传入，文件 `chmod 600` 且脚本退出时自动删除：

```ini
[client]
host=127.0.0.1
port=3306
user=root
password=******
```

### 5.7 保留策略与自动清理

每次备份结束后，本地与远端同步清理：日期目录按 `FULL_KEEP_DAYS`（默认 7 天）、增量文件按 `INCR_KEEP_DAYS`（默认 3 天）删除过期文件；远端清理失败不影响备份本身（备份优先）。

## 6. 目标机器部署

```bash
chmod +x backup.sh restore.sh
vi .env.restore         # 填恢复目标 MYSQL_USER / MYSQL_PASSWORD
./restore.sh list       # 验证能看到源机器传来的备份文件
```

## 7. 恢复操作

### 7.1 用法

```bash
./restore.sh list               # 查看可用备份（不执行恢复）
./restore.sh                    # 恢复最新全量 + 其后所有增量（自动检测）
./restore.sh 20261030_023000    # 指定从某个全量开始恢复（如最新全量文件损坏时）
CONFIRM=1 ./restore.sh          # 跳过交互确认（无人值守/演练脚本）
```

### 7.2 恢复流程

脚本按以下步骤执行，任何一步失败立即停止：

1. 收集备份文件，按路径排序（即按时间先后）选择全量，筛选时间戳晚于它的所有增量；
2. 对全量与每个增量做 `gzip -t` 完整性预检，损坏文件在动数据库之前就拦下；
3. 交互确认（默认要求输入 `yes`）；
4. `gunzip` 导入全量 dump（自带 `CREATE DATABASE` / `DROP TABLE`，无需手动建库）；
5. 按时间戳升序依次应用增量，顺序错乱会导致外键/状态错乱，脚本强制升序。

> 恢复是破坏性操作：dump 内含 `DROP TABLE`，同名库表会被覆盖且不可撤销，确认目标实例可以被覆盖再动手。

### 7.3 恢复后核对

首次使用或恢复演练后，建议核对：表数量、关键表行数与源库一致；应用验证通过后这套备份才算真正可用。

## 8. 要求与常见问题

| 问题 | 说明与处理 |
| ---- | ---------- |
| binlog 未开启 | 增量备份无法使用（只能全量）。开启 binlog 后重新执行 `./backup.sh full` 建立基线 |
| 增量链断裂 | binlog 被提前清理（保留时间小于增量保留周期）导致位点丢失。脚本会报错，立即重新全量 |
| 表引擎 | 建议全部 InnoDB，MyISAM 表无法保证一致性快照 |
| GTID | dump 已加 `--set-gtid-purged=OFF`；若源库开启 GTID，目标库也需开启才能应用增量 |
| 8.0 客户端导 5.7 报 `Unknown table 'COLUMN_STATISTICS'` | 在 `.env.backup` 的 `DUMP_EXTRA_OPTS` 填 `--column-statistics=0` |
| 上传临时失败 | 位点不推进，下次增量自动补传该区间，无需人工干预 |
| 备份运行日志 | 由 crontab 重定向保留在 `/var/log/mysql_backup_*.log`，按时间戳排查 |

同类方案：MinIO 的文件级备份恢复见 [MinIO 备份恢复](./MinIO备份恢复.md)，两者共用同一套双机架构与可靠性设计。

## 9. 附录：完整脚本与配置

以下四个文件放在同一目录（即第 3 节的脚本目录），`chmod +x backup.sh restore.sh` 后按第 4 节（源机器）、第 6 节（目标机器）部署。`.env` 文件按实际环境修改，必填项留空会在脚本启动时报错提示。

### 9.1 backup.sh（源机器执行）

```bash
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
```

### 9.2 .env.backup（源机器配置模板）

```bash
##################################################
# MySQL 备份配置（【源机器】使用，配合 backup.sh）
#
# 用法: 修改本文件后执行 ./backup.sh full / ./backup.sh incr
# 规则: 必填项留空会导致脚本启动时报错提示；可选留空的项目使用默认值
##################################################

# ============ 源 MySQL 连接 ============
# 脚本在源机器上执行，数据库是本地真机安装，所以一般是 127.0.0.1
MYSQL_HOST=127.0.0.1
MYSQL_PORT=3306
# 备份账号（建议直接用 root，因为增量备份需要 FLUSH LOGS / REPLICATION CLIENT 权限）
MYSQL_USER=root
# MySQL 密码（必填，留空则脚本报错）
MYSQL_PASSWORD=
# 需要备份的数据库，多个用空格分隔（如: app_db app_db_dev）
MYSQL_DATABASES=app_db

# ============ 客户端工具 ============
# mysql / mysqldump 命令路径；不在 PATH 里时填绝对路径
MYSQL_BIN=mysql
MYSQLDUMP_BIN=mysqldump
# 追加给 mysqldump 的额外参数（空格分隔）。
# 例: 8.0 客户端导 5.7 服务端报 Unknown table 'COLUMN_STATISTICS' 时填:
#     DUMP_EXTRA_OPTS=--column-statistics=0
DUMP_EXTRA_OPTS=

# ============ 本机暂存目录 ============
# 备份文件先落本机、上传成功后再按保留策略清理
# 留空则使用脚本所在目录下的 backups/mysql
LOCAL_BACKUP_DIR=

# ============ 目标机器（备份存放地） ============
# 备份文件上传到这里，其下按日期分目录: REMOTE_DIR/20261030/full_xxx.sql.gz
REMOTE_HOST=192.168.10.20
REMOTE_PORT=22
REMOTE_USER=root
REMOTE_DIR=/home/backup/mysql
# SSH 私钥路径；留空使用默认 ~/.ssh/id_rsa。
# 必须先配置免密登录（ssh-copy-id），脚本用 BatchMode 强制免密，密码登录会直接失败
SSH_KEY=

# ============ 保留策略 ============
# 全量备份保留天数：日期目录超过该天数后，本地与远端自动删除
FULL_KEEP_DAYS=7
# 增量备份保留天数：增量文件超过该天数后自动删除
INCR_KEEP_DAYS=3
```

### 9.3 restore.sh（目标机器执行）

```bash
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
```

### 9.4 .env.restore（目标机器配置模板）

```bash
##################################################
# MySQL 恢复配置（【目标机器】使用，配合 restore.sh）
#
# 用法: 修改本文件后执行 ./restore.sh list / ./restore.sh
# 说明: 备份脚本上传文件到 BACKUP_DIR，本机是这些文件的存放地，
#       恢复就是把它们导入 BACKUP_DIR 下的 MYSQL_* 指向的 MySQL 实例
##################################################

# ============ 备份文件目录 ============
# 备份文件所在目录（其下按日期分目录），与源机器 .env.backup 的 REMOTE_DIR 一致
BACKUP_DIR=/home/backup/mysql

# ============ 恢复目标 MySQL ============
# 恢复到哪个实例（目标机器上真机安装的 MySQL，一般是 127.0.0.1）
MYSQL_HOST=127.0.0.1
MYSQL_PORT=3306
# 恢复账号（必填，建议 root）
MYSQL_USER=
# 恢复账号密码（必填）
MYSQL_PASSWORD=
```
