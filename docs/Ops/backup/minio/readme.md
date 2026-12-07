---
draft: true
---

# MinIO 备份 / 恢复

MinIO 文件级备份恢复工具：直接备份数据目录（docker 挂载的 `./data`），全量 + 增量，按日期分目录存放并自动上传到目标机器。可复用于其他项目，只需修改 `.env.backup` / `.env.restore`。

- **源机器**（运行 MinIO）：填 `.env.backup`，用 `backup.sh`
- **目标机器**（172.31.12.215）：填 `.env.restore`，用 `restore.sh`
- 同一套脚本目录放到两台机器上即可

## 备份原理

| 类型 | 方式 | 频率 |
|------|------|------|
| 全量 | 第 1 步 `cp -a` 复制数据目录生成快照 → `tar czf` 打包 → 上传 | 每天 1 次（低峰） |
| 增量 | `cp` 上次备份后新增/修改的文件（基于 mtime）→ 打包 → 上传 | 30 分钟 ~ 1 小时 1 次 |

> 增量只捕获新增/修改，**不记录删除**；被删除的对象在下次全量中体现。
> 仅备份 `data` 数据目录，`config/`（证书等）不在备份范围。

备份文件结构（本地暂存与远端一致）：

```
/home/lwgs_contract_manage_app/minio/
  20261030/
    full_20261030_030000.tar.gz    # 全量（包内为 ./bucket/... 相对路径）
    incr_20261030_100000.tar.gz    # 增量
  20261031/
    ...
```

恢复 = 解压某个全量 + 按时间顺序应用其后所有增量（覆盖同名文件）。

## 一、源机器部署

```bash
# 1. 配置免密（增量频率高，必须免密）
ssh-keygen -t rsa -N "" -f ~/.ssh/id_rsa        # 已有可跳过
ssh-copy-id -p 22 root@172.31.12.215

# 2. 部署并配置
chmod +x backup.sh restore.sh
vi .env.backup          # 核对 MINIO_DATA_DIR 与实际挂载目录一致

# 3. 手动首跑验证
./backup.sh full
./backup.sh incr
```

定时任务（crontab -e）：

```cron
# 全量：每天 03:00（低峰）
0 3 * * * cd /backup/minio && ./backup.sh full >> /var/log/minio_backup_full.log 2>&1
# 增量：每 30 分钟
*/30 * * * * cd /backup/minio && ./backup.sh incr >> /var/log/minio_backup_incr.log 2>&1
```

## 二、目标机器部署

```bash
chmod +x backup.sh restore.sh
vi .env.restore         # 核对 MINIO_DATA_DIR / MINIO_COMPOSE_DIR 与目标机实际部署一致
./restore.sh list
```

目标机器的 MinIO 建议与源机器使用相同镜像版本（数据目录元数据格式需兼容）。

## 三、恢复（目标机器）

```bash
./restore.sh list               # 查看可用备份
./restore.sh                    # 恢复最新全量 + 其后所有增量（自动检测最新增量）
./restore.sh 20261030_030000    # 恢复指定全量 + 其后所有增量
CONFIRM=1 ./restore.sh          # 跳过交互确认
```

流程：gzip 完整性校验 → 交互确认 → 停止容器 → 现有数据目录改名留作回退（`data.bak.<时间戳>`）→ 解压全量 → 依次解压增量 → 启动容器。确认业务正常后手动删除 `.bak` 目录。

## 四、要求与注意

1. 全量备份需要约 **2 倍数据目录**的本地磁盘空间（cp 快照 + 压缩包），注意暂存目录所在盘容量。
2. 备份期间 MinIO 正常运行不受影响；全量 cp 期间正在写入的对象可能在本次备份中不完整，重要批量写入后建议手动跑一次全量。
3. 恢复会**整体替换**目标数据目录（原目录自动改名为 `*.bak.<时间戳>` 留作回退，不会丢失）。
4. `MINIO_COMPOSE_DIR` 留空则不操作容器，此时请先手动 `docker compose stop` 再恢复。
5. 上传使用 scp（先传 `.uploading` 临时名，传完自动改名，远端只出现完整文件）。
6. 本机暂存目录 `backups/minio` 与远端均按 `FULL_KEEP_DAYS` / `INCR_KEEP_DAYS` 自动清理。
