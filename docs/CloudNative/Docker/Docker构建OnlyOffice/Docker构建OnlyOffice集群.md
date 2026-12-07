---
title: Docker 构建 OnlyOffice 集群
description: "Docker 构建 OnlyOffice 集群（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-onlyoffice-cluster"
hide_table_of_contents: false
keywords: ["Docker"]
tags: ["Docker", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---

# Docker 构建 OnlyOffice 集群（docker-compose 部署版本）

## 1. 选型

因项目需要，需在内网环境部署一套 office 的在线编辑软件。综合对比了几种主流解决方案，`onlyoffice` 比较合适：

| 解决方案 | 在线预览 | 在线编辑 | 本地依赖 | 内网使用 | 私有化部署 | 免费使用 |
| -------- | -------- | -------- | -------- | -------- | ---------- | -------- |
| `onlyoffice` | √ | √ | 无 | √ | √ | √ 最大 20 连接数 |
| `collabora` | √ | √ | 无 | √ | √ | √ 最大 20 连接数 |
| `MS Office Online` | √ | √ | 无 | √ | √ | 预览免费编辑需购买 |
| `google Doc` | √ | √ | 无 | × | × | √ |
| `永中 Office` | √ | × | 无 | × | × | √ |
| `pageOffice` | √ | √ | `Office` 软件 | √ | √ | × |

`OnlyOffice` 项目信息：
- `API` 文档：https://api.onlyoffice.com/editors/basic
- 项目地址：https://github.com/ONLYOFFICE/Docker-DocumentServer
- 官方示例：https://api.onlyoffice.com/zh/editors/basic

本文按 `docker-compose` 方式部署 **`PostgreSQL` + `RabbitMQ` + `Redis` + 3 个 `OnlyOffice` 实例（8091-8093）+ `Nginx` 负载均衡（80）**。多实例共享同一套数据库、消息队列与缓存，各实例只保留本地日志、字体与转换缓存，这是官方推荐的横向扩展方式；镜像、端口、目录、容器名等全部集中在 `.env` 中管理。

## 2. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/onlyoffice/postgres`（`ONLYOFFICE_HOME/postgres`） | `PostgreSQL` 数据（三个实例共用） | uid 999 |
| `/data/runtime/docker/onlyoffice/rabbitmq`（`ONLYOFFICE_HOME/rabbitmq`） | `RabbitMQ` 数据（三个实例共用） | uid 999 |
| `/data/runtime/docker/onlyoffice/redis`（`ONLYOFFICE_HOME/redis`） | `Redis` 数据（三个实例共用） | uid 999 |
| `/data/runtime/docker/onlyoffice/documentserver/8091~8093`（`ONLYOFFICE_HOME/documentserver`） | 各实例独立日志 / 数据 / 缓存 | root |
| `/data/runtime/docker/onlyoffice/fonts`（`ONLYOFFICE_HOME/fonts`） | 自定义字体（可选，只读） | 只读 |
| `/data/runtime/docker/onlyoffice/conf`（`ONLYOFFICE_HOME/conf`） | 配置文件（`nginx/office.conf`） | 只读 |

> `.env` 只需配置 `ONLYOFFICE_HOME`，compose 自动派生并挂载其下的 `postgres` / `rabbitmq` / `redis` / `documentserver/<端口>` / `fonts` / `conf`。`ONLYOFFICE_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。
>
> 3 个实例必须使用**各自独立**的 `logs` / `data` / `lib` 目录。若共用同一份缓存目录，多进程会互相覆盖锁文件与转换结果，表现为随机报错、文档打不开。

## 3. 创建宿主目录并设置权限

bind mount 首次使用需先建目录（`postgres`/`rabbitmq`/`redis` 授权 uid 999；`onlyoffice` 以 root 运行无需授权）：

```bash
# 1) 配置目录：首次部署把部署包 conf/ 复制到宿主根，之后直接修改宿主目录下的配置
mkdir -p /data/runtime/docker/onlyoffice/conf
cp -r ./conf/. /data/runtime/docker/onlyoffice/conf/

# 2) 数据目录：每个 OnlyOffice 实例使用独立子目录
mkdir -p /data/runtime/docker/onlyoffice/{postgres,rabbitmq,redis,fonts}
mkdir -p /data/runtime/docker/onlyoffice/documentserver/{8091,8092,8093}/{logs,data,lib}
chown -R 999:999 /data/runtime/docker/onlyoffice/{postgres,rabbitmq,redis}
```

## 4. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- OnlyOffice 集群环境变量（集中管理） ----------
# 官方镜像；如按文档第 10 节重新构建了自定义镜像（开启 WOPI / 换 logo），
# 把这里改为自定义镜像名，例如 exfoide/onlyoffice:7.3.3
ONLYOFFICE_IMAGE=onlyoffice/documentserver:7.3.3
POSTGRES_IMAGE=postgres:16.3
NGINX_IMAGE=nginx:1.26.3
# 多实例共享的消息队列 / 缓存（官方推荐做法）
RABBITMQ_IMAGE=rabbitmq:3.13-management
REDIS_IMAGE=redis:7.2-alpine

# 负载均衡入口端口（Nginx）
ONLYOFFICE_LB_PORT=80

# 宿主机服务根目录（compose 按需引用其下各子目录）
# 每个 OnlyOffice 实例会在 documentserver/<端口>/ 下使用独立的 logs/data/lib
ONLYOFFICE_HOME=/data/runtime/docker/onlyoffice
TZ=Asia/Shanghai
```

## 5. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `ONLYOFFICE_IMAGE` | `OnlyOffice` 镜像（官方或自定义重建镜像） | `onlyoffice/documentserver:7.3.3` |
| `POSTGRES_IMAGE` / `RABBITMQ_IMAGE` / `REDIS_IMAGE` / `NGINX_IMAGE` | 依赖组件镜像 | `postgres:16.3` / `rabbitmq:3.13-management` / `redis:7.2-alpine` / `nginx:1.26.3` |
| `ONLYOFFICE_LB_PORT` | `Nginx` 负载均衡入口端口 | `80` |
| `ONLYOFFICE_HOME` | 服务根目录，compose 自动挂载 `postgres` / `rabbitmq` / `redis` / `documentserver` / `fonts` / `conf` | `/data/runtime/docker/onlyoffice` |
| `TZ` | 时区 | `Asia/Shanghai` |

## 6. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
x-onlyoffice: &onlyoffice
  image: ${ONLYOFFICE_IMAGE}
  restart: always
  stdin_open: true
  stop_grace_period: 60s
  environment:
    DB_TYPE: postgres
    DB_HOST: postgres
    DB_PORT: 5432
    DB_NAME: onlyoffice
    DB_USER: onlyoffice
    DB_PWD: onlyoffice
    # 所有实例共享同一消息队列 / 缓存，协同编辑才能跨实例生效
    AMQP_URI: amqp://onlyoffice:onlyoffice@rabbitmq:5672
    REDIS_SERVER_HOST: redis
    REDIS_SERVER_PORT: 6379
    # JWT 关闭意味着任何能访问端口的人都能调用文档服务（SSRF/转码滥用），
    # 测试环境可接受；对外服务请开启 JWT 并配置密钥
    JWT_ENABLED: "false"
  depends_on:
    postgres:
      condition: service_healthy
    rabbitmq:
      condition: service_healthy
    redis:
      condition: service_healthy

services:
  postgres:
    image: ${POSTGRES_IMAGE}
    container_name: onlyoffice-postgres
    restart: always
    environment:
      POSTGRES_USER: onlyoffice
      POSTGRES_PASSWORD: onlyoffice
      POSTGRES_DB: onlyoffice
      TZ: ${TZ}
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/postgres:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U onlyoffice -d onlyoffice"]
      interval: 10s
      timeout: 5s
      retries: 10

  rabbitmq:
    image: ${RABBITMQ_IMAGE}
    container_name: onlyoffice-rabbitmq
    restart: always
    environment:
      RABBITMQ_DEFAULT_USER: onlyoffice
      RABBITMQ_DEFAULT_PASS: onlyoffice
      TZ: ${TZ}
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/rabbitmq:/var/lib/rabbitmq
    healthcheck:
      test: ["CMD", "rabbitmq-diagnostics", "-q", "ping"]
      interval: 10s
      timeout: 5s
      retries: 10

  redis:
    image: ${REDIS_IMAGE}
    container_name: onlyoffice-redis
    restart: always
    command: ["redis-server", "--appendonly", "yes"]
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/redis:/data
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 10

  onlyoffice-8091:
    <<: *onlyoffice
    container_name: onlyoffice-8091
    ports: ["8091:80"]
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8091/logs:/var/log/onlyoffice
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8091/data:/var/www/onlyoffice/Data
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8091/lib:/var/lib/onlyoffice
      # 自定义字体放到独立子目录，避免覆盖镜像自带字体
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/fonts:/usr/share/fonts/truetype/custom:ro

  onlyoffice-8092:
    <<: *onlyoffice
    container_name: onlyoffice-8092
    ports: ["8092:80"]
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8092/logs:/var/log/onlyoffice
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8092/data:/var/www/onlyoffice/Data
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8092/lib:/var/lib/onlyoffice
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/fonts:/usr/share/fonts/truetype/custom:ro

  onlyoffice-8093:
    <<: *onlyoffice
    container_name: onlyoffice-8093
    ports: ["8093:80"]
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8093/logs:/var/log/onlyoffice
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8093/data:/var/www/onlyoffice/Data
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/documentserver/8093/lib:/var/lib/onlyoffice
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/fonts:/usr/share/fonts/truetype/custom:ro

  nginx:
    image: ${NGINX_IMAGE}
    container_name: onlyoffice-nginx
    restart: always
    ports:
      - "${ONLYOFFICE_LB_PORT}:80"
    volumes:
      - ${ONLYOFFICE_HOME:?set ONLYOFFICE_HOME}/conf/nginx/office.conf:/etc/nginx/conf.d/office.conf:ro
    depends_on:
      - onlyoffice-8091
      - onlyoffice-8092
      - onlyoffice-8093

```

## 7. Nginx 负载配置（`${ONLYOFFICE_HOME}/conf/nginx/office.conf`）

```nginx
upstream office {
  hash $remote_addr consistent;
  server onlyoffice-8091:80;
  server onlyoffice-8092:80;
  server onlyoffice-8093:80;
}

server {
    listen       80;
    server_name  localhost;

    location / {
        proxy_pass http://office;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header Host $http_host;
        proxy_set_header X-Nginx-Proxy true;

        # WebSocket 配置
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";

        add_header X-Route-Ip $upstream_addr;
        add_header X-Route-Status $upstream_status;
    }
}
```

## 8. 启动集群

```bash
cd Docker构建OnlyOffice
docker compose up -d       # 启动 PostgreSQL + RabbitMQ + Redis + 3 个 OnlyOffice 实例 + Nginx
docker compose ps
docker compose logs -f
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

本方案启动 3 个 `onlyoffice` 实例：`onlyoffice-8091`、`onlyoffice-8092`、`onlyoffice-8093`，由 `Nginx`（端口 80）负载均衡。

## 9. 验证

浏览器访问 `http://<服务器IP>:80`，能正常打开 `OnlyOffice` 欢迎页即部署成功；多次刷新可见 `X-Route-Ip` 响应头在 8091/8092/8093 间轮换。

## 10. 重制 OnlyOffice 镜像（可选）

官方镜像默认不支持 WOPI 协议，且编辑器 logo 为 `ONLYOFFICE`。如需改造：

1. 编写 `Dockerfile`（基于 `onlyoffice/documentserver`，替换 logo、覆盖 `local.json` 开启 wopi）：
   - `local.json` 中新增：

```json
"wopi": { "enable": true },
"ipfilter": {
  "rules": [ { "address": "*", "allowed": true } ],
  "useforrequest": true,
  "errorcode": 403
}
```

2. 构建自定义镜像：`docker build --no-cache -f ./Dockerfile -t exfoide/onlyoffice:7.3.3 .`
3. 把 `.env` 中 `ONLYOFFICE_IMAGE` 改为自定义镜像名后重新 `docker compose up -d`

## 11. OnlyOffice 集成 WOPI 协议（摘要）

WOPI（Web Application Open Platform Interface）让宿主系统（WOPI Host）通过 `REST API` 与 `OnlyOffice` 客户端交换文件，交互流程：

1. 浏览器请求 WOPI Host 页面，Host 返回带 `access_token` 的编辑器地址
2. 编辑器（Client）携带 token 调用 Host 接口获取文件信息（`CheckFileInfo`）、文件内容（`GetFile`）
3. 用户编辑完成后编辑器调用 `PutFile` 保存，`Lock`/`UnLock`/`RefreshLock` 控制并发编辑

角色划分：
- **Web Office 编辑器**：浏览器中渲染的 `OnlyOffice` 前端
- **WOPI 服务器（Host）**：实现 [WOPI REST API](https://api.onlyoffice.com/zh/editors/wopi/restapi) 的文件管理系统
- **WOPI 客户端（Client）**：提供 `Office` 查看/编辑能力的平台（即本方案部署的 `OnlyOffice`）

官方文档：https://api.onlyoffice.com/zh/editors/wopi/
