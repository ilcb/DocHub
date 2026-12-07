---
title: Docker 构建 ELK
description: "Docker 构建 ELK（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-elk"
hide_table_of_contents: false
keywords: ["Docker", "ELK"]
tags: ["Docker", "ELK", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---
## Docker 构建 ELK（docker-compose 部署版本）

## ELK 架构

+ `Elasticsearch`：开源分布式搜索引擎，提供搜集、分析、存储数据三大功能。
+ `Logstash`：日志的搜集、分析、过滤工具，支持大量的数据获取方式。
+ `Kibana`：为 `Logstash` 和 `Elasticsearch` 提供友好的日志分析 Web 界面，帮助汇总、分析和搜索重要数据日志。

![ELK架构](img/ELK架构.jpg)

本文按 `docker-compose` 方式部署 **`Elasticsearch` + `Kibana` + `Logstash`** 三件套，镜像、端口、密码、目录、容器名等可配置项全部集中在 `.env` 中管理，其余配置项放在 `${ELK_HOME}/conf` 下（默认 `/data/runtime/docker/elk/conf`）。

## 1. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/elk/elasticsearch/data`（`ELK_HOME/elasticsearch/data`） | `ES` 数据（挂到 `/usr/share/elasticsearch/data`） | uid 1000 |
| `/data/runtime/docker/elk/logstash/data`（`ELK_HOME/logstash/data`） | Logstash 持久化队列 / 运行数据 | uid 1000 |
| `/data/runtime/docker/elk/conf`（`ELK_HOME/conf`） | 配置文件（`elasticsearch/kibana/logstash.yml`、`pipeline/`） | 只读 |

> `.env` 只需配置 `ELK_HOME`，compose 自动派生并挂载其下的 `conf` / `elasticsearch/data` / `logstash/data`。`ELK_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。
>
> `ES` 与 `Kibana` 的日志直接输出到 stdout，用 `docker compose logs` 查看即可，无需映射日志目录；`ES` 插件应通过自定义镜像预装，不建议把宿主机空目录挂到 `/usr/share/elasticsearch/plugins`（会覆盖镜像内已有插件）。

## 2. 创建宿主目录并设置权限

`Elasticsearch` 依赖 `vm.max_map_count`（`bootstrap.memory_lock` 还依赖 memlock ulimit），宿主机需先满足内核参数要求：

```bash
# 立即生效；写入 /etc/sysctl.conf 可持久化
sudo sysctl -w vm.max_map_count=262144
echo "vm.max_map_count=262144" | sudo tee -a /etc/sysctl.conf
```

bind mount 首次使用需先建目录并授权（`es`/`logstash` 容器内用户 uid 1000）：

```bash
# 1) 配置目录：首次部署把部署包 conf/ 复制到宿主根，之后直接修改宿主目录下的配置
mkdir -p /data/runtime/docker/elk/conf
cp -r ./conf/. /data/runtime/docker/elk/conf/

# 2) 数据目录
mkdir -p /data/runtime/docker/elk/{elasticsearch/data,logstash/data}
chown -R 1000:1000 /data/runtime/docker/elk
```

## 3. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- ELK 环境变量（集中管理） ----------

# ===== 镜像配置 =====
ELASTIC_IMAGE=elasticsearch:8.17.0
KIBANA_IMAGE=kibana:8.17.0
LOGSTASH_IMAGE=logstash:8.17.0

# ===== 容器名 =====
ELASTIC_CONTAINER_NAME=elasticsearch
KIBANA_CONTAINER_NAME=kibana
LOGSTASH_CONTAINER_NAME=logstash

# ===== 宿主机端口（宿主机:容器）=====
ELASTIC_PORT=9200
ELASTIC_TRANSPORT_PORT=9300
KIBANA_PORT=5601
LOGSTASH_PORT=4560

# ===== 密码（elastic 用户密码在首次启动时按 ELASTIC_PASSWORD 自动设置）=====
# 其它内置用户如需改密：docker compose exec elasticsearch elasticsearch-reset-password -u <user> -i
ELASTIC_PASSWORD=elastic
KIBANA_PASSWORD=elastic
LOGSTASH_PASSWORD=elastic

# ===== 宿主机服务根目录（compose 按需引用其下各子目录）=====
ELK_HOME=/data/runtime/docker/elk
TZ=Asia/Shanghai
```

## 4. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `ELASTIC_IMAGE` / `KIBANA_IMAGE` / `LOGSTASH_IMAGE` | 镜像版本 | `elasticsearch:8.17.0` 等 |
| `ELASTIC_PORT` / `ELASTIC_TRANSPORT_PORT` | `ES` HTTP / 节点通信端口 | `9200` / `9300` |
| `KIBANA_PORT` | Kibana 端口 | `5601` |
| `LOGSTASH_PORT` | Logstash TCP 输入端口 | `4560` |
| `ELASTIC_PASSWORD` / `KIBANA_PASSWORD` / `LOGSTASH_PASSWORD` | 各组件访问 `ES` 的密码 | `elastic` |
| `ELK_HOME` | 服务根目录，compose 自动挂载 `conf` / `elasticsearch/data` / `logstash/data` | `/data/runtime/docker/elk` |
| `TZ` | 时区 | `Asia/Shanghai` |

## 5. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  elasticsearch:
    image: ${ELASTIC_IMAGE}
    container_name: ${ELASTIC_CONTAINER_NAME}
    restart: always
    environment:
      - ELASTIC_PASSWORD=${ELASTIC_PASSWORD}
      - "ES_JAVA_OPTS=-Xms1g -Xmx1g"   # Xms 必须等于 Xmx
      - TZ=${TZ}
    ulimits:
      memlock:
        soft: -1
        hard: -1
    ports:
      - "${ELASTIC_PORT}:9200"
      - "${ELASTIC_TRANSPORT_PORT}:9300"
    volumes:
      - ${ELK_HOME:?set ELK_HOME}/conf/elasticsearch.yml:/usr/share/elasticsearch/config/elasticsearch.yml:ro
      - ${ELK_HOME:?set ELK_HOME}/elasticsearch/data:/usr/share/elasticsearch/data
      - /etc/localtime:/etc/localtime:ro
    healthcheck:
      test: ["CMD-SHELL", "curl -s -u elastic:${ELASTIC_PASSWORD} http://127.0.0.1:9200/_cluster/health | grep -qE '\"(green|yellow)\"'"]
      interval: 10s
      timeout: 10s
      retries: 20
    networks:
      - elk-network

  kibana:
    image: ${KIBANA_IMAGE}
    container_name: ${KIBANA_CONTAINER_NAME}
    restart: always
    environment:
      - ELASTICSEARCH_HOSTS=http://elasticsearch:9200
      - ELASTICSEARCH_USERNAME=kibana_system
      - ELASTICSEARCH_PASSWORD=${KIBANA_PASSWORD}
      - TZ=${TZ}
    ports:
      - "${KIBANA_PORT}:5601"
    volumes:
      - ${ELK_HOME:?set ELK_HOME}/conf/kibana.yml:/usr/share/kibana/config/kibana.yml:ro
      - /etc/localtime:/etc/localtime:ro
    depends_on:
      elasticsearch:
        condition: service_healthy
    networks:
      - elk-network

  logstash:
    image: ${LOGSTASH_IMAGE}
    container_name: ${LOGSTASH_CONTAINER_NAME}
    restart: always
    environment:
      - LOGSTASH_ELASTICSEARCH_PASSWORD=${LOGSTASH_PASSWORD}
      - TZ=${TZ}
    ports:
      - "${LOGSTASH_PORT}:4560"
    volumes:
      - ${ELK_HOME:?set ELK_HOME}/conf/logstash.yml:/usr/share/logstash/config/logstash.yml:ro
      - ${ELK_HOME:?set ELK_HOME}/conf/pipelines.yml:/usr/share/logstash/config/pipelines.yml:ro
      - ${ELK_HOME:?set ELK_HOME}/conf/pipeline:/usr/share/logstash/pipeline:ro
      # 持久化队列 / uuid 等运行数据（启用 PQ 时必须挂载）
      - ${ELK_HOME:?set ELK_HOME}/logstash/data:/usr/share/logstash/data
      - /etc/localtime:/etc/localtime:ro
    depends_on:
      elasticsearch:
        condition: service_healthy
    networks:
      - elk-network


networks:
  elk-network:
    driver: bridge
```

## 6. 设置密码（首次启动必须）

镜像默认开启 `xpack` 安全（`xpack.security.enabled=true`，见 `${ELK_HOME}/conf/elasticsearch.yml`）。`elastic` 用户密码由 `.env` 的 `ELASTIC_PASSWORD` 在首次启动时自动写入；`kibana_system` / `logstash_system` 等内置用户需要单独重置：

```bash
# 8.x 已移除 elasticsearch-setup-passwords，改用 elasticsearch-reset-password
# -u 指定用户，-i 表示交互式输入新密码
docker compose exec elasticsearch elasticsearch-reset-password -u kibana_system -i
docker compose exec elasticsearch elasticsearch-reset-password -u logstash_system -i
```

![set_password](img/set_password.jpg)

然后把设置的密码同步到 `.env` 的 `KIBANA_PASSWORD` / `LOGSTASH_PASSWORD`，再执行 `docker compose up -d` 重建 `kibana` / `logstash`。

## 7. 启动

```bash
cd Docker构建ELK
docker compose up -d
docker compose ps
docker compose logs -f
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

## 8. 验证

浏览器请求: `http://<服务器IP>:9200`（需携带账号密码验证）

![elasticsearch_install_success](img/elasticsearch_install_success.jpg)

Kibana 控制台: `http://<服务器IP>:5601`

### 管道示例（`${ELK_HOME}/conf/pipeline/test.conf`）

Logstash 监听 TCP 4560 端口，把收到的日志写入 Elasticsearch：

```conf
input {
  tcp {
    mode => "server"
    host => "0.0.0.0"
    port => 4560
  }
}

output {
  elasticsearch {
    hosts => ["http://elasticsearch:9200"]
    user => "elastic"
    password => "${LOGSTASH_ELASTICSEARCH_PASSWORD}"
    index => "logstash-%{+YYYY.MM.dd}"
  }
  stdout { codec => rubydebug }
}
```

> `logstash.yml` 已开启 `config.reload.automatic: true`，修改管道文件后自动热加载，无需重启。
