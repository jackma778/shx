#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
INSTALL_DIR=/usr/bin/v2ray
UNIT_DIR=/etc/systemd/system
XRAY_VERSION=v26.6.27
V2SCAR_RELEASE_BASE=${V2SCAR_RELEASE_BASE:-https://github.com/jackma778/shx/releases/download/v0.2}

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

select_arch() {
    case "$(uname -m)" in
        x86_64)
            xray_asset=Xray-linux-64.zip
            sidecar_asset=v2scar_linux64
            xray_sha256=b3e5902d06d6282fe53cfa2fc426058b9aeaa429b2c812e20887cd47f26d08bf
            ;;
        aarch64|arm64)
            xray_asset=Xray-linux-arm64-v8a.zip
            sidecar_asset=v2scar_linuxarm64
            xray_sha256=13a251379bea366c2cf10363ad71e75734193d401f26f518bf0c25e5c8f8c931
            ;;
        armv7*)
            xray_asset=Xray-linux-arm32-v7a.zip
            sidecar_asset=v2scar_linuxarmv7
            xray_sha256=c77245cf9bfd6b8ae0fa8247cd65a3478f1951e9712fcde0f0dda4a31e2ac26c
            ;;
        *) die '不支持此主机架构。' ;;
    esac
}

ensure_download_tools() {
    local missing=() tool
    for tool in curl unzip; do
        command -v "$tool" >/dev/null || missing+=("$tool")
    done
    (( ${#missing[@]} )) || return 0
    if command -v apt-get >/dev/null; then
        apt-get update && apt-get install -y "${missing[@]}"
    elif command -v dnf >/dev/null; then
        dnf install -y "${missing[@]}"
    elif command -v yum >/dev/null; then
        yum install -y "${missing[@]}"
    elif command -v zypper >/dev/null; then
        zypper --non-interactive install "${missing[@]}"
    else
        die '请先安装 curl 和 unzip。'
    fi
}

prepare_files() {
    ensure_download_tools
    select_arch
    WORK_DIR=$(mktemp -d)
    local source=${V2SCAR_BIN_SOURCE:-}
    if [[ -z $source && $sidecar_asset == v2scar_linux64 && -f $SCRIPT_DIR/v2scar_alpine ]]; then
        source="$SCRIPT_DIR/v2scar_alpine"
    elif [[ -z $source && -f $SCRIPT_DIR/dist/$sidecar_asset ]]; then
        source="$SCRIPT_DIR/dist/$sidecar_asset"
    fi
    if [[ -n $source ]]; then
        install -m 0755 -- "$source" "$WORK_DIR/v2scar"
    else
        download_file "${V2SCAR_RELEASE_BASE%/}/$sidecar_asset" "$WORK_DIR/v2scar" ||
            die '下载 v2scar 失败，可用 V2SCAR_BIN_SOURCE 指定本地二进制。'
        chmod 0755 "$WORK_DIR/v2scar"
    fi
    verify_sidecar "$WORK_DIR/v2scar"
    download_file "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$xray_asset" "$WORK_DIR/xray.zip"
    printf '%s  %s\n' "$xray_sha256" "$WORK_DIR/xray.zip" | sha256sum -c - || die 'Xray 压缩包校验失败。'
    unzip -p "$WORK_DIR/xray.zip" xray > "$WORK_DIR/xray"
    chmod 0755 "$WORK_DIR/xray"
    "$WORK_DIR/xray" version >/dev/null
    download_file https://github.com/v2fly/geoip/releases/latest/download/geoip.dat "$WORK_DIR/geoip.dat"
    download_file https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat "$WORK_DIR/geosite.dat"
}

install_files() {
    install -d -- "$INSTALL_DIR"
    install_file "$WORK_DIR/v2scar" "$INSTALL_DIR/v2scar" 0755
    install_file "$WORK_DIR/xray" "$INSTALL_DIR/xray" 0755
    install_file "$WORK_DIR/geoip.dat" "$INSTALL_DIR/geoip.dat" 0644
    install_file "$WORK_DIR/geosite.dat" "$INSTALL_DIR/geosite.dat" 0644
}

write_node_env() {
    local tmp
    tmp=$(mktemp "$INSTALL_DIR/.env.XXXXXX")
    printf 'token=%s\nnodeId=%s\n' "$node_token" "$node_id" > "$tmp"
    mv -f -- "$tmp" "$INSTALL_DIR/.env"
}

write_units() {
    cat > "$WORK_DIR/v2ray.service" <<EOF
[Unit]
Description=MCP Xray
Documentation=https://xtls.github.io
After=network-online.target v2scar.service
Wants=network-online.target
BindsTo=v2scar.service

[Service]
User=root
WorkingDirectory=$INSTALL_DIR
ExecStartPre=/bin/sh -ec 'for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do if $INSTALL_DIR/xray run -test -config server_config.json >/dev/null 2>&1; then exit 0; fi; sleep 2; done; exit 1'
ExecStart=$INSTALL_DIR/xray run -config $INSTALL_DIR/server_config.json
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
LimitNOFILE=1000000
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    cat > "$WORK_DIR/v2scar.service" <<EOF
[Unit]
Description=MCP v2scar
After=network-online.target
Wants=network-online.target v2ray.service

[Service]
User=root
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/v2scar --nodeid=$node_id
LimitNOFILE=1000000
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    install_file "$WORK_DIR/v2ray.service" "$UNIT_DIR/v2ray.service" 0644
    install_file "$WORK_DIR/v2scar.service" "$UNIT_DIR/v2scar.service" 0644
}

enable_managed_restart() {
    local dropin="$UNIT_DIR/v2scar.service.d"
    install -d -- "$dropin"
    printf '[Service]\nEnvironment=V2SCAR_RESTART_MODE=systemd\nEnvironment=V2SCAR_XRAY_BIN=%s/xray\n' "$INSTALL_DIR" > "$WORK_DIR/90-mcp-restart.conf"
    install_file "$WORK_DIR/90-mcp-restart.conf" "$dropin/90-mcp-restart.conf" 0644
    systemctl daemon-reload
}

restart_node() {
    systemctl restart v2scar.service v2ray.service
    systemctl is-active --quiet v2scar.service
    systemctl is-active --quiet v2ray.service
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
        /(^|[[:space:]\/])systemctl[[:space:]]+restart[[:space:]]/ &&
            /[[:space:]]v2scar(\.service)?([[:space:];|&]|$)/ { found = 1 }
        END { exit !found }
    ' <<< "$current"; then
        return 0
    fi
    minute=$(shuf -i 0-59 -n 1)
    hour=$(shuf -i 0-23 -n 1)
    weekday=$(shuf -i 0-6 -n 1)
    {
        if [[ -n $current ]]; then
            printf '%s\n' "$current"
        fi
        printf '%s %s * * %s systemctl restart v2scar\n' "$minute" "$hour" "$weekday"
    } | crontab - || printf 'Warning: could not schedule node restarts.\n' >&2
}


install_node() {
    [[ ! -e $UNIT_DIR/v2scar.service ]] || die '节点已安装，请选择 1 更新。'
    ensure_download_tools
    read_node_credentials
    prepare_files
    install_files
    remember_node_token
    write_node_env
    write_units
    enable_managed_restart
    systemctl enable v2scar.service v2ray.service
    configure_kernel
    restart_node
    schedule_node_restart
}

update_node() {
    load_node_credentials "$INSTALL_DIR/.env"
    [[ -f $UNIT_DIR/v2scar.service && -f $UNIT_DIR/v2ray.service ]] || die '找不到节点服务。'
    prepare_files
    install_files
    enable_managed_restart
    restart_node
}

refresh_port() {
    command -v curl >/dev/null || die '请先安装 curl。'
    load_node_credentials "$INSTALL_DIR/.env"
    local port result
    read -rp '请输入新的端口（回车由面板分配）：' port
    if [[ -n $port ]] && { [[ ! $port =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); }; then
        die '端口必须在 1–65535 之间。'
    fi
    result=$(api_call refresh_server_port --data-urlencode "id=$node_id" --data-urlencode "token=$node_token" \
        --data-urlencode "port=$port") || die '更新节点端口失败。'
    [[ $result =~ ^newPort=([0-9]{1,5})(\(|$) ]] || die 'MCP 未确认端口更新。'
    restart_node
}

remove_node() {
    systemctl disable --now v2scar.service v2ray.service
    rm -f -- "$UNIT_DIR/v2scar.service" "$UNIT_DIR/v2ray.service" "$UNIT_DIR/v2scar.service.d/90-mcp-restart.conf"
    systemctl daemon-reload
}

menu() {
    cat <<'MENU'
MCP systemd 节点
 0  安装并连接 MCP
 1  更新 v2scar、Xray 和地理数据
 2  启动或重启节点
 3  停止节点
 4  查看日志
 9  更换端口
88  卸载服务
MENU
}

main() {
    if [[ ${1:-} == --help ]]; then
        menu
        return
    fi
    require_root
    command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] || die '此脚本需在运行 systemd 的主机上执行。'
    trap cleanup EXIT
    local choice
    menu
    read -rp '请选择：' choice
    case "$choice" in
        0) install_node ;;
        1) update_node ;;
        2) restart_node ;;
        3) systemctl stop v2scar.service v2ray.service ;;
        4) journalctl -u v2scar.service -u v2ray.service -n 80 --no-pager ;;
        9) refresh_port ;;
        88) remove_node ;;
        *) die '选项无效。' ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
