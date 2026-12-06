#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
source <(sed '$d' install.sh)
mkdir -p temp
require_host() { :; }
init_temp() { TMP_DIR=$STATE; }
ensure_https() { :; }
install_relay() { :; }
prepare_warp() { mkdir -p "$STATE/warp"; : > "$TMP_DIR/wg.conf"; }
write_service() { :; }
rc-update() { :; }
port_busy() { [[ -f "$STATE/listening" ]]; }
test_proxy() {
    : > "$STATE/test-called"
    [[ -f "$STATE/listening" ]]
}

rc-service() {
    [[ $1 == "duosocks-$KIND" && $2 == start ]]
    (sleep 0.1; : > "$STATE/listening") &
    starter_pid=$!
}
for kind in direct warp; do
    STATE=$(mktemp -d "$PWD/temp/startup.XXXXXX")
    TMP_DIR=$STATE
    printf '%s\n' '# DuoSocks' 41350 41360 user password > "$STATE/request"
    install_one "$kind" "$STATE/request"
    wait "$starter_pid"
    [[ -f "$STATE/test-called" ]]
done

STATE=$(mktemp -d "$PWD/temp/startup.XXXXXX")
TMP_DIR=$STATE
printf '%s\n' '# DuoSocks' 41350 41360 user password > "$STATE/request"
rc-service() { [[ $1 == duosocks-direct && $2 == start ]]; }
set +e
(set -e; install_one direct "$STATE/request") > "$STATE/output" 2>&1
result=$?
set -e
[[ $result != 0 && ! -f "$STATE/test-called" ]]
grep -q '服务启动超时' "$STATE/output"

printf 'Delayed listener and startup timeout tests passed\n'
