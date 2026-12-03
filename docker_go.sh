#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd -- "$SCRIPT_DIR"
ENV_FILE="$SCRIPT_DIR/.env"
XRAY_VERSION=v26.6.27

API=https://api.cjy.me
TOKEN_FILE=/root/.mcptoken
BOOTSTRAP_TOKEN=MJJ6688
MIN_SIDECAR_PATCH=23
WORK_DIR=

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

require_root() {
    [[ $EUID -eq 0 ]] || die '请使用 root 执行。'
}

api_call() {
    local endpoint=$1
    shift
    curl -fsS --connect-timeout 10 --max-time 30 --get "$API/api/$endpoint" "$@"
}

env_value() {
    local key=$1 file=$2
    [[ -f $file ]] || return 0
    awk -v key="$key=" 'index($0, key)==1 {print substr($0, length(key)+1); exit}' "$file"
}

read_node_credentials() {
    read -rp '请输入主机识别 ID：' node_id
    [[ $node_id =~ ^[1-9][0-9]*$ ]] || die '主机识别 ID 必须为正整数。'
    node_token=$(env_value "$node_id" "$TOKEN_FILE")
    node_token=${node_token:-$BOOTSTRAP_TOKEN}
    local result rotated
    while true; do
        result=$(api_call verify_server_token --data-urlencode "id=$node_id" --data-urlencode "token=$node_token") ||
            die '连接 MCP 失败，请稍后重试。'
        [[ $result == 1 ]] && break
        read -rsp '验证未通过，请输入「我的主机」中的节点 Token：' node_token
        printf '\n'
        [[ -n $node_token ]] || die '未输入 Token。'
    done
    if [[ $node_token == "$BOOTSTRAP_TOKEN" ]]; then
        rotated=$(api_call refresh_server_token --data-urlencode "id=$node_id" --data-urlencode "token=$node_token") ||
            die '节点 Token 更新失败。'
        [[ $rotated =~ ^newToken=([A-Za-z0-9]+)$ ]] || die 'MCP 未返回有效的新 Token。'
        node_token=${BASH_REMATCH[1]}
    fi
}

remember_node_token() {
    local tmp
    tmp=$(mktemp "$TOKEN_FILE.XXXXXX")
    if [[ -f $TOKEN_FILE ]]; then
        awk -v key="$node_id=" 'index($0, key)!=1' "$TOKEN_FILE" > "$tmp"
    fi
    printf '%s=%s\n' "$node_id" "$node_token" >> "$tmp"
    mv -f -- "$tmp" "$TOKEN_FILE"
}

load_node_credentials() {
    local file=$1
    node_id=$(env_value nodeId "$file")
    node_token=$(env_value token "$file")
    [[ $node_id =~ ^[1-9][0-9]*$ && -n $node_token ]] || die '找不到已安装节点的配置。'
}

verify_sidecar() {
    local binary=$1 output
    output=$("$binary" --version) || die 'v2scar 无法运行，请检查二进制与主机架构。'
    if [[ $output =~ [[:space:]]0\.0\.([0-9]+)($|[[:space:]]) ]] &&
        (( 10#${BASH_REMATCH[1]} >= MIN_SIDECAR_PATCH )); then
        printf '%s\n' "$output"
    else
        die '远程重启需要 v2scar 0.0.23 或更高的 0.0.x 版本。'
    fi
}

download_file() {
    local url=$1 target=$2
    curl -fsSL --connect-timeout 10 --max-time 180 --retry 2 --output "$target" "$url" || return 1
    [[ -s $target ]] || die '下载文件为空。'
}

install_file() {
    local source=$1 target=$2 mode=$3 tmp
    tmp=$(mktemp "$target.XXXXXX")
    if ! install -m "$mode" -- "$source" "$tmp" || ! mv -f -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        die "写入失败：$target"
    fi
}

cleanup() {
    if [[ -n $WORK_DIR ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}

compose() {
    docker compose --project-directory "$SCRIPT_DIR" -f "$SCRIPT_DIR/docker-compose1.yml" "$@"
}

require_docker() {
    require_root
    command -v curl >/dev/null || die '请先安装 curl。'
    docker compose version >/dev/null || die '请先安装 Docker 和 Compose 插件。'
    [[ $(uname -m) == x86_64 ]] || die '此 Docker 安装包适用于 x86_64，请在其他架构使用 gox.sh。'
}

write_node_env() {
    local port=$1 tmp
    tmp=$(mktemp "$ENV_FILE.XXXXXX")
    printf 'nodeId=%s\nrunPort=%s\napi=%s\ntoken=%s\n' "$node_id" "$port" "$API" "$node_token" > "$tmp"
    mv -f -- "$tmp" "$ENV_FILE"
}

configure_kernel() {
    local config=${1:-/etc/sysctl.conf} file missing
    local -a existing=()
    for file in "$config" /etc/sysctl.d/*.conf /run/sysctl.d/*.conf \
        /usr/local/lib/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /lib/sysctl.d/*.conf; do
        [[ ! -f $file ]] || existing+=("$file")
    done
    missing=$(awk '
        /^[[:space:]]*[#;]/ { next }
        index($0, "=") {
            key = substr($0, 1, index($0, "=") - 1)
            gsub(/^[[:space:]]*-?[[:space:]]*|[[:space:]]+$/, "", key)
            gsub(/\//, ".", key)
            if (FILENAME == "-") {
                if (!(key in configured)) print
            } else {
                configured[key] = 1
            }
        }
    ' "${existing[@]}" - <<'SYSCTL'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
fs.file-max = 1000000
fs.inotify.max_user_instances = 8192
net.core.somaxconn = 32768
net.core.netdev_max_backlog = 32768
net.ipv4.ip_forward = 1
net.ipv4.ip_local_port_range = 10000 65000
net.ipv4.route.gc_timeout = 100
net.ipv4.tcp_rmem = 4096 87380 25000000
net.ipv4.tcp_wmem = 4096 16384 25000000
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_retries2 = 8
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_max_syn_backlog = 16384
net.ipv4.tcp_max_tw_buckets = 6000
net.ipv4.tcp_syn_retries = 1
net.ipv4.tcp_synack_retries = 1
net.ipv4.tcp_timestamps = 0
net.ipv4.tcp_max_orphans = 32768
net.netfilter.nf_conntrack_max = 20971520
net.nf_conntrack_max = 20971520
SYSCTL
    )
    if [[ -n $missing ]]; then
        printf '\n%s\n' "$missing" >> "$config"
        sysctl -p /dev/stdin <<< "$missing" ||
            printf 'Warning: some new sysctl settings could not be applied.\n' >&2
    fi
}

schedule_node_restart() {
    local current minute hour weekday
    if ! current=$(LC_ALL=C crontab -l 2>&1); then
        case "$current" in
            'no crontab for '*) current= ;;
            *) printf 'Warning: could not read crontab: %s\n' "$current" >&2; return 0 ;;
        esac
    fi
    if awk '
        /^[[:space:]]*#/ { next }
        /(^|[[:space:]\/])docker[[:space:]]+restart[[:space:]]/ &&
            /[[:space:]]mcpv2([[:space:];|&]|$)/ { found = 1 }
        END { exit !found }
    ' <<< "$current"; then
        return 0
    fi
    minute=$(shuf -i 0-59 -n 1)
    hour=$(shuf -i 3-6 -n 1)
    weekday=$(shuf -i 0-6 -n 1)
    {
        if [[ -n $current ]]; then
            printf '%s\n' "$current"
        fi
        printf '%s %s * * %s docker restart mcpv2\n' "$minute" "$hour" "$weekday"
    } | crontab - || printf 'Warning: could not schedule node restarts.\n' >&2
}


install_node() {
    local existing port
    existing=$(compose ps -a -q mcpv2)
    [[ -z $existing ]] || die '节点已安装，请选择 1 更新。'
    verify_sidecar "$SCRIPT_DIR/v2scar_alpine"
    [[ -x $SCRIPT_DIR/xray ]] || die '安装目录缺少 Xray。'
    read_node_credentials
    port=$(api_call refresh_server_port --data-urlencode "id=$node_id" --data-urlencode "token=$node_token" --data-urlencode show=1) ||
        die '读取节点端口失败。'
    [[ $port =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || die 'MCP 返回的端口无效。'
    remember_node_token
    write_node_env "$port"
    configure_kernel
    compose up -d --build mcpv2
    schedule_node_restart
}

update_node() {
    load_node_credentials "$ENV_FILE"
    verify_sidecar "$SCRIPT_DIR/v2scar_alpine"
    command -v unzip >/dev/null || die '请先安装 unzip。'
    WORK_DIR=$(mktemp -d)
    download_file "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/Xray-linux-64.zip" "$WORK_DIR/xray.zip"
    printf '%s  %s\n' b3e5902d06d6282fe53cfa2fc426058b9aeaa429b2c812e20887cd47f26d08bf "$WORK_DIR/xray.zip" |
        sha256sum -c - || die 'Xray 压缩包校验失败。'
    unzip -p "$WORK_DIR/xray.zip" xray > "$WORK_DIR/xray"
    chmod 0755 "$WORK_DIR/xray"
    "$WORK_DIR/xray" version >/dev/null
    download_file https://github.com/v2fly/geoip/releases/latest/download/geoip.dat "$WORK_DIR/geoip.dat"
    download_file https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat "$WORK_DIR/geosite.dat"
    install_file "$WORK_DIR/xray" "$SCRIPT_DIR/xray" 0755
    install_file "$WORK_DIR/geoip.dat" "$SCRIPT_DIR/geoip.dat" 0644
    install_file "$WORK_DIR/geosite.dat" "$SCRIPT_DIR/geosite.dat" 0644
    compose up -d --build --force-recreate mcpv2
}

refresh_port() {
    load_node_credentials "$ENV_FILE"
    local port result
    read -rp '请输入新的端口（回车由面板分配）：' port
    if [[ -n $port ]] && { [[ ! $port =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); }; then
        die '端口必须在 1–65535 之间。'
    fi
    result=$(api_call refresh_server_port --data-urlencode "id=$node_id" --data-urlencode "token=$node_token" \
        --data-urlencode "port=$port" --data-urlencode docker=1) || die '更新节点端口失败。'
    [[ $result =~ ^newPort=([0-9]{1,5})(\(|$) ]] || die 'MCP 未确认端口更新。'
    write_node_env "${BASH_REMATCH[1]}"
    compose restart mcpv2
}

menu() {
    cat <<'MENU'
MCP Docker 节点
 0  安装并连接 MCP
 1  更新 Xray、地理数据和容器配置
 2  重启节点
 3  停止节点
 4  查看日志
 9  更换端口
88  卸载容器
MENU
}

main() {
    if [[ ${1:-} == --help ]]; then
        menu
        return
    fi
    require_docker
    trap cleanup EXIT
    local choice
    menu
    read -rp '请选择：' choice
    case "$choice" in
        0) install_node ;;
        1) update_node ;;
        2) compose restart mcpv2 ;;
        3) compose stop mcpv2 ;;
        4) compose logs --tail=100 mcpv2 ;;
        9) refresh_port ;;
        88) compose down ;;
        *) die '选项无效。' ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
