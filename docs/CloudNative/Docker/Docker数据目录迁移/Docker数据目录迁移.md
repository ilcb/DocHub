---
title: Docker 数据目录迁移
description: "将 Docker 数据根目录（data-root）从 /var/lib/docker 迁移到独立数据盘"
slug: "/cloud-native/docker/data-root-migration"
hide_table_of_contents: false
keywords: ["Docker", "data-root", "数据迁移"]
tags: ["Docker", "运维", "CloudNative"]
date: 2026-12-07
categories: ["Docker"]
---

# Docker 数据目录迁移（data-root）

`Docker` 默认把镜像、容器、卷、构建缓存全部放在 `/var/lib/docker`，长期运行后很容易把系统盘撑满。本文通过修改 `daemon.json` 的 `data-root`，把数据整体迁移到独立数据盘（示例为 `/data/apps/docker`），并完成验证与回滚。

> **务必先停止 `Docker` 服务再迁移数据**，运行中直接拷贝会出现文件不一致，导致镜像/容器损坏。

## 1. 停止 Docker 服务

```bash
systemctl stop docker
```

确认服务已停止，且没有残留的 `containerd` 写入：

```bash
systemctl status docker --no-pager
```

## 2. 创建新的数据目录

```bash
mkdir -p /data/apps/docker
```

## 3. 迁移已有数据

如果 `/var/lib/docker` 下已有镜像、容器、卷，需要完整迁移。推荐 `rsync`，它能保留文件权限、属性和链接：

```bash
sudo rsync -aP /var/lib/docker/ /data/apps/docker
```

- `-a`：归档模式，保留所有文件属性（权限、属主、时间戳、符号链接等）；
- `-P`：显示进度，并支持断点续传。

> 源路径结尾的 `/` 不能省略：`/var/lib/docker/` 表示“目录里的内容”，`/var/lib/docker` 表示“目录本身”。写错会多套一层 `docker/` 目录。

迁移完成后可先比对大小：

```bash
du -sh /var/lib/docker /data/apps/docker
```

## 4. 修改 Docker 配置文件

编辑（或创建）`/etc/docker/daemon.json`：

```bash
sudo vi /etc/docker/daemon.json
```

添加或修改 `data-root` 字段（顺便加上日志轮转，避免单容器日志无限增长）：

```json
{
  "data-root": "/data/apps/docker",
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
```

> 若文件里已有其他配置，只需在原有 JSON 中增加 `data-root`，注意逗号与 JSON 格式正确；可用 `python3 -m json.tool /etc/docker/daemon.json` 校验。

## 5. 启动 Docker 并验证

```bash
systemctl daemon-reload
systemctl start docker
```

确认数据目录已生效：

```bash
sudo docker info | grep "Docker Root Dir"
```

输出为：

```text
Docker Root Dir: /data/apps/docker
```

即迁移成功。再检查镜像与容器是否完整：

```bash
docker images
docker ps -a
```

## 6. 清理与回滚

- **清理旧数据**：确认镜像、容器、卷均正常后再删除旧目录释放空间：

  ```bash
  sudo rm -rf /var/lib/docker
  ```

- **回滚**：若新目录有问题，停止 `Docker`，把 `daemon.json` 改回原样（或删除 `data-root`），把数据目录恢复/指回 `/var/lib/docker`，再启动服务即可。

## 7. 常见问题

**`docker info` 仍显示 `/var/lib/docker`**：`daemon.json` 未被加载。确认文件路径为 `/etc/docker/daemon.json`、JSON 语法正确，并执行过 `systemctl daemon-reload && systemctl restart docker`；也可用 `journalctl -u docker -n 50` 查看启动时的配置报错。

**启动失败提示 `failed to start daemon: ... data-root`**：目标目录不存在、权限不足或磁盘未挂载。先 `mkdir -p` 并确认挂载点已生效再启动。

**迁移后镜像不见了**：多为 `rsync` 源路径少了结尾 `/`，数据被放到 `/data/apps/docker/docker`。把该目录内容上移一层，或把 `data-root` 指向实际路径。

**磁盘空间没有释放**：旧的 `/var/lib/docker` 仍然占空间，需要手动删除；另外检查是否有容器日志、`overlay2` 残留或未清理的构建缓存（`docker system df`）。

**旧版本 Docker**：`data-root` 自 `Docker 17.05` 起使用；更早版本对应字段为 `graph`，现在已不建议使用，建议先升级。
