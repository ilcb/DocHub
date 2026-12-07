---
title: Docker 构建 Prometheus
description: "Docker 构建 Prometheus（docker-compose 部署版本）"
slug: "/cloud-native/docker/build-prometheus"
hide_table_of_contents: false
keywords: ["Docker"]
tags: ["Docker", "CloudNative"]
date: 2017-08-01
categories: ["Docker"]
---

# Docker 构建 Prometheus（docker-compose 部署版本）

## 1. Prometheus 介绍

`Prometheus` 是一个开源系统监控与告警工具包，它收集指标并将其存储为时间序列数据，支持可选的键值对标签。

| 组件 | 作用 |
|------|------|
| `Prometheus Server` | 收集和存储时间序列数据，提供 `PromQL` 查询 |
| `Node-Exporter` | 暴露宿主机的硬件与操作系统指标 |
| `AlertManager` | 处理告警：去重、分组、路由（邮件 / 钉钉 / 企业微信等） |
| `Grafana` | 第三方展示工具，编写 `PromQL` 查询语句可视化展示 |
| `cAdvisor` | 监控容器资源使用情况 |

本文按 `docker-compose` 方式部署上述监控全家桶，镜像、端口、目录、容器名等可配置项全部集中在 `.env` 中管理，其余配置项放在 `${PROMETHEUS_HOME}/conf` 下（默认 `/data/runtime/docker/prometheus/conf`）。

## 2. 宿主目录

| 宿主目录 | 用途 | 容器内用户 |
|---------|------|-----------|
| `/data/runtime/docker/prometheus/conf`（`PROMETHEUS_HOME/conf`） | 配置（`prometheus.yml`、`rules/`、`alertmanager/`） | 只读 |
| `/data/runtime/docker/prometheus/data`（`PROMETHEUS_HOME/data`） | `Prometheus` 时序数据（挂到容器 `/prometheus`） | uid 65534 |
| `/data/runtime/docker/prometheus/alertmanager`（`PROMETHEUS_HOME/alertmanager`） | 静默规则 / 通知日志（挂到 `/alertmanager`） | uid 65534 |
| `/data/runtime/docker/prometheus/grafana`（`PROMETHEUS_HOME/grafana`） | `Grafana` 数据库（挂到 `/var/lib/grafana`） | uid 472 |

> `.env` 只需配置 `PROMETHEUS_HOME`，compose 自动派生并挂载其下的 `conf` / `data` / `alertmanager` / `grafana`。`PROMETHEUS_HOME` 为必填（compose 使用 `:?` 校验），避免变量为空时拼出 `/data` 这类危险路径。
>
> 目录映射与官方镜像保持一致：配置放 `/etc/prometheus`，数据放 `/prometheus`，这也是 `prom/prometheus` 镜像默认的 `WORKDIR` 与数据卷。注意**不要把数据卷挂到 `/prometheus/data`**，否则 `--storage.tsdb.path=/prometheus` 仍会写入容器可写层，重建容器即丢数据。

## 3. 创建宿主目录并设置权限

bind mount 首次使用需先建目录（Prometheus / Alertmanager 以 `nobody`(65534) 运行，Grafana 以 `grafana`(472) 运行）：

```bash
# 1) 配置目录：首次部署把部署包 conf/ 复制到宿主根，之后直接修改宿主目录下的配置
mkdir -p /data/runtime/docker/prometheus/conf
cp -r ./conf/. /data/runtime/docker/prometheus/conf/

# 2) 数据目录
mkdir -p /data/runtime/docker/prometheus/{data,alertmanager,grafana}
chown -R 65534:65534 /data/runtime/docker/prometheus/data /data/runtime/docker/prometheus/alertmanager
chown -R 472:472 /data/runtime/docker/prometheus/grafana
```

## 4. 编制 .env

在本目录创建 `.env` 文件（内容如下，按需修改）：

```bash
# ---------- Prometheus 监控全家桶环境变量（集中管理） ----------

# ===== 镜像配置 =====
PROMETHEUS_IMAGE=prom/prometheus:v2.51.0
NODE_EXPORTER_IMAGE=prom/node-exporter:v1.7.0
ALERTMANAGER_IMAGE=prom/alertmanager:v0.27.0
GRAFANA_IMAGE=grafana/grafana:10.4.2
# gcr.io 国内拉取困难，可配置镜像加速或本地导入；版本与官方发布对齐
CADVISOR_IMAGE=gcr.io/cadvisor/cadvisor:v0.49.1

# ===== 宿主机端口（宿主机:容器）=====
PROMETHEUS_PORT=9090
NODE_EXPORTER_PORT=9100
ALERTMANAGER_PORT=9093
GRAFANA_PORT=3000
CADVISOR_PORT=9210

# ===== Grafana 管理员密码 =====
GRAFANA_ADMIN_PASSWORD=admin

# ===== 宿主机服务根目录（compose 自动派生 conf/data/alertmanager/grafana）=====
PROMETHEUS_HOME=/data/runtime/docker/prometheus
TZ=Asia/Shanghai
```

## 5. .env 变量说明

| 变量 | 说明 | 示例 |
|------|------|------|
| `PROMETHEUS_IMAGE` 等 | 各组件镜像（均已钉版本，按需升级） | `prom/prometheus:v2.51.0` |
| `PROMETHEUS_PORT` / `NODE_EXPORTER_PORT` / `ALERTMANAGER_PORT` / `GRAFANA_PORT` / `CADVISOR_PORT` | 宿主机端口 | `9090` / `9100` / `9093` / `3000` / `9210` |
| `GRAFANA_ADMIN_PASSWORD` | `Grafana` 管理员密码 | `admin` |
| `PROMETHEUS_HOME` | 服务根目录，compose 自动挂载 `conf` / `data` / `alertmanager` / `grafana` | `/data/runtime/docker/prometheus` |
| `TZ` | 时区 | `Asia/Shanghai` |

## 6. docker-compose.yml

在本目录创建 `docker-compose.yml`：

```yaml
services:
  prometheus:
    image: ${PROMETHEUS_IMAGE}
    container_name: prometheus
    restart: always
    # 官方镜像默认以 nobody(65534) 运行；bind mount 的数据目录需 chown 65534
    user: "65534:65534"
    ports:
      - "${PROMETHEUS_PORT}:9090"
    volumes:
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/conf/prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/conf/rules:/etc/prometheus/rules:ro
      # TSDB 路径是 /prometheus，数据卷必须挂到 /prometheus
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/data:/prometheus
      - /etc/localtime:/etc/localtime:ro
    command:
      - '--web.enable-lifecycle'                # 支持热更新
      - '--storage.tsdb.retention.time=100d'    # 保留 100 天数据
      - '--storage.tsdb.path=/prometheus'
      - '--config.file=/etc/prometheus/prometheus.yml'
    networks:
      - prom-network

  node-exporter:
    image: ${NODE_EXPORTER_IMAGE}
    container_name: node-exporter
    restart: always
    # 采集宿主机指标需要宿主 PID 命名空间
    pid: host
    ports:
      - "${NODE_EXPORTER_PORT}:9100"
    volumes:
      # 官方推荐：整个根目录以 rslave 挂入，配合 --path.rootfs
      - /:/host:ro,rslave
    command:
      - '--path.rootfs=/host'
    networks:
      - prom-network

  alertmanager:
    image: ${ALERTMANAGER_IMAGE}
    container_name: alertmanager
    restart: always
    user: "65534:65534"
    ports:
      - "${ALERTMANAGER_PORT}:9093"
    volumes:
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/conf/alertmanager/alertmanager.yml:/etc/alertmanager/alertmanager.yml:ro
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/conf/alertmanager/template:/etc/alertmanager/templates:ro
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/alertmanager:/alertmanager
      - /etc/localtime:/etc/localtime:ro
    command:
      - '--config.file=/etc/alertmanager/alertmanager.yml'
      - '--storage.path=/alertmanager'
    networks:
      - prom-network

  grafana:
    image: ${GRAFANA_IMAGE}
    container_name: grafana
    restart: always
    # 官方镜像默认以 grafana(472) 运行
    user: "472:472"
    ports:
      - "${GRAFANA_PORT}:3000"
    volumes:
      - ${PROMETHEUS_HOME:?set PROMETHEUS_HOME}/grafana:/var/lib/grafana
      - /etc/localtime:/etc/localtime:ro
    environment:
      - GF_SECURITY_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD}
      - GF_USERS_ALLOW_SIGN_UP=false
      - TZ=${TZ}
    depends_on:
      - prometheus
    networks:
      - prom-network

  cadvisor:
    image: ${CADVISOR_IMAGE}
    container_name: cadvisor
    restart: always
    privileged: true
    devices:
      - /dev/kmsg
    ports:
      - "${CADVISOR_PORT}:8080"
    volumes:
      - /:/rootfs:ro
      - /var/run:/var/run:ro
      - /sys:/sys:ro
      - /var/lib/docker/:/var/lib/docker:ro
      - /dev/disk/:/dev/disk:ro
    networks:
      - prom-network


networks:
  prom-network:
    driver: bridge
```

> `Grafana` 插件不再通过 `GF_INSTALL_PLUGINS` 在启动时联网安装（离线环境会启动失败），需要时执行：
> `docker compose exec -u 472 grafana grafana-cli plugins install <plugin-id>`，插件会写入挂载的 `/var/lib/grafana/plugins`。

## 7. 配置文件说明

### 7.1 `${PROMETHEUS_HOME}/conf/prometheus.yml`（抓取目标）

`compose` 内直接用服务名互相访问：

```yaml
global:
  scrape_interval: 15s
  scrape_timeout: 15s
  evaluation_interval: 60s

alerting:
  alertmanagers:
  - static_configs:
    - targets: ["alertmanager:9093"]

rule_files:
  - '/etc/prometheus/rules/*.yml'

scrape_configs:
  - job_name: 'prometheus'
    static_configs:
    - targets: ["prometheus:9090"]
      labels: { instance: prometheus }
  - job_name: 'node-exporter'
    static_configs:
    - targets: ["node-exporter:9100"]
  - job_name: 'alertmanager'
    static_configs:
    - targets: ["alertmanager:9093"]
  - job_name: 'grafana'
    static_configs:
    - targets: ["grafana:3000"]
  - job_name: 'cadvisor'
    static_configs:
    - targets: ["cadvisor:8080"]
```

> 监控其它主机 / `Oracle` 时，往 `scrape_configs` 追加 job，并同步到宿主机 `${PROMETHEUS_HOME}/conf/rules` 下的规则文件。

### 7.2 `${PROMETHEUS_HOME}/conf/rules/rule.yml`（告警阈值）

```yaml
groups:
- name: Hosts.rules
  rules:
  - alert: HostDown
    expr: up{job=~"node-exporter|prometheus|grafana|alertmanager"} == 0
    for: 1m
    labels: { severity: ERROR }
    annotations:
      title: 'Instance down'
      summary: "{{$labels.instance}}"
      description: "主机: 【 {{ $labels.instance }} 】has been down for more than 1 minute"
```

### 7.3 `${PROMETHEUS_HOME}/conf/alertmanager/alertmanager.yml`（邮件告警）

```yaml
global:
  resolve_timeout: 5m
  smtp_smarthost: 'smtp.qq.com:587'
  smtp_from: 'xx@qq.com'
  smtp_auth_username: 'xx@qq.com'
  smtp_auth_password: 'xxxx'      # qq 邮箱授权码
  # 587 使用 STARTTLS；Go 的 SMTP 客户端不支持 465 隐式 SSL
  smtp_require_tls: true
  smtp_hello: 'qq.com'

templates:
  - '/etc/alertmanager/templates/*.tmpl'

route:
  group_by: ['alertname']
  group_wait: 5s
  group_interval: 5s
  repeat_interval: 5m
  receiver: 'email'

receivers:
  - name: 'email'
    email_configs:
    - to: 'xx@126.com'
      html: '{{ template "email.html" . }}'
      headers: { Subject: "[WARN]告警" }
      send_resolved: true
```

## 8. 启动

```bash
cd Docker构建Prometheus
docker compose up -d
docker compose ps
docker compose logs -f
docker compose down        # 停止并移除容器（bind mount 数据保留）
docker compose down -v     # 仅清理残留命名卷；bind mount 数据不受影响
```

## 9. 访问入口

| 服务 | 地址 | 默认账号 |
|------|------|----------|
| `Prometheus` | `http://<服务器IP>:9090` | - |
| `Node-Exporter` | `http://<服务器IP>:9100/metrics` | - |
| `AlertManager` | `http://<服务器IP>:9093` | - |
| `Grafana` | `http://<服务器IP>:3000` | `admin` / `.env` 中 `GRAFANA_ADMIN_PASSWORD` |
| `cAdvisor` | `http://<服务器IP>:9210` | - |

## 10. 告警扩展（摘要）

### 10.1 钉钉告警

使用 `prometheus-webhook-dingtalk` 转发 `AlertManager` 告警到钉钉机器人：

1. 在钉钉群添加自定义机器人，记录 `Webhook` 与 `Sign`
2. 部署 `prometheus-webhook-dingtalk`（`config.yml` 配置 webhook url / secret），监听 8060
3. `${PROMETHEUS_HOME}/conf/alertmanager/alertmanager.yml` 的 route 增加 `dingtalk-webhook` receiver，webhook 指向 `http://<钉钉插件部署主机ip>:8060/dingtalk/webhook1/send`
4. 重启 `AlertManager` 生效

### 10.2 监控 Oracle

`Prometheus` 官方不直接采集 `Oracle`，需部署 `oracledb_exporter`（二进制方式，非容器），依赖 `Oracle Instant Client`：

1. 安装 `oracle-instantclient12.2-basic`，配置 `tnsnames.ora` 与 `LD_LIBRARY_PATH`、`DATA_SOURCE_NAME` 环境变量
2. 启动 `oracledb_exporter --web.listen-address=0.0.0.0:9161 --default.metrics ./default-metrics.toml`
3. 在 `${PROMETHEUS_HOME}/conf/prometheus.yml` 追加 job：`targets: ['<数据库主机ip>:9161']`
4. 在 `${PROMETHEUS_HOME}/conf/rules` 下新增表空间告警规则：

```yaml
groups:
- name: Oracle.rules
  rules:
  - alert: TableSpaceWarning
    expr: oracledb_tablespace_used_percent{tablespace=~".+",type="PERMANENT"} > 80
    for: 30s
    labels: { severity: WARNING }
    annotations:
      title: '数据库表空间预警'
      description: "主机: [{{$labels.instance}}] 表空间 [{{$labels.tablespace}}] 使用率超过80%, 当前: {{ $value }}%"
```

> `Prometheus` 配置修改后无需重启：`curl -X POST http://<服务器IP>:9090/-/reload`（已开启 `--web.enable-lifecycle`）。
