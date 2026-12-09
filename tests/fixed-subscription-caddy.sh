#!/usr/bin/env bash
set -euo pipefail
source <(sed '/^command_name=/,$d' manager.sh)

test_dir=$(mktemp -d)
server_pid=''
finish_test() {
    local status=$?
    if [[ -n $server_pid ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    if (( status != 0 )) && [[ -r $test_dir/caddy.log ]]; then
        cat "$test_dir/caddy.log" >&2
    fi
    if [[ -s $test_dir/core.pid ]]; then kill "$(cat "$test_dir/core.pid")" 2>/dev/null || true; fi
    if (( status != 0 )); then tail -20 "$test_dir/core.log" >&2 || true; fi
    rm -rf -- "$test_dir"
    return "$status"
}
trap finish_test EXIT

domain=node.example
loopback=127.0.0.1
secondary=198.51.100.2
prefix=/profiles/five
ip link set lo up
ip address add "$secondary/32" dev lo
# 以下位址僅存在於本次測試的私有網路命名空間。
for v4 in 1.1.1.1 1.0.0.1 1.0.0.2; do ip address add "$v4/32" dev lo; done

caddyfile="$test_dir/Caddyfile"
scratch="$test_dir/scratch"
profiles="$test_dir/published"
export XDG_DATA_HOME="$test_dir/data" XDG_CONFIG_HOME="$test_dir/config"
export CURL_CA_BUNDLE="$test_dir/tls.crt"
mkdir -p "$scratch"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" \
    -keyout "$test_dir/tls.key" -out "$CURL_CA_BUNDLE" >"$test_dir/openssl.log" 2>&1

cat >"$caddyfile" <<CADDY
{
    auto_https disable_redirects
    admin 127.0.0.1:2019
}
$domain:8443 {
    bind 127.0.0.1
    tls "$CURL_CA_BUNDLE" "$test_dir/tls.key"
    respond "subscription fixture"
}
CADDY
# 在暫存目錄執行正式的節點與訂閱產生流程，僅替代服務管理及主機層操作。
source lib/ui.sh
source lib/firewall.sh
fw_dir="$test_dir/firewall"
fw_mode=manual
template="$PWD/client-template.json"
units="$test_dir/units"
mkdir "$units"
cfg() { printf '%s/node/config.json' "$test_dir"; }
preflight() { cert="$CURL_CA_BUNDLE"; }
if [[ ${1:-} == --migrate ]]; then
    # 預建測試 CA，目標網域必須等到嚮導掛上站點後才可簽發。
    cat >"$caddyfile" <<'CADDY'
{
    auto_https disable_redirects
    skip_install_trust
    admin 127.0.0.1:2019
}
:80 {
    respond "ready"
}
ca-init.localhost:9443 {
    bind 127.0.0.1
    tls internal
    respond "fixture CA"
}
CADDY
fi
core=$(command -v sing-box)
check() { jq -e 'type == "object"' "$1" >/dev/null; }
show_qr() { print_link "$1"; }
# 隔離的網路命名空間沒有 systemd。使用真實的 sing-box，僅代管行程生命週期。
systemctl() {
    case "$1" in
        reload) caddy reload --config "$caddyfile" --adapter caddyfile ;;
        show)
            if [[ $2 == -p && $3 == ActiveState ]]; then
                if [[ -s $test_dir/core.pid ]] && kill -0 "$(cat "$test_dir/core.pid")" 2>/dev/null; then echo active; else echo inactive; fi
            else cat "$test_dir/core.pid"; fi ;;
        is-active) kill -0 "$(cat "$test_dir/core.pid")" ;;
        restart|start)
            if [[ -s $test_dir/core.pid ]]; then
                local old attempt
                old=$(cat "$test_dir/core.pid")
                kill "$old" || return 1
                for ((attempt=0; attempt<100; attempt++)); do
                    [[ -e /proc/$old/exe ]] || break
                    sleep .05
                done
            fi
            "$core" run -c "$(cfg "$five")" >>"$test_dir/core.log" 2>&1 </dev/null &
            echo "$!" >"$test_dir/core.pid" ;;
    esac
}
export XDG_CONFIG_HOME="$test_dir/settings"
mkdir -p "$XDG_CONFIG_HOME/jc"
printf '%s\n' '測試: "A" #1' >"$XDG_CONFIG_HOME/jc/region"
if [[ ${1:-} == --migrate ]]; then
    (dpkg-query() { :; }; reality_target_ready() { :; }
     five_deploy - 1.1.1.1 4443,20002,20003,20004,20005 74b37110-8fe0-49da-b684-c5399f908e61 \
        www.example.org ws.example.org,hy.example.org,tuic.example.org,any.example.org) >/dev/null
else
    (five_deploy "$domain" 1.1.1.1 4443,20002,20003,20004,20005 74b37110-8fe0-49da-b684-c5399f908e61) >/dev/null
fi
# The fixture runs as root. An extracted Caddy package has no installed
# service account, so its published files use group root in this case.
if ! getent group caddy >/dev/null; then
    profile_dir() { mkdir -p -m 750 -- "$1"; }
    chgrp() {
        if [[ $1 == caddy ]]; then shift; command chgrp root "$@"
        else command chgrp "$@"; fi
    }
fi

request() {
    local address=$1 path=$2
    shift 2
    curl --noproxy '*' -sS --connect-timeout 1 --max-time 4 \
        --resolve "$domain:8443:$address" "$@" "https://$domain:8443$path"
}

caddy run --config "$caddyfile" --adapter caddyfile >"$test_dir/caddy.log" 2>&1 &
server_pid=$!
if [[ ${1:-} == --migrate ]]; then
    source tests/domain-migration.sh
    exit
fi
for ((attempt=0; attempt<40; attempt++)); do
    if request "$loopback" / -f >/dev/null 2>&1; then break; fi
    kill -0 "$server_pid"
    sleep 0.2
done
request "$loopback" / -f >/dev/null
if request "$secondary" / >/dev/null 2>&1; then
    echo 'The Caddy listener was reachable on the secondary address before activation' >&2
    exit 1
fi

password=$(openssl rand -hex 16)
auth_checks() {
    local address=$1 ext code
    for ext in sub json; do
        code=$(request "$address" "$prefix/all.$ext" -o /dev/null -w '%{http_code}')
        [[ $code == 401 ]]
        code=$(request "$address" "$prefix/all.$ext" -u 'lax:wrong' -o /dev/null -w '%{http_code}')
        [[ $code == 401 ]]
        code=$(request "$address" "$prefix/all.$ext" -u "lax:$password" -o "$test_dir/download" -w '%{http_code}')
        [[ $code == 200 ]]
        cmp "$test_dir/download" "$test_dir/node/profiles/all.$ext"
    done
}

five_share --publish <<<"$password"$'\n'"$password" >"$test_dir/legacy"
auth_checks "$loopback"
grep -Fq "https://$domain:4443$prefix/all.sub" "$test_dir/legacy"

# Force a post-reload failure to exercise the reverse listener migration.
cp "$caddyfile" "$test_dir/loopback.Caddyfile"
old_batch=$(stat -c %i "$profiles/five")
if (
    trap cleanup EXIT
    fw_commit() { return 1; }
    fw_rollback() { :; }
    five_share --publish --fixed
) >"$test_dir/rollback"; then
    echo 'An unsuccessful firewall commit did not fail the publication' >&2
    exit 1
fi
cmp "$test_dir/loopback.Caddyfile" "$caddyfile"
[[ $(stat -c %i "$profiles/five") == "$old_batch" ]]
auth_checks "$loopback"
if request "$secondary" / >/dev/null 2>&1; then
    echo 'The fixed listener remained reachable after rollback' >&2
    cat "$test_dir/rollback" >&2
    exit 1
fi
mkdir -p "$scratch"

five_share --publish --fixed >"$test_dir/fixed"
grep -Fq "https://$domain:8443$prefix/all.sub" "$test_dir/fixed"
grep -Fq "https://$domain:4443$prefix/all.sub" "$test_dir/fixed"
auth_checks "$loopback"
auth_checks "$secondary"

yaml_url="$prefix/all.yaml"
grep -Fq "https://$domain:8443$yaml_url" "$test_dir/fixed"
for creds in '' 'lax:wrong'; do
    args=()
    if [[ -n $creds ]]; then args=(-u "$creds"); fi
    [[ $(request "$secondary" "$yaml_url" "${args[@]}" -o /dev/null -w '%{http_code}') == 401 ]]
done
expected_host=1.1.1.1
expected_reality_port=4443
verify_yaml() {
    local path=${1:-$yaml_url} host=${2:-$expected_host} address=${3:-$secondary}
    request "$address" "$path" -f -u "lax:$password" -o "$test_dir/nodes.yaml"
    python3 - "$test_dir/nodes.yaml" "$test_dir/node/profiles/all.json" "$host" "$expected_reality_port" <<'PY'
import json
import sys
import yaml

with open(sys.argv[1]) as f:
    doc = yaml.safe_load(f)
with open(sys.argv[2]) as f:
    nodes = [n for n in json.load(f)["outbounds"] if "server_port" in n]
proxies = doc["proxies"]
assert len(proxies) == len(nodes) == 5
names = [n["tag"] for n in nodes]
manual, automatic = doc["proxy-groups"]
assert manual == {"name": "SingDeck", "type": "select", "proxies": names + ["自動選擇"]}
assert automatic == {"name": "自動選擇", "type": "url-test", "proxies": names,
                     "url": "https://www.gstatic.com/generate_204", "interval": 300, "tolerance": 50}
assert doc["rules"] == ["MATCH,SingDeck"]
by_name = {p["name"]: p for p in proxies}
assert by_name[manual["proxies"][0]]["type"] == "vless"
expected_ports = {"vless": int(sys.argv[4]), "vmess": 20002, "hysteria2": 20003, "tuic": 20004, "anytls": 20005}
for members in (manual["proxies"][:-1], automatic["proxies"]):
    resolved = [by_name[name] for name in members]
    assert {p["type"]: p["port"] for p in resolved} == expected_ports
    assert all(p["server"] == sys.argv[3] for p in resolved)
for p, n in zip(proxies, nodes):
    assert (p["name"], p["type"], p["port"]) == (n["tag"], n["type"], n["server_port"])
    assert p["skip-cert-verify"] is False
    assert p.get("sni", p.get("servername")) == n["tls"]["server_name"]
    for key in ("password", "uuid"):
        assert p.get(key) == n.get(key)
assert proxies[0]["reality-opts"] == {"public-key": nodes[0]["tls"]["reality"]["public_key"],
                                      "short-id": nodes[0]["tls"]["reality"]["short_id"]}
assert proxies[1]["ws-opts"]["path"] == nodes[1]["transport"]["path"]
assert proxies[3]["alpn"] == ["h3"]
PY
    mihomo -t -d "$test_dir" -f "$test_dir/nodes.yaml"
}

verify_yaml
[[ $(stat -c %a "$profiles/five/all.yaml") == 640 ]]
v6=2606:4700::101
ip -6 address add "$v6/128" dev lo nodad
if dual_listeners_ready "$(cfg "$five")" 2>/dev/null; then exit 1; fi
enable_dual_profiles "$v6" <<<n
[[ ! -e $profiles/five/ipv4.yaml && ! -e $profiles/five/ipv6.yaml ]]
enable_dual_profiles "$v6" <<<y
dual_listeners_ready "$(cfg "$five")"
verify_dual() {
    verify_yaml "$prefix/ipv4.yaml" "$expected_host" "$expected_host"
    verify_yaml "$prefix/ipv6.yaml" "$v6" "[$v6]"
}
for family in 4 6; do
    for address in "$secondary" "[$v6]"; do
        [[ $(request "$address" "$prefix/ipv$family.yaml" -o /dev/null -w '%{http_code}') == 401 ]]
        [[ $(request "$address" "$prefix/ipv$family.yaml" -u lax:wrong -o /dev/null -w '%{http_code}') == 401 ]]
    done
done
verify_dual
change_five_port reality 5443
expected_reality_port=5443
verify_dual
verify_yaml
change_five_address 1.0.0.1 <<<y
expected_host=1.0.0.1
verify_dual
v6=2606:4700::102
ip -6 address add "$v6/128" dev lo nodad
change_five_address "$v6" <<<y
verify_dual
verify_yaml
# 第二份 YAML 寫入失敗時，兩個固定網址及原本的 all.yaml 必須維持原批次。
if (
    scratch=$(mktemp -d "$test_dir/failed-family.XXXXXX")
    trap cleanup EXIT
    eval "$(declare -f render_mihomo | sed '1s/render_mihomo/render_original/')"
    render_mihomo() {
        if [[ ${2:-} == *:* ]]; then touch "$test_dir/failed-second-family"; return 1; fi
        render_original "$@"
    }
    change_five_address 1.0.0.2 <<<y
); then exit 1; fi
[[ -e $test_dir/failed-second-family ]]
verify_dual
verify_yaml
cp "$test_dir/nodes.yaml" "$test_dir/last-good"
if (
    scratch=$(mktemp -d "$test_dir/failed.XXXXXX")
    trap cleanup EXIT
    render_mihomo() { return 1; }
    change_five_port hy2 20443
); then exit 1; fi
verify_yaml
cmp "$test_dir/last-good" "$test_dir/nodes.yaml"
five_share --publish >"$test_dir/refreshed"
grep -Fq "https://$domain:8443$yaml_url" "$test_dir/refreshed"
auth_checks "$secondary"
echo 'Authenticated Mihomo profile passed actual client parsing, port/address refresh and rollback'

# 逐一走實際輪替入口；每次都從同一個 HTTPS 網址重抓已發布的檔案。
rotate() (
    scratch=$(mktemp -d "$test_dir/rotate.XXXXXX")
    trap cleanup EXIT
    rotate_five_credentials "$1"
)

active_hashes() { sha256sum "$test_dir/node/config.json" "$test_dir/node/profiles/"* "$profiles/five/"*; }
before=$(active_hashes)
rotate uuid <<< '' >"$test_dir/cancel" 2>&1
[[ $(active_hashes) == "$before" ]]
[[ $(sed -n 's/^  · //p' "$test_dir/cancel" | paste -sd '|') == 'VLESS-REALITY|VMess WS|TUIC' ]]
grep -Fq '確認輪替？' "$test_dir/cancel"
for scope in uuid hy2 tuic anytls all; do
    previous=$(mktemp -d "$test_dir/previous.XXXXXX")
    cp -a "$test_dir/node/config.json" "$test_dir/node/profiles" "$previous/"
    rotate "$scope" <<< Y >"$test_dir/rotation.log" 2>&1
    python3 tests/check-rotated-profiles.py "$previous" "$test_dir/node" "$scope"
    for label in "${kinds[@]}" all; do
        for ext in json sub; do
            request "$secondary" "$prefix/$label.$ext" -f -u "lax:$password" | cmp - "$test_dir/node/profiles/$label.$ext"
        done
    done
    verify_dual
    verify_yaml
    [[ ! -e $test_dir/node/credential-rotation.pending ]]
done
before=$(active_hashes)
for failure in restart yaml after-exchange; do
    if (
        case "$failure" in
            restart)
                cp "$test_dir/node/config.json" "$test_dir/original-server"
                restart_managed() { cmp -s "$test_dir/original-server" "$test_dir/node/config.json"; } ;;
            yaml) render_mihomo() { return 1; } ;;
            after-exchange)
                # 第一次提交失敗，讓回復程序正常完成其提交點。
                eval "$(declare -f close_rotation | sed '1s/close_rotation/finish_original/')"
                close_rotation() {
                    if [[ -e $test_dir/commit-failed ]]; then finish_original "$@"
                    else touch "$test_dir/commit-failed"; return 1; fi
                } ;;
        esac
        rotate all <<< Y
    ) >"$test_dir/rollback-rotation.log" 2>&1; then exit 1; fi
    grep -Fq '已回退到輪替前' "$test_dir/rollback-rotation.log"
    [[ $(active_hashes) == "$before" && ! -e $test_dir/node/credential-rotation.pending ]]
    verify_yaml
done
# SIGKILL 無法執行 EXIT trap；下一次持鎖操作仍要能用持久化記錄修復兩邊。
if (
    close_rotation() { kill -KILL "$BASHPID"; }
    rotate all <<< Y
) >"$test_dir/interrupted.log" 2>&1; then exit 1; fi
pending="$test_dir/node/credential-rotation.pending"
[[ -d $pending && $(active_hashes) != "$before" ]]
if (restart_managed() { return 1; }; recover_rotation "$pending"); then exit 1; fi
[[ -s $pending/paths ]]
recover_rotation "$pending"
[[ $(active_hashes) == "$before" && ! -e $pending ]]
verify_yaml
echo 'Credential scopes, HTTPS refresh and rollback before/after publication passed'

# 以真實 TLS、Basic Auth、sing-box 與核心 socket 診斷走訪完整健檢。
anonymous=$(five_health)
grep -Fq '帳密下載尚未驗證' <<<"$anonymous"
wrong=$(five_health --login <<< 'wrong')
[[ $(grep -c '帳密遭拒' <<<"$wrong") == 3 ]]
report=$(five_health --login <<< "$password")
[[ $(grep -c '服務已監聽' <<<"$report") == 5 ]]
[[ $(grep -c '帳密下載成功（200）且內容一致' <<<"$report") == 3 ]]
grep -Fq 'Mihomo IPv4：五節點與群組內容一致' <<<"$report"
grep -Fq 'Mihomo IPv6：五節點與群組內容一致' <<<"$report"
grep -Fq 'TLS 憑證：即將到期' <<<"$report"
grep -Fq '待外部驗證' <<<"$report"
[[ $report != *"$domain"* && $report != *"$password"* && $report != *"$v6"* && $report != *'://'* ]]
printf '\n# stale\n' >>"$profiles/five/ipv6.yaml"
report=$(five_health)
grep -Fq 'Mihomo IPv6：檔案缺漏、位址或內容異常' <<<"$report"
grep -Fq 'Mihomo IPv4：五節點與群組內容一致' <<<"$report"
mv "$profiles/five/ipv6.yaml" "$test_dir/missing.yaml"
report=$(five_health)
grep -Fq 'HTTPS IPv6：匿名已拒絕，但發布檔案缺漏或為空' <<<"$report"
mv "$test_dir/missing.yaml" "$profiles/five/ipv6.yaml"
# 在隔離測試站點移除認證，確認健檢會辨識匿名 200，且不回顯內容。
cp "$caddyfile" "$test_dir/authenticated.Caddyfile"
sed -i '/^[[:space:]]*basic_auth {/,+2d; /^[[:space:]]*basicauth {/,+2d' "$caddyfile"
systemctl reload caddy
report=$(five_health)
[[ $(grep -c '匿名請求未收到 Basic 認證挑戰' <<<"$report") == 3 && $report != *'vless://'* ]]
cp "$test_dir/authenticated.Caddyfile" "$caddyfile"
systemctl reload caddy
old_pid=$(cat "$test_dir/core.pid")
kill "$old_pid"
for ((attempt=0; attempt<100; attempt++)); do
    [[ -e /proc/$old_pid/exe ]] || break
    sleep .05
done
[[ ! -e /proc/$old_pid/exe ]]
rm "$test_dir/core.pid"
rc=0
report=$(five_health) || rc=$?
[[ $rc == 3 && $(grep -c '：未監聽' <<<"$report") == 5 ]]
five_control start
report=$(five_health)
[[ $(grep -c '服務已監聽' <<<"$report") == 5 ]]
(
    # 模擬 TCP 埠被其他 PID 佔用，保留其餘四個真實 socket。
    ss() {
        if [[ $* == *"sport = :5443"* ]]; then echo 'LISTEN 0 10 *:5443 *:* users:(("foreign",pid=9999999,fd=9))'
        else command ss "$@"; fi
    }
    report=$(five_health)
    grep -Fq 'VLESS-REALITY TCP：未找到屬於此服務的監聽' <<<"$report"
    [[ $(grep -c '服務已監聽' <<<"$report") == 4 && $report != *foreign* ]]
)
echo 'Deployment health: TLS, auth challenges, authenticated content, five sockets, stopped/start and stale IPv6 passed'
