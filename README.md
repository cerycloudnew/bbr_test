# Linux 网络优化脚本 (BBR + 协议栈自适应调优 v4.0)

针对代理、隧道、中转及高并发 Linux 服务器的一站式网络优化脚本。**完全项目内自包含，不依赖任何第三方外部脚本。**

## 快速开始

### 方式一：单行命令运行（推荐）

```bash
sudo bash <(curl -fsSL https://raw.githubusercontent.com/cerycloudnew/bbr_test/main/tools.sh)
```

### 方式二：克隆整个项目运行

```bash
git clone https://github.com/cerycloudnew/bbr_test.git
cd bbr_test
sudo bash tools.sh
```

### 方式三：非交互式命令行模式（适合批量部署 / cloud-init）

```bash
# 智能自适应一键优化（自动检测环境并确认执行）
sudo bash tools.sh --smart -y

# 手动指定实际公网带宽 (500Mbps) 与目标 RTT (160ms) 进行 BDP 调优
sudo bash tools.sh --smart -y --bw 500 --rtt 160

# 仅查看当前网络优化状态或并发检测环境（无需 root）
bash tools.sh --status
bash tools.sh --detect

# 一键回滚：移除本脚本写入的全部优化配置并可选恢复初始备份
sudo bash tools.sh --restore
```

## 项目结构

```text
bbr_test/
├── tools.sh                 # 主脚本 v4.0（交互式菜单 + 非交互 CLI）
├── scripts/
│   └── bbr_install.sh       # 项目内置 BBR 启用与旧内核升级脚本（发行版官方源 / ELRepo HTTPS）
└── README.md
```

## 核心特性 (v4.0)

- **零外部脚本依赖**：完全项目内自包含，内置 [scripts/bbr_install.sh](scripts/bbr_install.sh)；Linux 4.9+ 直接原生启用 `BBR + FQ`，旧内核仅通过发行版官方源 / ELRepo HTTPS 安全升级，并校验 `/boot/vmlinuz-*` 后更新 GRUB。
- **并发环境检测 & 精准 BDP 计算**：
  - 6 节点并发 `ping`（约 2~3 秒完成），将**国内三网**与**国际 Anycast** 分组统计，避免 Anycast 低延迟拉低回国 RTT 均值。
  - 自动识别 CPU、内存、虚拟化类型与默认路由网卡，按内存分级上限（`<1GB: 16MB` / `1-4GB: 64MB` / `>=4GB: 128MB`）与实际带宽计算最优缓冲区。
- **模块化 Drop-in 配置 & 一键回滚**：
  - 所有配置均以独立 Drop-in 文件写入，不覆盖系统原有的 `/etc/sysctl.conf`、`/etc/security/limits.conf` 或 `/etc/systemd/system.conf`。
  - 首次执行自动备份初始配置至 `/var/backups/bbr-tune/initial/`，随时可通过菜单或 `--restore` 一键还原。
- **高并发代理 / 隧道专项优化**：
  - 写入前自动探测 `/proc/sys/`，动态跳过当前内核不支持或已废弃的参数，无报错生效。
  - 扩大出站临时端口范围（`1024 65535`）、按物理内存计算 `tcp_mem` 防止高并发 OOM、调优 `optmem_max` 与 UDP 缓冲区下限（利于 Hysteria2 / TUIC / WireGuard / HTTP3）。
  - `nf_conntrack_max` 与 `hashsize` 按内存自适应分级，并通过 `/etc/modules-load.d/` 与 `/etc/modprobe.d/` 持久化，重启不丢失。
  - `net.ipv4.conf.all.route_localnet=1` 默认关闭并改为按需显式开启（`--route-localnet`），降低本机回环暴露风险。

## 命令行参数速查

| 命令 / 选项 | 说明 | 是否需要 root |
| :--- | :--- | :---: |
| `--smart` | 智能一键优化（并发测速 + BDP 自适应 + 可选配套优化） | 是 |
| `--one-click` | 一键全部标准优化（TCP + Conntrack + 转发 + 资源限制） | 是 |
| `--bbr` | 检测并启用 BBR + FQ（旧内核调用项目内置脚本升级） | 是 |
| `--tcp` | 仅执行标准 TCP / UDP 协议栈调优 | 是 |
| `--conntrack` | 仅执行 Conntrack 调优（按内存自适应 + 持久化） | 是 |
| `--forward` | 开启 IPv4 + IPv6 内核转发 | 是 |
| `--ulimit` | 系统资源限制调优（Drop-in 安全模式） | 是 |
| `--banping` / `--unbanping` | 屏蔽 / 开放 ICMP Ping | 是 |
| `--status` | 查看当前网络参数与已生效的托管配置 | 否 |
| `--detect` | 仅执行系统硬件与并发 RTT 环境检测 | 否 |
| `--restore` | 移除本脚本全部托管配置并可选恢复初始备份 | 是 |
| `--update` | 从本仓库更新脚本 | 视目录权限 |
| `-y`, `--yes` | 自动确认所有交互提示 | - |
| `--bw <Mbps>` | 指定实际公网带宽（Mbps），覆盖 `--smart` BDP 估算 | - |
| `--rtt <ms>` | 指定目标 RTT（ms），覆盖 `--smart` 测速基准 | - |
| `--route-localnet` | 配合转发优化显式开启 `route_localnet=1`（透明代理按需） | - |

## 本脚本托管的配置文件

执行优化后，所有配置均集中在以下独立文件中，清理或排查一目了然：

- `/etc/sysctl.d/99-bbr-*.conf`（TCP/UDP、Conntrack、转发、ICMP、文件句柄、BBR）
- `/etc/modules-load.d/99-bbr*.conf`（开机自动加载 `tcp_bbr`、`sch_fq`、`nf_conntrack`）
- `/etc/modprobe.d/99-bbr-conntrack.conf`（持久化 `nf_conntrack` `hashsize`）
- `/etc/security/limits.d/99-bbr-tune.conf`（`nofile` / `nproc` / `memlock` 限制）
- `/etc/profile.d/99-bbr-ulimit.sh`（交互 Shell 自动加载 `ulimit`）
- `/etc/systemd/system.conf.d/99-bbr-tune.conf`（systemd 默认 `NOFILE` / `NPROC`）

## 支持系统

- Debian 10 / 11 / 12 / 13+
- Ubuntu 18.04 / 20.04 / 22.04 / 24.04+
- RHEL / CentOS / Rocky Linux / AlmaLinux 7 / 8 / 9+
- OpenVZ / LXC / Docker 容器环境自动识别并提示内核权限限制
