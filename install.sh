#!/bin/sh
# DuoSocks
set -eu
umask 077

STATE=/etc/duosocks
MANAGER=/usr/local/bin/ds
RELAY=/usr/local/bin/ds-relay
RELEASE=https://github.com/BlackCatCmx/DuoSocks/releases/latest/download
WG_IFACE=ds-warp
WG_PORT=49174
WG_TABLE=41360
WG_PRIORITY=4136
WG_ENDPOINT=162.159.192.1:4500
API=https://api.cloudflareclient.com/v0a2158/reg
TMP_DIR=

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*"; }

usage() {
    cat <<'EOF'
安装：
  sh install.sh '41350:41360' '用户名:密码'
  sh install.sh '41350:41360' --auth-b64 '用户名:密码的Base64'

管理：
  ds                         打开菜单
  ds test                    测试两个 localhost 出口
  ds restart direct|warp     重启一个入口
  ds reinstall direct|warp   重装一个入口，保留配置和 WARP 账号

端口顺序：直连:WARP。两个入口共用初始鉴权，用户名不能含冒号。
用户名和密码各为 1～255 字节，不支持控制字符。
当前支持 Alpine/OpenRC、amd64/arm64、TCP SOCKS5，WARP 为 IPv4 出站。
EOF
}

require_host() {
    [ "$(id -u)" -eq 0 ] || die '请使用 root 运行'
    [ -r /etc/alpine-release ] || die '当前安装器支持 Alpine Linux'
    command -v rc-service >/dev/null 2>&1 || die '缺少 OpenRC'
    command -v supervise-daemon >/dev/null 2>&1 || die '缺少 OpenRC supervise-daemon'
    case "$(uname -m)" in
        x86_64) ARCH=amd64 ;;
        aarch64) ARCH=arm64 ;;
        *) die '当前提供 amd64 和 arm64 构建' ;;
    esac
}

cleanup() {
    [ -n "$TMP_DIR" ] || return 0
    rm -f -- "$TMP_DIR/relay" "$TMP_DIR/license" "$TMP_DIR/request" \
        "$TMP_DIR/config" "$TMP_DIR/curl.conf" "$TMP_DIR/decoded" \
        "$TMP_DIR/printable" "$TMP_DIR/private.key" "$TMP_DIR/register.json" \
        "$TMP_DIR/account.json" "$TMP_DIR/activated.json" "$TMP_DIR/wg.conf" \
        "$TMP_DIR/service" "$TMP_DIR/manager"
    rmdir -- "$TMP_DIR"
}

init_temp() {
    [ -n "$TMP_DIR" ] && return 0
    mkdir -p "$STATE/temp"
    TMP_DIR=$(mktemp -d "$STATE/temp/install.XXXXXX")
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

validate_port() {
    case "$1" in ''|*[!0-9]*) die "无效端口：$1" ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || die "端口超出范围：$1"
}

parse_ports() {
    case "$1" in *:*) ;; *) die '端口格式应为 直连端口:WARP端口' ;; esac
    DIRECT_PORT=${1%%:*}
    WARP_PORT=${1#*:}
    validate_port "$DIRECT_PORT"
    validate_port "$WARP_PORT"
    [ "$DIRECT_PORT" -ne "$WARP_PORT" ] || die '两个端口不能相同'
}

parse_auth() {
    case "$1" in *:*) ;; *) die '鉴权格式应为 用户名:密码' ;; esac
    USERNAME=${1%%:*}
    PASSWORD=${1#*:}
    for credential in "$USERNAME" "$PASSWORD"; do
        size=$(printf '%s' "$credential" | wc -c)
        [ "$size" -ge 1 ] && [ "$size" -le 255 ] || die '用户名和密码各为 1～255 字节'
        case "$credential" in *'
'*) die '鉴权不支持控制字符' ;; esac
        if printf '%s' "$credential" | LC_ALL=C grep -q '[[:cntrl:]]'; then
            die '鉴权不支持控制字符'
        fi
    done
}

decode_auth() {
    init_temp
    printf '%s' "$1" | base64 -d > "$TMP_DIR/decoded" || die 'Base64 解码失败'
    LC_ALL=C tr -d '\000-\037\177' < "$TMP_DIR/decoded" > "$TMP_DIR/printable"
    cmp -s "$TMP_DIR/decoded" "$TMP_DIR/printable" || die '鉴权不支持控制字符'
    AUTH=$(cat "$TMP_DIR/decoded")
}

service_name() {
    case "$1" in direct|warp) printf 'duosocks-%s\n' "$1" ;; *) die '入口应为 direct 或 warp' ;; esac
}

load_config() {
    config_file=$STATE/$1.conf
    [ -f "$config_file" ] || die "$1 尚未完成配置，请重新执行安装命令"
    {
        IFS= read -r marker
        IFS= read -r PORT
        IFS= read -r USERNAME
        IFS= read -r PASSWORD
    } < "$config_file"
    [ "$marker" = '# DuoSocks' ] || die "拒绝读取未知配置：$config_file"
    validate_port "$PORT"
    parse_auth "$USERNAME:$PASSWORD"
}

load_request() {
    {
        IFS= read -r marker
        IFS= read -r DIRECT_PORT
        IFS= read -r WARP_PORT
        IFS= read -r USERNAME
        IFS= read -r PASSWORD
    } < "$2"
    [ "$marker" = '# DuoSocks' ] || die '无效安装请求'
    parse_ports "$DIRECT_PORT:$WARP_PORT"
    parse_auth "$USERNAME:$PASSWORD"
    case "$1" in direct) PORT=$DIRECT_PORT ;; warp) PORT=$WARP_PORT ;; esac
}

port_busy() {
    netstat -ltn 2>/dev/null | awk -v port="$1" '
        $6 == "LISTEN" && $4 ~ (":" (port + 0) "$") { found=1 }
        END { exit !found }'
}

check_port() {
    if ! port_busy "$PORT"; then return 0; fi
    old_port=
    if [ -f "$STATE/$KIND.conf" ]; then old_port=$(sed -n '2p' "$STATE/$KIND.conf"); fi
    if [ "$old_port" = "$PORT" ] && [ -f "/etc/init.d/$SERVICE" ] && \
        grep -q '^# DuoSocks$' "/etc/init.d/$SERVICE" && \
        rc-service "$SERVICE" status >/dev/null 2>&1; then
        return 0
    fi
    netstat -ltnp 2>/dev/null | awk -v port="$PORT" '$6 == "LISTEN" && $4 ~ (":" (port + 0) "$")'
    die "$KIND 端口 $PORT 已被其他服务占用，请修改端口后重新安装"
}

ensure_https() {
    packages=
    command -v curl >/dev/null 2>&1 || packages="$packages curl"
    [ -r /etc/ssl/certs/ca-certificates.crt ] || packages="$packages ca-certificates"
    if [ -n "$packages" ]; then apk add --no-cache $packages; fi
}

download() {
    curl -q --fail --location --show-error --silent --retry 2 --retry-delay 2 \
        --connect-timeout 8 --max-time 60 "$1" -o "$2"
}

install_relay() {
    info "下载 $ARCH 静态代理程序……"
    download "$RELEASE/ds-relay-linux-$ARCH" "$TMP_DIR/relay"
    download "$RELEASE/MICROSOCKS-LICENSE" "$TMP_DIR/license"
    [ -s "$TMP_DIR/relay" ] || die '下载的代理程序为空'
    chmod 755 "$TMP_DIR/relay"
    mv -f "$TMP_DIR/relay" "$RELAY"
    mv -f "$TMP_DIR/license" "$STATE/MICROSOCKS-LICENSE"
}

register_warp() {
    mkdir -p "$STATE/warp"
    if [ ! -s "$STATE/warp/account.json" ]; then
        info '向 Cloudflare 注册 WARP 设备……'
        wg genkey > "$TMP_DIR/private.key"
        public_key=$(wg pubkey < "$TMP_DIR/private.key")
        install_id=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c 1-22)
        fcm_token="$install_id:APA91b$(head -c 110 /dev/urandom | base64 | tr -d '\n')"
        jq -n --arg key "$public_key" --arg id "$install_id" --arg fcm "$fcm_token" \
            --arg tos "$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')" \
            '{key:$key,install_id:$id,fcm_token:$fcm,tos:$tos,model:"PC",serial_number:$id,locale:"en_US"}' \
            > "$TMP_DIR/register.json"
        curl -q --fail --show-error --silent --connect-timeout 8 --max-time 30 \
            -A 'okhttp/3.12.1' -H 'CF-Client-Version: a-6.10-2158' \
            -H 'Content-Type: application/json' --data-binary @"$TMP_DIR/register.json" \
            "$API" -o "$TMP_DIR/account.json"
        jq -e '.id and .token and .config.peers[0].public_key' "$TMP_DIR/account.json" >/dev/null
        mv "$TMP_DIR/private.key" "$STATE/warp/private.key"
        mv "$TMP_DIR/account.json" "$STATE/warp/account.json"
    fi
    if ! jq -e '.warp_enabled == true' "$STATE/warp/account.json" >/dev/null; then
        device_id=$(jq -er '.id' "$STATE/warp/account.json")
        token=$(jq -er '.token' "$STATE/warp/account.json")
        printf 'header = "Authorization: Bearer %s"\n' "$token" > "$TMP_DIR/curl.conf"
        curl -q --config "$TMP_DIR/curl.conf" --fail --show-error --silent \
            --connect-timeout 8 --max-time 30 -X PATCH -A 'okhttp/3.12.1' \
            -H 'CF-Client-Version: a-6.10-2158' -H 'Content-Type: application/json' \
            --data-binary '{"warp_enabled":true}' "$API/$device_id" -o "$TMP_DIR/activated.json"
        jq -e '.warp_enabled == true and .config.interface.addresses.v4 and .config.peers[0].public_key' \
            "$TMP_DIR/activated.json" >/dev/null
        mv "$TMP_DIR/activated.json" "$STATE/warp/account.json"
    fi
    [ -s "$STATE/warp/private.key" ] || die 'WARP 私钥缺失，账号无法使用'
}

prepare_warp() {
    packages=
    command -v wg >/dev/null 2>&1 || packages="$packages wireguard-tools-wg"
    command -v jq >/dev/null 2>&1 || packages="$packages jq"
    if ! ip -V 2>/dev/null | grep -q iproute2; then packages="$packages iproute2-minimal"; fi
    if [ -n "$packages" ]; then apk add --no-cache $packages; fi
    register_warp
    peer_key=$(jq -er '.config.peers[0].public_key' "$STATE/warp/account.json")
    {
        printf '[Interface]\nPrivateKey = %s\nListenPort = %s\n' "$(cat "$STATE/warp/private.key")" "$WG_PORT"
        printf '[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0\n' "$peer_key"
        printf 'Endpoint = %s\nPersistentKeepalive = 25\n' "$WG_ENDPOINT"
    } > "$TMP_DIR/wg.conf"
}

warp_address() {
    jq -er '.config.interface.addresses.v4' "$STATE/warp/account.json"
}

network_up() {
    address=$(warp_address)
    ip link add name "$WG_IFACE" type wireguard
    wg setconf "$WG_IFACE" "$STATE/warp/wg.conf"
    ip address add "$address/32" dev "$WG_IFACE"
    ip link set dev "$WG_IFACE" mtu 1280 up
    ip route add table "$WG_TABLE" default dev "$WG_IFACE"
    ip rule add priority "$WG_PRIORITY" from "$address/32" lookup "$WG_TABLE"
}

network_down() {
    address=$(warp_address)
    if ip rule show | grep -q "^$WG_PRIORITY:.*from $address .*lookup $WG_TABLE"; then
        ip rule del priority "$WG_PRIORITY" from "$address/32" lookup "$WG_TABLE"
    fi
    if ip link show dev "$WG_IFACE" >/dev/null 2>&1; then ip link delete dev "$WG_IFACE"; fi
}

write_service() {
    cat > "$TMP_DIR/service" <<EOF
#!/sbin/openrc-run
# DuoSocks
description="DuoSocks $KIND SOCKS5"
command="$MANAGER"
command_args="_serve $KIND"
supervisor=supervise-daemon
pidfile="/run/$SERVICE.pid"
respawn_delay=3
respawn_max=0

depend() {
    need net
}
EOF
    if [ "$KIND" = warp ]; then
        cat >> "$TMP_DIR/service" <<'EOF'

start_pre() {
    /usr/local/bin/ds _network up
}

stop_post() {
    /usr/local/bin/ds _network down
}
EOF
    fi
    chmod 755 "$TMP_DIR/service"
    mv -f "$TMP_DIR/service" "/etc/init.d/$SERVICE"
}

install_one() {
    KIND=$1
    SERVICE=$(service_name "$KIND")
    require_host
    init_temp
    if [ "$#" -eq 2 ]; then load_request "$KIND" "$2"; else load_config "$KIND"; fi
    if [ -f "/etc/init.d/$SERVICE" ] && ! grep -q '^# DuoSocks$' "/etc/init.d/$SERVICE"; then
        die "已有同名服务 $SERVICE，拒绝覆盖"
    fi
    check_port
    ensure_https
    install_relay
    if [ "$KIND" = warp ]; then prepare_warp; fi
    printf '%s\n' '# DuoSocks' "$PORT" "$USERNAME" "$PASSWORD" > "$TMP_DIR/config"
    if [ -f "/etc/init.d/$SERVICE" ] && rc-service "$SERVICE" status >/dev/null 2>&1; then
        rc-service "$SERVICE" stop
    elif [ "$KIND" = warp ] && [ -f "$STATE/warp/wg.conf" ]; then
        network_down
    fi
    mv -f "$TMP_DIR/config" "$STATE/$KIND.conf"
    if [ "$KIND" = warp ]; then mv -f "$TMP_DIR/wg.conf" "$STATE/warp/wg.conf"; fi
    write_service
    rc-update add "$SERVICE" default
    rc-service "$SERVICE" start
    waited=0
    until port_busy "$PORT"; do
        [ "$waited" -lt 8 ] || die "$KIND 服务启动超时：端口 $PORT 未监听"
        sleep 1
        waited=$((waited + 1))
    done
    test_proxy "$KIND"
}

curl_quote() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

test_proxy() {
    load_config "$1"
    init_temp
    {
        printf 'proxy = "socks5h://127.0.0.1:%s"\n' "$PORT"
        printf 'proxy-user = "%s:%s"\n' "$(curl_quote "$USERNAME")" "$(curl_quote "$PASSWORD")"
        printf 'noproxy = ""\n'
    } > "$TMP_DIR/curl.conf"
    if trace=$(curl -q --config "$TMP_DIR/curl.conf" --fail --silent --show-error \
        --connect-timeout 8 --max-time 15 https://1.1.1.1/cdn-cgi/trace); then
        exit_ip=$(printf '%s\n' "$trace" | sed -n 's/^ip=//p')
        warp=$(printf '%s\n' "$trace" | sed -n 's/^warp=//p')
        [ -n "$exit_ip" ] || { info "$1 :$PORT 失败：未取得出口 IP"; return 1; }
        if [ "$1" = warp ] && [ "$warp" != on ]; then
            info "warp :$PORT 失败：出口未经过 WARP"
            return 1
        fi
        info "$1 :$PORT 可用，出口 $exit_ip，warp=$warp"
    else
        info "$1 :$PORT 连接失败"
        return 1
    fi
}

test_all() {
    result=0
    for kind in direct warp; do
        if ! "$MANAGER" _test "$kind"; then result=1; fi
    done
    return "$result"
}

serve() {
    load_config "$1"
    set -- "$RELAY" -q -i 0.0.0.0 -p "$PORT" -u "$USERNAME" -P "$PASSWORD"
    if [ "$KIND" = warp ]; then set -- "$@" -b "$(warp_address)"; fi
    exec "$@"
}

install_both() {
    require_host
    parse_ports "$1"
    case "$#:$2" in
        2:*) AUTH=$2 ;;
        3:--auth-b64) decode_auth "$3" ;;
        *) usage; die '安装参数不正确' ;;
    esac
    parse_auth "$AUTH"
    init_temp
    if [ -e "$MANAGER" ] && ! grep -q '^# DuoSocks$' "$MANAGER"; then die '已有其他 ds 命令，拒绝覆盖'; fi
    cp "$0" "$TMP_DIR/manager"
    chmod 755 "$TMP_DIR/manager"
    mv -f "$TMP_DIR/manager" "$MANAGER"
    printf '%s\n' '# DuoSocks' "$DIRECT_PORT" "$WARP_PORT" "$USERNAME" "$PASSWORD" > "$TMP_DIR/request"
    result=0
    for kind in direct warp; do
        if [ ! -f "$STATE/$kind.conf" ]; then
            case "$kind" in direct) port=$DIRECT_PORT ;; warp) port=$WARP_PORT ;; esac
            printf '%s\n' '# DuoSocks' "$port" "$USERNAME" "$PASSWORD" > "$STATE/$kind.conf"
        fi
        if "$MANAGER" _install "$kind" "$TMP_DIR/request"; then
            info "$kind 安装完成"
        else
            info "$kind 安装未通过，请按上方错误处理后重试；另一入口独立运行"
            result=1
        fi
    done
    return "$result"
}

menu() {
    while :; do
        printf '\n1. 测试两个出口\n2. 重启直连入口\n3. 重启 WARP 入口\n4. 重装直连入口\n5. 重装 WARP 入口\n0. 退出\n选择：'
        IFS= read -r choice || return 0
        case "$choice" in
            1) "$MANAGER" test || true ;;
            2) "$MANAGER" restart direct || true ;;
            3) "$MANAGER" restart warp || true ;;
            4) "$MANAGER" reinstall direct || true ;;
            5) "$MANAGER" reinstall warp || true ;;
            0) return 0 ;;
            *) info '请选择 0～5' ;;
        esac
    done
}

main() {
    [ "$#" -gt 0 ] || { require_host; menu; return; }
    case "$1" in
        -h|--help) usage ;;
        test) require_host; test_all ;;
        restart)
            [ "$#" -eq 2 ] || die '用法：ds restart direct|warp'
            require_host
            SERVICE=$(service_name "$2")
            rc-service "$SERVICE" restart
            ;;
        reinstall)
            [ "$#" -eq 2 ] || die '用法：ds reinstall direct|warp'
            install_one "$2"
            ;;
        _install) shift; install_one "$@" ;;
        _test) require_host; test_proxy "$2" ;;
        _serve) KIND=$2; serve "$KIND" ;;
        _network)
            case "$2" in up) network_up ;; down) network_down ;; *) die '无效网络操作' ;; esac
            ;;
        *) [ "$#" -ge 2 ] || { usage; exit 1; }; install_both "$@" ;;
    esac
}

main "$@"
