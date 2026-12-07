---
draft: true
---

# MySQL 备份 / 恢复

标准 MySQL 备份恢复工具：全量（mysqldump 一致性快照）+ 增量（binlog），备份文件按日期分目录存放并自动上传到目标机器。可复用于其他项目，只需修改 `.env.backup` / `.env.restore`。

- **源机器**（运行 MySQL）：填 `.env.backup`，用 `backup.sh`
- **目标机器**（172.31.12.215）：填 `.env.restore`，用 `restore.sh`
- 同一套脚本目录放到两台机器上即可

## 备份原理

| 类型 | 方式 | 频率 |
|------|------|------|
| 全量 | `mysqldump --single-transaction --source-data=2 --flush-logs`（InnoDB 一致性快照，不锁表，并记录 binlog 位点） | 每天 1 次 |
| 增量 | `FLUSH BINARY LOGS` 滚动后用 `mysqlbinlog` 导出上次位点之后的所有事件（SQL） | 30 分钟 ~ 1 小时 1 次 |

备份文件结构（本地暂存与远端一致）：

```
/home/lwgs_contract_manage_app/mysql/
  20261030/
    full_20261030_023000.sql.gz    # 全量
    incr_20261030_100000.sql.gz    # 增量（binlog 导出的 SQL）
  20261031/
    ...
```

恢复 = 导入某个全量 + 按时间顺序应用其后所有增量，可恢复到最近一次增量备份的时间点。

## 一、源机器部署

```bash
# 1. 配置免密（增量频率高，必须免密；脚本使用 BatchMode，密码登录会直接失败）
ssh-keygen -t rsa -N "" -f ~/.ssh/id_rsa        # 已有可跳过
ssh-copy-id -p 22 root@172.31.12.215

# 2. 部署并配置
chmod +x backup.sh restore.sh
vi .env.backup          # 填 MYSQL_PASSWORD 等

# 3. 手动首跑验证
./backup.sh full        # 全量（同时记录增量基线）
./backup.sh incr        # 增量
```

定时任务（crontab -e）：

```cron
# 全量：每天 02:30
30 2 * * * cd /backup/mysql && ./backup.sh full >> /var/log/mysql_backup_full.log 2>&1
# 增量：每 30 分钟
*/30 * * * * cd /backup/mysql && ./backup.sh incr >> /var/log/mysql_backup_incr.log 2>&1
```

## 二、目标机器部署

```bash
chmod +x backup.sh restore.sh
vi .env.restore         # 填恢复目标 MYSQL_PASSWORD 等
./restore.sh list       # 验证能看到备份文件
```

## 三、恢复（目标机器）

```bash
./restore.sh list               # 查看可用备份
./restore.sh                    # 恢复最新全量 + 其后所有增量（自动检测最新增量）
./restore.sh 20261030_023000    # 恢复指定全量 + 其后所有增量
CONFIRM=1 ./restore.sh          # 跳过交互确认
```

流程：gzip 完整性校验 → 交互确认 → 导入全量 dump → 按顺序应用增量。同名库表会被覆盖（dump 自带 DROP TABLE），不可撤销。

## 四、要求与注意

1. **增量依赖 binlog**：源库需 `log_bin=ON`（`SELECT @@log_bin;` 确认为 1）。备份账号需要 `RELOAD`（FLUSH LOGS）、`REPLICATION CLIENT`、`SELECT` 权限，建议直接用 root。
2. **binlog 保留时间必须大于增量保留周期**：8.0 看 `binlog_expire_logs_seconds`，5.7 看 `expire_logs_days`。binlog 被提前清理会导致增量链断裂（脚本检测到会报错并提示重新全量）。
3. 恢复目标实例需可覆盖（同名表 DROP 重建）；表建议全部 InnoDB，MyISAM 表无法保证一致性快照。
4. GTID：dump 已加 `--set-gtid-purged=OFF`；若源库开启 GTID，目标库也需开启 GTID 才能应用增量。
5. 8.0 客户端导 5.7 服务端报 `Unknown table 'COLUMN_STATISTICS'` 时，在 `.env.backup` 的 `DUMP_EXTRA_OPTS` 填 `--column-statistics=0`。
6. 上传使用 scp（先传 `.uploading` 临时名，传完自动改名，远端只出现完整文件）；本地上传失败时增量位点不推进，下次自动补传该区间。
7. 本机暂存目录 `backups/mysql` 与远端均按 `FULL_KEEP_DAYS` / `INCR_KEEP_DAYS` 自动清理；备份运行日志由 crontab 重定向保留。
8. 首次使用或恢复演练后，建议核对：表数量、关键表行数与源库一致。
