---
title: K8s 系列教程目录
description: "Kubernetes 系列教程目录(共 25 篇,模块化组织)"
slug: "/cloud-native/orchestration/k8s-tutorial-toc"
hide_table_of_contents: false
keywords: ["K8s", "Kubernetes", "教程目录", "学习路线"]
tags: ["K8s", "CloudNative"]
date: 2026-11-01
categories: ["Orchestration"]
---

# K8s 系列教程目录

一套面向初学者的 Kubernetes 系列教程总体规划,共 **25 篇 + 附录**。全系列默认读者已有可用集群(安装部署不在范围内,可参考本站[《安装 K8s》](/docs/cloud-native/orchestration/install-k8s)及[官方文档](https://kubernetes.io/zh-cn/docs/setup/))。

## 总体编排逻辑

1. **一条主线**:部分 = K8s 架构分层,篇序 = 一个应用从镜像到生产的落地路径。
2. **编号 = 依赖序**:每篇前置知识只在更早编号的篇章中出现,顺序阅读不会遇到未讲过的概念;难度只升不回跳(先基础后高级、由浅入深)。
3. **先原理后实战**:每篇内部按"是什么 / 为什么 → 怎么用"展开;系列层面原理集中于 15–17 篇,安排在两次实战(18 / 24)之前。
4. **单主题单篇**:每个对象 / 机制全系列只有一个归属篇,后文需要时只写"见第 N 篇",不复述。
5. **模块成员 = 写作验收清单**:每篇必须覆盖所属模块列出的全部英文术语;标题使用官方英文术语,与 [kubernetes.io](https://kubernetes.io/zh-cn/docs/concepts/) Concepts 一一对应。

**依赖链**:

```
01–03 地基 → 04 最小单元 → 05 组织机制 → 06/07 控制器 → 08/09 接入
→ 10/11 配置与存储 → 12/13 资源与调度 → 14 治理 → 15–17 内部原理
→ 18 阶段实战 → 19–23 运维生态 → 24 综合实战 → 25 收官
```

---

## 一、基础 Foundations(01–03)

> 编排逻辑:先建立认知框架——底层技术、集群设计、交互方式,零基础可读。

### 容器与镜像 Container & Image

- **01 Container / Image / Registry** — 容器、镜像与镜像仓库

### 集群与交互 Cluster & CLI

- **02 Kubernetes Architecture** — 架构全景与声明式设计(Control Plane / Worker Node / Declarative API / Control Loop)
- **03 YAML & kubectl** — 资源清单与命令行观察(Manifest、`--dry-run`、get / describe / logs)

## 二、工作负载 Workloads(04–07)

> 编排逻辑:部署逻辑第一步;顺序刻意——最小单元 → 组织机制 → Label 就位后控制器才讲得通。

### 基础对象 Core Objects

- **04 Pod** — 最小调度单元(多容器 / Init Container / 生命周期与探针)
- **05 Namespace & Label / Selector** — 资源组织与筛选〔前置:04〕

### 控制器 Controllers

- **06 Deployment & ReplicaSet** — 无状态应用:副本维持、滚动更新、回滚、金丝雀〔前置:05〕
- **07 StatefulSet / DaemonSet / Job / CronJob** — 有状态应用 / 守护进程 / 批处理与定时任务〔前置:06〕

## 三、服务与入口 Service & Traffic(08–09)

> 编排逻辑:应用如何被访问;Service 依赖 Label 寻址与 Deployment 副本,故必排于此。

- **08 Service** — 服务暴露(ClusterIP / NodePort / LoadBalancer / ExternalName)+ kube-proxy / CoreDNS 转发原理〔前置:05/06〕
- **09 Ingress** — HTTP 路由与 TLS(附 Gateway API 简介)〔前置:08〕

## 四、配置与存储 Config & Storage(10–11)

> 编排逻辑:补齐应用的"输入"与"状态";存储排于 StatefulSet 之后,PVC 与之结合才有意义。

### 配置与密钥 Configuration

- **10 ConfigMap & Secret** — 配置管理与敏感信息(注入 / 热更新 / 私有仓库认证)〔前置:04〕

### 存储 Storage

- **11 Volume / PV / PVC / StorageClass / CSI** — 持久化存储:从用法到动态供给原理〔前置:04/07〕

## 五、调度与配额 Scheduling & Quota(12–13)

> 编排逻辑:集群的分配决策;13 依赖 12——没有 requests/limits,调度无据可依,顺序不可互换。

- **12 Requests & Limits / QoS / LimitRange / ResourceQuota** — 资源管理与配额〔前置:04/05〕
- **13 Scheduling** — 调度原理(过滤 → 打分 → 绑定)与高级调度(Affinity / Taints & Tolerations / Topology Spread / PriorityClass / PDB)〔前置:12〕

## 六、安全与治理 Security(14)

> 编排逻辑:上线前的"审批关";至此全部"零件"讲完,读者已具备部署任何应用的知识。

- **14 ServiceAccount / RBAC / Security Context / NetworkPolicy** — 安全与权限一篇通(认证 / 鉴权 / 准入三道门)〔前置:03/05〕

## 七、内部原理 Internals(15–17)

> 编排逻辑:原理置于此处而非开头的理由——全讲"你已用过的东西如何实现",带着 01–14 的操作经验读,每个机制都有使用记忆;同时满足"原理在实战前讲完"。

- **15 Request Lifecycle** — 一次 kubectl apply 的完整旅程(API Server → etcd → Scheduler → kubelet → Container Runtime)〔前置:03–14 串讲〕
- **16 Controller Pattern** — 控制器模式与声明式 API 的实现(List-Watch / Informer / 控制循环)〔前置:06〕
- **17 CNI** — Pod 网络模型与跨节点通信(Flannel / Calico / Cilium,eBPF 简介;Service 转发不重复,见 08)〔前置:08〕

## 八、阶段实战 Lab(18)

> 编排逻辑:第一级台阶验收;只用已学知识,走完一遍完整部署逻辑。

- **18 Hands-on Lab** — 综合运用 04–14 全部对象部署完整应用(Web + API + DB)〔前置:04–17〕

## 九、运维与生态 Ops & Ecosystem(19–23)

> 编排逻辑:部署的"第二天";顺序循依赖——HPA 依赖 12 的资源指标,GitOps 依赖 20 的 Helm,排错篇全部引用旧篇。

### 弹性 Scaling

- **19 HPA / VPA** — 自动扩缩容原理与实战(metrics-server)〔前置:12〕

### 工具 Tools

- **20 Helm & Kustomize** — 包管理与多环境配置〔前置:03–14〕

### 可观测性 Observability

- **21 Prometheus & Grafana / EFK & Loki** — 监控告警与日志收集〔前置:06/10〕

### 交付 Delivery

- **22 GitOps & CI/CD** — Argo CD 发布流水线〔前置:20〕

### 排障 Troubleshooting

- **23 Troubleshooting & FAQ** — Pod 异常速查(ImagePullBackOff / CrashLoopBackOff / OOMKilled / Pending)+ 网络 / DNS / 存储排查 + 高频 FAQ〔前置:08/11/17〕

## 十、收官(24–25)

> 编排逻辑:第二级验收 + 全景收束;24 只组装不讲新概念,25 给超纲主题出路,保证正篇边界干净。

- **24 Capstone Project** — 微服务全链路 + Helm / Kustomize / GitOps 灰度发布(只组装前文,不讲新概念)〔前置:18–22〕
- **25 Roadmap** — 知识全景图与进阶路线(CRD & Operator / Service Mesh / Multi-Cluster / Backup & Restore 各一段导读 + 官方链接)

## 附录 Appendix

- **A. kubectl Cheat Sheet** — 命令速查表
- **B. YAML Templates** — 常用资源清单模板
- **C. 常见报错速查** — 高频错误与解法
- **D. Glossary** — 术语表(中英对照)

---

## 写作约定

- **每篇统一骨架**:它是什么 → 没有它会怎样 → 最小可用示例 → 完整实战 → 常见坑 → 小结 + 练习。
- **模块即验收清单**:写某篇时,所属模块列出的每个英文术语都必须覆盖到。
- **引用不复述**:跨篇需要时只写"见第 N 篇";每篇开头标注前置篇目。
- **官方链接**:每篇末尾附 kubernetes.io/zh-cn 对应文档链接;官方 tutorial(留言板、WordPress + MySQL、Cassandra)可改编为阶段练习。
- **版本锚定**:以 v1.28–v1.30 为基准,涉及 API 变化(如 dockershim 移除、PSP 废弃)单独标注。
