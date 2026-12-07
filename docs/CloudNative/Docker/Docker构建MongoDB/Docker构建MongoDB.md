---
title: Docker 构建 MongoDB
description: "Docker 构建 MongoDB（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-mongo"
hide_table_of_contents: false
keywords: ["Docker", "MongoDB"]
tags: ["Docker", "MongoDB", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---
## Docker 构建 MongoDB（docker-compose 部署版本）

`MongoDB` 是一款开源的非关系型文档数据库。本文按 `docker-compose` 方式部署 `MongoDB` 单节点（开启鉴权），镜像、端口、账号、容器名、数据目录等全部集中在 `.env` 中管理。

## 1. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/mongodb/data`（`MONGO_HOME/data`） | 数据文件 | uid 999 |

> `.env` 只需配置 `MONGO_HOME`，compose 自动派生并挂载其下的 `data`。`MONGO_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。

## 2. 创建宿主目录并设置权限

bind mount 首次使用需先建目录并授权（容器内 `mongodb` 用户 uid 999）：

```bash
mkdir -p /data/runtime/docker/mongodb/data
chown -R 999:999 /data/runtime/docker/mongodb
```

## 3. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- MongoDB 环境变量（集中管理） ----------
MONGO_IMAGE=mongo:7.0.2
MONGO_ROOT_USER=admin
MONGO_ROOT_PASSWORD=root_password
MONGO_PORT=27017
MONGO_CONTAINER_NAME=mongodb
# 宿主机服务根目录（compose 自动派生 data 子目录）
MONGO_HOME=/data/runtime/docker/mongodb
TZ=Asia/Shanghai
```

## 4. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `MONGO_IMAGE` | 镜像版本 | `mongo:7.0.2` |
| `MONGO_CONTAINER_NAME` | 容器名 | `mongodb` |
| `MONGO_PORT` | 宿主机端口 | `27017` |
| `MONGO_ROOT_USER` / `MONGO_ROOT_PASSWORD` | 管理员账号密码 | `admin` / `root_password` |
| `MONGO_HOME` | 服务根目录，compose 自动挂载 `data` | `/data/runtime/docker/mongodb` |
| `TZ` | 时区 | `Asia/Shanghai` |

## 5. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  mongodb:
    image: ${MONGO_IMAGE}
    container_name: ${MONGO_CONTAINER_NAME}
    restart: unless-stopped
    environment:
      MONGO_INITDB_ROOT_USERNAME: ${MONGO_ROOT_USER}
      MONGO_INITDB_ROOT_PASSWORD: ${MONGO_ROOT_PASSWORD}
      MONGO_INITDB_DATABASE: admin
      TZ: ${TZ}
    ports:
      - "${MONGO_PORT}:27017"
    command:
      - "--auth"
      - "--bind_ip_all"
    volumes:
      # 单节点只需数据目录；/data/configdb 仅副本集 config server 使用
      - ${MONGO_HOME:?set MONGO_HOME}/data:/data/db
    healthcheck:
      test: ["CMD", "mongosh", "--quiet", "--eval", "db.adminCommand('ping')"]
      interval: 10s
      timeout: 5s
      retries: 10

```

## 6. 启动

```bash
cd Docker构建MongoDB
docker compose up -d
docker compose ps
docker compose logs -f mongodb
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

## 7. 验证

```bash
# root 用户进入 MongoDB 验证
docker exec -it mongodb mongosh -u admin -p root_password --authenticationDatabase admin
```

### 创建业务用户

```bash
use admin
db.createUser({
  user: 'appuser',
  pwd: 'app123456',
  roles: [
    { role: "readWriteAnyDatabase", db: "admin" },
    { role: "dbAdminAnyDatabase", db: "admin" }
  ]
});
```

### 验证用户创建

```bash
docker exec -it mongodb mongosh -u appuser -p app123456 --authenticationDatabase admin
```
