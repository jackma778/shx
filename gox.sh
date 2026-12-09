#!/bin/bash
set -euo pipefail

INSTALL_DIR=/usr/bin/v2ray
UNIT_DIR=/etc/systemd/system

API=https://api.cjy.me
TOKEN_FILE=/root/.mcptoken
BOOTSTRAP_TOKEN=MJJ6688
WORK_DIR=

DOCKER_DIR=/root/mcp/shx
V2SCAR_LATEST_VERSION=${V2SCAR_LATEST_VERSION:-0.0.23}
V2SCAR_RELEASE_BASE=${V2SCAR_RELEASE_BASE:-https://github.com/jackma778/shx/releases/download/v0.1}
XRAY_VERSION=${XRAY_VERSION:-v26.6.27}

message() {
    local color=$1 label=$2
    shift 2
    if [[ -t 2 && -z ${NO_COLOR:-} && ${TERM:-} != dumb ]]; then
        printf '\033[%sm[%s] %s\033[0m\n' "$color" "$label" "$*" >&2
    else
        printf '[%s] %s\n' "$label" "$*" >&2
    fi
}

progress() { message 36 MCP "$@"; }
success() { message 32 MCP "$@"; }
warn() { message 33 警告 "$@"; }
error() { message 31 错误 "$@"; }

die() {
    error "$@"
    exit 1
}

require_root() {
    [[ $EUID -eq 0 ]] || die '请使用 root 执行。'
}

api_call() {
    local endpoint=$1 reply body status
    shift
    if ! reply=$(curl -sS --connect-timeout 10 --max-time 30 --get \
        --write-out '\n%{http_code}' "$API/api/$endpoint" "$@"); then
        error "无法连接 MCP 接口 ${endpoint}，请检查网络或面板地址。"
        return 1
    fi
    status=${reply##*$'\n'}
    body=${reply%$'\n'*}
    case "$status" in
        2[0-9][0-9]) printf '%s\n' "$body" ;;
        401)
            warn 'MCP 拒绝了 Token（HTTP 401）。请在「我的主机」核对节点 Token。'
            return 41 ;;
        404)
            if [[ $body =~ \"msg\"[[:space:]]*:[[:space:]]*\"id[[:space:]]error\" ]]; then
                error "MCP 找不到主机 ID ${node_id}（HTTP 404）。请核对 ID，或先在面板添加节点。"
            else
                error "MCP 接口 $endpoint 返回 HTTP 404。请检查面板地址和 API 路径。"
            fi
            return 1 ;;
        *)
            error "MCP 接口 $endpoint 返回 HTTP ${status}。"
            return 1 ;;
    esac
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
}

verify_node_credentials() {
    progress '正在向 MCP 验证节点凭据...'
    local result rotated status
    while true; do
        if result=$(api_call verify_server_token --data-urlencode "id=$node_id" --data-urlencode "token=$node_token"); then
            case "$result" in
                1) break ;;
                0) progress 'MCP 未确认该节点 Token。校验接口需要节点专用 Token。' ;;
                *) die 'MCP 返回了无法识别的 Token 校验结果。' ;;
            esac
        else
            status=$?
            [[ $status == 41 ]] || return "$status"
        fi
        [[ -z ${deploy_node_id:-} ]] || die '对接命令中的 Token 无效，请从「我的主机」重新复制命令。'
        read -rsp '请输入「我的主机」里的节点 Token：' node_token
        printf '\n' >&2
        [[ -n $node_token ]] || die '未输入 Token，已取消。'
    done
    if [[ $node_token == "$BOOTSTRAP_TOKEN" ]]; then
        rotated=$(api_call refresh_server_token --data-urlencode "id=$node_id" --data-urlencode "token=$node_token") || return
        [[ $rotated =~ ^newToken=([A-Za-z0-9]+)$ ]] || die 'MCP 未返回有效的新 Token。'
        node_token=${BASH_REMATCH[1]}
        remember_node_token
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

download_file() {
    local url=$1 target=$2
    local -a display=(--silent --show-error)
    if [[ -t 2 ]]; then display=(--progress-bar --show-error); fi
    progress "正在下载 ${target##*/}..."
    curl --fail --location "${display[@]}" --connect-timeout 10 --max-time 180 --retry 2 \
        --output "$target" "$url" || return 1
    [[ -s $target ]] || die '下载文件为空。'
    progress "下载完成 ${target##*/}。"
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
    for tool in curl unzip "$@"; do
        command -v "$tool" >/dev/null || missing+=("$tool")
    done
    (( ${#missing[@]} )) || return 0
    progress "正在安装下载依赖：${missing[*]}。"
    if command -v apt-get >/dev/null; then
        apt-get update && apt-get install -y "${missing[@]}"
    elif command -v dnf >/dev/null; then
        dnf install -y "${missing[@]}"
    elif command -v yum >/dev/null; then
        yum install -y "${missing[@]}"
    elif command -v zypper >/dev/null; then
        zypper --non-interactive install "${missing[@]}"
    else
        die "请先安装以下命令：${missing[*]}。"
    fi
}

prepare_docker() {
    local choice status
    if ! command -v docker >/dev/null; then
        warn '未检测到 Docker。可以安装 Docker，或改用 systemd 部署。'
        read -rp '安装 Docker？[y=安装 / s=改用 systemd / N=取消] ' choice || return 2
        case "$choice" in
            y|Y)
                ensure_download_tools wget || die '安装 Docker 下载依赖失败。'
                progress '正在通过 Docker 官方脚本安装 Docker 和 Compose...'
                wget -qO- https://get.docker.com/ | sh || die 'Docker 安装失败。可以改用 systemd 部署。'
                if command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] &&
                    ! timeout -k 2s 10s docker info >/dev/null 2>&1; then
                    progress '正在启动 Docker 服务...'
                    systemctl start docker || die '无法启动 Docker 服务。'
                fi ;;
            s|S) return 3 ;;
            *) progress '已取消安装 Docker。下次可选择 systemd 部署。'; return 2 ;;
        esac
    fi
    progress '正在检查 Docker Compose 插件...'
    timeout -k 2s 10s docker compose version >/dev/null || {
        status=$?
        case "$status" in
            124|137) die 'Docker Compose 版本检查超时。请检查 docker compose version 是否能正常返回。' ;;
            130) exit 130 ;;
            *) die 'Docker Compose 插件不可用。请安装插件或改用 systemd 部署。' ;;
        esac
    }
    progress '正在检查 Docker 服务...'
    timeout -k 2s 10s docker info >/dev/null || {
        status=$?
        case "$status" in
            124|137) die 'Docker 服务检查超时。请检查 docker info 是否能正常返回。' ;;
            130) exit 130 ;;
            *) die 'Docker 服务不可用。请启动 Docker 或改用 systemd 部署。' ;;
        esac
    }
}

install_files() {
    progress "正在写入节点文件到 $NODE_DIR..."
    install -d -- "$NODE_DIR"
    install_sidecar
    install_file "$WORK_DIR/xray" "$NODE_DIR/xray" 0755
    install_file "$WORK_DIR/geoip.dat" "$NODE_DIR/geoip.dat" 0644
    install_file "$WORK_DIR/geosite.dat" "$NODE_DIR/geosite.dat" 0644
}

write_node_env() {
    local tmp
    tmp=$(mktemp "$INSTALL_DIR/.env.XXXXXX")
    if [[ -f $INSTALL_DIR/.env ]]; then
        awk '!/^(token|nodeId)=/' "$INSTALL_DIR/.env" > "$tmp"
    fi
    printf 'token=%s\nnodeId=%s\n' "$node_token" "$node_id" >> "$tmp"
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
ExecStartPre=/bin/sleep 2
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
PartOf=v2ray.service

[Service]
User=root
WorkingDirectory=$INSTALL_DIR
Environment=V2SCAR_RESTART_MODE=systemd
Environment=V2SCAR_XRAY_BIN=$INSTALL_DIR/xray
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

restart_node() {
    progress '正在重启 v2scar 和 Xray 服务...'
    systemctl restart v2scar.service v2ray.service
    systemctl is-active --quiet v2scar.service
    systemctl is-active --quiet v2ray.service
    success 'v2scar 和 Xray 服务均已启动。'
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
                if (key in configured) {
                    printf "[MCP] 已有配置，跳过 %s\n", key > "/dev/stderr"
                } else {
                    print
                }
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
        progress "正在补写缺失的内核参数到 $config..."
        printf '\n%s\n' "$missing" >> "$config"
        while IFS= read -r setting; do
            progress "已写入内核参数 $setting"
        done <<< "$missing"
        sysctl -p /dev/stdin <<< "$missing" ||
            warn '部分新增内核参数未能立即生效。'
    else
        progress '内核参数均已有配置。'
    fi
}

remove_node() {
    systemctl disable --now v2scar.service v2ray.service
    rm -f -- "$UNIT_DIR/v2scar.service" "$UNIT_DIR/v2ray.service"
    systemctl daemon-reload
}

schedule_node_restart() (
    local current minute hour weekday hours=0-23 check_status
    local job='systemctl restart v2scar'
    local -a system_tables=()
    local table

    if command -v flock >/dev/null && [[ -d /run/lock ]]; then
        exec 9>/run/lock/mcp-node-crontab.lock && flock 9 || {
            warn '无法锁定 crontab，已跳过写入。'
            return 0
        }
    fi
    if [[ $backend == docker ]]; then
        hours=3-6
        job='docker restart mcpv2'
    fi
    if ! current=$(LC_ALL=C crontab -l 2>&1); then
        case "$current" in
            'no crontab for '*) current= ;;
            *) warn "无法读取 crontab：$current"; return 0 ;;
        esac
    fi
    for table in /etc/crontab /etc/cron.d/*; do
        [[ ! -f $table || ! -r $table || ${table##*/} == *.* ]] || system_tables+=("$table")
    done
    # Match the identifiers used by the original Docker and systemd installers.
    if awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*[[:alpha:]_][[:alnum:]_]*[[:space:]]*=/ { next }
        {
            sub(/[[:space:]]+#.*/, "")
            if ($0 ~ /mcpv2|v2scar/) found = 1
        }
        END { if (!found) exit 3 }
    ' - "${system_tables[@]}" <<< "$current"; then
        return 0
    else
        check_status=$?
        if [[ $check_status != 3 ]]; then
            warn '无法检查现有重启任务，已跳过写入。'
            return 0
        fi
    fi
    minute=$(shuf -i 0-59 -n 1)
    hour=$(shuf -i "$hours" -n 1)
    weekday=$(shuf -i 0-6 -n 1)
    {
        if [[ -n $current ]]; then
            printf '%s\n' "$current"
        fi
        printf '%s %s * * %s %s\n' "$minute" "$hour" "$weekday" "$job"
    } | crontab - || warn '无法写入定时重启任务。'
)

sidecar_current() {
    local version output
    [[ -x $1 ]] && output=$("$1" --version 2>/dev/null) || return 1
    [[ $output =~ (^|[[:space:]])([0-9]+\.[0-9]+\.[0-9]+)([[:space:]]|$) ]] || return 1
    version=${BASH_REMATCH[2]}
    [[ $(printf '%s\n' "$V2SCAR_LATEST_VERSION" "$version" | sort -V | tail -n1) == "$version" ]]
}

prepare_sidecar() {
    if sidecar_current "$SIDECAR_BIN"; then
        progress '已安装的 v2scar 达到目标版本。'
        return
    fi
    progress "正在更新 v2scar（目标版本 ${V2SCAR_LATEST_VERSION}）..."
    local source=${V2SCAR_BIN_SOURCE:-}
    if [[ -n $source ]]; then
        [[ -f $source && -r $source ]] || die "无法读取 v2scar 文件：$source"
        install -m 0755 -- "$source" "$WORK_DIR/v2scar"
    else
        local url="${V2SCAR_RELEASE_BASE%/}/$sidecar_asset"
        download_file "$url" "$WORK_DIR/v2scar" ||
            die "无法下载 ${url}。请指定已上传此架构附件的 V2SCAR_RELEASE_BASE，或用 V2SCAR_BIN_SOURCE 指定本地文件。"
        chmod 0755 "$WORK_DIR/v2scar"
    fi
    sidecar_current "$WORK_DIR/v2scar" || die "v2scar 文件无法运行或低于目标版本 ${V2SCAR_LATEST_VERSION}。"
}

prepare_work() {
    select_arch
    WORK_DIR=$(mktemp -d)
}

prepare_files() {
    ensure_download_tools
    prepare_work
    progress "正在为 $backend 节点准备 $sidecar_asset 和 ${xray_asset}。"
    prepare_sidecar
    progress "正在准备 Xray $XRAY_VERSION..."
    local url="https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$xray_asset"
    local checksum=${XRAY_SHA256:-}
    if [[ -z $checksum && $XRAY_VERSION == v26.6.27 ]]; then
        checksum=$xray_sha256
    elif [[ -z $checksum ]]; then
        download_file "$url.dgst" "$WORK_DIR/xray.dgst" ||
            die '无法获取 Xray 校验文件，请设置 XRAY_SHA256。'
        checksum=$(awk 'tolower($1) ~ /^sha(2-)?256/ {
            for (i=2;i<=NF;i++) if (length($i)==64 && $i ~ /^[[:xdigit:]]+$/) { print $i; exit }
        }' "$WORK_DIR/xray.dgst")
    fi
    [[ $checksum =~ ^[[:xdigit:]]{64}$ ]] || die '缺少有效的 Xray SHA256。'
    download_file "$url" "$WORK_DIR/xray.zip"
    printf '%s  %s\n' "$checksum" "$WORK_DIR/xray.zip" | sha256sum -c - || die 'Xray 压缩包校验失败。'
    progress '正在解压并验证 Xray 可执行文件...'
    unzip -p "$WORK_DIR/xray.zip" xray > "$WORK_DIR/xray"
    chmod 0755 "$WORK_DIR/xray"
    "$WORK_DIR/xray" version >/dev/null
    download_file https://github.com/v2fly/geoip/releases/latest/download/geoip.dat "$WORK_DIR/geoip.dat"
    download_file https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat "$WORK_DIR/geosite.dat"
}

install_sidecar() {
    if [[ -f $WORK_DIR/v2scar ]]; then
        install_file "$WORK_DIR/v2scar" "$SIDECAR_BIN" 0755
    fi
}

docker_files_present() {
    local dir=$1 file
    for file in .env xray v2scar_alpine geoip.dat geosite.dat; do
        [[ -s $dir/$file ]] || return 1
    done
    if [[ -f $dir/compose.mcp.yml ]]; then
        [[ -s $dir/docker/Dockerfile && -s $dir/shx-docker-entrypoint.sh ]]
    else
        [[ -s $dir/docker-compose.yml || -s $dir/docker-compose1.yml ]]
    fi
}

systemd_files_present() {
    local file
    for file in "$UNIT_DIR/v2scar.service" "$UNIT_DIR/v2ray.service" \
        "$INSTALL_DIR/.env" "$INSTALL_DIR/v2scar" "$INSTALL_DIR/xray" \
        "$INSTALL_DIR/geoip.dat" "$INSTALL_DIR/geosite.dat"; do
        [[ -s $file ]] || return 1
    done
}

detect_nodes() {
    systemd_installed=0 systemd_reinstall=0 docker_installed=0 docker_reinstall=0 docker_project=
    if [[ -f $UNIT_DIR/v2scar.service ]]; then
        systemd_installed=1
        if ! systemd_files_present; then
            systemd_reinstall=1
        fi
    fi
    [[ ${1:-} != systemd ]] || return 0
    local mount_dir
    if command -v docker >/dev/null &&
        mount_dir=$(docker inspect --type container --format \
            '{{range .Mounts}}{{if eq .Destination "/usr/local/share/v2ray"}}{{.Source}}{{end}}{{end}}' \
            mcpv2 2>/dev/null); then
        [[ $mount_dir == /* && $mount_dir != / ]] ||
            die '现有 mcpv2 容器没有可识别的宿主机挂载目录。'
        DOCKER_DIR=$mount_dir
        docker_project=$(docker inspect --format \
            '{{if .Config.Labels}}{{index .Config.Labels "com.docker.compose.project"}}{{end}}' mcpv2)
        docker_installed=1
    elif [[ -f $DOCKER_DIR/compose.mcp.yml ]]; then
        docker_installed=1
    elif [[ -f ./compose.mcp.yml ]]; then
        DOCKER_DIR=$(pwd -P)
        docker_installed=1
    fi
    if [[ $docker_installed == 1 ]] && ! docker_files_present "$DOCKER_DIR"; then
        docker_reinstall=1
    fi
}

compose() {
    local -a project=()
    [[ -z $docker_project ]] || project=(-p "$docker_project")
    docker compose "${project[@]}" --project-directory "$DOCKER_DIR" \
        --env-file "$DOCKER_DIR/.env" -f "$DOCKER_DIR/compose.mcp.yml" "$@"
}

write_docker_files() {
    install -d -- "$DOCKER_DIR/docker"
    progress "正在生成 Dockerfile、Compose 和入口脚本（${DOCKER_DIR}）..."
    cat > "$WORK_DIR/Dockerfile" <<'DOCKERFILE'
FROM alpine:3.24
RUN apk add --no-cache ca-certificates procps-ng
DOCKERFILE
    cat > "$WORK_DIR/compose.mcp.yml" <<'COMPOSE'
services:
  mcpv2:
    build: ./docker
    container_name: mcpv2
    restart: always
    network_mode: host
    logging:
      driver: json-file
      options:
        max-size: "5k"
        max-file: "2"
    volumes:
      - ./:/usr/local/share/v2ray
    working_dir: /usr/local/share/v2ray
    entrypoint: ["/bin/sh", "/usr/local/share/v2ray/shx-docker-entrypoint.sh"]
    command: ["--nodeid=${nodeId:-0}", "--grpc=127.0.0.1:8079"]
    healthcheck:
      test: ["CMD-SHELL", "pgrep -x xray >/dev/null && pgrep -x v2scar_alpine >/dev/null"]
      interval: 30s
      timeout: 3s
      retries: 2
      start_period: 30s
COMPOSE
    cat > "$WORK_DIR/shx-docker-entrypoint.sh" <<'ENTRYPOINT'
#!/bin/sh
set -eu

cd /usr/local/share/v2ray
export V2SCAR_RESTART_MODE=docker
export V2SCAR_DOCKER_RESTART_PID=$$
export V2SCAR_XRAY_BIN="${V2SCAR_XRAY_BIN:-$PWD/xray}"

xray_pid=
sidecar_pid=

child_running() {
    [ -n "$1" ] && kill -0 "$1" 2>/dev/null
}

stop_children() {
    trap '' TERM INT USR1
    for child in "$xray_pid" "$sidecar_pid"; do
        if child_running "$child"; then
            kill -TERM "$child" 2>/dev/null || true
        fi
    done

    seconds=0
    while [ "$seconds" -lt 5 ] && { child_running "$xray_pid" || child_running "$sidecar_pid"; }; do
        sleep 1
        seconds=$((seconds + 1))
    done

    for child in "$xray_pid" "$sidecar_pid"; do
        if child_running "$child"; then
            kill -KILL "$child" 2>/dev/null || true
        fi
        if [ -n "$child" ]; then
            wait "$child" || true
        fi
    done
}

trap 'stop_children; exit 0' TERM INT USR1
./v2scar_alpine "$@" &
sidecar_pid=$!
sleep 2

attempt=0
while ! { [ -s server_config.json ] && "$V2SCAR_XRAY_BIN" run -test -config server_config.json >/dev/null 2>&1; }; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ] || ! kill -0 "$sidecar_pid" 2>/dev/null; then
        printf '%s\n' '[ERROR] Xray configuration did not become ready.' >&2
        stop_children
        exit 1
    fi
    sleep 1
done

"$V2SCAR_XRAY_BIN" run -c server_config.json &
xray_pid=$!

while kill -0 "$sidecar_pid" 2>/dev/null && kill -0 "$xray_pid" 2>/dev/null; do
    sleep 1
done
printf '%s\n' '[ERROR] Xray or v2scar exited; restarting the container.' >&2
stop_children
exit 1
ENTRYPOINT
    install_file "$WORK_DIR/Dockerfile" "$DOCKER_DIR/docker/Dockerfile" 0644
    install_file "$WORK_DIR/compose.mcp.yml" "$DOCKER_DIR/compose.mcp.yml" 0644
    install_file "$WORK_DIR/shx-docker-entrypoint.sh" "$DOCKER_DIR/shx-docker-entrypoint.sh" 0755
}

valid_port() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

write_docker_env() {
    local port=$1 tmp file="$NODE_DIR/.env"
    tmp=$(mktemp "$file.XXXXXX")
    if [[ $(env_value nodeId "$file") == "$node_id" ]]; then
        awk '!/^(runPort|token)=/' "$file" > "$tmp"
        printf 'runPort=%s\ntoken=%s\n' "$port" "$node_token" >> "$tmp"
    else
        printf 'nodeId=%s\nrunPort=%s\napi=%s\ntoken=%s\n' "$node_id" "$port" "$API" "$node_token" > "$tmp"
    fi
    mv -f -- "$tmp" "$file"
}

deploy() {
    local operation=$1
    if [[ $backend == docker ]]; then
        write_docker_files
        progress '正在构建 Docker 运行镜像...'
        compose build mcpv2
    fi
    if [[ $operation == restart ]]; then install_sidecar; else install_files; fi
    if [[ $backend == docker ]]; then
        progress '正在创建或重建 mcpv2 容器...'
        compose up -d --no-build --force-recreate mcpv2
        success 'Docker 已完成容器启动。可在菜单选 4 查看日志。'
    else
        progress '正在配置 systemd 服务...'
        write_units
        systemctl daemon-reload
        if [[ $operation == install ]]; then systemctl enable v2scar.service v2ray.service; fi
        restart_node
    fi
}

install_node() {
    local port saved_node_id saved_token
    progress "开始安装 $backend 节点（${NODE_DIR}）。"
    ensure_download_tools
    saved_node_id=$(env_value nodeId "$NODE_DIR/.env")
    saved_token=$(env_value token "$NODE_DIR/.env")
    if [[ -n $deploy_node_id ]]; then
        if [[ $installed == 1 && $saved_node_id =~ ^[1-9][0-9]*$ && $saved_node_id != "$deploy_node_id" ]]; then
            die "安装目录已有主机 ID ${saved_node_id}，请使用该主机的部署命令。"
        fi
        node_id=$deploy_node_id
        node_token=$deploy_token
    elif [[ $saved_node_id =~ ^[1-9][0-9]*$ && -n $saved_token ]]; then
        load_node_credentials "$NODE_DIR/.env"
    else
        read_node_credentials
    fi
    verify_node_credentials
    if [[ $backend == docker ]]; then
        progress '正在从 MCP 获取节点端口...'
        port=$(api_call refresh_server_port --data-urlencode "id=$node_id" \
            --data-urlencode "token=$node_token" --data-urlencode show=1) || return
        valid_port "$port" || die 'MCP 返回的端口无效。'
    fi
    prepare_files
    install -d -- "$NODE_DIR"
    if [[ $saved_node_id =~ ^[1-9][0-9]*$ && $saved_node_id != "$node_id" ]]; then
        rm -f -- "$NODE_DIR/server_config.json" "$NODE_DIR/server_config.json.restart-state"
    fi
    remember_node_token
    if [[ $backend == docker ]]; then
        write_docker_env "$port"
    elif [[ $saved_token != "$node_token" || $saved_node_id != "$node_id" ]]; then
        write_node_env
    fi
    configure_kernel
    deploy install
    schedule_node_restart
    success '节点安装完成。'
}

update_node() {
    progress "开始更新 $backend 节点（${NODE_DIR}）。"
    load_node_credentials "$NODE_DIR/.env"
    if [[ $backend == systemd ]]; then
        [[ -f $UNIT_DIR/v2scar.service && -f $UNIT_DIR/v2ray.service ]] || die '节点服务文件不完整。'
    fi
    prepare_files
    deploy update
    success '节点更新完成。'
}

restart_installed() {
    progress "正在检查 $backend 节点的 v2scar 版本..."
    if ! sidecar_current "$SIDECAR_BIN" ||
        [[ $backend == docker && ! -f $DOCKER_DIR/compose.mcp.yml ]]; then
        if [[ $backend == systemd ]]; then load_node_credentials "$NODE_DIR/.env"; fi
        prepare_work
        if ! sidecar_current "$SIDECAR_BIN"; then
            [[ -n ${V2SCAR_BIN_SOURCE:-} ]] || command -v curl >/dev/null || ensure_download_tools
            prepare_sidecar
        fi
        deploy restart
    elif [[ $backend == docker ]]; then
        if docker inspect --type container mcpv2 >/dev/null 2>&1; then
            progress '正在重启 mcpv2 容器...'
            docker restart mcpv2
        else
            progress '正在构建并启动 mcpv2 容器...'
            compose up -d --build mcpv2
        fi
    else
        restart_node
    fi
}

refresh_port() {
    command -v curl >/dev/null || ensure_download_tools
    load_node_credentials "$NODE_DIR/.env"
    local port result
    local -a flag=()
    [[ $backend != docker ]] || flag=(--data-urlencode docker=1)
    read -rp '请输入新的端口（回车由面板分配）：' port
    [[ -z $port ]] || valid_port "$port" || die '端口必须在 1–65535 之间。'
    progress '正在向 MCP 提交端口变更...'
    result=$(api_call refresh_server_port --data-urlencode "id=$node_id" --data-urlencode "token=$node_token" \
        --data-urlencode "port=$port" "${flag[@]}") || return
    [[ $result =~ ^newPort=([0-9]{1,5})(\(|$) ]] || die 'MCP 未确认端口更新。'
    port=${BASH_REMATCH[1]}
    valid_port "$port" || die 'MCP 返回的端口无效。'
    local front_port_pattern='\(前置端口：([0-9]{1,5})\)$'
    local front_port=
    if [[ $result =~ $front_port_pattern ]]; then
        front_port=${BASH_REMATCH[1]}
    fi
    if valid_port "$front_port"; then
        success "MCP 已将服务端口更新为 ${port}（前置端口：${front_port}）。"
    else
        success "MCP 已将服务端口更新为 ${port}。"
    fi
    if [[ $backend == docker ]]; then
        write_docker_env "$port"
        if [[ -f $DOCKER_DIR/compose.mcp.yml ]] && sidecar_current "$SIDECAR_BIN"; then
            progress '正在重建 mcpv2 容器以应用新端口...'
            compose up -d --no-build --force-recreate mcpv2
            success 'Docker 已完成容器启动。'
            return
        fi
    fi
    restart_installed
}

main() {
    local backend= action= choice= installed reinstall docker_status
    local deploy_node_id= deploy_token=
    while (( $# )); do
        case "$1" in
            --node-id)
                (( $# >= 2 )) || die '--node-id 需要主机 ID。'
                deploy_node_id=$2
                shift 2 ;;
            --token)
                (( $# >= 2 )) || die '--token 需要节点 Token。'
                deploy_token=$2
                shift 2 ;;
            *) break ;;
        esac
    done
    if [[ -n $deploy_node_id || -n $deploy_token ]]; then
        [[ $deploy_node_id =~ ^[1-9][0-9]*$ && $deploy_token =~ ^[[:alnum:]]{1,32}$ ]] ||
            die '对接命令中的主机 ID 或 Token 格式无效，请重新复制命令。'
    fi
    case "${1:-}" in
        --help|-h)
            printf '%s\n' '用法：bash gox.sh [--node-id ID --token TOKEN] [docker|systemd] [install|update|restart]' \
                'Docker 新装使用 /root/mcp/shx。已有 Docker 节点使用原 Compose 目录。'
            return ;;
        docker|systemd) backend=$1; shift ;;
        systemctl) backend=systemd; shift ;;
        '') ;;
        *) die '请指定 docker 或 systemd。' ;;
    esac
    action=${1:-}
    case "$action" in ''|install|update|restart) ;; *) die '操作无效。' ;; esac
    (( $# <= 1 )) || die '参数过多。'
    if [[ -n $deploy_node_id ]]; then
        [[ -z $action || $action == install ]] || die '对接命令仅用于安装节点。'
    fi
    [[ $V2SCAR_LATEST_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'v2scar 目标版本格式无效。'
    [[ $XRAY_VERSION =~ ^v[0-9][0-9A-Za-z.-]*$ ]] || die 'Xray 版本应为 v 开头的发布标签。'
    require_root
    trap cleanup EXIT
    detect_nodes "$backend"
    if [[ -z $backend ]]; then
        case "$docker_installed:$systemd_installed" in
            1:0) backend=docker ;;
            0:1) backend=systemd ;;
            *)
                if [[ $docker_installed == 1 && $systemd_installed == 1 ]]; then
                    printf '检测到两种节点，请选择要管理的部署。\n'
                else
                    printf '请选择要安装的部署。\n'
                fi
                printf ' 1  Docker\n 2  systemd\n'
                read -rp '请选择：' choice
                case "$choice" in 1) backend=docker ;; 2) backend=systemd ;; *) die '选项无效。' ;; esac ;;
        esac
    fi
    if [[ $backend == docker ]]; then
        if [[ $action == update || $action == restart ]] && ! command -v docker >/dev/null; then
            die '未检测到 Docker，请安装 Docker 或选择 systemd 部署。'
        fi
        if ! command -v docker >/dev/null; then
            if prepare_docker; then
                detect_nodes docker
            else
                docker_status=$?
                [[ $docker_status == 3 ]] || return 0
                backend=systemd
            fi
        else
            prepare_docker
        fi
    fi
    if [[ $backend == docker ]]; then
        installed=$docker_installed
        NODE_DIR=$DOCKER_DIR
        SIDECAR_BIN=$NODE_DIR/v2scar_alpine
        reinstall=$docker_reinstall
    else
        command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] || die '此选项需要运行中的 systemd。'
        installed=$systemd_installed
        NODE_DIR=$INSTALL_DIR
        SIDECAR_BIN=$NODE_DIR/v2scar
        reinstall=$systemd_reinstall
    fi
    if [[ $reinstall == 1 ]]; then
        warn "$backend 节点的安装文件缺失（${NODE_DIR}）。"
        if ! read -rp "是否重新安装 $backend 节点？[y/N] " choice || [[ $choice != [yY] ]]; then
            progress '已取消重新安装。'
            return 0
        fi
        install_node
        return
    fi
    if [[ $installed == 0 ]]; then
        [[ -z $action || $action == install ]] || die '没有检测到此部署。'
        install_node
        return
    fi
    case "$action" in
        install) die '节点已安装，可使用 update 更新。' ;;
        update) update_node; return ;;
        restart) restart_installed; return ;;
    esac
    printf 'MCP %s 节点\n' "$backend"
    printf '%s\n' ' 1  更新节点' ' 2  启动或重启' ' 3  停止' ' 4  查看日志' ' 9  更换端口' '88  卸载'
    read -rp '请选择：' choice
    case "$choice" in
        1) update_node ;;
        2) restart_installed ;;
        3) if [[ $backend == docker ]]; then docker stop mcpv2; else systemctl stop v2scar.service v2ray.service; fi ;;
        4) if [[ $backend == docker ]]; then docker logs --tail=100 mcpv2; else journalctl -u v2scar.service -u v2ray.service -n 80 --no-pager; fi ;;
        9) refresh_port ;;
        88)
            if [[ $backend == systemd ]]; then
                remove_node
            elif [[ -f $DOCKER_DIR/compose.mcp.yml ]]; then
                compose down
                rm -f -- "$DOCKER_DIR/compose.mcp.yml"
            else
                docker rm -f mcpv2
            fi ;;
        *) die '选项无效。' ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
