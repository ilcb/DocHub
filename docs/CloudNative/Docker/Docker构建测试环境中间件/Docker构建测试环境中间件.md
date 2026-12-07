---
title: Docker 构建测试环境中间件
description: "Docker 构建测试环境中间件（midware docker-compose 合集，按需独立启动）"
slug: "/cloud-native/docker/build-midware"
hide_table_of_contents: false
keywords: ["Docker", "docker-compose", "中间件"]
tags: ["Docker", "CloudNative", "中间件"]
date: 2026-12-07
categories: ["Docker"]
---

# Docker 构建测试环境中间件（midware 合集）

测试环境往往需要同时使用 `MySQL`、`Redis`、`MongoDB`、`Kafka`、`ELK`、`Nacos` 等一批中间件。把它们全部塞进一个 `docker-compose.yml` 里会导致启动慢、端口冲突、一个服务异常牵连全局；本文采用 **“一个中间件一个子目录、各自独立、按需启动”** 的组织方式（下文简称 `midware`），每个子目录自带 `docker-compose.yml`、`.env` 与所需配置。

整体约定：

- **宿主数据根目录统一为 `/data/runtime/docker/<服务>/...`**，数据直接落在宿主机，便于备份与迁移；
- 镜像、端口、目录、容器名等可配置项**全部集中在各子目录的 `.env`** 中；
- 目录只配一个 `*_HOME`，compose 自动引用 `*_HOME/data`、`*_HOME/logs`、`*_HOME/conf`，不再为每个子目录单独建变量。

各中间件的单独部署细节，可对照本系列的其他《Docker 构建 XXX》文档。

## 1. 目录结构

```text
midware/
├── mysql/      docker-compose.yml + .env + conf/my.cnf     （默认复用本地 MySQL，见下）
├── redis/      docker-compose.yml + .env + conf/redis.conf
├── mongo/      docker-compose.yml + .env
├── minio/      docker-compose.yml + .env
├── kafka/      docker-compose.yml + .env
├── nginx/      docker-compose.yml + conf/（nginx.conf、static/CXNDpfAXml.txt、logrotate/nginx）
├── elk/        docker-compose.yml + .env + conf/（es/kibana/logstash 配置、pipeline）
├── jenkins/    docker-compose.yml + .env（jenkins + sonarqube + postgres）
├── nacos/      docker-compose.yml + .env（standalone 内嵌存储，可选 MySQL 持久化）
├── onlyoffice/ docker-compose.yml + .env + conf/nginx/office.conf（postgres + 3 节点 + nginx LB）
├── opengauss/  docker-compose.yml + .env + init/（首次初始化建用户/库/schema）
├── postgresql/ docker-compose.yml + .env
├── prometheus/ docker-compose.yml + .env + conf/（prometheus + node-exporter + alertmanager + grafana + cadvisor）
├── rabbitmq/   docker-compose.yml + .env
├── rocketmq/   docker-compose.yml + .env + conf/broker.conf（namesrv + broker + console）
└── zookeeper/  docker-compose.yml + .env
```

## 2. 配置约定（都在各子目录 .env 里）

每个子目录的 `.env` 集中管理四类配置，改完重新 `docker compose up -d` 即可生效：

| 类型 | 变量命名 | 示例 |
|------|----------|------|
| 镜像版本 | `*_IMAGE` / `*_VERSION` | `REDIS_IMAGE=redis:7.2-alpine`、`GITLAB_VERSION=17.4.1-ce.0` |
| 宿主端口 | `*_PORT` | `REDIS_PORT=6379`、`MINIO_API_PORT=9000`、`NGINX_HTTP_PORT=80` |
| 宿主目录 | `*_HOME` | `MINIO_HOME=/data/runtime/docker/minio`、`NGINX_HOME=/data/runtime/docker/nginx` |
| 容器名 | `*_CONTAINER_NAME` | `REDIS_CONTAINER_NAME=test-redis` |

每个服务只配一个根目录变量（如 `KAFKA_HOME`、`MONGO_HOME`、`MYSQL_HOME`、`REDIS_HOME`、`MINIO_HOME`），compose 内部引用其子目录：

- **默认值** → `.env` 中预填 `/data/runtime/docker/<服务>`（统一约定，便于备份/迁移）；
- **必填** → compose 用 `${KAFKA_HOME:?set KAFKA_HOME}` 校验，变量为空时直接报错，避免拼出 `/data` 这类危险路径；
- **子目录** → 由 compose 派生，如 `${KAFKA_HOME}/data`、`${MYSQL_HOME}/conf`、`${NGINX_HOME}/logs`。

```bash
# 例：Kafka 的 .env 只写这一行目录配置
KAFKA_HOME=/data/runtime/docker/kafka
# compose 内实际挂载的是 ${KAFKA_HOME}/data -> /bitnami/kafka
```

## 3. 宿主目录与权限

`bind mount` 首次使用需先建目录并授权一次。容器内非 `root` 用户需能写宿主目录，按各镜像默认 `uid`：

```bash
mkdir -p /data/runtime/docker/{gitlab/{config,logs,data},kafka/data,minio/data,mongo/data,mysql/{data,logs,conf},nginx/{html,logs,ssl,conf},redis/{data,conf},elk/{elasticsearch/data,logstash/data,conf},sonarqube/{postgres,data,logs,extensions},jenkins/data,nacos/{logs,data},prometheus/{data,alertmanager,grafana,conf},rabbitmq/data,rocketmq/{nameserver/logs,broker/{logs,store},conf},zookeeper/{data,conf,datalog},postgres/data,onlyoffice/{postgres,rabbitmq,redis,fonts,conf,documentserver/{8091,8092,8093}/{logs,data,lib}},opengauss/{data,backup}}

chown -R 999:999   /data/runtime/docker/{mongo,mysql,redis,sonarqube,postgres}
chown -R 999:999   /data/runtime/docker/onlyoffice/{postgres,rabbitmq,redis}
chown -R 1000:1000 /data/runtime/docker/{elk,jenkins,zookeeper}
chown -R 1001:1001 /data/runtime/docker/kafka
chown -R 3000:3000 /data/runtime/docker/rocketmq
chown -R 65534:65534 /data/runtime/docker/prometheus/{data,alertmanager}
chown -R 472:472   /data/runtime/docker/prometheus/grafana
chown -R 101:101   /data/runtime/docker/nginx/logs           # nginx worker uid 101（写日志）
# gitlab（容器内 root 运行）与 minio（已设 user: root）无需授权；nginx/html、nginx/ssl 只读即可
```

> **目录权限**是 `bind mount` 最常见的报错来源：出现 `Permission denied`、`Could not create local repository` 之类错误时，先核对宿主目录属主是否为上表对应 `uid`。

目录映射遵循以下原则（各分篇的 compose 已按此实现）：

1. **数据目录挂到镜像默认路径**：`Elasticsearch` → `/usr/share/elasticsearch/data`，`Prometheus` → `/prometheus`，`RocketMQ` → `/home/rocketmq/store`，`ZooKeeper` → `/data` + `/datalog`，`Redis` → `/data`。不要自创路径，否则镜像内的启动脚本找不到数据。
2. **配置只读挂载**：配置文件/目录统一加 `:ro`；MySQL/Redis 这类按“目录”加载配置的镜像，优先挂目录而不是单个文件（宿主文件不存在时 Docker 会把它建成目录，导致服务启动失败）。
3. **不挂用不到的目录**：单节点 `MongoDB` 不需要 `/data/configdb`；`OnlyOffice` 使用外部 `PostgreSQL` 后不需要再挂 `/var/lib/postgresql`；空的 `/home/nacos/conf` 会覆盖镜像默认配置，默认不挂。
4. **多实例不共享可写缓存**：`OnlyOffice` 每个实例使用独立的 `logs/data/lib`，只共享数据库、`RabbitMQ` 与 `Redis`。
5. **一个服务一个根目录**：`.env` 只配 `*_HOME`，compose 内部引用 `*_HOME/data`、`*_HOME/logs`、`*_HOME/conf`；变量用 `:?` 设为必填，避免空值被拼成 `/data`。

## 4. 按需启动

进入对应子目录执行 `docker compose up -d` 即可，**各中间件互不影响**：

```bash
cd midware/redis && docker compose up -d      # 只启动 Redis
cd midware/mongo && docker compose up -d      # 只启动 MongoDB
cd midware/minio && docker compose up -d      # 只启动 MinIO
cd midware/kafka && docker compose up -d      # 只启动 Kafka
cd midware/nginx && docker compose up -d      # 只启动 Nginx（反代/负载均衡）
cd midware/elk && docker compose up -d        # 只启动 ELK（es + kibana + logstash，首次启动需设密码，见下）
cd midware/jenkins && docker compose up -d    # 只启动 Jenkins + SonarQube + PostgreSQL
cd midware/nacos && docker compose up -d      # 只启动 Nacos
cd midware/onlyoffice && docker compose up -d # 只启动 OnlyOffice 集群（3 节点 + nginx LB）
cd midware/opengauss && docker compose up -d  # 只启动 openGauss（首次启动自动初始化）
cd midware/postgresql && docker compose up -d # 只启动 PostgreSQL
cd midware/prometheus && docker compose up -d # 只启动监控全家桶（prometheus/grafana/alertmanager/cadvisor）
cd midware/rabbitmq && docker compose up -d   # 只启动 RabbitMQ
cd midware/rocketmq && docker compose up -d   # 只启动 RocketMQ（namesrv + broker + console）
cd midware/zookeeper && docker compose up -d  # 只启动 ZooKeeper
```

通用命令（在任一子目录下）：

```bash
docker compose config      # 校验语法 / 查看变量展开（不启动）
docker compose ps          # 查看状态 / 健康检查
docker compose logs -f     # 跟踪日志
docker compose down        # 停止并移除容器（数据保留）
docker compose down -v     # 仅清空命名卷；宿主目录（/data/runtime/docker/<服务>）数据不受影响，需手动删除
```

## 5. 端口规划与冲突规避

默认端口若同时启动会撞车，同一台机器按需错开（改对应 `.env` 端口即可）：

| 冲突端口 | 涉及服务 | 规避方式 |
|---------|---------|---------|
| `80/443` | gitlab、nginx、onlyoffice（LB） | 不要同时启动，或改用 `NGINX_HTTP_PORT` / `ONLYOFFICE_LB_PORT` 错开 |
| `9000` | minio(API)、sonarqube | 二选一启动，或改 `MINIO_API_PORT` / `SONAR_PORT` |
| `9093` | kafka(controller)、prometheus(alertmanager) | 错开 `KAFKA_CONTROLLER_PORT` / `ALERTMANAGER_PORT` |

以下端口已默认错开，互不影响：`9080`（rocketmq console）、`9210`（cadvisor，避开 ES 的 9200）、`3000`（grafana）、`15672`（rabbitmq 管理台）、`8848/9848`（nacos）。

## 6. 端口 / 密码约定（对齐 app/，无需改配置即可连通）

| 中间件 | 端口 | 关键账号 / 密码 |
|--------|------|-----------------|
| MySQL | 3306（本地实例） | `root / <见 .env>` |
| Redis | 6379 | 密码 `<见 .env>`（非生产的 6279） |
| MongoDB | 27017 | `admin / <见 .env>` |
| MinIO | 9000(API) / 9001(UI) | `<见 .env>` |
| Kafka | 9092 / 9093 | KRaft 单节点，PLAINTEXT |
| Nginx | 80 / 443 | 生产反代配置（SSL + 双节点 upstream） |
| ELK | 9200 / 5601 / 4560 | `elastic / <见 .env>`（首次启动按文档设置） |
| Jenkins | 8080 / 50000 | 初始密码见 `/var/jenkins_home/secrets/initialAdminPassword` |
| SonarQube | 9000 | `admin / admin`（首次登录强制改密） |
| Nacos | 8848 / 9848 | `nacos / nacos` |
| OnlyOffice | 80（nginx LB） | 3 节点 8091-8093，JWT 关闭 |
| openGauss | 15432 | `omm / <见 .env>`；业务账号密码见 `.env` |
| PostgreSQL | 5432 | `postgres / <见 .env>` |
| Prometheus | 9090 / 3000 / 9093 / 9210 | grafana admin 密码在 `.env` |
| RabbitMQ | 5672 / 15672 | `admin / <见 .env>` |
| RocketMQ | 9876 / 10911 / 10909 / 9080 | 控制台默认免登录 |
| ZooKeeper | 2181 | - |

> 备份 / 恢复脚本见项目根的 `backup/` 目录。

## 7. 专项说明

### 7.1 MySQL 默认复用本地实例

`midware/mysql/` 默认**不启动容器**（`.env` 中 `MYSQL_IMAGE` 注释、服务挂在 `container` profile 下），以复用本机已装的 `MySQL`，避免 `3306` 端口冲突与重复下载。

如需改用容器跑 `MySQL`：

```bash
# 1) 取消 midware/mysql/.env 中 MYSQL_IMAGE 一行的注释
# 2) 带 profile 启动
cd midware/mysql && docker compose --profile container up -d
```

### 7.2 Nginx 保持生产原样

`midware/nginx/` 内容与生产一致：`SSL`、双节点 `upstream`、域名 `www.yns-cxfw.com`。配置就近放在 `conf/` 下，其余可配置项集中在 `.env`：

- 镜像 / 容器名 / 端口：`NGINX_IMAGE`、`NGINX_CONTAINER_NAME`、`NGINX_HTTP_PORT`、`NGINX_HTTPS_PORT`
- 根目录：`NGINX_HOME`（默认 `/data/runtime/docker/nginx`）；`conf/`、`ssl/`、`logs/`、`html/` 均由 compose 自动派生
- SSL 证书：`${NGINX_HOME}/ssl`（需存在 `server.crt` / `server.key`）
- 日志目录：`${NGINX_HOME}/logs`（`logrotate` 已同步该路径）
- 静态首页目录：`${NGINX_HOME}/html`

> `conf/nginx.conf` 里 `upstream` 目前指向 `127.0.0.1` 的 `180xx` 端口（生产网关地址），测试时请改成 `app/` 里各服务的实际地址 / 端口。

### 7.3 openGauss 首次启动自动建库

`midware/opengauss/` 使用官方镜像 `opengauss/opengauss-server:latest`，容器内固定 `5432`，宿主机默认映射 **`15432`**（避开本机 `PostgreSQL`）。

- **初始化只执行一次**：数据目录 `OPENGAUSS_DATA_DIR`（默认 `/data/runtime/docker/opengauss/data`）必须为空才会触发；已有数据时 `GS_PASSWORD` 及 `init/` 脚本均不生效。
- **自动创建的账号 / 库**（见 `init/01-init-db.sh`）：

  | 用户 | 密码 | 数据库 | 兼容模式 | 默认 schema |
  |------|------|--------|----------|-------------|
  | mpass | `OPENGAUSS_APP_DB_PASSWORD`（默认 `Admin@123456`） | phone_plus | B（MySQL 兼容） | mpass |
  | uc | 同上 | user_center | B（MySQL 兼容） | uc |

- **备份目录**：宿主 `OPENGAUSS_BACKUP_DIR`（默认 `/data/runtime/docker/opengauss/backup`）挂载到容器 `/backup`，`gs_dump` 生成的 dump 直接落在宿主机。容器内 `omm` 的 **`uid=70`**，如需 `omm` 读写该目录，先授权一次：

  ```bash
  mkdir -p /data/runtime/docker/opengauss/backup
  chown -R 70:70 /data/runtime/docker/opengauss/backup
  ```

  ```bash
  # 备份 user_center（文件落宿主 .../opengauss/backup/user_center_20261205.sql）
  # 注意：openGauss 的 gs_dump 数据库名是位置参数，不是 -d
  docker compose exec opengauss su - omm -c \
    "gs_dump -p 5432 user_center -f /backup/user_center_20261205.sql"
  ```

- **用备份目录恢复已有 dump**（以 `user_center.uc`、`phone_plus.mpass` 为例，放入宿主备份目录后在容器内即 `/backup/...`）：

  ```bash
  # 1) 授权给 omm（uid=70）
  chown -R 70:70 /data/runtime/docker/opengauss/backup

  # 2) 目标库/用户不存在时先创建（全新实例也可由 init/01-init-db.sh 自动创建）
  docker compose exec opengauss su - omm -c \
    "gsql -d postgres -p 5432 -c \"CREATE USER IF NOT EXISTS mpass WITH PASSWORD 'Admin@123456'; CREATE USER IF NOT EXISTS uc WITH PASSWORD 'Admin@123456'; CREATE DATABASE IF NOT EXISTS phone_plus ENCODING 'UTF8' OWNER mpass TEMPLATE template0 DBCOMPATIBILITY 'B'; CREATE DATABASE IF NOT EXISTS user_center ENCODING 'UTF8' OWNER uc TEMPLATE template0 DBCOMPATIBILITY 'B';\""

  # 3) dump 内含 CREATE SCHEMA；目标 schema 已存在时先删掉，否则恢复会报 already exists
  docker compose exec opengauss su - omm -c \
    "gsql -d phone_plus -p 5432 -c 'DROP SCHEMA IF EXISTS mpass CASCADE;'"
  docker compose exec opengauss su - omm -c \
    "gsql -d user_center -p 5432 -c 'DROP SCHEMA IF EXISTS uc CASCADE;'"

  # 4) 恢复（ON_ERROR_STOP=1 表示遇错立即停止）
  docker compose exec opengauss su - omm -c \
    "gsql -d phone_plus -p 5432 -v ON_ERROR_STOP=1 -f /backup/phone_plus.mpass"
  docker compose exec opengauss su - omm -c \
    "gsql -d user_center -p 5432 -v ON_ERROR_STOP=1 -f /backup/user_center.uc"

  # 5) 校验
  docker compose exec opengauss su - omm -c \
    "gsql -d phone_plus -p 5432 -c '\\dt mpass.*'"
  docker compose exec opengauss su - omm -c \
    "gsql -d user_center -p 5432 -c '\\dt uc.*'"
  ```

  > 若导出时加了 `--clean`，dump 自带 `DROP`，可跳过第 3 步；若 dump 为自定义 / 目录格式（`gs_dump -F c/d/t`），改用 `gs_restore -d <库名> -p 5432 /backup/<文件>` 恢复，不要用 `gsql -f`。

  新增 / 调整挂载后执行 `docker compose up -d` 重建容器（数据目录与备份目录均保留）；若宿主机 `Docker` 不支持在线改挂载，先 `docker compose down`（不要加 `-v`）再 `up -d`。

- **应用连接串**：

  ```text
  jdbc:opengauss://<host>:15432/phone_plus?currentSchema=mpass
  jdbc:opengauss://<host>:15432/user_center?currentSchema=uc
  ```

- **进入容器手工维护**：

  ```bash
  docker compose exec opengauss su - omm
  gsql -d postgres -p 5432 -r
  ```

- 修改 `.env` 中的密码后，对**已初始化**的实例不会自动生效，需进入库执行 `ALTER USER ... PASSWORD ...`；`GS_PASSWORD` 只在首次初始化时写入。

### 7.4 ELK 首次启动需设置密码

`elasticsearch` / `kibana` / `logstash` 镜像默认开启 `xpack` 安全。`elastic` 用户密码由 `.env` 的 `ELASTIC_PASSWORD` 在首次启动时自动写入；其它内置用户需单独重置：

```bash
docker compose exec elasticsearch elasticsearch-reset-password -u kibana_system -i
docker compose exec elasticsearch elasticsearch-reset-password -u logstash_system -i
```

再把设置的密码同步到 `elk/.env` 的 `KIBANA_PASSWORD / LOGSTASH_PASSWORD`，然后 `docker compose up -d` 重建 `kibana` / `logstash`。详见《Docker 构建 ELK》。

### 7.5 避免重复下载镜像

各 `.env` 里的镜像 `tag` 若与本地已有镜像一致，`Docker` 会直接复用、不会重拉。核对：

```bash
docker images | grep -E "redis|mongo|minio|kafka|nginx"
```

`tag` 对不上时，把对应 `.env` 的 `*_IMAGE` 改成本地已有的 `tag` 即可。

## 8. 常见问题

**容器内 `Maven` 报 `Could not create local repository`**：确认 `/var/jenkins_home` 挂载目录属主为容器内用户（如 `1000`），或调整对应 `*_HOME` 下子目录的权限。

**`Permission denied` 写宿主目录失败**：按第 3 节重新 `chown` 对应 `uid`，注意 `ls -ln` 查看数字属主而不是用户名。

**`down -v` 后数据还在**：`-v` 只删除 `Docker` 命名卷，`bind mount` 的宿主目录 `/data/runtime/docker/<服务>` 不受影响，需手动删除。

**端口被占用**：按第 5 节调整 `.env` 端口，`docker compose config` 可先校验变量展开是否正确。

**`SonarQube` 起不来**：内嵌 `Elasticsearch` 需要宿主内核参数支持，执行：

```bash
sudo sysctl -w vm.max_map_count=262144
echo "vm.max_map_count=262144" | sudo tee -a /etc/sysctl.conf
```
