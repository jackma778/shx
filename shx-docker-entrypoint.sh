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
