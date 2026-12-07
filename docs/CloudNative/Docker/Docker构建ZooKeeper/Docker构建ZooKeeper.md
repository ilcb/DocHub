---
title: Docker 构建 ZooKeeper
description: "Docker 构建 ZooKeeper（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-zookeeper"
hide_table_of_contents: false
keywords: ["Docker"]
tags: ["Docker", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---
## Docker 构建 ZooKeeper（docker-compose 部署版本）

`ZooKeeper` 是分布式协调服务。本文按 `docker-compose` 方式部署 `ZooKeeper` 单节点，镜像、端口、目录、容器名等全部集中在 `.env` 中管理。

> 如配合 `Kafka` 使用，建议改用「Docker构建Kafka」中的 KRaft 模式（无需 `ZooKeeper`）。

## 1. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/zookeeper/data`（`ZOOKEEPER_HOME/data`） | 数据快照（`dataDir`） | uid 1000 |
| `/data/runtime/docker/zookeeper/conf`（`ZOOKEEPER_HOME/conf`） | 配置（`zoo.cfg` 等） | uid 1000 |
| `/data/runtime/docker/zookeeper/datalog`（`ZOOKEEPER_HOME/datalog`） | 事务日志（`dataLogDir`） | uid 1000 |

> `.env` 只需配置 `ZOOKEEPER_HOME`，compose 自动派生并挂载其下的 `data` / `conf` / `datalog`。`ZOOKEEPER_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。

## 2. 创建宿主目录并初始化配置

bind mount 首次使用需先建目录并授权（容器内 zookeeper 用户 uid 1000）：

```bash
mkdir -p /data/runtime/docker/zookeeper/{data,conf,datalog}
chown -R 1000:1000 /data/runtime/docker/zookeeper
```

`/conf` 可以保持为空：官方入口脚本检测到 `zoo.cfg` 不存在时，会用镜像自带的默认值（含 `dataDir=/data`、`dataLogDir=/datalog`）自动生成。只有需要自定义时才复制一份样例再修改：

```bash
# 可选：把镜像内的 zoo_sample.cfg 复制到宿主 conf 目录作为自定义起点
docker run --rm -v /data/runtime/docker/zookeeper/conf:/mnt \
  --entrypoint sh zookeeper:3.9.1 -c 'cp /conf/zoo_sample.cfg /mnt/zoo.cfg'
chown 1000:1000 /data/runtime/docker/zookeeper/conf/zoo.cfg
```

## 3. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- ZooKeeper 环境变量（集中管理） ----------
ZOOKEEPER_IMAGE=zookeeper:3.9.1
ZOOKEEPER_CONTAINER_NAME=zookeeper
ZOOKEEPER_PORT=2181
# 宿主机服务根目录（compose 自动派生 data/conf/datalog 子目录）
ZOOKEEPER_HOME=/data/runtime/docker/zookeeper
TZ=Asia/Shanghai
```

## 4. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `ZOOKEEPER_IMAGE` | 镜像版本 | `zookeeper:3.9.1` |
| `ZOOKEEPER_CONTAINER_NAME` | 容器名 | `zookeeper` |
| `ZOOKEEPER_PORT` | 客户端端口 | `2181` |
| `ZOOKEEPER_HOME` | 服务根目录，compose 自动挂载 `data` / `conf` / `datalog` | `/data/runtime/docker/zookeeper` |
| `TZ` | 时区 | `Asia/Shanghai` |

> 镜像入口脚本会在 `zoo.cfg` 不存在时自动由 `zoo_sample.cfg` 生成默认配置；如需自定义，编辑 `${ZOOKEEPER_HOME}/conf/zoo.cfg` 后重启即可。

## 5. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  zookeeper:
    image: ${ZOOKEEPER_IMAGE}
    container_name: ${ZOOKEEPER_CONTAINER_NAME}
    restart: unless-stopped
    environment:
      TZ: ${TZ}
    ports:
      - "${ZOOKEEPER_PORT}:2181"
    volumes:
      - ${ZOOKEEPER_HOME:?set ZOOKEEPER_HOME}/data:/data
      - ${ZOOKEEPER_HOME:?set ZOOKEEPER_HOME}/conf:/conf
      - ${ZOOKEEPER_HOME:?set ZOOKEEPER_HOME}/datalog:/datalog
    healthcheck:
      test: ["CMD-SHELL", "zkServer.sh status >/dev/null 2>&1 || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 10

```

## 6. 启动

```bash
cd Docker构建ZooKeeper
docker compose up -d
docker compose ps
docker compose logs -f zookeeper
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

## 7. 验证

```bash
docker exec -it zookeeper /bin/bash ./bin/zkServer.sh status
# 输出 ZooKeeper JMX enabled by default / Mode: standalone 即正常
```

![容器状态](img/容器状态.jpg)
