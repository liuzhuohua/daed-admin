#!/bin/bash
# =============================================================================
# daed 一键管理脚本
# 支持：安装 / 更新 / 卸载
# 系统：Linux x86_64 / arm64 / armv7
# =============================================================================

set -e

# ========================= 颜色定义 =========================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# ========================= 常量定义 =========================
DAED_BIN="/usr/local/bin/daed"
DAED_CONFIG_DIR="/etc/daed"
DAED_DATA_DIR="/usr/local/share/daed"
DAED_SERVICE="/etc/systemd/system/daed.service"
DAED_REPO="daeuniverse/daed"
DAED_WEB_PORT=2023

# GitHub 镜像列表
MIRRORS=(
    "https://github.com"
    "https://ghproxy.com/https://github.com"
    "https://gh.ddlc.top/https://github.com"
    "https://ghgo.xyz/https://github.com"
    "https://kkgithub.com"
)

# ========================= 工具函数 =========================
msg_info()    { echo -e "${CYAN}[信息]${RESET} $*"; }
msg_ok()      { echo -e "${GREEN}[成功]${RESET} $*"; }
msg_warn()    { echo -e "${YELLOW}[警告]${RESET} $*"; }
msg_error()   { echo -e "${RED}[错误]${RESET} $*"; }
msg_title()   { echo -e "\n${BOLD}${BLUE}$*${RESET}\n"; }
msg_divider() { echo -e "${BLUE}$(printf '─%.0s' {1..60})${RESET}"; }

# 检查 root 权限
check_root() {
    if [[ $EUID -ne 0 ]]; then
        msg_error "请使用 root 权限运行此脚本！"
        echo -e "请执行：${YELLOW}sudo bash $0${RESET}"
        exit 1
    fi
}

# 检查系统架构
get_arch() {
    local arch
    arch=$(uname -m)
    case $arch in
        x86_64)        echo "x86_64" ;;
        aarch64|arm64) echo "arm64"  ;;
        armv7l)        echo "armv7"  ;;
        *)
            msg_error "不支持的系统架构：$arch"
            exit 1
            ;;
    esac
}

# 检查依赖工具
check_deps() {
    local deps=("curl" "unzip" "systemctl")
    local missing=()

    for dep in "${deps[@]}"; do
        if ! command -v "$dep" &>/dev/null; then
            missing+=("$dep")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        msg_warn "缺少依赖：${missing[*]}，正在自动安装..."
        if command -v apt-get &>/dev/null; then
            apt-get update -qq && apt-get install -y -qq "${missing[@]}"
        elif command -v yum &>/dev/null; then
            yum install -y -q "${missing[@]}"
        elif command -v dnf &>/dev/null; then
            dnf install -y -q "${missing[@]}"
        elif command -v pacman &>/dev/null; then
            pacman -Sy --noconfirm "${missing[@]}"
        else
            msg_error "无法自动安装依赖，请手动安装：${missing[*]}"
            exit 1
        fi
        msg_ok "依赖安装完成"
    fi
}

# 获取最新正式版本号（只匹配 vX.Y.Z 格式）
get_latest_version() {
    local version
    version=$(curl -s "https://api.github.com/repos/${DAED_REPO}/releases" \
        | grep '"tag_name"' \
        | grep -oP '"v\d+\.\d+\.\d+"' \
        | tr -d '"' \
        | sort -V \
        | tail -1)

    if [[ -z "$version" ]]; then
        msg_error "无法获取最新版本信息，请检查网络连接！"
        exit 1
    fi
    echo "$version"
}

# 获取当前已安装版本
get_installed_version() {
    if [[ -f "$DAED_BIN" ]]; then
        "$DAED_BIN" version 2>/dev/null \
            | grep -oP 'v\d+\.\d+\.\d+' \
            | head -1 \
            || echo "未知版本"
    else
        echo ""
    fi
}

# ========================= 修复：用 Python/od 兼容检测 ZIP 魔数 =========================
is_valid_zip() {
    local file="$1"

    # 文件必须存在且大于 100 字节
    if [[ ! -f "$file" ]]; then
        return 1
    fi
    local size
    size=$(wc -c < "$file")
    if [[ "$size" -lt 100 ]]; then
        return 1
    fi

    # 方法1：用 python3 读取文件头（最可靠）
    if command -v python3 &>/dev/null; then
        if python3 -c "
import sys
with open('$file', 'rb') as f:
    magic = f.read(4)
sys.exit(0 if magic[:2] == b'PK' else 1)
" 2>/dev/null; then
            return 0
        fi
    fi

    # 方法2：用 od 读取前两字节（POSIX 标准工具）
    if command -v od &>/dev/null; then
        local magic
        magic=$(od -A n -N 2 -t x1 "$file" 2>/dev/null | tr -d ' \n')
        if [[ "$magic" == "504b" ]]; then
            return 0
        fi
    fi

    # 方法3：用 file 命令检测
    if command -v file &>/dev/null; then
        if file "$file" 2>/dev/null | grep -qi "zip"; then
            return 0
        fi
    fi

    # 方法4：直接尝试 unzip 测试（最终保底）
    if unzip -t "$file" &>/dev/null; then
        return 0
    fi

    return 1
}

# 下载文件并验证是否为有效 ZIP
download_with_mirror() {
    local url_path="$1"
    local output="$2"
    local success=false

    for mirror in "${MIRRORS[@]}"; do
        # kkgithub 镜像路径格式不同，直接替换域名
        local full_url
        if [[ "$mirror" == "https://kkgithub.com" ]]; then
            full_url="${mirror}/${url_path}"
        else
            full_url="${mirror}/${url_path}"
        fi

        msg_info "尝试从镜像下载：${full_url}"

        # 下载
        if ! curl -fL \
            --connect-timeout 15 \
            --max-time 300 \
            --retry 1 \
            -o "$output" \
            "$full_url" \
            --progress-bar 2>&1; then
            msg_warn "下载请求失败，尝试下一个镜像..."
            rm -f "$output"
            continue
        fi

        # 验证是否为有效 ZIP
        local file_size
        file_size=$(wc -c < "$output" 2>/dev/null || echo 0)
        msg_info "已下载文件大小：${file_size} 字节，正在验证..."

        if is_valid_zip "$output"; then
            success=true
            msg_ok "文件验证通过，是有效的 ZIP 文件！"
            break
        else
            msg_warn "文件不是有效的 ZIP（大小：${file_size}B），跳过此镜像..."
            rm -f "$output"
            continue
        fi
    done

    if [[ "$success" == false ]]; then
        msg_error "所有镜像均下载失败！"
        msg_info "请手动下载：https://github.com/${DAED_REPO}/releases"
        exit 1
    fi
}

# 从解压目录安装所有文件
install_from_extracted() {
    local extract_dir="$1"
    local arch="$2"

    # 查找二进制文件（优先精确匹配，再降级）
    local bin_file
    bin_file=$(find "$extract_dir" -type f -name "daed-linux-${arch}" | head -1)

    if [[ -z "$bin_file" ]]; then
        bin_file=$(find "$extract_dir" -type f \
            ! -name "*.service" \
            ! -name "*.desktop" \
            ! -name "*.dat" \
            ! -name "*.png" \
            ! -name "*.zip" \
            | xargs -I{} sh -c 'test -x "{}" && echo "{}"' 2>/dev/null \
            | head -1)
    fi

    if [[ -z "$bin_file" ]]; then
        msg_error "解压目录中未找到 daed 二进制文件！"
        msg_info "目录内容："
        find "$extract_dir" -type f
        return 1
    fi

    msg_info "找到二进制文件：$(basename "$bin_file")"
    install -m 755 "$bin_file" "$DAED_BIN"
    msg_ok "二进制文件已安装至：${DAED_BIN}"

    # 安装 geo 数据文件
    mkdir -p "$DAED_DATA_DIR"
    local dat_count=0
    while IFS= read -r -d '' dat_file; do
        cp "$dat_file" "$DAED_DATA_DIR/"
        msg_ok "已安装数据文件：$(basename "$dat_file") -> ${DAED_DATA_DIR}/"
        (( dat_count++ )) || true
    done < <(find "$extract_dir" -type f -name "*.dat" -print0)

    if [[ $dat_count -eq 0 ]]; then
        msg_warn "未找到 geo 数据文件，将在首次启动时自动下载"
    fi

    mkdir -p "$DAED_CONFIG_DIR"
    msg_ok "配置目录已就绪：${DAED_CONFIG_DIR}"
    return 0
}

# 显示 Banner
show_banner() {
    clear
    echo -e "${BOLD}${CYAN}"
    cat << 'EOF'
   ____    _    _____   ____
  |  _ \  / \  | ____| |  _ \
  | | | |/ _ \ |  _|   | | | |
  | |_| / ___ \| |___  | |_| |
  |____/_/   \_\|_____| |____/

EOF
    echo -e "${RESET}${BOLD}        daed 一键管理脚本${RESET}"
    echo -e "${CYAN}        https://github.com/daeuniverse/daed${RESET}"
    msg_divider
}

# 配置 systemd 服务
install_service() {
    msg_info "配置 systemd 服务..."
    cat > "$DAED_SERVICE" << EOF
[Unit]
Description=daed - A Modern Dashboard For dae
Documentation=https://github.com/daeuniverse/daed
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${DAED_BIN} run -c ${DAED_CONFIG_DIR}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
LimitNPROC=512

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    msg_ok "systemd 服务配置完成"
}

# 获取本机 IP
get_local_ip() {
    local ip
    ip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[\d.]+' | head -1)
    [[ -z "$ip" ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    [[ -z "$ip" ]] && ip="127.0.0.1"
    echo "$ip"
}

# ========================= 安装功能 =========================
do_install() {
    msg_title "🚀 开始安装 daed"

    if [[ -f "$DAED_BIN" ]]; then
        local installed_ver
        installed_ver=$(get_installed_version)
        msg_warn "检测到 daed 已安装（当前版本：${installed_ver}）"
        echo -e "如需更新请选择 ${YELLOW}[2] 更新${RESET}，或继续将重新安装。"
        read -rp "是否继续重新安装？[y/N] " confirm
        [[ ! "$confirm" =~ ^[Yy]$ ]] && { msg_info "已取消安装。"; return; }
    fi

    check_deps

    local arch version
    arch=$(get_arch)
    msg_info "检测系统架构：${arch}"

    msg_info "正在获取最新版本信息..."
    version=$(get_latest_version)
    msg_ok "最新版本：${version}"

    local filename="daed-linux-${arch}.zip"
    local url_path="${DAED_REPO}/releases/download/${version}/${filename}"
    local tmp_dir
    tmp_dir=$(mktemp -d)
    local tmp_file="${tmp_dir}/${filename}"

    msg_info "开始下载 daed ${version}..."
    download_with_mirror "$url_path" "$tmp_file"

    msg_info "正在解压文件..."
    unzip -q "$tmp_file" -d "$tmp_dir"
    rm -f "$tmp_file"

    # 停止旧服务
    if systemctl is-active --quiet daed 2>/dev/null; then
        msg_info "停止旧版 daed 服务..."
        systemctl stop daed
    fi

    install_from_extracted "$tmp_dir" "$arch"
    rm -rf "$tmp_dir"

    install_service

    msg_info "正在启动 daed 服务..."
    systemctl enable --now daed
    sleep 2

    if systemctl is-active --quiet daed; then
        msg_divider
        msg_ok "daed ${version} 安装并启动成功！"
        echo ""
        echo -e "  ${BOLD}Web 管理界面：${RESET}${GREEN}http://$(get_local_ip):${DAED_WEB_PORT}${RESET}"
        echo -e "  ${BOLD}配置文件目录：${RESET}${DAED_CONFIG_DIR}"
        echo -e "  ${BOLD}服务状态查看：${RESET}systemctl status daed"
        echo -e "  ${BOLD}查看运行日志：${RESET}journalctl -u daed -f"
        msg_divider
    else
        msg_warn "daed 服务未能正常启动，请查看日志："
        journalctl -u daed -n 20 --no-pager 2>/dev/null || true
        echo -e "  ${YELLOW}journalctl -u daed -n 30 --no-pager${RESET}"
    fi
}

# ========================= 更新功能 =========================
do_update() {
    msg_title "🔄 开始更新 daed"

    if [[ ! -f "$DAED_BIN" ]]; then
        msg_error "未检测到 daed 安装，请先安装！"
        return
    fi

    check_deps

    local arch installed_ver latest_ver
    arch=$(get_arch)
    installed_ver=$(get_installed_version)

    msg_info "当前安装版本：${installed_ver}"
    msg_info "正在获取最新版本信息..."
    latest_ver=$(get_latest_version)
    msg_info "最新可用版本：${latest_ver}"

    if [[ "$installed_ver" == "$latest_ver" ]]; then
        msg_ok "当前已是最新版本（${latest_ver}），无需更新！"
        read -rp "是否强制重新安装？[y/N] " confirm
        [[ ! "$confirm" =~ ^[Yy]$ ]] && { msg_info "已取消更新。"; return; }
    fi

    local filename="daed-linux-${arch}.zip"
    local url_path="${DAED_REPO}/releases/download/${latest_ver}/${filename}"
    local tmp_dir
    tmp_dir=$(mktemp -d)
    local tmp_file="${tmp_dir}/${filename}"

    msg_info "开始下载 daed ${latest_ver}..."
    download_with_mirror "$url_path" "$tmp_file"

    msg_info "正在解压文件..."
    unzip -q "$tmp_file" -d "$tmp_dir"
    rm -f "$tmp_file"

    msg_info "停止 daed 服务..."
    systemctl stop daed

    # 备份旧版本
    cp "$DAED_BIN" "${DAED_BIN}.bak"
    msg_info "旧版本已备份至：${DAED_BIN}.bak"

    install_from_extracted "$tmp_dir" "$arch"
    rm -rf "$tmp_dir"

    msg_info "正在重启 daed 服务..."
    systemctl start daed
    sleep 2

    if systemctl is-active --quiet daed; then
        msg_divider
        msg_ok "daed 更新成功！"
        echo -e "  ${BOLD}更新前版本：${RESET}${installed_ver}"
        echo -e "  ${BOLD}当前版本：  ${RESET}${latest_ver}"
        echo -e "  ${BOLD}旧版本备份：${RESET}${DAED_BIN}.bak"
        msg_divider
    else
        msg_warn "更新后服务未能正常启动，正在回滚..."
        cp "${DAED_BIN}.bak" "$DAED_BIN"
        systemctl start daed
        msg_warn "已回滚到旧版本：${installed_ver}"
        msg_warn "请查看日志：journalctl -u daed -n 30 --no-pager"
    fi
}

# ========================= 卸载功能 =========================
do_uninstall() {
    msg_title "🗑️  开始卸载 daed"

    if [[ ! -f "$DAED_BIN" ]] && [[ ! -f "$DAED_SERVICE" ]]; then
        msg_warn "未检测到 daed 安装，无需卸载！"
        return
    fi

    echo -e "${RED}${BOLD}警告：此操作将完全删除 daed 及其相关文件！${RESET}"
    echo ""
    read -rp "请输入 YES 确认卸载（区分大小写）：" confirm
    [[ "$confirm" != "YES" ]] && { msg_info "已取消卸载操作。"; return; }

    if systemctl is-active --quiet daed 2>/dev/null; then
        msg_info "正在停止 daed 服务..."
        systemctl stop daed
    fi
    if systemctl is-enabled --quiet daed 2>/dev/null; then
        msg_info "正在禁用 daed 服务..."
        systemctl disable daed
    fi

    local keep_config=false
    if [[ -d "$DAED_CONFIG_DIR" ]]; then
        read -rp "是否保留配置文件目录（${DAED_CONFIG_DIR}）？[y/N] " keep_cfg
        [[ "$keep_cfg" =~ ^[Yy]$ ]] && keep_config=true
    fi

    msg_info "正在删除文件..."
    [[ -f "$DAED_BIN" ]]       && rm -f "$DAED_BIN"       && msg_info "已删除：${DAED_BIN}"
    [[ -f "${DAED_BIN}.bak" ]] && rm -f "${DAED_BIN}.bak" && msg_info "已删除：${DAED_BIN}.bak"
    [[ -f "$DAED_SERVICE" ]]   && rm -f "$DAED_SERVICE"    && msg_info "已删除：${DAED_SERVICE}"
    [[ -d "$DAED_DATA_DIR" ]]  && rm -rf "$DAED_DATA_DIR"  && msg_info "已删除：${DAED_DATA_DIR}"

    if [[ "$keep_config" == false ]] && [[ -d "$DAED_CONFIG_DIR" ]]; then
        rm -rf "$DAED_CONFIG_DIR"
        msg_info "已删除配置目录：${DAED_CONFIG_DIR}"
    else
        msg_info "已保留配置目录：${DAED_CONFIG_DIR}"
    fi

    systemctl daemon-reload

    msg_divider
    msg_ok "daed 已成功卸载！"
    msg_divider
}

# ========================= 状态查看 =========================
do_status() {
    msg_title "📊 daed 运行状态"

    echo -e "${BOLD}二进制文件：${RESET}"
    if [[ -f "$DAED_BIN" ]]; then
        local ver
        ver=$(get_installed_version)
        echo -e "  状态：${GREEN}已安装${RESET}（版本：${ver}）"
        echo -e "  路径：${DAED_BIN}"
    else
        echo -e "  状态：${RED}未安装${RESET}"
    fi

    echo ""
    echo -e "${BOLD}系统服务：${RESET}"
    if systemctl is-active --quiet daed 2>/dev/null; then
        echo -e "  运行状态：${GREEN}● 运行中${RESET}"
    else
        echo -e "  运行状态：${RED}● 已停止${RESET}"
    fi
    if systemctl is-enabled --quiet daed 2>/dev/null; then
        echo -e "  开机自启：${GREEN}已启用${RESET}"
    else
        echo -e "  开机自启：${YELLOW}未启用${RESET}"
    fi

    echo ""
    echo -e "${BOLD}访问地址：${RESET}"
    echo -e "  ${GREEN}http://$(get_local_ip):${DAED_WEB_PORT}${RESET}"

    echo ""
    echo -e "${BOLD}最近日志（最后 10 条）：${RESET}"
    journalctl -u daed -n 10 --no-pager 2>/dev/null || echo "  暂无日志"

    msg_divider
}

# ========================= 主菜单 =========================
show_menu() {
    show_banner

    if [[ -f "$DAED_BIN" ]]; then
        local ver status_text
        ver=$(get_installed_version)
        if systemctl is-active --quiet daed 2>/dev/null; then
            status_text="${GREEN}运行中${RESET}"
        else
            status_text="${RED}已停止${RESET}"
        fi
        echo -e "  当前版本：${CYAN}${ver}${RESET}　　服务状态：${status_text}"
    else
        echo -e "  当前状态：${YELLOW}未安装${RESET}"
    fi

    echo ""
    echo -e "  ${BOLD}[1]${RESET} 安装 daed"
    echo -e "  ${BOLD}[2]${RESET} 更新 daed"
    echo -e "  ${BOLD}[3]${RESET} 卸载 daed"
    echo -e "  ${BOLD}[4]${RESET} 查看状态"
    echo -e "  ${BOLD}[5]${RESET} 启动服务"
    echo -e "  ${BOLD}[6]${RESET} 停止服务"
    echo -e "  ${BOLD}[7]${RESET} 重启服务"
    echo -e "  ${BOLD}[0]${RESET} 退出脚本"
    echo ""
    msg_divider
}

# ========================= 主程序入口 =========================
main() {
    check_root

    case "${1:-}" in
        install)   check_deps; do_install;   exit 0 ;;
        update)    check_deps; do_update;    exit 0 ;;
        uninstall) do_uninstall;             exit 0 ;;
        status)    do_status;                exit 0 ;;
    esac

    while true; do
        show_menu
        read -rp "请输入选项 [0-7]：" choice
        echo ""
        case "$choice" in
            1) do_install ;;
            2) do_update ;;
            3) do_uninstall ;;
            4) do_status ;;
            5)
                systemctl start daed \
                    && msg_ok "daed 服务已启动" \
                    || msg_error "启动失败，请查看日志：journalctl -u daed -f"
                ;;
            6)
                systemctl stop daed \
                    && msg_ok "daed 服务已停止" \
                    || msg_error "停止失败"
                ;;
            7)
                systemctl restart daed \
                    && msg_ok "daed 服务已重启" \
                    || msg_error "重启失败，请查看日志：journalctl -u daed -f"
                ;;
            0)
                msg_info "感谢使用，再见！"
                exit 0
                ;;
            *)
                msg_warn "无效选项，请输入 0-7 之间的数字"
                ;;
        esac
        echo ""
        read -rp "按 Enter 键返回主菜单..." _
    done
}

main "$@"
