#!/usr/bin/env bash
# ============================================================
# Linux 网络优化脚本 v4.0
# 针对代理 / 隧道 / 中转服务器深度调优
# 仓库: https://github.com/cerycloudnew/bbr_test
# ============================================================

set -uo pipefail

SCRIPT_VERSION="4.0"
REPO_OWNER="cerycloudnew"
REPO_NAME="bbr_test"
REPO_BRANCH="main"
REPO_URL="https://github.com/${REPO_OWNER}/${REPO_NAME}"
REPO_RAW_BASE="https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_BRANCH}"

# 脚本所在目录（当通过本地文件运行时用于定位同项目 scripts/）
SCRIPT_SOURCE="${BASH_SOURCE[0]:-$0}"
if [[ -f "$SCRIPT_SOURCE" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SOURCE")" 2>/dev/null && pwd || pwd)"
else
  SCRIPT_DIR=""
fi

# 模块化 Drop-in 配置路径（不污染系统默认配置文件，便于回滚）
SYSCTL_TCP_CONF="/etc/sysctl.d/99-bbr-tcp.conf"
SYSCTL_CONNTRACK_CONF="/etc/sysctl.d/99-bbr-conntrack.conf"
SYSCTL_FORWARD_CONF="/etc/sysctl.d/99-bbr-forward.conf"
SYSCTL_ICMP_CONF="/etc/sysctl.d/99-bbr-icmp.conf"
SYSCTL_FS_CONF="/etc/sysctl.d/99-bbr-fs.conf"
SYSCTL_KERNEL_CONF="/etc/sysctl.d/99-bbr-kernel.conf"

LIMITS_DROPIN="/etc/security/limits.d/99-bbr-tune.conf"
PROFILE_DROPIN="/etc/profile.d/99-bbr-ulimit.sh"
SYSTEMD_DROPIN_DIR="/etc/systemd/system.conf.d"
SYSTEMD_DROPIN="${SYSTEMD_DROPIN_DIR}/99-bbr-tune.conf"
MODULES_BBR_CONF="/etc/modules-load.d/99-bbr.conf"
MODULES_CONNTRACK_CONF="/etc/modules-load.d/99-bbr-conntrack.conf"
MODPROBE_CONNTRACK_CONF="/etc/modprobe.d/99-bbr-conntrack.conf"
BACKUP_ROOT="/var/backups/bbr-tune"

# 颜色定义
Green_font_prefix="\033[32m"
Red_font_prefix="\033[31m"
Yellow_font_prefix="\033[33m"
Cyan_font_prefix="\033[36m"
Blue_font_prefix="\033[34m"
Purple_font_prefix="\033[35m"
Bold_prefix="\033[1m"
Dim_prefix="\033[2m"
Font_color_suffix="\033[0m"

Info="${Green_font_prefix}[信息]${Font_color_suffix}"
Error="${Red_font_prefix}[错误]${Font_color_suffix}"
Tip="${Yellow_font_prefix}[注意]${Font_color_suffix}"

# 运行期 CLI 选项
AUTO_YES=0
CLI_BW_MBPS=""
CLI_RTT_MS=""
ENABLE_ROUTE_LOCALNET=0
INTERACTIVE_MODE=1

# RTT 测速目标（国内三网与国际 Anycast 分组统计，避免 Anycast 1ms 拉低回国均值）
RTT_CN_ORDER=("北京电信" "北京联通" "北京移动")
declare -A RTT_CN_TARGETS=(
  ["北京电信"]="219.141.136.10"
  ["北京联通"]="202.106.50.1"
  ["北京移动"]="221.179.155.161"
)

RTT_GLOBAL_ORDER=("Cloudflare Anycast" "Google Anycast" "Quad9 Anycast")
declare -A RTT_GLOBAL_TARGETS=(
  ["Cloudflare Anycast"]="1.1.1.1"
  ["Google Anycast"]="8.8.8.8"
  ["Quad9 Anycast"]="9.9.9.9"
)

# 全局检测结果变量
CPU_CORES=1
MEM_TOTAL_KB=0
MEM_TOTAL_BYTES=0
MEM_TOTAL_MB=0
MEM_TOTAL_GB="0.0"
NIC_NAME="unknown"
NIC_SPEED_MBPS=1000
NIC_SPEED_SOURCE="default"
RTT_CN_AVG="-1"
RTT_GLOBAL_AVG="-1"
RTT_EFFECTIVE="-1"
RTT_EFFECTIVE_SOURCE="fallback"
declare -A RTT_RESULTS=()

opsy=""
arch=""
kern=""
virtual=""
cname=""

# ============================================================
# 基础工具函数
# ============================================================

copyright() {
  echo -e "${Cyan_font_prefix}╭──────────────────────────────────────────────────────────╮${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  ${Bold_prefix}${Green_font_prefix}Linux 网络优化脚本 v${SCRIPT_VERSION}${Font_color_suffix}                                    ${Cyan_font_prefix}│${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  针对代理 / 隧道 / 中转服务器深度调优 (自包含无外部依赖) ${Cyan_font_prefix}│${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  Repo: ${REPO_URL}         ${Cyan_font_prefix}│${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}╰──────────────────────────────────────────────────────────╯${Font_color_suffix}"
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${Error} 此操作需要 root 权限，请使用 sudo 或 root 用户运行！"
    return 1
  fi
  return 0
}

confirm_action() {
  local prompt="${1:-确认执行?}"
  local default_yes="${2:-0}"
  if [[ "$AUTO_YES" -eq 1 ]]; then
    return 0
  fi
  local ans
  if [[ "$default_yes" -eq 1 ]]; then
    read -r -p "${prompt} [Y/n]: " ans
    [[ -z "$ans" || "$ans" =~ ^[yY]$ ]]
  else
    read -r -p "${prompt} [y/N]: " ans
    [[ "$ans" =~ ^[yY]$ ]]
  fi
}

check_container_warn() {
  virt_check
  if [[ "$virtual" == "OpenVZ" || "$virtual" == "LXC" || "$virtual" == "Docker" ]]; then
    echo -e "${Tip} 当前运行在 ${Yellow_font_prefix}${virtual}${Font_color_suffix} 容器环境中，部分内核 sysctl 参数可能受宿主机权限限制而被自动忽略。"
  fi
}

# 首次修改系统配置前自动创建一份原始快照，便于一键回滚
ensure_backup() {
  mkdir -p "$BACKUP_ROOT"
  local base_dir="${BACKUP_ROOT}/initial"
  if [[ ! -d "$base_dir" ]]; then
    mkdir -p "$base_dir"
    [[ -f /etc/sysctl.conf ]] && cp -a /etc/sysctl.conf "${base_dir}/sysctl.conf" 2>/dev/null || true
    [[ -f /etc/security/limits.conf ]] && cp -a /etc/security/limits.conf "${base_dir}/limits.conf" 2>/dev/null || true
    [[ -f /etc/systemd/system.conf ]] && cp -a /etc/systemd/system.conf "${base_dir}/system.conf" 2>/dev/null || true
    sysctl -a 2>/dev/null | grep -E '^(net\.core\.|net\.ipv4\.tcp_|net\.ipv4\.udp_|net\.ipv4\.ip_|net\.ipv4\.icmp_|net\.netfilter\.nf_conntrack|fs\.file-max)' \
      > "${base_dir}/sysctl_runtime.snapshot" 2>/dev/null || true
    echo -e "${Info} 已自动备份初始系统配置至 ${base_dir}"
  fi
}

# 精准清理 /etc/sysctl.conf 中的冲突键（严格匹配行首 key = ...，避免误删近似前缀键或注释）
# 注：procps-ng 中 /etc/sysctl.conf 会在 /etc/sysctl.d/*.conf 之后加载，因此需清理旧冲突键
clean_legacy_sysctl_conf() {
  [[ -f /etc/sysctl.conf ]] || return 0
  local key escaped
  for key in "$@"; do
    escaped="${key//./\\.}"
    sed -i -E "/^[[:space:]]*${escaped}[[:space:]]*=/d" /etc/sysctl.conf
  done
}

# 仅当内核 /proc/sys 存在对应参数时写入，避免废弃参数（如 4.15+ 的 tcp_fack）导致 sysctl 报错
# 注释严格独立成行，彻底杜绝 sysctl 行内注释解析错误
write_sysctl_kv() {
  local file="$1"
  local key="$2"
  local val="$3"
  local comment="${4:-}"
  local proc_path="/proc/sys/${key//.//}"
  if [[ -e "$proc_path" ]]; then
    if [[ -n "$comment" ]]; then
      printf "# %s\n" "$comment" >> "$file"
    fi
    printf "%s = %s\n" "$key" "$val" >> "$file"
    return 0
  fi
  return 1
}

apply_sysctl_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    sysctl -e -p "$file" >/dev/null 2>&1 || true
  fi
  sysctl -e --system >/dev/null 2>&1 || true
}

# ============================================================
# 系统信息与硬件环境检测
# ============================================================

get_opsy() {
  if [[ -r /etc/os-release ]]; then
    awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/, "", $2); print $2; exit}' /etc/os-release
    return
  fi
  if [[ -r /etc/redhat-release ]]; then
    cat /etc/redhat-release
    return
  fi
  if [[ -r /etc/lsb-release ]]; then
    awk -F= '/^DISTRIB_DESCRIPTION=/{gsub(/^"|"$/, "", $2); print $2; exit}' /etc/lsb-release
    return
  fi
  echo "Unknown Linux"
}

virt_check() {
  if command -v systemd-detect-virt &>/dev/null; then
    local v
    v=$(systemd-detect-virt 2>/dev/null || true)
    case "$v" in
      kvm) virtual="KVM"; return ;;
      qemu) virtual="QEMU/KVM"; return ;;
      vmware) virtual="VMware"; return ;;
      microsoft) virtual="Hyper-V"; return ;;
      xen) virtual="Xen"; return ;;
      oracle) virtual="VirtualBox"; return ;;
      openvz) virtual="OpenVZ"; return ;;
      lxc|lxc-libvirt) virtual="LXC"; return ;;
      docker|podman) virtual="Docker"; return ;;
      parallels) virtual="Parallels"; return ;;
      amazon) virtual="AWS Nitro/KVM"; return ;;
      none) virtual="Physical/Dedicated"; return ;;
      "") ;;
      *) virtual="$v"; return ;;
    esac
  fi

  local sys_vendor="" product_name=""
  [[ -r /sys/class/dmi/id/sys_vendor ]] && sys_vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
  [[ -r /sys/class/dmi/id/product_name ]] && product_name=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)

  if [[ -f /.dockerenv ]] || grep -qaE 'docker|containerd' /proc/1/cgroup 2>/dev/null; then
    virtual="Docker"
  elif grep -qa 'lxc' /proc/1/cgroup 2>/dev/null || grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; then
    virtual="LXC"
  elif [[ -f /proc/user_beancounters ]]; then
    virtual="OpenVZ"
  elif [[ -e /proc/xen ]]; then
    virtual="Xen"
  elif [[ "$sys_vendor" == *QEMU* || "$product_name" == *KVM* || "$cname" == *KVM* || "$cname" == *QEMU* ]]; then
    virtual="KVM"
  elif [[ "$sys_vendor" == *VMware* || "$product_name" == *VMware* ]]; then
    virtual="VMware"
  elif [[ "$sys_vendor" == *Microsoft* ]]; then
    virtual="Hyper-V"
  elif [[ "$sys_vendor" == *innotek* || "$product_name" == *VirtualBox* ]]; then
    virtual="VirtualBox"
  elif [[ "$sys_vendor" == *Parallels* ]]; then
    virtual="Parallels"
  else
    virtual="Physical/Dedicated"
  fi
}

get_system_info() {
  cname=$(awk -F: '/model name/ {name=$2} END {print name}' /proc/cpuinfo 2>/dev/null | sed 's/^[ \t]*//;s/[ \t]*$//' || true)
  opsy=$(get_opsy)
  arch=$(uname -m)
  kern=$(uname -r)
  virt_check
}

detect_cpu() {
  CPU_CORES=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)
  [[ "$CPU_CORES" =~ ^[0-9]+$ && "$CPU_CORES" -gt 0 ]] || CPU_CORES=1
}

# 直接读取 /proc/meminfo，避免受 locale 影响导致 free 解析失败
detect_memory() {
  MEM_TOTAL_KB=$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
  [[ "$MEM_TOTAL_KB" =~ ^[0-9]+$ ]] || MEM_TOTAL_KB=0
  MEM_TOTAL_BYTES=$((MEM_TOTAL_KB * 1024))
  MEM_TOTAL_MB=$((MEM_TOTAL_KB / 1024))
  MEM_TOTAL_GB=$(awk -v kb="$MEM_TOTAL_KB" 'BEGIN{printf "%.2f", kb / 1048576}')
}

detect_bandwidth() {
  # 严格匹配 default 路由中的 dev 字段（兼容无 via 的点对点网卡）
  NIC_NAME=$(ip route show default 2>/dev/null | awk '/default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  if [[ -z "$NIC_NAME" ]]; then
    NIC_NAME=$(find /sys/class/net -maxdepth 1 -mindepth 1 -printf '%f\n' 2>/dev/null | grep -v '^lo$' | head -n1 || true)
  fi
  [[ -z "$NIC_NAME" ]] && NIC_NAME="unknown"

  NIC_SPEED_MBPS=1000
  NIC_SPEED_SOURCE="估算值，虚拟网卡未上报速率"

  if command -v ethtool &>/dev/null && [[ "$NIC_NAME" != "unknown" ]]; then
    local speed
    speed=$(ethtool "$NIC_NAME" 2>/dev/null | awk '/Speed:/{gsub(/[^0-9]/,"",$2); print $2; exit}' || true)
    if [[ "$speed" =~ ^[0-9]+$ && "$speed" -gt 0 ]]; then
      NIC_SPEED_MBPS="$speed"
      NIC_SPEED_SOURCE="ethtool 链路速率"
      return
    fi
  fi

  if [[ -r "/sys/class/net/${NIC_NAME}/speed" ]]; then
    local speed
    speed=$(cat "/sys/class/net/${NIC_NAME}/speed" 2>/dev/null || true)
    if [[ "$speed" =~ ^[0-9]+$ && "$speed" -gt 0 ]]; then
      NIC_SPEED_MBPS="$speed"
      NIC_SPEED_SOURCE="sysfs 链路速率"
      return
    fi
  fi
}

_ping_one() {
  local ip="$1"
  if ! command -v ping &>/dev/null; then
    echo "-1"
    return
  fi
  local result
  result=$(LC_ALL=C ping -c 3 -i 0.2 -W 2 "$ip" 2>/dev/null | awk -F'/' '/rtt|round-trip/{print $5; exit}' || true)
  if [[ -z "$result" ]]; then
    # 部分非 root 或受限环境不支持 -i 0.2，回退到默认间隔
    result=$(LC_ALL=C ping -c 3 -W 2 "$ip" 2>/dev/null | awk -F'/' '/rtt|round-trip/{print $5; exit}' || true)
  fi
  if [[ -n "$result" && "$result" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    printf "%.1f" "$result"
  else
    echo "-1"
  fi
}

# 并发测速，总耗时约 2~3 秒；分别计算国内三网平均 RTT 与国际 Anycast 参考 RTT
detect_rtt() {
  RTT_RESULTS=()
  RTT_CN_AVG="-1"
  RTT_GLOBAL_AVG="-1"
  RTT_EFFECTIVE="-1"
  RTT_EFFECTIVE_SOURCE="fallback"

  local tmpdir
  tmpdir=$(mktemp -d)
  local idx=0
  local pids=()
  local all_names=()
  local all_ips=()

  local name
  for name in "${RTT_CN_ORDER[@]}"; do
    all_names+=("$name")
    all_ips+=("${RTT_CN_TARGETS[$name]}")
  done
  for name in "${RTT_GLOBAL_ORDER[@]}"; do
    all_names+=("$name")
    all_ips+=("${RTT_GLOBAL_TARGETS[$name]}")
  done

  for idx in "${!all_names[@]}"; do
    (
      _ping_one "${all_ips[$idx]}" > "${tmpdir}/${idx}"
    ) &
    pids+=($!)
  done

  local pid
  for pid in "${pids[@]}"; do
    wait "$pid" 2>/dev/null || true
  done

  for idx in "${!all_names[@]}"; do
    name="${all_names[$idx]}"
    local val="-1"
    [[ -r "${tmpdir}/${idx}" ]] && val=$(cat "${tmpdir}/${idx}" 2>/dev/null || echo "-1")
    [[ -z "$val" ]] && val="-1"
    RTT_RESULTS["$name"]="$val"
  done
  rm -rf "$tmpdir"

  # 计算国内三网均值
  local cn_sum="0" cn_cnt=0
  for name in "${RTT_CN_ORDER[@]}"; do
    local rtt="${RTT_RESULTS[$name]}"
    if [[ "$rtt" != "-1" ]]; then
      cn_sum=$(awk -v s="$cn_sum" -v r="$rtt" 'BEGIN{printf "%.3f", s + r}')
      cn_cnt=$((cn_cnt + 1))
    fi
  done
  if [[ "$cn_cnt" -gt 0 ]]; then
    RTT_CN_AVG=$(awk -v s="$cn_sum" -v c="$cn_cnt" 'BEGIN{printf "%.1f", s / c}')
  fi

  # 计算国际 Anycast 均值
  local gl_sum="0" gl_cnt=0
  for name in "${RTT_GLOBAL_ORDER[@]}"; do
    local rtt="${RTT_RESULTS[$name]}"
    if [[ "$rtt" != "-1" ]]; then
      gl_sum=$(awk -v s="$gl_sum" -v r="$rtt" 'BEGIN{printf "%.3f", s + r}')
      gl_cnt=$((gl_cnt + 1))
    fi
  done
  if [[ "$gl_cnt" -gt 0 ]]; then
    RTT_GLOBAL_AVG=$(awk -v s="$gl_sum" -v c="$gl_cnt" 'BEGIN{printf "%.1f", s / c}')
  fi

  # 代理/隧道服务器优先采用国内方向 RTT 计算 BDP；国内不通时回退到国际方向
  if [[ "$RTT_CN_AVG" != "-1" ]]; then
    RTT_EFFECTIVE="$RTT_CN_AVG"
    RTT_EFFECTIVE_SOURCE="国内三网均值"
  elif [[ "$RTT_GLOBAL_AVG" != "-1" ]]; then
    RTT_EFFECTIVE="$RTT_GLOBAL_AVG"
    RTT_EFFECTIVE_SOURCE="国际节点均值"
  else
    RTT_EFFECTIVE="-1"
    RTT_EFFECTIVE_SOURCE="ICMP不可达 (回退默认 100ms)"
  fi
}

_rtt_color() {
  local rtt="$1"
  if [[ "$rtt" == "-1" ]]; then
    echo -n "$Red_font_prefix"
  elif awk -v r="$rtt" 'BEGIN{exit !(r > 150)}'; then
    echo -n "$Red_font_prefix"
  elif awk -v r="$rtt" 'BEGIN{exit !(r > 30)}'; then
    echo -n "$Yellow_font_prefix"
  else
    echo -n "$Green_font_prefix"
  fi
}

detect_environment() {
  echo -e "${Info} 正在并发检测系统与网络环境，请稍候..."
  echo ""

  get_system_info
  detect_cpu
  detect_memory
  detect_bandwidth
  detect_rtt

  local mem_color="$Green_font_prefix"
  local mem_level="大内存 (>=4GB) — 缓冲区上限 128 MB"
  if [[ "$MEM_TOTAL_MB" -lt 1024 ]]; then
    mem_color="$Red_font_prefix"
    mem_level="小内存 (<1GB) — 缓冲区上限 16 MB"
  elif [[ "$MEM_TOTAL_MB" -lt 4096 ]]; then
    mem_color="$Yellow_font_prefix"
    mem_level="中内存 (1-4GB) — 缓冲区上限 64 MB"
  fi

  echo -e "${Cyan_font_prefix}╭── 系统环境检测结果 ───────────────────────────────────────${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  系统版本  : ${Bold_prefix}${opsy}${Font_color_suffix} (${virtual}, ${arch})"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  内核版本  : ${Green_font_prefix}${kern}${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  CPU 核数  : ${Bold_prefix}${CPU_CORES}${Font_color_suffix} 核"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  物理内存  : ${mem_color}${Bold_prefix}${MEM_TOTAL_GB} GB${Font_color_suffix} (${MEM_TOTAL_MB} MB) — ${mem_level}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  默认网卡  : ${Bold_prefix}${NIC_NAME}${Font_color_suffix} @ ${Green_font_prefix}${NIC_SPEED_MBPS} Mbps${Font_color_suffix} (${NIC_SPEED_SOURCE})"
  echo -e "${Cyan_font_prefix}├── RTT 延迟测试 (并发探测) ────────────────────────────────${Font_color_suffix}"

  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  ${Dim_prefix}[国内三网方向 — 用于代理/回国 BDP 评估]${Font_color_suffix}"
  local name ip rtt rtt_color rtt_display
  for name in "${RTT_CN_ORDER[@]}"; do
    ip="${RTT_CN_TARGETS[$name]}"
    rtt="${RTT_RESULTS[$name]}"
    rtt_color=$(_rtt_color "$rtt")
    [[ "$rtt" == "-1" ]] && rtt_display="超时/不可达" || rtt_display="${rtt} ms"
    printf "${Cyan_font_prefix}│${Font_color_suffix}    %s            %-16s  ${rtt_color}%s${Font_color_suffix}\n" "$name" "$ip" "$rtt_display"
  done

  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  ${Dim_prefix}[国际 Anycast 参考 — 就近节点延迟]${Font_color_suffix}"
  for name in "${RTT_GLOBAL_ORDER[@]}"; do
    ip="${RTT_GLOBAL_TARGETS[$name]}"
    rtt="${RTT_RESULTS[$name]}"
    rtt_color=$(_rtt_color "$rtt")
    [[ "$rtt" == "-1" ]] && rtt_display="超时/不可达" || rtt_display="${rtt} ms"
    printf "${Cyan_font_prefix}│${Font_color_suffix}    %-18s  %-16s  ${rtt_color}%s${Font_color_suffix}\n" "$name" "$ip" "$rtt_display"
  done

  local rtt_level rtt_level_color
  if [[ "$RTT_EFFECTIVE" == "-1" ]]; then
    rtt_level="无法检测（将回退默认 100ms 计算）"
    rtt_level_color="$Red_font_prefix"
  elif awk -v r="$RTT_EFFECTIVE" 'BEGIN{exit !(r < 30)}'; then
    rtt_level="低延迟 (<30ms) — 本地/近距离"
    rtt_level_color="$Green_font_prefix"
  elif awk -v r="$RTT_EFFECTIVE" 'BEGIN{exit !(r < 150)}'; then
    rtt_level="中延迟 (30-150ms) — 亚太区域"
    rtt_level_color="$Yellow_font_prefix"
  else
    rtt_level="高延迟 (>150ms) — 跨洲长肥管道"
    rtt_level_color="$Red_font_prefix"
  fi

  echo -e "${Cyan_font_prefix}├── 综合评估 ───────────────────────────────────────────────${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  国内均值  : ${Bold_prefix}$([[ "$RTT_CN_AVG" == "-1" ]] && echo "N/A" || echo "${RTT_CN_AVG} ms")${Font_color_suffix}  |  国际参考: ${Bold_prefix}$([[ "$RTT_GLOBAL_AVG" == "-1" ]] && echo "N/A" || echo "${RTT_GLOBAL_AVG} ms")${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  调优基准  : ${rtt_level_color}${Bold_prefix}$([[ "$RTT_EFFECTIVE" == "-1" ]] && echo "100.0 ms (默认)" || echo "${RTT_EFFECTIVE} ms")${Font_color_suffix} (${RTT_EFFECTIVE_SOURCE}) — ${rtt_level_color}${rtt_level}${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}╰───────────────────────────────────────────────────────────${Font_color_suffix}"
  echo ""
}

# ============================================================
# 核心调优模块
# ============================================================

# 共享的 TCP/UDP 协议栈参数写入引擎（供 tcp_tune 与 smart_optimize 复用）
# 参数: mode_label rtt_desc bw_mbps buf_max rmem_def wmem_def tcp_rmem_def tcp_wmem_def
#       slow_start_idle notsent_lowat fin_timeout keepalive_time
apply_tcp_profile() {
  local mode_label="$1"
  local rtt_desc="$2"
  local bw_mbps="$3"
  local buf_max="$4"
  local rmem_def="$5"
  local wmem_def="$6"
  local tcp_rmem_def="$7"
  local tcp_wmem_def="$8"
  local slow_start_idle="$9"
  local notsent_lowat="${10}"
  local fin_timeout="${11}"
  local keepalive_time="${12}"

  ensure_backup
  check_container_warn
  detect_memory
  detect_cpu

  # 加载 BBR 与 FQ 模块并持久化
  mkdir -p /etc/modules-load.d /etc/sysctl.d
  modprobe tcp_bbr 2>/dev/null || true
  modprobe sch_fq 2>/dev/null || true

  local bbr_available=0
  if [[ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]] && \
     grep -qw "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control; then
    bbr_available=1
    cat > "$MODULES_BBR_CONF" << 'EOF'
# 自动加载 BBR 拥塞控制与 FQ 队列调度模块
tcp_bbr
sch_fq
EOF
  else
    echo -e "${Tip} 当前内核未检测到 BBR 模块，将先应用其余 TCP 参数；如需启用 BBR 请运行菜单 [1] 内核检测/升级。"
  fi

  # 根据内存规模安全计算 tcp_mem（单位: 4KB 页）和队列上限，避免小内存机器 OOM
  local total_pages=$((MEM_TOTAL_KB / 4))
  [[ "$total_pages" -lt 65536 ]] && total_pages=65536
  local tcp_mem_min=$((total_pages / 8))
  local tcp_mem_pressure=$((total_pages / 4))
  local tcp_mem_max=$((total_pages / 2))

  local max_tw_buckets=262144
  local max_orphans=32768
  local somaxconn=16384
  local syn_backlog=16384
  local netdev_backlog=16384
  if [[ "$MEM_TOTAL_MB" -ge 4096 ]]; then
    max_tw_buckets=2000000
    max_orphans=65536
    somaxconn=65535
    syn_backlog=65535
    netdev_backlog=65535
  elif [[ "$MEM_TOTAL_MB" -ge 1024 ]]; then
    max_tw_buckets=524288
    max_orphans=32768
    somaxconn=32768
    syn_backlog=32768
    netdev_backlog=32768
  fi

  # 清理 /etc/sysctl.conf 中可能覆盖本配置的旧条目
  clean_legacy_sysctl_conf \
    net.core.default_qdisc \
    net.ipv4.tcp_congestion_control \
    net.core.rmem_max \
    net.core.wmem_max \
    net.core.rmem_default \
    net.core.wmem_default \
    net.core.optmem_max \
    net.ipv4.tcp_rmem \
    net.ipv4.tcp_wmem \
    net.ipv4.tcp_mem \
    net.ipv4.udp_rmem_min \
    net.ipv4.udp_wmem_min \
    net.ipv4.tcp_no_metrics_save \
    net.ipv4.tcp_ecn \
    net.ipv4.tcp_frto \
    net.ipv4.tcp_mtu_probing \
    net.ipv4.tcp_rfc1337 \
    net.ipv4.tcp_sack \
    net.ipv4.tcp_fack \
    net.ipv4.tcp_window_scaling \
    net.ipv4.tcp_adv_win_scale \
    net.ipv4.tcp_moderate_rcvbuf \
    net.ipv4.tcp_timestamps \
    net.ipv4.tcp_fastopen \
    net.ipv4.tcp_slow_start_after_idle \
    net.ipv4.tcp_notsent_lowat \
    net.ipv4.tcp_tw_reuse \
    net.ipv4.tcp_max_tw_buckets \
    net.ipv4.tcp_fin_timeout \
    net.ipv4.tcp_max_orphans \
    net.ipv4.tcp_keepalive_time \
    net.ipv4.tcp_keepalive_intvl \
    net.ipv4.tcp_keepalive_probes \
    net.ipv4.tcp_max_syn_backlog \
    net.ipv4.tcp_synack_retries \
    net.ipv4.tcp_syn_retries \
    net.ipv4.ip_local_port_range \
    net.core.somaxconn \
    net.core.netdev_max_backlog \
    net.core.netdev_budget \
    net.core.netdev_budget_usecs

  # 生成干净、无行内注释的 Drop-in 配置文件
  local buf_human
  buf_human=$(awk -v b="$buf_max" 'BEGIN{printf "%.1f MB", b / 1048576}')

  cat > "$SYSCTL_TCP_CONF" << EOF
# ============================================================
# Linux 网络协议栈深度调优 (v${SCRIPT_VERSION} - ${mode_label})
# 环境: RTT=${rtt_desc} | 带宽基准=${bw_mbps}Mbps | 内存=${MEM_TOTAL_GB}GB | CPU=${CPU_CORES}核
# 缓冲区上限: ${buf_human} (${buf_max} bytes)
# 生成时间: $(date '+%Y-%m-%d %H:%M:%S')
# 注意: sysctl 不支持行内注释，所有说明均独立成行
# ============================================================

EOF

  if [[ "$bbr_available" -eq 1 ]]; then
    echo "# --- BBR 拥塞控制与 FQ 调度 ---" >> "$SYSCTL_TCP_CONF"
    write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.default_qdisc" "fq" "FQ 公平队列调度器，BBR 最佳搭档"
    write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_congestion_control" "bbr" "启用 Google TCP BBR 拥塞控制算法"
    echo "" >> "$SYSCTL_TCP_CONF"
  fi

  echo "# --- 套接字与 TCP/UDP 缓冲区 ---" >> "$SYSCTL_TCP_CONF"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.rmem_max" "$buf_max" "接收缓冲区最大值 (所有协议)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.wmem_max" "$buf_max" "发送缓冲区最大值 (所有协议)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.rmem_default" "$rmem_def" "默认接收缓冲区 (控制高并发内存占用)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.wmem_default" "$wmem_def" "默认发送缓冲区 (控制高并发内存占用)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.optmem_max" "65536" "套接字辅助缓冲区上限 (利于 QUIC/UDP)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_rmem" "4096 ${tcp_rmem_def} ${buf_max}" "TCP 接收缓冲自动调节范围 (min default max)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_wmem" "4096 ${tcp_wmem_def} ${buf_max}" "TCP 发送缓冲自动调节范围 (min default max)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_mem" "${tcp_mem_min} ${tcp_mem_pressure} ${tcp_mem_max}" "TCP 全局内存页保护阈值，防止高并发 OOM"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.udp_rmem_min" "16384" "UDP 接收缓冲下限 (利于 Hysteria2/TUIC/WireGuard)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.udp_wmem_min" "16384" "UDP 发送缓冲下限"
  echo "" >> "$SYSCTL_TCP_CONF"

  echo "# --- TCP 协议栈行为优化 ---" >> "$SYSCTL_TCP_CONF"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_no_metrics_save" "1" "不缓存历史路由指标，避免单次抖动污染后续连接"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_ecn" "2" "ECN: 服务端被动响应，兼容性最佳"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_frto" "2" "F-RTO: 区分真实丢包与乱序引发的虚假超时"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_mtu_probing" "1" "路径 MTU 探测，避免跨网黑洞分片"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_rfc1337" "1" "防止 TIME_WAIT 阶段被旧报文异常重置"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_sack" "1" "选择性确认，提高丢包重传效率"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_window_scaling" "1" "允许大于 64KB 的 TCP 滑动窗口"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_adv_win_scale" "1" "保留均衡的内核缓冲开销比例，降低高并发内存压力"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_moderate_rcvbuf" "1" "自动动态调节 TCP 接收缓冲区"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_timestamps" "1" "启用时间戳，精确计算 RTT 并支持 PAWS"
  echo "" >> "$SYSCTL_TCP_CONF"

  echo "# --- 延迟与吞吐平衡 ---" >> "$SYSCTL_TCP_CONF"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_fastopen" "3" "TCP Fast Open: 客户端与服务端均启用"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_slow_start_after_idle" "$slow_start_idle" "空闲后是否重置慢启动 (长连接代理通常关闭)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_notsent_lowat" "$notsent_lowat" "未发送数据低水位 (低延迟设小降抖动，高 BDP 设大保吞吐)"
  echo "" >> "$SYSCTL_TCP_CONF"

  echo "# --- 端口范围与连接回收 ---" >> "$SYSCTL_TCP_CONF"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.ip_local_port_range" "1024 65535" "扩大出站临时端口范围，防止代理高并发端口耗尽"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_tw_reuse" "1" "允许复用 TIME_WAIT 端口加速出站连接"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_max_tw_buckets" "$max_tw_buckets" "TIME_WAIT 桶数量上限 (按内存分级)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_fin_timeout" "$fin_timeout" "FIN_WAIT2 超时时间 (秒)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_max_orphans" "$max_orphans" "孤儿连接上限 (按内存分级)"
  echo "" >> "$SYSCTL_TCP_CONF"

  echo "# --- Keepalive 死连接探测 ---" >> "$SYSCTL_TCP_CONF"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_keepalive_time" "$keepalive_time" "空闲多久开始发送保活探测 (秒)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_keepalive_intvl" "30" "保活探测间隔 (秒)"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_keepalive_probes" "3" "探测失败次数上限"
  echo "" >> "$SYSCTL_TCP_CONF"

  echo "# --- 握手队列与网卡软中断队列 ---" >> "$SYSCTL_TCP_CONF"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_max_syn_backlog" "$syn_backlog" "SYN 半连接队列长度"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_synack_retries" "2" "SYN-ACK 重试次数"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.ipv4.tcp_syn_retries" "3" "SYN 重试次数"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.somaxconn" "$somaxconn" "listen() 全连接队列上限"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.netdev_max_backlog" "$netdev_backlog" "网卡接收队列积压上限"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.netdev_budget" "600" "每次软中断处理数据包数量上限"
  write_sysctl_kv "$SYSCTL_TCP_CONF" "net.core.netdev_budget_usecs" "20000" "每次软中断处理时间预算 (微秒)"

  apply_sysctl_file "$SYSCTL_TCP_CONF"
  echo -e "${Info} TCP/UDP 协议栈调优已写入 ${SYSCTL_TCP_CONF} 并生效"
}

tcp_tune() {
  require_root || return 1
  echo -e "${Info} 开始标准 TCP 深度调优（按内存自动适配上限）..."
  detect_memory
  local buf_max=$((64 * 1024 * 1024))
  if [[ "$MEM_TOTAL_MB" -lt 1024 ]]; then
    buf_max=$((16 * 1024 * 1024))
  fi
  apply_tcp_profile "标准均衡模式" "通用" "1000" \
    "$buf_max" 262144 262144 87380 65536 0 65536 15 300
}

conntrack_tune() {
  require_root || return 1
  echo -e "${Info} 开始 Conntrack 连接跟踪调优（按内存自适应）..."
  ensure_backup
  check_container_warn
  detect_memory

  modprobe nf_conntrack 2>/dev/null || true
  if [[ ! -d /proc/sys/net/netfilter ]]; then
    echo -e "${Tip} 当前内核未加载 nf_conntrack 模块（或处于受限容器环境），跳过 Conntrack 调优。"
    return 0
  fi

  # 按内存安全分级，防止低配 VPS 因 conntrack 满载触发 OOM
  local ct_max ct_hash
  if [[ "$MEM_TOTAL_MB" -lt 1024 ]]; then
    ct_max=131072
  elif [[ "$MEM_TOTAL_MB" -lt 2048 ]]; then
    ct_max=262144
  elif [[ "$MEM_TOTAL_MB" -lt 4096 ]]; then
    ct_max=524288
  elif [[ "$MEM_TOTAL_MB" -lt 8192 ]]; then
    ct_max=1048576
  else
    ct_max=2097152
  fi
  ct_hash=$((ct_max / 4))

  mkdir -p /etc/modules-load.d /etc/modprobe.d /etc/sysctl.d

  # 持久化内核模块加载与 hashsize，确保重启后依然生效
  cat > "$MODULES_CONNTRACK_CONF" << 'EOF'
# 开机自动加载 nf_conntrack，确保 systemd-sysctl 阶段参数生效
nf_conntrack
EOF

  cat > "$MODPROBE_CONNTRACK_CONF" << EOF
# Conntrack 哈希桶大小 (nf_conntrack_max / 4)
options nf_conntrack hashsize=${ct_hash}
EOF

  if [[ -w /sys/module/nf_conntrack/parameters/hashsize ]]; then
    echo "$ct_hash" > /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
  fi

  clean_legacy_sysctl_conf \
    net.netfilter.nf_conntrack_max \
    net.netfilter.nf_conntrack_buckets \
    net.netfilter.nf_conntrack_tcp_timeout_fin_wait \
    net.netfilter.nf_conntrack_tcp_timeout_time_wait \
    net.netfilter.nf_conntrack_tcp_timeout_close_wait \
    net.netfilter.nf_conntrack_tcp_timeout_established \
    net.netfilter.nf_conntrack_udp_timeout \
    net.netfilter.nf_conntrack_udp_timeout_stream \
    net.netfilter.nf_conntrack_icmp_timeout

  cat > "$SYSCTL_CONNTRACK_CONF" << EOF
# ============================================================
# Conntrack 连接跟踪优化 (v${SCRIPT_VERSION})
# 物理内存: ${MEM_TOTAL_GB} GB | max=${ct_max} | hashsize=${ct_hash}
# ============================================================
EOF

  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_max" "$ct_max" "最大连接跟踪条目数"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_tcp_timeout_fin_wait" "30" "TCP FIN_WAIT 超时"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_tcp_timeout_time_wait" "30" "TCP TIME_WAIT 超时"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_tcp_timeout_close_wait" "15" "TCP CLOSE_WAIT 超时"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_tcp_timeout_established" "7200" "TCP 已建立连接超时 (2小时)"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_udp_timeout" "30" "UDP 单向超时"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_udp_timeout_stream" "60" "UDP 双向流超时"
  write_sysctl_kv "$SYSCTL_CONNTRACK_CONF" "net.netfilter.nf_conntrack_icmp_timeout" "10" "ICMP 超时"

  apply_sysctl_file "$SYSCTL_CONNTRACK_CONF"
  echo -e "${Info} Conntrack 调优完成: max=${Green_font_prefix}${ct_max}${Font_color_suffix}, hashsize=${Green_font_prefix}${ct_hash}${Font_color_suffix} (已持久化至 modprobe/modules-load)"
}

enable_forwarding() {
  require_root || return 1
  echo -e "${Info} 开启内核转发 (IPv4 + IPv6)..."
  ensure_backup
  check_container_warn

  local use_route_localnet="$ENABLE_ROUTE_LOCALNET"
  if [[ "$use_route_localnet" -eq 0 && "$AUTO_YES" -eq 0 ]]; then
    echo -e "${Tip} route_localnet=1 仅在需要本机透明代理 (TPROXY/DNAT 到 127.0.0.1) 时开启，否则可能增加本机回环暴露风险。"
    if confirm_action "是否同时开启 net.ipv4.conf.all.route_localnet=1?" 0; then
      use_route_localnet=1
    fi
  fi

  mkdir -p /etc/sysctl.d
  clean_legacy_sysctl_conf \
    net.ipv4.conf.all.route_localnet \
    net.ipv4.ip_forward \
    net.ipv4.conf.all.forwarding \
    net.ipv4.conf.default.forwarding \
    net.ipv6.conf.all.forwarding \
    net.ipv6.conf.default.forwarding

  cat > "$SYSCTL_FORWARD_CONF" << EOF
# ============================================================
# 内核转发配置 (v${SCRIPT_VERSION})
# ============================================================
EOF

  write_sysctl_kv "$SYSCTL_FORWARD_CONF" "net.ipv4.ip_forward" "1" "开启 IPv4 转发"
  write_sysctl_kv "$SYSCTL_FORWARD_CONF" "net.ipv4.conf.all.forwarding" "1" "所有接口开启 IPv4 转发"
  write_sysctl_kv "$SYSCTL_FORWARD_CONF" "net.ipv4.conf.default.forwarding" "1" "默认接口开启 IPv4 转发"
  write_sysctl_kv "$SYSCTL_FORWARD_CONF" "net.ipv6.conf.all.forwarding" "1" "所有接口开启 IPv6 转发"
  write_sysctl_kv "$SYSCTL_FORWARD_CONF" "net.ipv6.conf.default.forwarding" "1" "默认接口开启 IPv6 转发"
  if [[ "$use_route_localnet" -eq 1 ]]; then
    write_sysctl_kv "$SYSCTL_FORWARD_CONF" "net.ipv4.conf.all.route_localnet" "1" "允许路由回环地址 (透明代理按需启用)"
  fi

  apply_sysctl_file "$SYSCTL_FORWARD_CONF"
  echo -e "${Info} 内核转发已开启 (IPv4 + IPv6$( [[ "$use_route_localnet" -eq 1 ]] && echo " + route_localnet" ))"
}

banping() {
  require_root || return 1
  ensure_backup
  mkdir -p /etc/sysctl.d
  clean_legacy_sysctl_conf net.ipv4.icmp_echo_ignore_all net.ipv4.icmp_echo_ignore_broadcasts

  cat > "$SYSCTL_ICMP_CONF" << EOF
# ICMP 屏蔽配置 (v${SCRIPT_VERSION})
net.ipv4.icmp_echo_ignore_all = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
EOF
  apply_sysctl_file "$SYSCTL_ICMP_CONF"
  echo -e "${Info} ICMP Ping 已屏蔽"
}

unbanping() {
  require_root || return 1
  ensure_backup
  mkdir -p /etc/sysctl.d
  clean_legacy_sysctl_conf net.ipv4.icmp_echo_ignore_all net.ipv4.icmp_echo_ignore_broadcasts

  cat > "$SYSCTL_ICMP_CONF" << EOF
# ICMP 开放配置 (v${SCRIPT_VERSION})
net.ipv4.icmp_echo_ignore_all = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
EOF
  apply_sysctl_file "$SYSCTL_ICMP_CONF"
  echo -e "${Info} ICMP Ping 已开放"
}

ulimit_tune() {
  require_root || return 1
  echo -e "${Info} 开始系统资源限制调优 (Drop-in 模式，不破坏原有配置)..."
  ensure_backup

  local target_nofile=1048576
  local cur_file_max
  cur_file_max=$(sysctl -n fs.file-max 2>/dev/null || echo 0)

  # 只在系统当前 fs.file-max 低于目标值时调高，绝不调低高配机器默认值
  mkdir -p /etc/sysctl.d
  clean_legacy_sysctl_conf fs.file-max
  if [[ "$cur_file_max" =~ ^[0-9]+$ && "$cur_file_max" -lt "$target_nofile" ]]; then
    cat > "$SYSCTL_FS_CONF" << EOF
# 文件句柄总数上限 (v${SCRIPT_VERSION})
fs.file-max = ${target_nofile}
EOF
    apply_sysctl_file "$SYSCTL_FS_CONF"
  else
    rm -f "$SYSCTL_FS_CONF"
    echo -e "${Info} 当前 fs.file-max (${cur_file_max}) 已 >= ${target_nofile}，保持系统更高默认值不变"
  fi

  # 写入独立的 limits.d drop-in，不覆盖 /etc/security/limits.conf
  mkdir -p /etc/security/limits.d
  cat > "$LIMITS_DROPIN" << EOF
# Linux 网络优化脚本资源限制配置 (v${SCRIPT_VERSION})
# 注意: 不修改 core 限制，避免服务崩溃时 core dump 打满磁盘
root     soft   nofile    ${target_nofile}
root     hard   nofile    ${target_nofile}
root     soft   nproc     ${target_nofile}
root     hard   nproc     ${target_nofile}
root     soft   memlock   unlimited
root     hard   memlock   unlimited

*        soft   nofile    ${target_nofile}
*        hard   nofile    ${target_nofile}
*        soft   nproc     ${target_nofile}
*        hard   nproc     ${target_nofile}
*        soft   memlock   unlimited
*        hard   memlock   unlimited
EOF

  # 写入独立的 /etc/profile.d/ 而不是直接修改 /etc/profile
  mkdir -p /etc/profile.d
  cat > "$PROFILE_DROPIN" << EOF
# Linux 网络优化脚本自动加载 nofile 限制
ulimit -SHn ${target_nofile} 2>/dev/null || true
EOF
  chmod 644 "$PROFILE_DROPIN"

  # 兼容 Debian/Ubuntu 与 RHEL/CentOS PAM limits 模块
  local pam_file
  for pam_file in /etc/pam.d/common-session /etc/pam.d/common-session-noninteractive /etc/pam.d/system-auth; do
    if [[ -f "$pam_file" ]] && ! grep -qE '^[[:space:]]*session[[:space:]]+.*pam_limits\.so' "$pam_file"; then
      echo "session required pam_limits.so" >> "$pam_file"
    fi
  done

  # 写入独立的 systemd drop-in，绝不重复追加 [Manager] 到 /etc/systemd/system.conf
  if command -v systemctl &>/dev/null && [[ -d /run/systemd/system ]]; then
    mkdir -p "$SYSTEMD_DROPIN_DIR"
    cat > "$SYSTEMD_DROPIN" << EOF
[Manager]
DefaultTimeoutStopSec=30s
DefaultLimitNOFILE=${target_nofile}
DefaultLimitNPROC=${target_nofile}
EOF
    systemctl daemon-reload 2>/dev/null || true
  fi

  ulimit -SHn "$target_nofile" 2>/dev/null || true
  echo -e "${Info} 系统资源限制调优完成 (nofile/nproc = ${target_nofile})"
}

# ============================================================
# 智能自适应优化 (BDP + 内存分级 + 延迟模式)
# ============================================================

smart_optimize() {
  require_root || return 1
  echo -e "${Info} 智能一键优化: 自动检测环境并计算最佳自适应参数"
  echo ""

  detect_environment

  # 允许用户覆盖或确认有效带宽与 RTT（避免 10G/25G 虚拟网卡速率高估实际公网带宽）
  local effective_bw="$NIC_SPEED_MBPS"
  if [[ -n "$CLI_BW_MBPS" ]]; then
    effective_bw="$CLI_BW_MBPS"
  elif [[ "$NIC_SPEED_MBPS" -ge 10000 ]]; then
    effective_bw=1000
    echo -e "${Tip} 检测到网卡链路速率为 ${NIC_SPEED_MBPS} Mbps（常见于云服务器虚拟网卡），为避免缓冲过大，默认按 ${Green_font_prefix}1000 Mbps${Font_color_suffix} 估算 BDP。"
    if [[ "$AUTO_YES" -eq 0 ]]; then
      local input_bw
      read -r -p "请输入实际公网带宽 (Mbps，直接回车使用 1000): " input_bw
      if [[ "$input_bw" =~ ^[0-9]+$ && "$input_bw" -gt 0 ]]; then
        effective_bw="$input_bw"
      fi
    fi
  fi

  local effective_rtt="$RTT_EFFECTIVE"
  if [[ -n "$CLI_RTT_MS" ]]; then
    effective_rtt="$CLI_RTT_MS"
  elif [[ "$effective_rtt" == "-1" ]]; then
    effective_rtt="100.0"
  fi

  # 内存分级: 确定缓冲区硬上限
  local buf_cap_bytes
  if [[ "$MEM_TOTAL_MB" -lt 1024 ]]; then
    buf_cap_bytes=$((16 * 1024 * 1024))
  elif [[ "$MEM_TOTAL_MB" -lt 4096 ]]; then
    buf_cap_bytes=$((64 * 1024 * 1024))
  else
    buf_cap_bytes=$((128 * 1024 * 1024))
  fi

  # BDP 计算: buffer = bandwidth(bps) * RTT(s) * 2 / 8
  local bdp_bytes
  bdp_bytes=$(awk -v bw="$effective_bw" -v rtt="$effective_rtt" 'BEGIN{
    val = int((bw * 1000000.0) * (rtt / 1000.0) * 2.0 / 8.0);
    printf "%d", val
  }')

  # 限制在 [4MB, buf_cap_bytes] 区间，并按 1MB 向上对齐更工整
  if [[ "$bdp_bytes" -gt "$buf_cap_bytes" ]]; then
    bdp_bytes="$buf_cap_bytes"
  fi
  if [[ "$bdp_bytes" -lt 4194304 ]]; then
    bdp_bytes=4194304
  fi
  bdp_bytes=$(( ((bdp_bytes + 1048575) / 1048576) * 1048576 ))
  [[ "$bdp_bytes" -gt "$buf_cap_bytes" ]] && bdp_bytes="$buf_cap_bytes"

  local buf_human
  buf_human=$(awk -v b="$bdp_bytes" 'BEGIN{printf "%.1f MB", b / 1048576}')

  # 延迟分级参数（修正 tcp_notsent_lowat 方向，并保持默认 socket 缓冲安全）
  local mode_label slow_start_idle notsent_lowat rmem_def wmem_def tcp_rmem_def tcp_wmem_def fin_timeout keepalive_time
  if awk -v r="$effective_rtt" 'BEGIN{exit !(r < 30)}'; then
    mode_label="低延迟模式 (<30ms)"
    slow_start_idle=0
    notsent_lowat=16384
    rmem_def=262144
    wmem_def=262144
    tcp_rmem_def=87380
    tcp_wmem_def=65536
    fin_timeout=10
    keepalive_time=600
  elif awk -v r="$effective_rtt" 'BEGIN{exit !(r < 150)}'; then
    mode_label="中延迟模式 (30-150ms)"
    slow_start_idle=0
    notsent_lowat=65536
    rmem_def=262144
    wmem_def=262144
    tcp_rmem_def=87380
    tcp_wmem_def=65536
    fin_timeout=15
    keepalive_time=300
  else
    mode_label="高延迟长肥管道模式 (>150ms)"
    slow_start_idle=0
    notsent_lowat=131072
    rmem_def=524288
    wmem_def=524288
    tcp_rmem_def=131072
    tcp_wmem_def=131072
    fin_timeout=20
    keepalive_time=180
  fi

  echo -e "${Info} 自适应参数方案:"
  echo -e "  调优模式      : ${Green_font_prefix}${mode_label}${Font_color_suffix}"
  echo -e "  BDP 输入基准  : 带宽 ${effective_bw} Mbps × RTT ${effective_rtt} ms × 2"
  echo -e "  最大缓冲区    : ${Green_font_prefix}${buf_human}${Font_color_suffix} (内存封顶 $((buf_cap_bytes / 1048576)) MB)"
  echo -e "  notsent_lowat : ${notsent_lowat} bytes | fin_timeout: ${fin_timeout}s | keepalive: ${keepalive_time}s"
  echo ""

  if ! confirm_action "确认应用智能自适应 TCP 调优?" 1; then
    echo -e "${Tip} 已取消"
    return 0
  fi

  apply_tcp_profile "$mode_label" "${effective_rtt}ms" "$effective_bw" \
    "$bdp_bytes" "$rmem_def" "$wmem_def" "$tcp_rmem_def" "$tcp_wmem_def" \
    "$slow_start_idle" "$notsent_lowat" "$fin_timeout" "$keepalive_time"

  echo ""
  if confirm_action "是否同时执行配套优化 (Conntrack + 内核转发 + 系统资源限制)?" 1; then
    echo ""
    conntrack_tune
    echo ""
    enable_forwarding
    echo ""
    ulimit_tune
  fi

  echo ""
  echo -e "${Info} =========================================="
  echo -e "${Info} 智能自适应优化全部完成！"
  echo -e "${Info} 基准 RTT: ${effective_rtt}ms | 缓冲区上限: ${buf_human}"
  echo -e "${Info} 建议运行 [查看当前优化状态] 核验参数，部分 limits 需重新登录生效"
  echo -e "${Info} =========================================="
}

one_click() {
  require_root || return 1
  echo -e "${Tip} 即将执行一键全部标准优化 (TCP + Conntrack + 内核转发 + 资源限制)"
  if ! confirm_action "确认执行?" 1; then
    echo -e "${Tip} 已取消"
    return 0
  fi
  tcp_tune
  echo ""
  conntrack_tune
  echo ""
  enable_forwarding
  echo ""
  ulimit_tune
  echo ""
  echo -e "${Info} =========================================="
  echo -e "${Info} 一键全部优化完成！建议重新登录或重启使所有限制生效。"
  echo -e "${Info} =========================================="
}

# ============================================================
# 内置 BBR 启用 / 旧内核升级（完全项目内自包含，不依赖外部脚本）
# ============================================================

bbr() {
  require_root || return 1
  modprobe tcp_bbr 2>/dev/null || true

  if [[ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]] && \
     grep -qw "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control; then
    echo -e "${Info} 内核 $(uname -r) 已原生支持 BBR，直接启用 BBR + FQ..."
    ensure_backup
    mkdir -p /etc/modules-load.d /etc/sysctl.d
    modprobe sch_fq 2>/dev/null || true
    cat > "$MODULES_BBR_CONF" << 'EOF'
# 自动加载 BBR 与 FQ 模块
tcp_bbr
sch_fq
EOF
    clean_legacy_sysctl_conf net.core.default_qdisc net.ipv4.tcp_congestion_control
    cat > "$SYSCTL_KERNEL_CONF" << 'EOF'
# 内置 BBR 启用配置
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    apply_sysctl_file "$SYSCTL_KERNEL_CONF"
    echo -e "${Info} 当前拥塞控制: ${Green_font_prefix}$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 'N/A')${Font_color_suffix} | 队列调度: ${Green_font_prefix}$(sysctl -n net.core.default_qdisc 2>/dev/null || echo 'N/A')${Font_color_suffix}"
    return 0
  fi

  echo -e "${Tip} 当前内核 $(uname -r) 未检测到 BBR 支持，调用项目内置内核安装模块 scripts/bbr_install.sh..."
  local extra_args=()
  [[ "$AUTO_YES" -eq 1 ]] && extra_args+=("--yes")

  if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/scripts/bbr_install.sh" ]]; then
    bash "${SCRIPT_DIR}/scripts/bbr_install.sh" "${extra_args[@]}"
  else
    # 当通过 bash <(curl ...) 无本地目录运行时，从本仓库拉取同项目 scripts/bbr_install.sh
    local tmp_script
    tmp_script=$(mktemp)
    if curl -fsSL "${REPO_RAW_BASE}/scripts/bbr_install.sh" -o "$tmp_script" && bash -n "$tmp_script"; then
      bash "$tmp_script" "${extra_args[@]}"
      local rc=$?
      rm -f "$tmp_script"
      return "$rc"
    else
      rm -f "$tmp_script"
      echo -e "${Error} 获取项目内脚本 ${REPO_RAW_BASE}/scripts/bbr_install.sh 失败，请检查网络连接或克隆完整仓库后重试。"
      return 1
    fi
  fi
}

# ============================================================
# 状态查看与回滚
# ============================================================

show_status() {
  local cc qdisc tfo rmem_max wmem_max tcp_rmem tcp_wmem port_range ip_fwd
  local ct_max ct_cnt icmp_val icmp_text

  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "N/A")
  qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "N/A")
  tfo=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo "N/A")
  rmem_max=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "N/A")
  wmem_max=$(sysctl -n net.core.wmem_max 2>/dev/null || echo "N/A")
  tcp_rmem=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null || echo "N/A")
  tcp_wmem=$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null || echo "N/A")
  port_range=$(sysctl -n net.ipv4.ip_local_port_range 2>/dev/null || echo "N/A")
  ip_fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "N/A")
  ct_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo "N/A")
  ct_cnt=$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null || echo "N/A")
  icmp_val=$(sysctl -n net.ipv4.icmp_echo_ignore_all 2>/dev/null || echo "")

  if [[ "$icmp_val" == "1" ]]; then
    icmp_text="${Yellow_font_prefix}已屏蔽${Font_color_suffix}"
  elif [[ "$icmp_val" == "0" ]]; then
    icmp_text="${Green_font_prefix}开放${Font_color_suffix}"
  else
    icmp_text="N/A"
  fi

  local rmem_mb="N/A" wmem_mb="N/A"
  [[ "$rmem_max" =~ ^[0-9]+$ ]] && rmem_mb=$(awk -v b="$rmem_max" 'BEGIN{printf "%.1f MB", b / 1048576}')
  [[ "$wmem_max" =~ ^[0-9]+$ ]] && wmem_mb=$(awk -v b="$wmem_max" 'BEGIN{printf "%.1f MB", b / 1048576}')

  echo -e "${Cyan_font_prefix}╭── 当前网络与系统优化状态 ─────────────────────────────────${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  内核版本        : $(uname -r)"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  拥塞控制        : ${Green_font_prefix}${cc}${Font_color_suffix} (可用: $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo 'N/A'))"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  队列调度        : ${Green_font_prefix}${qdisc}${Font_color_suffix}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  TCP FastOpen    : ${tfo}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  rmem_max        : ${rmem_max} bytes (${rmem_mb})"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  wmem_max        : ${wmem_max} bytes (${wmem_mb})"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  tcp_rmem        : ${tcp_rmem}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  tcp_wmem        : ${tcp_wmem}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  临时端口范围    : ${port_range}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  IPv4 转发       : ${ip_fwd}  |  IPv6 转发: $(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo 'N/A')"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  Conntrack       : ${ct_cnt} / ${ct_max}"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  文件描述符上限  : $(ulimit -n) (fs.file-max: $(sysctl -n fs.file-max 2>/dev/null || echo 'N/A'))"
  echo -e "${Cyan_font_prefix}│${Font_color_suffix}  ICMP Ping       : ${icmp_text}"
  echo -e "${Cyan_font_prefix}├── 本脚本托管的配置文件 ───────────────────────────────────${Font_color_suffix}"
  local f found=0
  for f in "$SYSCTL_TCP_CONF" "$SYSCTL_CONNTRACK_CONF" "$SYSCTL_FORWARD_CONF" "$SYSCTL_ICMP_CONF" \
           "$SYSCTL_FS_CONF" "$SYSCTL_KERNEL_CONF" "$LIMITS_DROPIN" "$PROFILE_DROPIN" \
           "$SYSTEMD_DROPIN" "$MODULES_BBR_CONF" "$MODULES_CONNTRACK_CONF" "$MODPROBE_CONNTRACK_CONF"; do
    if [[ -f "$f" ]]; then
      echo -e "${Cyan_font_prefix}│${Font_color_suffix}    ${Green_font_prefix}✓${Font_color_suffix} ${f}"
      found=1
    fi
  done
  if [[ "$found" -eq 0 ]]; then
    echo -e "${Cyan_font_prefix}│${Font_color_suffix}    (尚未生成任何本脚本托管配置文件)"
  fi
  echo -e "${Cyan_font_prefix}╰───────────────────────────────────────────────────────────${Font_color_suffix}"
}

restore_defaults() {
  require_root || return 1
  echo -e "${Tip} 即将移除本脚本写入的所有 Drop-in 优化配置，并可选恢复初始备份。"
  if ! confirm_action "确认恢复默认配置?" 0; then
    echo -e "${Tip} 已取消"
    return 0
  fi

  local f
  for f in "$SYSCTL_TCP_CONF" "$SYSCTL_CONNTRACK_CONF" "$SYSCTL_FORWARD_CONF" "$SYSCTL_ICMP_CONF" \
           "$SYSCTL_FS_CONF" "$SYSCTL_KERNEL_CONF" "$LIMITS_DROPIN" "$PROFILE_DROPIN" \
           "$SYSTEMD_DROPIN" "$MODULES_BBR_CONF" "$MODULES_CONNTRACK_CONF" "$MODPROBE_CONNTRACK_CONF"; do
    if [[ -f "$f" ]]; then
      rm -f "$f"
      echo -e "  已移除: ${f}"
    fi
  done

  if [[ -f "${BACKUP_ROOT}/initial/sysctl.conf" ]]; then
    if confirm_action "检测到初始 /etc/sysctl.conf 备份，是否一并还原?" 1; then
      cp -a "${BACKUP_ROOT}/initial/sysctl.conf" /etc/sysctl.conf
      echo -e "  已还原: /etc/sysctl.conf"
    fi
  fi

  sysctl -e --system >/dev/null 2>&1 || true
  if command -v systemctl &>/dev/null && [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload 2>/dev/null || true
  fi

  echo -e "${Info} 优化配置已清理完成！建议重启系统以使全部内核默认值完全复位。"
}

Update_Shell() {
  echo -e "${Info} 正在从本仓库 (${REPO_OWNER}/${REPO_NAME}@${REPO_BRANCH}) 检查更新..."

  # 如果在 git 仓库内运行，优先使用 git pull 同步整个项目（含 scripts/）
  if [[ -n "$SCRIPT_DIR" && -d "${SCRIPT_DIR}/.git" ]] && command -v git &>/dev/null; then
    echo -e "${Info} 检测到 Git 仓库目录 (${SCRIPT_DIR})，执行 git pull..."
    if git -C "$SCRIPT_DIR" pull --ff-only; then
      chmod +x "${SCRIPT_DIR}/tools.sh" "${SCRIPT_DIR}/scripts/bbr_install.sh" 2>/dev/null || true
      echo -e "${Info} 更新完成，请重新运行脚本！"
      exit 0
    else
      echo -e "${Error} git pull 失败，请检查本地是否有未提交改动或网络状态。"
      return 1
    fi
  fi

  local tmp_file
  tmp_file=$(mktemp)
  if curl -fsSL "${REPO_RAW_BASE}/tools.sh" -o "$tmp_file" && bash -n "$tmp_file"; then
    if [[ -f "$SCRIPT_SOURCE" && -w "$SCRIPT_SOURCE" ]]; then
      cp "$tmp_file" "$SCRIPT_SOURCE"
      chmod +x "$SCRIPT_SOURCE"
      rm -f "$tmp_file"
      echo -e "${Info} 更新成功，正在重启新版本脚本..."
      exec bash "$SCRIPT_SOURCE"
    else
      chmod +x "$tmp_file"
      echo -e "${Info} 下载新版成功，正在运行..."
      bash "$tmp_file"
      local rc=$?
      rm -f "$tmp_file"
      exit "$rc"
    fi
  else
    rm -f "$tmp_file"
    echo -e "${Error} 下载或校验新版本失败，请检查网络连接。"
    return 1
  fi
}

# ============================================================
# CLI 参数解析与交互菜单
# ============================================================

usage() {
  cat << EOF
Linux 网络优化脚本 v${SCRIPT_VERSION}
仓库: ${REPO_URL}

用法:
  sudo bash tools.sh                  # 进入交互式菜单
  sudo bash tools.sh [命令] [选项]    # 非交互式 CLI 模式

命令:
  --smart           智能一键优化 (并发测速 + BDP自适应 + 可选配套优化)
  --one-click       一键全部标准优化 (TCP + Conntrack + 转发 + 资源限制)
  --bbr             检测并启用 BBR + FQ（旧内核调用项目内置脚本升级）
  --tcp             仅执行标准 TCP/UDP 协议栈调优
  --conntrack       仅执行 Conntrack 调优 (按内存分级 + 持久化)
  --forward         开启 IPv4 + IPv6 内核转发
  --ulimit          系统资源限制调优 (Drop-in 模式)
  --banping         屏蔽 ICMP Ping
  --unbanping       开放 ICMP Ping
  --status          查看当前网络优化状态（无需 root）
  --detect          仅执行环境与并发 RTT 检测（无需 root）
  --restore         移除本脚本全部优化配置并可选恢复初始备份
  --update          从本仓库更新脚本

选项:
  -y, --yes         自动确认所有交互提示（适合自动化/批量部署）
  --bw <Mbps>       手动指定公网带宽 (Mbps)，用于 --smart BDP 计算
  --rtt <ms>        手动指定目标 RTT (ms)，用于 --smart BDP 计算
  --route-localnet  配合 --forward/--one-click/--smart 开启 route_localnet=1
  -v, --version     显示版本号
  -h, --help        显示帮助信息
EOF
}

menu() {
  while true; do
    clear 2>/dev/null || true
    copyright
    get_system_info
    echo -e "当前系统: ${Bold_prefix}${opsy}${Font_color_suffix} | ${Green_font_prefix}${virtual}${Font_color_suffix} | ${arch} | 内核 ${Green_font_prefix}${kern}${Font_color_suffix}"
    echo ""
    echo -e "  ${Purple_font_prefix}1.${Font_color_suffix}  智能一键优化 (并发环境检测 + BDP自适应 + 配套调优) ${Yellow_font_prefix}[推荐]${Font_color_suffix}"
    echo -e "  ${Yellow_font_prefix}2.${Font_color_suffix}  一键全部标准优化 (TCP + Conntrack + 转发 + 资源限制)"
    echo -e "  ${Green_font_prefix}3.${Font_color_suffix}  检测并启用 BBR + FQ (旧内核使用内置脚本升级)"
    echo -e "  ${Green_font_prefix}4.${Font_color_suffix}  TCP / UDP 协议栈深度调优"
    echo -e "  ${Green_font_prefix}5.${Font_color_suffix}  Conntrack 连接跟踪优化 (按内存自适应 + 持久化)"
    echo -e "  ${Green_font_prefix}6.${Font_color_suffix}  开启内核转发 (IPv4 + IPv6)"
    echo -e "  ${Green_font_prefix}7.${Font_color_suffix}  系统资源限制调优 (Drop-in 安全模式)"
    echo -e "  ${Green_font_prefix}8.${Font_color_suffix}  屏蔽 ICMP Ping    ${Green_font_prefix}9.${Font_color_suffix}  开放 ICMP Ping"
    echo -e "  ${Cyan_font_prefix}10.${Font_color_suffix} 查看当前优化状态"
    echo -e "  ${Blue_font_prefix}11.${Font_color_suffix} 自动检测环境 (并发 RTT / 带宽 / 内存 / CPU)"
    echo -e "  ${Red_font_prefix}12.${Font_color_suffix} 恢复默认配置 (清理本脚本优化并还原备份)"
    echo -e "  ${Green_font_prefix}13.${Font_color_suffix} 升级脚本 (${REPO_OWNER}/${REPO_NAME})"
    echo -e "  ${Dim_prefix}0.${Font_color_suffix}  退出脚本"
    echo ""

    local num
    read -r -p "请输入选项 [0-13]: " num
    echo ""
    case "$num" in
      1) smart_optimize ;;
      2) one_click ;;
      3) bbr ;;
      4) tcp_tune ;;
      5) conntrack_tune ;;
      6) enable_forwarding ;;
      7) ulimit_tune ;;
      8) banping ;;
      9) unbanping ;;
      10) show_status ;;
      11) detect_environment ;;
      12) restore_defaults ;;
      13) Update_Shell ;;
      0|q|Q)
        echo -e "${Info} 已退出。"
        exit 0
        ;;
      *)
        echo -e "${Error} 请输入正确选项 [0-13]"
        ;;
    esac

    echo ""
    read -r -p "按回车键返回主菜单..." _
  done
}

main() {
  local action=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --smart|--one-click|--bbr|--tcp|--conntrack|--forward|--ulimit|--banping|--unbanping|--status|--detect|--restore|--update)
        action="$1"
        INTERACTIVE_MODE=0
        ;;
      -y|--yes)
        AUTO_YES=1
        ;;
      --bw)
        shift
        if [[ $# -eq 0 || ! "$1" =~ ^[0-9]+$ || "$1" -le 0 ]]; then
          echo -e "${Error} --bw 需要一个正整数 (Mbps)"
          exit 1
        fi
        CLI_BW_MBPS="$1"
        ;;
      --rtt)
        shift
        if [[ $# -eq 0 || ! "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
          echo -e "${Error} --rtt 需要一个有效数值 (ms)"
          exit 1
        fi
        CLI_RTT_MS="$1"
        ;;
      --route-localnet)
        ENABLE_ROUTE_LOCALNET=1
        ;;
      -v|--version)
        echo "bbr_test tools.sh v${SCRIPT_VERSION}"
        exit 0
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo -e "${Error} 未知参数: $1"
        usage
        exit 1
        ;;
    esac
    shift
  done

  if [[ "$INTERACTIVE_MODE" -eq 1 ]]; then
    menu
    return
  fi

  case "$action" in
    --smart) smart_optimize ;;
    --one-click) one_click ;;
    --bbr) bbr ;;
    --tcp) tcp_tune ;;
    --conntrack) conntrack_tune ;;
    --forward) enable_forwarding ;;
    --ulimit) ulimit_tune ;;
    --banping) banping ;;
    --unbanping) unbanping ;;
    --status) show_status ;;
    --detect) detect_environment ;;
    --restore) restore_defaults ;;
    --update) Update_Shell ;;
  esac
}

main "$@"
