---
title: Docker 构建 RocketMQ
description: "Docker 构建 RocketMQ（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-rocketmq"
hide_table_of_contents: false
keywords: ["Docker"]
tags: ["Docker", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---
## Docker 构建 RocketMQ（docker-compose 部署版本）

`RocketMQ` 是阿里巴巴开源的消息中间件。本文按 `docker-compose` 方式部署 **NameServer（9876）+ Broker（10911/10909）+ Console 控制台（9080）** 三个组件，镜像、端口、目录、容器名等全部集中在 `.env` 中管理。

## 1. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/rocketmq/nameserver/logs`（`ROCKETMQ_HOME/nameserver/logs`） | NameServer 日志 | uid 3000 |
| `/data/runtime/docker/rocketmq/broker/logs`（`ROCKETMQ_HOME/broker/logs`） | Broker 日志 | uid 3000 |
| `/data/runtime/docker/rocketmq/broker/store`（`ROCKETMQ_HOME/broker/store`） | Broker 消息存储 | uid 3000 |
| `/data/runtime/docker/rocketmq/conf`（`ROCKETMQ_HOME/conf`） | 配置文件（`broker.conf`） | 只读 |

> `.env` 只需配置 `ROCKETMQ_HOME`，compose 自动派生并挂载其下的 `nameserver/logs` / `broker/logs` / `broker/store` / `conf`。`ROCKETMQ_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。
>
> `apache/rocketmq` 镜像默认以 `rocketmq`（uid 3000）运行，家目录是 `/home/rocketmq`。日志与存储必须挂到 `/home/rocketmq/logs`、`/home/rocketmq/store`；挂到 `/root/...` 会因无写权限而丢数据。NameServer 不落盘消息，只保留日志即可。

## 2. 创建宿主目录并设置权限

bind mount 首次使用需先建目录并授权（容器内 `rocketmq` 用户 uid 3000）：

```bash
# 1) 配置目录：首次部署把部署包 conf/ 复制到宿主根，之后直接修改宿主目录下的配置
mkdir -p /data/runtime/docker/rocketmq/conf
cp -r ./conf/. /data/runtime/docker/rocketmq/conf/

# 2) 日志 / 存储目录
mkdir -p /data/runtime/docker/rocketmq/{nameserver/logs,broker/{logs,store}}
chown -R 3000:3000 /data/runtime/docker/rocketmq
```

## 3. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- RocketMQ 环境变量（集中管理） ----------
ROCKETMQ_IMAGE=apache/rocketmq:5.3.2
# 官方 Dashboard（旧 styletang/rocketmq-console-ng 已多年未更新，对 5.x 兼容差）
ROCKETMQ_CONSOLE_IMAGE=apacherocketmq/rocketmq-dashboard:1.0.0

# ===== 容器名 =====
ROCKETMQ_NAMESRV_CONTAINER_NAME=rmqnamesrv
ROCKETMQ_BROKER_CONTAINER_NAME=rmqbroker
ROCKETMQ_CONSOLE_CONTAINER_NAME=rmq-dashboard

# ===== 宿主机端口（宿主机:容器）=====
ROCKETMQ_NAMESRV_PORT=9876
ROCKETMQ_BROKER_PORT=10911
ROCKETMQ_BROKER_VIP_PORT=10909
ROCKETMQ_CONSOLE_PORT=9080

# ===== 宿主机服务根目录（compose 按需引用其下各子目录）=====
ROCKETMQ_HOME=/data/runtime/docker/rocketmq
TZ=Asia/Shanghai
```

## 4. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `ROCKETMQ_IMAGE` | 服务端镜像 | `apache/rocketmq:5.3.2` |
| `ROCKETMQ_CONSOLE_IMAGE` | 控制台镜像 | `apacherocketmq/rocketmq-dashboard:1.0.0` |
| `ROCKETMQ_NAMESRV_PORT` | NameServer 端口 | `9876` |
| `ROCKETMQ_BROKER_PORT` | Broker 端口 | `10911` |
| `ROCKETMQ_BROKER_VIP_PORT` | Broker VIP 端口 | `10909` |
| `ROCKETMQ_CONSOLE_PORT` | 控制台端口 | `9080` |
| `ROCKETMQ_HOME` | 服务根目录，compose 自动挂载 `nameserver/logs` / `broker/logs` / `broker/store` / `conf` | `/data/runtime/docker/rocketmq` |
| `TZ` | 时区 | `Asia/Shanghai` |

## 5. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  namesrv:
    image: ${ROCKETMQ_IMAGE}
    container_name: ${ROCKETMQ_NAMESRV_CONTAINER_NAME}
    restart: unless-stopped
    environment:
      MAX_HEAP_SIZE: 256M
      HEAP_NEWSIZE: 128M
      MAX_POSSIBLE_HEAP: "100000000"
      TZ: ${TZ}
    ports:
      - "${ROCKETMQ_NAMESRV_PORT}:9876"
    volumes:
      # NameServer 无持久化数据，只需保留日志
      - ${ROCKETMQ_HOME:?set ROCKETMQ_HOME}/nameserver/logs:/home/rocketmq/logs
    command: sh mqnamesrv

  broker:
    image: ${ROCKETMQ_IMAGE}
    container_name: ${ROCKETMQ_BROKER_CONTAINER_NAME}
    restart: unless-stopped
    depends_on:
      - namesrv
    environment:
      NAMESRV_ADDR: namesrv:9876
      MAX_POSSIBLE_HEAP: "200000000"
      MAX_HEAP_SIZE: 512M
      HEAP_NEWSIZE: 256M
      TZ: ${TZ}
    ports:
      - "${ROCKETMQ_BROKER_PORT}:10911"
      - "${ROCKETMQ_BROKER_VIP_PORT}:10909"
    volumes:
      - ${ROCKETMQ_HOME:?set ROCKETMQ_HOME}/broker/logs:/home/rocketmq/logs
      - ${ROCKETMQ_HOME:?set ROCKETMQ_HOME}/broker/store:/home/rocketmq/store
      - ${ROCKETMQ_HOME:?set ROCKETMQ_HOME}/conf/broker.conf:/home/rocketmq/broker.conf:ro
    command: sh mqbroker -c /home/rocketmq/broker.conf

  console:
    image: ${ROCKETMQ_CONSOLE_IMAGE}
    container_name: ${ROCKETMQ_CONSOLE_CONTAINER_NAME}
    restart: unless-stopped
    depends_on:
      - namesrv
    environment:
      JAVA_OPTS: "-Drocketmq.namesrv.addr=namesrv:9876 -Dcom.rocketmq.sendMessageWithVIPChannel=false"
      TZ: ${TZ}
    ports:
      - "${ROCKETMQ_CONSOLE_PORT}:8080"

```

### broker.conf 说明

`conf/broker.conf` 挂载进 broker 容器，关键项：

```properties
brokerClusterName=DefaultCluster
brokerName=broker-a
brokerId=0                     # 0 表示 master，正整数表示 slave
brokerIP1=127.0.0.1            # 内部使用填内网 IP，对外使用填公网 IP（客户端连接必需）
brokerRole=ASYNC_MASTER
flushDiskType=ASYNC_FLUSH
autoCreateTopicEnable=true     # 线下开启，线上关闭
diskMaxUsedSpaceRatio=95
```

> **注意**：`brokerIP1` 必须改为宿主机可达 IP，否则外部客户端无法连接 broker。

## 6. 启动

```bash
cd Docker构建RocketMQ
docker compose up -d       # 启动 NameServer + Broker + Console
docker compose ps
docker compose logs -f broker
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

## 7. 验证

浏览器访问 `RocketMQ` 控制台：`http://<服务器IP>:9080`

![rocketmq-main.png](img/rocketmq-main.png)
