---
title: Docker 搭建 Redis Cluster
description: "使用 Docker 在单机搭建 6 节点 Redis Cluster（3 主 3 从）"
slug: "/cloud-native/docker/redis-cluster"
hide_table_of_contents: false
keywords: ["Docker", "Redis", "Redis Cluster"]
tags: ["Docker", "Redis", "CloudNative"]
date: 2026-12-07
categories: ["Docker"]
---

# Docker 搭建 Redis Cluster（3 主 3 从）

单机用 `Docker` 启动 6 个 `Redis` 节点（`6379` ~ `6384`），通过 `redis-cli --cluster create` 组建 **3 主 3 从** 的 `Redis Cluster`，用于验证槽位分配、请求重定向与主从切换。

> 单机集群仅用于测试/学习。生产环境应把节点分散到不同物理机，并保证每台机器的端口与总线端口互通。

## 1. 下载镜像

```bash
docker pull redis:7.2-alpine
```

## 2. 创建容器网络

为让 `redis-cluster` 各节点与外界通信，先创建一个桥接网络：

```bash
docker network create myredis
```

查看网络：

```bash
docker network ls
docker network inspect myredis
```

## 3. 生成节点配置

用 `shell` 循环批量生成 `6379` ~ `6384` 六个节点的配置：

```bash
for port in $(seq 6379 6384);
do
  mkdir -p /home/redis/node-${port}/{conf,data}
  cat << EOF > /home/redis/node-${port}/conf/redis.conf
port ${port}
requirepass 1234
masterauth 1234
bind 0.0.0.0
protected-mode no
daemonize no
appendonly yes
cluster-enabled yes
cluster-config-file nodes.conf
cluster-node-timeout 5000
cluster-announce-ip 服务器IP地址
cluster-announce-port ${port}
cluster-announce-bus-port 1${port}
EOF
done

# redis 镜像内用户为 uid 999；宿主目录必须可写，否则 AOF / nodes.conf 写不进去
chown -R 999:999 /home/redis
```

关键配置说明：

- `port`：节点端口；
- `requirepass`：访问密码，客户端连接时需要认证；
- `masterauth`：从节点同步主节点数据时使用的密码。集群模式下**必须与 `requirepass` 一致**，否则主从切换后无法同步；
- `bind 0.0.0.0`：监听所有网卡；
- `protected-mode`：保护模式，默认 `yes`；开启后需配置 `bind ip` 或访问密码，关闭后外部网络可直接访问；
- `daemonize`：是否后台启动，默认 `no`（容器内保持 `no`，由容器管理进程）；
- `appendonly`：是否开启 `AOF` 持久化，默认 `no`；
- `cluster-enabled`：是否开启集群模式；
- `cluster-config-file`：集群节点信息文件，由 `Redis` 自动维护，**不要手工修改**；
- `cluster-node-timeout`：集群节点连接超时时间（毫秒）；
- `cluster-announce-ip`：节点对外公布的 IP。需要外网访问时填服务器公网 IP；仅内部访问时可填内网 IP，更安全；
- `cluster-announce-port`：节点映射端口；
- `cluster-announce-bus-port`：节点总线端口，固定为 `1` + 端口，即 `16379` ~ `16384`。

目录结构（可用 `tree` 查看，未安装先 `yum install -y tree`）：

```text
/home/redis/
├── node-6379/{conf/redis.conf,data/}
├── node-6380/{conf/redis.conf,data/}
├── node-6381/{conf/redis.conf,data/}
├── node-6382/{conf/redis.conf,data/}
├── node-6383/{conf/redis.conf,data/}
└── node-6384/{conf/redis.conf,data/}
```

## 4. 启动节点容器

同样用循环批量启动：

```bash
for port in $(seq 6379 6384); \
do \
  docker run -d -p ${port}:${port} -p 1${port}:1${port} \
    -v /home/redis/node-${port}/conf/redis.conf:/usr/local/etc/redis/redis.conf:ro \
    -v /home/redis/node-${port}/data:/data \
    --restart always --name redis-${port} --net myredis \
    --sysctl net.core.somaxconn=1024 \
    redis redis-server /usr/local/etc/redis/redis.conf
done
```

参数说明：

- `-d`：后台运行，启动后打印容器 ID；
- `-p`：端口映射，业务端口与总线端口都要映射；
- `-v`：配置文件以只读方式挂载，数据目录可写（宿主目录需提前 `chown 999`）；
- `--sysctl net.core.somaxconn=1024`：调整内核参数，提升连接队列上限（该参数按网络命名空间隔离，无需 `--privileged`）；
- `--restart always`：容器退出时总是重启；
- `--name`：容器名；
- `--net myredis`：使用上面创建的虚拟网络。

> `--privileged` 并不是 Redis Cluster 的必需项；只有需要修改非命名空间级内核参数时才考虑，且会显著放大容器权限，能不加就不加。

检查 6 个容器是否都已启动：

```bash
docker ps --filter "name=redis-"
```

## 5. 创建集群

任选一个节点进入容器：

```bash
docker exec -it redis-6379 /bin/bash
```

执行创建命令（`--cluster-replicas 1` 表示每个主节点配 1 个从节点）：

```bash
redis-cli -a 1234 --cluster create \
  服务器IP地址:6379 服务器IP地址:6380 服务器IP地址:6381 \
  服务器IP地址:6382 服务器IP地址:6383 服务器IP地址:6384 \
  --cluster-replicas 1
```

输出会列出主从分配方案，输入 `yes` 确认。看到 `All 16384 slots covered` 即表示槽位分配完成、集群创建成功：

```text
[OK] All 16384 slots covered.
```

## 6. 查看节点信息

```bash
# 进入集群模式客户端（-c 支持 MOVED 重定向）
redis-cli -c -a 1234

# 查看集群状态
cluster info

# 查看所有节点及主从关系
cluster nodes
```

`cluster info` 中 `cluster_state:ok`、`cluster_slots_assigned:16384` 为正常。

## 7. 测试

在集群客户端中写入一个 key，`Redis` 会按槽位路由到对应节点：

```bash
redis-cli -c -a 1234
127.0.0.1:6379> set name redis-cluster
127.0.0.1:6379> get name
```

也可以连另一个节点验证重定向，例如连接 `6381` 读取刚才的 key，能取到值说明集群路由正常。外网客户端（如 Windows `cmd`）用相同方式连接 `6379`/`6381` 即可验证外部访问。

## 8. 常见问题

**`(error) MOVED` / `(error) ASK`**：正常现象，说明数据不在当前节点。`redis-cli` 加 `-c` 自动跟随重定向；客户端需使用支持集群模式的驱动。

**`Clusterdown` 或从节点同步失败**：检查 `masterauth` 是否与 `requirepass` 一致，密码不一致时主从复制会被拒绝。

**集群创建卡住 / 节点无法握手**：`cluster-announce-ip` 填错或总线端口未放行。防火墙需放行 `6379`~`6384` 与 `16379`~`16384`，且公布的 IP 必须是客户端可访问的地址。

**`Node ... is not empty`**：节点里已有数据，无法加入集群。清空数据目录或执行 `flushall`、`cluster reset` 后重试（`cluster reset` 会清空集群状态，谨慎操作）。

**重启后集群状态异常**：`nodes.conf` 与 `data` 目录需同时持久化；只挂载了配置而未挂载数据目录时，节点状态会丢失。

> 测试环境可使用 `1234` 之类的简单密码，生产环境务必替换为强密码，并配合 `ACL`、网络隔离与端口访问控制。
