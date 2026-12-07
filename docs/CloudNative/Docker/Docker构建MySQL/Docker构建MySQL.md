---
title: Docker 构建 MySQL
description: "Docker 构建 MySQL（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-mysql"
hide_table_of_contents: false
keywords: ["Docker", "MySQL"]
tags: ["Docker", "MySQL", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---
## Docker 构建 MySQL（docker-compose 部署版本）

`MySQL` 是最流行的开源关系型数据库。本文按 `docker-compose` 方式部署 `MySQL` 单节点，镜像、端口、密码、容器名、数据目录等全部集中在 `.env` 中管理。

## 1. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/mysql/data`（`MYSQL_HOME/data`） | 数据库数据文件 | uid 999 |
| `/data/runtime/docker/mysql/logs`（`MYSQL_HOME/logs`） | `MySQL` 运行日志 | uid 999 |
| `/data/runtime/docker/mysql/conf`（`MYSQL_HOME/conf`） | 配置文件（`my.cnf`） | 只读 |

> `.env` 只需配置 `MYSQL_HOME`，compose 自动派生并挂载其下的 `data` / `logs` / `conf`。`MYSQL_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。

## 2. 创建宿主目录并设置权限

bind mount 首次使用需先建目录并授权（容器内 `mysql` 用户 uid 999）：

```bash
# 1) 配置目录：把部署包 conf/ 复制到宿主机服务根目录
mkdir -p /data/runtime/docker/mysql/conf
cp -r ./conf/. /data/runtime/docker/mysql/conf/

# 2) 数据 / 日志目录
mkdir -p /data/runtime/docker/mysql/{data,logs}
chown -R 999:999 /data/runtime/docker/mysql
```

## 3. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- MySQL 环境变量（集中管理） ----------
MYSQL_IMAGE=mysql:8.0.36
MYSQL_CONTAINER_NAME=mysql
MYSQL_ROOT_PASSWORD=root1234
MYSQL_DATABASE=myapp
MYSQL_USER=myapp
MYSQL_PASSWORD=myapp123
MYSQL_PORT=3306
# 宿主机服务根目录（compose 自动派生 data/logs/conf 子目录）
MYSQL_HOME=/data/runtime/docker/mysql
TZ=Asia/Shanghai
```

## 4. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `MYSQL_IMAGE` | 镜像版本 | `mysql:8.0.36` |
| `MYSQL_CONTAINER_NAME` | 容器名 | `mysql` |
| `MYSQL_PORT` | 宿主机端口 | `3306` |
| `MYSQL_ROOT_PASSWORD` | root 密码 | `root1234` |
| `MYSQL_DATABASE` / `MYSQL_USER` / `MYSQL_PASSWORD` | 初始化库与业务账号 | `myapp` / `myapp` / `myapp123` |
| `MYSQL_HOME` | 服务根目录，compose 自动挂载 `data` / `logs` / `conf` | `/data/runtime/docker/mysql` |
| `TZ` | 时区 | `Asia/Shanghai` |

## 5. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  mysql:
    image: ${MYSQL_IMAGE}
    container_name: ${MYSQL_CONTAINER_NAME}
    restart: unless-stopped
    environment:
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD}
      MYSQL_DATABASE: ${MYSQL_DATABASE}
      MYSQL_USER: ${MYSQL_USER}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD}
      TZ: ${TZ}
    ports:
      - "${MYSQL_PORT}:3306"
    volumes:
      - ${MYSQL_HOME:?set MYSQL_HOME}/data:/var/lib/mysql
      # 挂目录而不是单个文件：文件不存在时 Docker 会把它建成目录，导致 mysqld 启动失败
      - ${MYSQL_HOME:?set MYSQL_HOME}/conf:/etc/mysql/conf.d:ro
      - ${MYSQL_HOME:?set MYSQL_HOME}/logs:/var/log/mysql
    healthcheck:
      test: ["CMD", "mysqladmin", "ping", "-h", "localhost", "-p${MYSQL_ROOT_PASSWORD}"]
      interval: 10s
      timeout: 5s
      retries: 10

```

## 6. 启动

```bash
cd Docker构建MySQL
docker compose up -d
docker compose ps
docker compose logs -f mysql
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

## 7. 验证

```bash
docker exec -it mysql /bin/bash
mysql -h localhost -u root -p
# 输入 root 密码，确认连接成功
```
