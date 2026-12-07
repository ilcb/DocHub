---
title: Docker 构建 Nginx
description: "Docker 构建 Nginx（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-ngnix"
hide_table_of_contents: false
keywords: ["Docker"]
tags: ["Docker", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---
## Docker 构建 Nginx（docker-compose 部署版本）

`Nginx` 是高性能的反向代理 / 负载均衡中间件。本文按 `docker-compose` 方式部署 `Nginx`，配置统一放在宿主目录 `${NGINX_HOME}/conf`（默认 `/data/runtime/docker/nginx/conf`，含 `nginx.conf` 主配置 + `conf.d/` 子配置），镜像、端口、目录、容器名等全部集中在 `.env` 中管理。

> 容器内的文件修改在容器重启后会丢失，所以将配置文件、日志、静态页面映射到宿主机，见下方 `volumes` 配置。

## 1. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/nginx/html`（`NGINX_HOME/html`） | 静态网站目录 | 只读即可 |
| `/data/runtime/docker/nginx/logs`（`NGINX_HOME/logs`） | 访问 / 错误日志 | uid 101（worker 写日志） |
| `/data/runtime/docker/nginx/conf`（`NGINX_HOME/conf`） | 配置文件（`nginx.conf`、`conf.d/`） | 只读 |
| `/data/runtime/docker/nginx/ssl`（`NGINX_HOME/ssl`） | HTTPS 证书（`server.crt` / `server.key`） | 只读 |

> `.env` 只需配置 `NGINX_HOME`，compose 自动派生并挂载其下的 `conf` / `ssl` / `html` / `logs`。`NGINX_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。

## 2. 创建宿主目录并设置权限

bind mount 首次使用需先建目录（`html`/`ssl` 只读即可，`logs` 授权 `nginx` worker uid 101 写日志）：

```bash
# 1) 配置目录：把部署包 conf/ 复制到宿主机服务根目录
mkdir -p /data/runtime/docker/nginx/conf
cp -r ./conf/. /data/runtime/docker/nginx/conf/

# 2) 网站 / 日志 / 证书目录
mkdir -p /data/runtime/docker/nginx/{html,logs,ssl}
chown -R 101:101 /data/runtime/docker/nginx/logs
```

## 3. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- Nginx 环境变量（集中管理） ----------

# ===== 镜像配置 =====
NGINX_IMAGE=nginx:1.26.3
NGINX_CONTAINER_NAME=nginx

# ===== 宿主机端口映射（宿主机:容器）=====
NGINX_HTTP_PORT=80
NGINX_HTTPS_PORT=443

# ===== 宿主机服务根目录（compose 自动派生 conf/ssl/html/logs）=====
NGINX_HOME=/data/runtime/docker/nginx
```

## 4. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `NGINX_IMAGE` | 镜像版本 | `nginx:1.26.3` |
| `NGINX_CONTAINER_NAME` | 容器名 | `nginx` |
| `NGINX_HTTP_PORT` | HTTP 端口 | `80` |
| `NGINX_HTTPS_PORT` | HTTPS 端口 | `443` |
| `NGINX_HOME` | 服务根目录，compose 自动挂载 `conf` / `ssl` / `html` / `logs` | `/data/runtime/docker/nginx` |

## 5. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  nginx:
    image: ${NGINX_IMAGE}
    container_name: ${NGINX_CONTAINER_NAME}
    restart: unless-stopped
    ports:
      - "${NGINX_HTTP_PORT}:80"
      # 443 已映射；证书放到 ${NGINX_HOME}/ssl，在 conf.d 中引用 /etc/nginx/ssl/server.crt|key
      - "${NGINX_HTTPS_PORT}:443"
    # Linux 宿主机上把 host.docker.internal 解析到宿主网关（Docker Desktop 自带）
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ${NGINX_HOME:?set NGINX_HOME}/conf/nginx.conf:/etc/nginx/nginx.conf:ro
      - ${NGINX_HOME:?set NGINX_HOME}/conf/conf.d:/etc/nginx/conf.d:ro
      - ${NGINX_HOME:?set NGINX_HOME}/ssl:/etc/nginx/ssl:ro
      - ${NGINX_HOME:?set NGINX_HOME}/html:/usr/share/nginx/html
      - ${NGINX_HOME:?set NGINX_HOME}/logs:/var/log/nginx
      - /etc/localtime:/etc/localtime:ro
      - /etc/timezone:/etc/timezone:ro
    networks:
      - nginx-network


networks:
  nginx-network:
    driver: bridge
```

## 6. 启动

```bash
cd Docker构建Nginx
docker compose up -d
docker compose ps
docker compose logs -f nginx
docker compose down
```

## 7. 验证

```bash
# 确认运行状态
docker ps -a | grep nginx

# 本机访问
curl http://localhost:80
# 或浏览器打开 http://<服务器IP>:80
```
