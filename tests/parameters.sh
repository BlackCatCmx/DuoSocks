#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
source <(sed '$d' install.sh)
mkdir -p temp
STATE=$(mktemp -d "$PWD/temp/parameters.XXXXXX")
TMP_DIR=$STATE

reject() {
    if ("$@") >/dev/null 2>&1; then
        printf 'Expected rejection: %s\n' "$1" >&2
        exit 1
    fi
}

parse_ports '41350:41360'
[[ $DIRECT_PORT == 41350 && $WARP_PORT == 41360 ]]
for ports in '41350' '41350:41350' '0:41360' '41350:65536' 'a:41360' '1:2:3'; do
    reject parse_ports "$ports"
done

parse_auth 'user:password:with:colons'
[[ $USERNAME == user && $PASSWORD == password:with:colons ]]
parse_auth "user name:p a'ss\"word\\:tail"
expected_user=$USERNAME
expected_password=$PASSWORD
printf '%s\n' '# DuoSocks' 41350 "$USERNAME" "$PASSWORD" > "$STATE/direct.conf"
load_config direct
[[ $USERNAME == "$expected_user" && $PASSWORD == "$expected_password" ]]
for auth in 'missing-colon' ':password' 'user:' $'user:line\nbreak' $'user:tab\tvalue'; do
    reject parse_auth "$auth"
done
reject parse_auth "user:$(printf '%0256d' 0)"

encoded=$(printf '%s' 'user:password:tail' | base64 | tr -d '\n')
decode_auth "$encoded"
parse_auth "$AUTH"
[[ $USERNAME == user && $PASSWORD == password:tail ]]
reject decode_auth 'invalid!'
reject decode_auth "$(printf 'user:pass\000word' | base64 | tr -d '\n')"
reject decode_auth "$(printf 'user:pass\n' | base64 | tr -d '\n')"
[[ $(curl_quote 'a"b\c') == 'a\"b\\c' ]]

printf 'Parameter, credential round-trip and Base64 tests passed\n'
