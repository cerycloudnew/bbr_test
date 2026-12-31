#!/usr/bin/env bash
# ============================================================
# 项目内置 BBR 启用与旧内核升级脚本 (v4.0)
# 替代原外部第三方脚本，仅使用发行版官方源 / ELRepo (HTTPS)
# 仓库: https://github.com/cerycloudnew/bbr_test
# ============================================================

set -uo pipefail

Green="\033[32m"
Red="\033[31m"
Yellow="\033[33m"
Cyan="\033[36m"
Reset="\033[0m"

Info="${Green}[信息]${Reset}"
Error="${Red}[错误]${Reset}"
Tip="${Yellow}[注意]${Reset}"

AUTO_YES=0
NO_REBOOT=0

SYSCTL_BBR_CONF="/etc/sysctl.d/99-bbr-kernel.conf"
MODULES_BBR_CONF="/etc/modules-load.d/99-bbr.conf"

usage() {
  cat << 'EOF'
用法: bash scripts/bbr_install.sh [选项]

选项:
  -y, --yes        自动确认操作，不弹出交互提示
  --no-reboot      升级内核后不自动询问/执行重启
  -h, --help       显示帮助信息
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -y|--yes) AUTO_YES=1 ;;
      --no-reboot) NO_REBOOT=1 ;;
      -h|--help) usage; exit 0 ;;
      *)
        echo -e "${Error} 未知参数: $1"
        usage
        exit 1
        ;;
    esac
    shift
  done
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${Error} 请使用 root 权限运行本脚本 (sudo bash $0)"
    exit 1
  fi
}

detect_virt() {
  if command -v systemd-detect-virt &>/dev/null; then
    local v
    v=$(systemd-detect-virt 2>/dev/null || true)
    if [[ -n "$v" && "$v" != "none" ]]; then
      echo "$v"
      return
    fi
  fi
  if [[ -f /proc/user_beancounters ]]; then
    echo "openvz"
  elif grep -qaE 'docker|containerd' /proc/1/cgroup 2>/dev/null || [[ -f /.dockerenv ]]; then
    echo "docker"
  elif grep -qa 'lxc' /proc/1/cgroup 2>/dev/null || grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; then
    echo "lxc"
  else
    echo "none"
  fi
}

detect_distro() {
  OS_ID="unknown"
  OS_VERSION_ID="0"
  OS_PRETTY="Unknown Linux"

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION_ID="${VERSION_ID:-0}"
    OS_PRETTY="${PRETTY_NAME:-$OS_ID $OS_VERSION_ID}"
  elif [[ -r /etc/redhat-release ]]; then
    OS_ID="centos"
    OS_PRETTY=$(cat /etc/redhat-release)
    OS_VERSION_ID=$(grep -oE '[0-9]+' /etc/redhat-release | head -n1 || echo "0")
  fi
  OS_MAJOR="${OS_VERSION_ID%%.*}"
}

kernel_supports_bbr() {
  # 先尝试加载模块
  modprobe tcp_bbr 2>/dev/null || true
  if [[ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]] && \
     grep -qw "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control; then
    return 0
  fi
  return 1
}

kernel_version_ge_49() {
  local kver major minor
  kver=$(uname -r)
  major=$(echo "$kver" | cut -d. -f1)
  minor=$(echo "$kver" | cut -d. -f2 | grep -oE '^[0-9]+' || echo 0)
  if [[ "$major" -gt 4 ]] || [[ "$major" -eq 4 && "$minor" -ge 9 ]]; then
    return 0
  fi
  return 1
}

enable_bbr_config() {
  mkdir -p /etc/modules-load.d /etc/sysctl.d

  cat > "$MODULES_BBR_CONF" << 'EOF'
# 自动加载 BBR 拥塞控制与 FQ 调度模块
tcp_bbr
sch_fq
EOF

  modprobe tcp_bbr 2>/dev/null || true
  modprobe sch_fq 2>/dev/null || true

  # 清理 /etc/sysctl.conf 中的冲突键，避免覆盖 /etc/sysctl.d/
  if [[ -f /etc/sysctl.conf ]]; then
    sed -i -E '/^[[:space:]]*net\.core\.default_qdisc[[:space:]]*=/d' /etc/sysctl.conf
    sed -i -E '/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=/d' /etc/sysctl.conf
  fi

  cat > "$SYSCTL_BBR_CONF" << 'EOF'
# 项目内置 BBR 启用配置
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

  sysctl -e -p "$SYSCTL_BBR_CONF" >/dev/null 2>&1 || true
  sysctl -e --system >/dev/null 2>&1 || true
}

verify_boot_kernel() {
  if ! ls /boot/vmlinuz-* 2>/dev/null | grep -qv 'rescue'; then
    echo -e "${Error} 未在 /boot 下检测到可用内核镜像 (vmlinuz-*)，请勿盲目重启！"
    return 1
  fi
  echo -e "${Info} 已检测到可用内核镜像:"
  ls -1 /boot/vmlinuz-* 2>/dev/null | grep -v 'rescue' | sed 's/^/  - /'
  return 0
}

update_grub_el() {
  if command -v grubby &>/dev/null; then
    local latest_kernel
    latest_kernel=$(ls -1t /boot/vmlinuz-* 2>/dev/null | grep -v 'rescue' | head -n1 || true)
    if [[ -n "$latest_kernel" ]]; then
      grubby --set-default="$latest_kernel" || true
    fi
  fi

  if [[ -f /boot/grub2/grub.cfg ]]; then
    grub2-mkconfig -o /boot/grub2/grub.cfg
    grub2-set-default 0 2>/dev/null || true
  elif [[ -f /boot/efi/EFI/centos/grub.cfg ]]; then
    grub2-mkconfig -o /boot/efi/EFI/centos/grub.cfg
    grub2-set-default 0 2>/dev/null || true
  elif [[ -f /boot/efi/EFI/redhat/grub.cfg ]]; then
    grub2-mkconfig -o /boot/efi/EFI/redhat/grub.cfg
    grub2-set-default 0 2>/dev/null || true
  elif [[ -f /boot/efi/EFI/rocky/grub.cfg ]]; then
    grub2-mkconfig -o /boot/efi/EFI/rocky/grub.cfg
    grub2-set-default 0 2>/dev/null || true
  elif [[ -f /boot/efi/EFI/almalinux/grub.cfg ]]; then
    grub2-mkconfig -o /boot/efi/EFI/almalinux/grub.cfg
    grub2-set-default 0 2>/dev/null || true
  fi
}

upgrade_kernel() {
  local arch pkg_mgr
  arch=$(uname -m)

  if [[ "$arch" != "x86_64" && "$arch" != "aarch64" ]]; then
    echo -e "${Error} 暂不支持架构: ${arch}（仅支持 x86_64 / aarch64）"
    exit 1
  fi

  echo -e "${Info} 检测到系统: ${OS_PRETTY} (${arch})，当前内核: $(uname -r)"
  echo -e "${Tip} 将通过发行版官方源 / ELRepo (HTTPS) 安装支持 BBR 的新内核"

  if [[ "$AUTO_YES" -ne 1 ]]; then
    read -r -p "确认继续安装新内核? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[yY]$ ]]; then
      echo -e "${Tip} 已取消内核升级"
      exit 0
    fi
  fi

  case "$OS_ID" in
    debian)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      if [[ "$arch" == "x86_64" ]]; then
        apt-get install -y linux-image-amd64
      else
        apt-get install -y linux-image-arm64
      fi
      if command -v update-grub &>/dev/null; then
        update-grub
      fi
      ;;
    ubuntu)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -y
      apt-get install -y linux-image-generic
      if command -v update-grub &>/dev/null; then
        update-grub
      fi
      ;;
    centos|rhel|rocky|almalinux|ol)
      if command -v dnf &>/dev/null; then
        pkg_mgr="dnf"
      else
        pkg_mgr="yum"
      fi

      "$pkg_mgr" install -y ca-certificates
      rpm --import https://www.elrepo.org/RPM-GPG-KEY-elrepo.org

      case "$OS_MAJOR" in
        7)
          "$pkg_mgr" install -y https://www.elrepo.org/elrepo-release-7.el7.elrepo.noarch.rpm
          ;;
        8)
          "$pkg_mgr" install -y https://www.elrepo.org/elrepo-release-8.el8.elrepo.noarch.rpm
          ;;
        9)
          "$pkg_mgr" install -y https://www.elrepo.org/elrepo-release-9.el9.elrepo.noarch.rpm
          ;;
        *)
          echo -e "${Tip} 未匹配到 ELRepo 发行版版本 (${OS_MAJOR})，尝试使用系统默认源升级内核..."
          "$pkg_mgr" upgrade -y kernel
          update_grub_el
          return 0
          ;;
      esac

      "$pkg_mgr" --enablerepo=elrepo-kernel install -y kernel-ml
      update_grub_el
      ;;
    fedora)
      dnf upgrade -y kernel
      ;;
    *)
      echo -e "${Error} 暂不支持为 ${OS_ID} 自动升级内核，请手动通过系统包管理器升级至 Linux 4.9+ 内核"
      exit 1
      ;;
  esac
}

main() {
  parse_args "$@"
  require_root
  detect_distro

  local virt
  virt=$(detect_virt)

  echo -e "${Cyan}========== BBR 内核检测与启用 ==========${Reset}"
  echo -e "当前系统: ${OS_PRETTY}"
  echo -e "当前内核: $(uname -r) ($(uname -m))"
  echo -e "虚拟化  : ${virt}"

  if kernel_supports_bbr; then
    echo -e "${Info} 当前内核已原生支持 BBR，无需更换内核！"
    enable_bbr_config
    local cc qdisc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "N/A")
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "N/A")
    echo -e "${Info} 当前拥塞控制: ${Green}${cc}${Reset} | 队列调度: ${Green}${qdisc}${Reset}"
    if [[ "$cc" == "bbr" ]]; then
      echo -e "${Info} BBR + FQ 已成功启用并持久化！"
    else
      echo -e "${Tip} 配置已写入 ${SYSCTL_BBR_CONF}，如在容器中运行可能受宿主机权限限制"
    fi
    exit 0
  fi

  # 容器环境无法自行更换内核
  if [[ "$virt" == "openvz" || "$virt" == "lxc" || "$virt" == "docker" || "$virt" == "lxc-libvirt" ]]; then
    echo -e "${Error} 当前处于 ${virt} 容器环境，共享宿主机内核，无法在容器内更换内核。"
    echo -e "${Tip} 请联系宿主机管理员在宿主机开启 BBR 模块。"
    exit 1
  fi

  if kernel_version_ge_49; then
    echo -e "${Tip} 内核版本 >= 4.9，但未找到 tcp_bbr 模块（可能是定制精简内核）。"
  else
    echo -e "${Tip} 当前内核低于 4.9，不支持原生 BBR，需要升级内核。"
  fi

  upgrade_kernel
  enable_bbr_config

  if ! verify_boot_kernel; then
    exit 1
  fi

  echo -e "${Info} 新内核与 BBR 配置已完成，重启后将自动启用 BBR + FQ。"
  if [[ "$NO_REBOOT" -eq 1 ]]; then
    echo -e "${Tip} 已指定 --no-reboot，请稍后手动执行 reboot。"
    exit 0
  fi

  if [[ "$AUTO_YES" -eq 1 ]]; then
    echo -e "${Info} 5 秒后自动重启系统..."
    sleep 5
    reboot
  else
    read -r -p "是否立即重启系统以加载新内核? [y/N]: " do_reboot
    if [[ "$do_reboot" =~ ^[yY]$ ]]; then
      reboot
    else
      echo -e "${Tip} 请稍后手动执行 reboot 使新内核生效。"
    fi
  fi
}

main "$@"
