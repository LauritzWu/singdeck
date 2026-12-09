#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
umask 077

core=/usr/bin/sing-box
caddyfile=/etc/caddy/Caddyfile
units=/etc/systemd/system
profiles=/var/lib/caddy/private-profiles
five=sing-box-jc-five
# Continue managing units installed before the JC rename.
legacy_five=sing-box-lauritz-five
if [[ ! -e /etc/$five && ! -e $units/$five.service ]] &&
   [[ -e /etc/$legacy_five || -e $units/$legacy_five.service ]]; then
    five=$legacy_five
fi
template=$(dirname -- "$0")/client-template.json
kinds=(reality vmess hy2 tuic anytls)
protocols=(tcp tcp udp udp tcp)
node_types=(vless vmess hysteria2 tuic anytls)

accent='' green='' yellow='' red='' reset=''
fail() { printf '%s操作未完成：%s%s\n' "$red" "$*" "$reset" >&2; exit 1; }
cfg() { printf '/etc/%s/config.json' "$1"; }
fetch() { curl -fsSL --retry 2 --connect-timeout 8 --max-time 25 "$@"; }
put() {
    local dest=$1 mode=$2 group=$3 temp
    temp=$(mktemp "$(dirname -- "$dest")/.duo.XXXXXX")
    if cat >"$temp" && chmod "$mode" "$temp" && chgrp "$group" "$temp" && mv -fT -- "$temp" "$dest"; then return 0; fi
    rm -f -- "$temp"
    return 1
}
private_put() { put "$1" 600 root; }
valid_domain() {
    local re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$'
    [[ $# == 1 && ${#1} -le 253 && $1 =~ $re ]] || fail '請輸入有效的小寫域名'
}
valid_ip() {
    local a b c d
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || fail '請輸入公網 IPv4'
    IFS=. read -r a b c d <<<"$1"
    (( a>0 && a<224 && b<=255 && c<=255 && d<=255 && a!=10 && a!=127 &&
       !(a==100 && b>=64 && b<=127) && !(a==169 && b==254) &&
       !(a==172 && b>=16 && b<=31) && !(a==192 && (b==168 || (b==0 && (c==0 || c==2)))) &&
       !(a==198 && (b==18 || b==19 || (b==51 && c==100))) && !(a==203 && b==0 && c==113) )) ||
        fail '請輸入公網 IPv4'
}
valid_node_address() {
    if [[ $1 != *:* ]]; then
        valid_ip "$1"
        return
    fi
    [[ $1 =~ ^[23][[:xdigit:]]{3}:[[:xdigit:]:]+$ ]] ||
        fail '請輸入公網 IPv6（不帶方括號、埠或介面名）'
    ip -6 route get "$1" >/dev/null 2>&1 ||
        fail 'IPv6 地址無效或 VPS 無 IPv6 路由'
}
detect_public_address() {
    local family=$1 host
    [[ $family == 4 || $family == 6 ]] || fail '請選擇 IPv4 或 IPv6'
    host=$(curl --noproxy '*' "-$family" -fsS --connect-timeout 3 --max-time 6 https://ipwho.is/ |
        jq -er 'select(.success == true) | .ip') || fail '公網 IP 檢測失敗，請手動輸入公網地址'
    if [[ $family == 4 && $host == *:* || $family == 6 && $host != *:* ]]; then
        fail '檢測結果的地址型別與所選模式不一致，請手動輸入'
    fi
    valid_node_address "$host"
    printf '%s\n' "$host"
}

site_curl() {
    curl --noproxy '*' --max-time 8 --resolve "$1:8443:127.0.0.1" "${@:3}" "https://$1:8443$2"
}
find_cert() {
    local matches=() item
    for item in "${2:-/var/lib/caddy/.local/share/caddy/certificates}"/*/"$1"/"$1".crt; do
        [[ -f $item && -f ${item%.crt}.key ]] && matches+=("$item")
    done
    (( ${#matches[@]} == 1 )) || fail '需要恰好一組 Caddy 憑證和私鑰'
    cert=${matches[0]}
    openssl x509 -in "$cert" -checkend 0 -noout >/dev/null
}
caddy_quic_listening() {
    local address=$1
    ss -H -lnup '( sport = :8443 )' |
        awk -v address="$address" '
            /"caddy"/ && ($4 == address ||
                (address == ":8443" && $4 ~ /^(\*|0\.0\.0\.0|\[::\]):8443$/)) {
                found = 1
            }
            END {exit !found}
        '
}

release_caddy_quic() {
    local source=$1 address=$2 attempt
    if ! caddy_quic_listening "$address"; then return 0; fi

    # Caddy starts new sockets before closing old ones. Keep TCP and the
    # other site's listeners active while releasing this UDP socket.
    caddy adapt --config "$source" --adapter caddyfile >"$scratch/caddy-current.json" || return 1
    jq -e --arg address "$address" '
        .apps.http.servers |= (
            to_entries |
            if (map(select(.value.listen == [$address])) | length) != 1 then
                error("Unable to identify an isolated subscription listener")
            else
                map(if .value.listen == [$address] then
                    .value.protocols |= ((. // ["h1", "h2", "h3"]) | map(select(. != "h3")))
                else . end) | from_entries
            end
        )
    ' "$scratch/caddy-current.json" >"$scratch/caddy-without-quic.json" || return 1
    caddy reload --config "$scratch/caddy-without-quic.json" || return 1
    for ((attempt=0; attempt<40; attempt++)); do
        if ! caddy_quic_listening "$address"; then return 0; fi
        sleep 0.25
    done
    return 1
}

reload_site() {
    local candidate=$1 backup
    caddy validate --config "$candidate" --adapter caddyfile
    backup="$caddyfile.duo.$(date +%s%N).bak"
    private_put "$backup" <"$caddyfile"
    if [[ -z $site_backup ]]; then site_backup=$backup; fi
    if [[ ${2:-} == fixed-subscription ]]; then
        site_bind_migration=true
        release_caddy_quic "$backup" 127.0.0.1:8443 ||
            fail '無法釋放回環 HTTP/3 監聽，正在恢復原 Caddy 配置'
    fi
    if [[ -n $domain_pending ]]; then touch "$domain_pending/site-changing" || fail '無法記錄 Caddy 切換狀態'; fi
    put "$caddyfile" 644 root <"$candidate"
    systemctl reload caddy || fail 'Caddy 過載失敗，正在恢復原配置'
}
packages() {
    local managed=false with_caddy=true version key=/etc/apt/keyrings/sagernet.asc source=/etc/apt/sources.list.d/sagernet.sources
    local target=(sing-box)
    if [[ ${1:-} == --no-caddy ]]; then with_caddy=false; shift; fi
    if [[ ${1:-} == --restart-managed ]]; then managed=true; shift; fi
    version=${2:-}
    if (( $# )); then
        [[ $# == 2 && $1 == --version && $version =~ ^[0-9][0-9A-Za-z.+:~\-]*$ ]] ||
            fail '請輸入完整 APT 版本號'
        target=(--allow-downgrades "sing-box=$version")
    fi
    [[ ! -e $units/sing-box.service || -x $core ]] || fail '檢測到舊同名服務，請先遷移'
    if $with_caddy && ! command -v caddy >/dev/null; then
        apt-get update
        apt-get install -y ca-certificates curl caddy
    fi
    mkdir -p /etc/apt/keyrings
    if [[ ! -s $key ]]; then
        fetch https://sing-box.app/gpg.key -o "$scratch/sagernet.asc"
        grep -qxF -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "$scratch/sagernet.asc" || fail '軟體源金鑰格式異常'
        put "$key" 644 root <"$scratch/sagernet.asc"
    fi
    if [[ ! -e $source ]]; then
        put "$source" 644 root <<'APT'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Signed-By: /etc/apt/keyrings/sagernet.asc
APT
    fi
    apt-get update
    if $managed && [[ -x $core ]]; then
        upgrade_managed "${target[@]}"
    else
        apt-get install -y "${target[@]}"
    fi
    "$core" version
}

restart_managed() {
    local service=$1 ports
    local listeners=()
    ports=$(jq -er '.inbounds[] | select(.listen_port > 0) |
        "\(.listen_port)/\(if .type == "hysteria2" or .type == "tuic" then "udp" else "tcp" end)"' "$(cfg "$service")") || return 1
    mapfile -t listeners <<<"$ports"
    systemctl "${2:-restart}" "$service" && socket_ready "$service" "${listeners[@]}"
}

upgrade_managed() {
    local installed service
    local saved=()
    installed=$(dpkg-query -W -f='${Version}' sing-box) || fail '未找到已安裝的 sing-box 軟體包'
    dpkg-query -S "$core" >/dev/null || fail '當前核心由其他方式安裝'
    if systemctl is-active --quiet sing-box; then
        fail '檢測到獨立的 sing-box 服務，請先安排其升級'
    fi
    apt-get -s install "$@" >/dev/null || fail '無法安裝目標版本，當前版本仍在執行'
    for service in sing-box-reality sing-box-hy2 "$five" "$legacy_five"; do
        [[ " ${upgrade_running[*]} " != *" $service "* ]] || continue
        if systemctl is-active --quiet "$service"; then
            check "$(cfg "$service")" || fail "$service 當前配置無法透過校驗"
            upgrade_running+=("$service")
        fi
    done

    (cd "$scratch" && apt-get download "sing-box=$installed") ||
        fail '無法下載當前版本作為回退包，已取消切換'
    saved=("$scratch"/sing-box_*.deb)
    [[ ${#saved[@]} == 1 && -f ${saved[0]} &&
        $(dpkg-deb -f "${saved[0]}" Package) == sing-box &&
        $(dpkg-deb -f "${saved[0]}" Version) == "$installed" ]] ||
        fail '回退包校驗失敗，已取消切換'

    upgrade_backup=${saved[0]}
    printf '正在切換 sing-box 版本，執行中的 JC 服務將短暫重啟。\n'
    NEEDRESTART_MODE=l apt-get install -y "$@" || fail '安裝失敗，正在恢復原版本'
    for service in "${upgrade_running[@]}"; do
        check "$(cfg "$service")" || fail "$service 配置校驗失敗，正在恢復原版本"
    done
    for service in "${upgrade_running[@]}"; do
        restart_managed "$service" || fail "$service 啟動或監聽驗證失敗，正在恢復原版本"
    done
    upgrade_backup=''
    printf '版本切換完成。請從客戶端複測連線。\n'
}
uninstall() {
    local state service pid answer package processes fragment kind ext
    local shortcut region config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
    local managed=() owned_pids=() files=() dirs=()
    package=$(dpkg-query -W -f='${Status}' sing-box 2>/dev/null) || package=''
    # Older installations may still share the official sing-box binary.
    for service in sing-box-reality sing-box-hy2; do
        state=$(systemctl show -p LoadState --value "$service.service") || [[ $state == not-found ]] ||
            fail "無法確認 $service.service 的狀態"
        [[ $state == not-found ]] || fail "檢測到舊雙協議服務 $service.service，請先遷移並移除舊服務"
    done
    state=$(systemctl show -p LoadState --value "$five.service") || [[ $state == not-found ]] ||
        fail "無法確認 $five.service 的狀態"
    case "$state" in
        not-found) ;;
        loaded)
            fragment=$(systemctl show -p FragmentPath --value "$five.service")
            [[ $fragment == "$units/$five.service" && ! -L $fragment ]] ||
                fail "檢測到外部服務定義 $five.service"
            managed+=("$five.service")
            files+=("$fragment")
            pid=$(systemctl show -p MainPID --value "$five.service")
            owned_pids+=("$pid")
            ;;
        *) fail "無法確認 $five.service 的狀態（$state）" ;;
    esac
    processes=$(pgrep -x sing-box) || [[ $? == 1 ]] || fail '無法檢查正在執行的 sing-box 程序'
    for pid in $processes; do
        [[ " ${owned_pids[*]} " == *" $pid "* ]] || fail "檢測到其他 sing-box 程序（PID $pid），請先檢查"
    done
    if [[ $package == 'install ok installed' ]]; then dpkg --no-act --remove sing-box; fi
    dirs+=("/etc/$five")
    if [[ -d /usr/local/lib/jc && ! -L /usr/local/lib/jc &&
          -f /usr/local/lib/jc/.managed-by-jc ]]; then
        dirs+=("/usr/local/lib/jc")
    fi
    if [[ -d $profiles && ! -L $profiles ]]; then
        if managed_batch_workspace; then dirs+=("$profiles/.singdeck-batch"); fi
        if [[ -d $profiles/five && ! -L $profiles/five ]]; then
            files+=("$profiles/five/all.yaml" "$profiles/five/ipv4.yaml" "$profiles/five/ipv6.yaml")
            for kind in "${kinds[@]}" all; do
                for ext in json sub; do files+=("$profiles/five/$kind.$ext"); done
            done
        fi
    fi
    for region in "$config_home/jc" "$config_home/lauritz-duo"; do
        if [[ -d $region && ! -L $region ]]; then files+=("$region/region" "$region/region.auto"); fi
    done
    for shortcut in /usr/local/bin/sd /usr/local/bin/singdeck /usr/local/bin/JC; do
        if [[ -L $shortcut && $(readlink -- "$shortcut") == jc ]]; then
            files+=("$shortcut")
        fi
    done
    for shortcut in /usr/local/bin/jc /usr/local/bin/duo; do
        if [[ -f $shortcut && ! -L $shortcut ]] &&
           grep -qxF -e '# Managed by JC' -e '# Managed by Lauritz Duo' "$shortcut"; then
            files+=("$shortcut")
        fi
    done
    if (( ${#managed[@]} )); then
        printf '將停止並取消開機啟動的服務\n'
        printf '  %s\n' "${managed[@]}"
    fi
    printf '%s\n' '完整解除安裝 JC 將移除 sing-box 軟體包及 JC 節點配置、憑據、訂閱檔案和快捷命令。' \
        '將清理閒置且由 JC 建立的 UFW 規則。Caddy 網站、憑證及其在用規則會保留。' \
        '如果當前 SSH 經過這些節點，請先改用獨立的管理連線。'
    printf '  %s1. 確認完整解除安裝（刪除節點配置和憑據）%s\n  0. 取消並返回\n' "$red" "$reset"
    read -r -p "${yellow}請選擇 [Enter 預設 0]：$reset" answer || return 2
    if [[ $answer != 1 ]]; then
        printf '已取消解除安裝。\n'
        return 2
    fi
    if (( ${#managed[@]} )); then
        systemctl disable --now "${managed[@]}"
    fi
    if [[ $package == 'install ok installed' ]]; then dpkg --remove sing-box; fi
    rm -rf -- "${dirs[@]}"
    fw_prune
    rm -f -- "$fw_dir/mode"
    if (( ${#files[@]} )); then rm -f -- "${files[@]}"; fi
    systemctl daemon-reload
    printf '%sJC 已完整解除安裝。%s\n' "$green" "$reset"
    printf '重新安裝請訪問 https://github.com/LauritzWu/singdeck/releases/latest\n'
}
configure_site() {
    local first_line
    valid_domain "$1"
    if grep -qxF "$1:8443 {" "$caddyfile"; then
        printf '站點已存在，繼續檢查憑證。\n'
        return
    fi
    grep -Eq '^[[:space:]]*:80[[:space:]]*\{' "$caddyfile" || fail '未找到 Caddy 預設 :80 站點'
    first_line=$(awk '!/^[[:space:]]*(#|$)/ {print; exit}' "$caddyfile")
    {
        if [[ ! $first_line =~ ^[[:space:]]*\{([[:space:]]*(#.*)?)$ ]]; then
            printf '{\n    auto_https disable_redirects\n}\n\n'
        fi
        cat "$caddyfile"
        cat <<CADDY

$1:8443 {
    bind 127.0.0.1
    tls {
        issuer acme {
            disable_tlsalpn_challenge
        }
    }
    respond "LAX server is online."
}
CADDY
    } >"$scratch/Caddyfile"
    reload_site "$scratch/Caddyfile"
    printf 'Caddy 已過載。憑證籤發需要公網 TCP 80。\n'
}

site() {
    local domain=$1 started
    valid_domain "$domain"
    caddy_port_available 80
    fw_open 80/tcp acme || fail '無法管理憑證籤發所需的 UFW 規則'
    if ! certificate_ready "$domain"; then
        started=$(date +%s)
        configure_site "$domain"
        wait_for_certificate "$domain" "$started" || fail 'Caddy 公信憑證未就緒'
    fi
}

caddy_port_available() {
    local rows
    rows=$(ss -H -lntp "( sport = :$1 )")
    if [[ -n $rows ]] && grep -qv '"caddy"' <<<"$rows"; then
        fail "TCP $1 已由其他服務監聽"
    fi
}
reality_keys() {
    local pair
    pair=$("$core" generate reality-keypair)
    private=$(awk 'tolower($0) ~ /^private *key:/ {print $NF}' <<<"$pair")
    public=$(awk 'tolower($0) ~ /^public *key:/ {print $NF}' <<<"$pair")
    [[ $private =~ ^[A-Za-z0-9_-]{43}$ && $public =~ ^[A-Za-z0-9_-]{43}$ ]] || fail 'REALITY 金鑰格式異常'
}
unit_file() {
    local service=$1 cap=$2 dependencies=network-online.target
    if [[ ${3:-} != --no-caddy ]]; then dependencies+=" caddy.service"; fi
    put "$units/$service.service" 644 root <<UNIT
[Unit]
Description=JC $service
Wants=$dependencies
After=$dependencies

[Service]
ExecStart=$core run -c $(cfg "$service")
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE$cap

[Install]
WantedBy=multi-user.target
UNIT
}
socket_ready() {
    local service=$1 pid i index port proto flag rows okay
    shift
    for ((i=0; i<10; i++)); do
        pid=$(systemctl show -p MainPID --value "$service") || return 1
        if [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$core" ]]; then
            okay=1
            for index in "$@"; do
                port=${index%/*}; proto=${index#*/}
                flag=-lntp
                [[ $proto == udp ]] && flag=-lnup
                rows=$(ss -H "$flag" "( sport = :$port )") || return 1
                [[ $rows == *"pid=$pid,"* ]] || okay=0
            done
            (( okay )) && return 0
        fi
        sleep .5
    done
    return 1
}
check() { "$core" check -c "$1"; }

created=() started=()
upgrade_backup='' upgrade_running=()
port_backup='' port_paths=()
rotation_staging='' rotation_pending=''
address_backup='' address_paths=()
site_backup=''
site_bind_migration=false
domain_pending=''
publish_stage='' publish_inode=''
cleanup() {
    local code=$? name recovered=true
    if (( code != 0 )) && [[ -n $domain_pending ]]; then
        [[ ! -d $domain_pending ]] || recover_domain "$domain_pending" || printf '域名遷移回退未完成，私有備份：%s\n' "$domain_pending" >&2
        # 遷移日誌負責網站和規則，避免再次執行共用回退。
        site_backup=''; fw_pending=()
    fi
    if [[ -n $rotation_staging ]]; then rm -rf -- "$rotation_staging"; fi
    if [[ -n $rotation_pending ]]; then
        if [[ -d $rotation_pending ]] && ! recover_rotation "$rotation_pending"; then
            printf '自動回退未完成，保留私有備份：%s\n' "$rotation_pending" >&2
            rm -rf -- "$scratch"
            return 1
        fi
        # 回復程序已處理對外目錄；若提交點已通過則保留新版本。
        publish_inode=''
    fi
    if [[ -n $publish_stage ]]; then finish_profile_batch "$code" || recovered=false; fi
    if (( code != 0 )); then
        if [[ -n $site_backup ]]; then
            if $site_bind_migration && ! release_caddy_quic "$caddyfile" :8443; then
                printf '無法釋放固定入口的 HTTP/3 監聽，正在嘗試恢復原 Caddy 配置。\n' >&2
            fi
            if ! put "$caddyfile" 644 root <"$site_backup" || ! systemctl reload caddy; then
                printf 'Caddy 恢復待重試，備份位於 %s。\n' "$site_backup" >&2
            fi
        fi
        if [[ -n $address_backup ]]; then
            if restore_five_files "$address_backup" "${address_paths[@]}"; then
                printf '已恢復原節點連結和訂閱。備份位於 %s\n' "$address_backup" >&2
            else
                printf '自動恢復未完成，備份位於 %s\n' "$address_backup" >&2
            fi
        fi
        if [[ -n $port_backup ]]; then
            if restore_five_port; then
                printf '已恢復原監聽埠和客戶端配置。備份位於 %s\n' "$port_backup" >&2
            else
                printf '自動恢復未完成，備份位於 %s\n' "$port_backup" >&2
            fi
        fi
        if [[ -n $upgrade_backup ]]; then
            if NEEDRESTART_MODE=l apt-get -y install --reinstall --allow-downgrades --no-download "$upgrade_backup"; then
                for name in "${upgrade_running[@]}"; do
                    restart_managed "$name" || recovered=false
                done
            else
                recovered=false
            fi
            if $recovered; then
                printf '已恢復原 sing-box 版本和執行中的 JC 服務。\n' >&2
            else
                printf '自動恢復失敗，原版本安裝包保留在 %s\n' "$upgrade_backup" >&2
                return "$code"
            fi
        fi
        for name in "${started[@]}"; do
            systemctl disable --now "$name" || systemctl stop "$name" || true
        done
        for name in "${created[@]}"; do rm -rf -- "$name"; done
        if (( ${#started[@]} )); then systemctl daemon-reload || true; fi
        fw_rollback
    fi
    rm -rf -- "$scratch"
}
new_service() {
    local service=$1 dir
    dir=$(dirname "$(cfg "$service")")
    mkdir -m 700 -- "$dir"
    created+=("$dir" "$units/$service.service")
}
ensure_unused() {
    [[ ! -e $(dirname "$(cfg "$1")") && ! -L $(dirname "$(cfg "$1")") &&
       ! -e $units/$1.service && ! -L $units/$1.service ]] || fail "$1 已存在"
}
preflight() {
    valid_domain "$1"
    dpkg-query -S "$core" >/dev/null
    site_curl "$1" / -sS -o /dev/null
    find_cert "$1"
}
server_doc() {
    jq '{inbounds:.,outbounds:[{type:"direct",tag:"direct"}],
         route:{rules:[{ip_is_private:true,action:"reject"}],final:"direct"}}'
}
port_number() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
reality_uri() {
    printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&flow=xtls-rprx-vision#%s\n' \
        "$1" "$2" "$3" "${6:-$domain}" "$public" "$4" "$5"
}
auth_block() {
    local pass repeat version major minor LC_ALL=C
    read -r -s -p '訂閱密碼（16–72 位元組）：' pass; printf '\n' >&2
    read -r -s -p '再輸入一次：' repeat; printf '\n' >&2
    [[ ${#pass} -ge 16 && ${#pass} -le 72 && $pass == "$repeat" ]] || fail '密碼長度不符或兩次輸入不同'
    hash=$(printf '%s\n' "$pass" | caddy hash-password)
    [[ $hash =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] || fail '密碼雜湊無效'
    version=$(caddy version)
    [[ $version =~ ^v?([0-9]+)\.([0-9]+) ]] || fail '無法識別 Caddy 版本'
    major=${BASH_REMATCH[1]}; minor=${BASH_REMATCH[2]}
    auth=basicauth
    if (( major>2 || (major==2 && minor>=8) )); then auth=basic_auth; fi
}
auth_required() {
    local code
    code=$(site_curl "$1" "$2" -sS -o /dev/null -w '%{http_code}')
    [[ $code == 401 ]] || fail "匿名訪問 $2 返回 $code，停止釋出"
}
profile_dir() {
    mkdir -p -- "$1" || return 1
    chown root:caddy -- "$1" || return 1
    chmod 750 -- "$1"
}
managed_batch_workspace() {
    local work="$profiles/.singdeck-batch"
    [[ -d $work && ! -L $work && -f $work/.managed-by-singdeck && ! -L $work/.managed-by-singdeck ]]
}

exchange_profile_dirs() {
    python3 - "$1" "$2" <<'PY'
import ctypes
import os
import sys

libc = ctypes.CDLL(None, use_errno=True)
at_fdcwd = -100
rename_exchange = 2
if libc.renameat2(at_fdcwd, os.fsencode(sys.argv[1]),
                  at_fdcwd, os.fsencode(sys.argv[2]), rename_exchange) != 0:
    raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
PY
}

render_mihomo() {
    # @json 會對節點名稱、密碼及 WS 路徑加引號，避免內容改變 YAML 結構。
    jq -er --arg address "${2:-}" '
        def text: if type == "string" and length > 0 then . else error("缺少節點欄位") end;
        def port: if type == "number" and floor == . and . >= 1 and . <= 65535
                  then . else error("節點連線埠無效") end;
        def proxy:
            if .tls.enabled != true or .tls.insecure == true or .tls.certificate_public_key_sha256 != null
            then error("此訂閱需要自有域名的 TLS 設定") else . end |
            (.tls.server_name | text) as $sni |
            {name:(.tag|text), type, server:(.server|text), port:(.server_port|port), udp:true,
             "skip-cert-verify":false} +
            (if .type == "vless" then
                {uuid:(.uuid|text), flow:(.flow|text), tls:true, servername:$sni,
                 "client-fingerprint":(.tls.utls.fingerprint|text),
                 "reality-opts":{"public-key":(.tls.reality.public_key|text),"short-id":(.tls.reality.short_id|text)}}
             elif .type == "vmess" and .transport.type == "ws" then
                {uuid:(.uuid|text), alterId:.alter_id, cipher:(.security|text), tls:true,
                 servername:$sni, network:"ws", "ws-opts":{path:(.transport.path|text),
                 headers:(.transport.headers // {Host:$sni})}}
             elif .type == "tuic" then {uuid:(.uuid|text), password:(.password|text), sni:$sni, alpn:.tls.alpn}
             elif .type == "hysteria2" or .type == "anytls" then {password:(.password|text), sni:$sni}
             else error("無法轉換此節點") end);
        [.outbounds[] | select(has("server_port")) | proxy | if $address != "" then .server=$address else . end] as $nodes |
        ($nodes | map(.name)) as $names |
        "自動選擇" as $auto |
        if ($nodes | map(.type) | sort) != ["anytls","hysteria2","tuic","vless","vmess"]
            or ($names | unique | length) != 5 then error("五協定節點不完整") else
            "proxies:", ($nodes[] | "  - " + @json),
            "proxy-groups:", (
                {name:"SingDeck", type:"select", proxies:($names + [$auto])},
                {name:$auto, type:"url-test", proxies:$names,
                 url:"https://www.gstatic.com/generate_204", interval:300, tolerance:50}
                | "  - " + @json
            ),
            "rules:", "  - MATCH,SingDeck"
        end
    ' "$1"
}

dual_profiles_exist() {
    [[ -e $profiles/five/ipv4.yaml || -e $profiles/five/ipv6.yaml ]]
}

# 位址隨訂閱目錄一起交換及回退，避免另存狀態造成半套更新。
published_family_address() {
    local family=$1 marker address
    marker="# SingDeck IPv$family "
    IFS= read -r address <"$profiles/five/ipv$family.yaml" || return 1
    [[ $address == "$marker"* ]] || return 1
    address=${address#"$marker"}
    if [[ $family == 4 ]]; then valid_ip "$address"; else [[ $address == *:* ]] && valid_node_address "$address" || return 1; fi
    printf '%s\n' "$address"
}

dual_listeners_ready() {
    local config=$1 pid port proto flag rows
    pid=$(systemctl show -p MainPID --value "$five") || return 1
    [[ $pid =~ ^[1-9][0-9]*$ && $(readlink "/proc/$pid/exe") == "$core" ]] || return 1
    local sockets
    sockets=$(jq -er '.inbounds | if (map(.type)|sort) == ["anytls","hysteria2","tuic","vless","vmess"]
        and all(.[]; .listen == "::") then .[] |
        [.listen_port, (if (.type=="hysteria2" or .type=="tuic") then "udp" else "tcp" end)] | @tsv
        else error("五協定設定未使用雙棧監聽") end' "$config") || return 1
    while read -r port proto; do
        flag=-lntpe
        if [[ $proto == udp ]]; then flag=-lnupe; fi
        rows=$(ss -H -6 "$flag" "( sport = :$port )") || return 1
        awk -v pid="$pid" -v p="$port" '
            ($4 == "*:"p || $4 == "[::]:"p) && index($0,"pid="pid",") && / v6only:0( |$)/ {ok=1}
            END {exit !ok}' <<<"$rows" || return 1
    done <<<"$sockets"
}

publish_profile_batch() {
    local source=$1 domain=$2 enable_yaml=$3 work="$profiles/.singdeck-batch" live="$profiles/five" name
    shift 3
    local v4='' v6='' family address
    if [[ ${1:-} == --dual ]]; then
        v4=$2; v6=$3; shift 3
    elif dual_profiles_exist; then
        v4=$(published_family_address 4) && v6=$(published_family_address 6) || fail '雙棧訂閱位址不完整，未切換批次'
    fi
    if [[ -n $v4 ]]; then
        enable_yaml=true
        ip -4 route get "$v4" >/dev/null 2>&1 || fail 'VPS 缺少 IPv4 路由，未發布雙棧訂閱'
        dual_listeners_ready "$(cfg "$five")" || fail '未確認五個埠均由 sing-box 雙棧監聽，未發布訂閱'
    fi
    if [[ $enable_yaml == true || -f $live/all.yaml ]]; then
        valid_domain "$domain"
        auth_required "$domain" /profiles/five/all.yaml
        render_mihomo "$source/all.json" >"$scratch/all.yaml" || fail 'Mihomo 訂閱產生失敗'
        enable_yaml=true
    fi
    (( $# )) || [[ $enable_yaml == true ]] || return 0
    [[ ! -L $profiles && ! -L $live ]] || fail '訂閱目錄為符號連結，已停止發布'
    profile_dir "$profiles" || fail '無法準備訂閱根目錄'
    profile_dir "$live" || fail '無法準備訂閱目錄'
    if mkdir -m 700 -- "$work" 2>/dev/null; then
        touch "$work/.managed-by-singdeck" || fail '無法標記暫存目錄'
    elif ! managed_batch_workspace; then
        fail "無法確認暫存目錄歸屬：$work"
    fi
    # The manager lock excludes other publishers. After SIGKILL, only the
    # live directory is authoritative, on either side of the exchange.
    publish_stage="$work/next"
    rm -rf -- "$publish_stage" || fail '無法清理上次的暫存檔'
    cp -a -- "$live" "$publish_stage" || fail '無法準備訂閱副本'
    for name in "$@"; do
        [[ -s $source/$name ]] || fail "訂閱檔案為空：$name"
        put "$publish_stage/$name" 640 caddy <"$source/$name" || fail "無法寫入訂閱：$name"
        case "$name" in
            *.json) jq -e 'type == "object"' "$publish_stage/$name" >/dev/null || fail "JSON 無效：$name" ;;
            *.sub) base64 -d "$publish_stage/$name" >/dev/null || fail "Base64 無效：$name" ;;
        esac
    done
    if [[ $enable_yaml == true ]]; then
        put "$publish_stage/all.yaml" 640 caddy <"$scratch/all.yaml" || fail '無法寫入 Mihomo 訂閱'
    fi
    if [[ -n $v4 ]]; then
        for family in 4 6; do
            name="ipv$family.yaml"
            auth_required "$domain" "/profiles/five/$name"
            if [[ $family == 4 ]]; then address=$v4; else address=$v6; fi
            printf '# SingDeck IPv%s %s\n' "$family" "$address" >"$scratch/$name" &&
                render_mihomo "$source/all.json" "$address" >>"$scratch/$name" &&
                put "$publish_stage/$name" 640 caddy <"$scratch/$name" || fail "無法產生 IPv$family 訂閱"
        done
    fi
    publish_inode=$(stat -c '%d:%i' -- "$publish_stage") || fail '無法識別訂閱批次'
    exchange_profile_dirs "$publish_stage" "$live" || fail '無法切換訂閱批次，請檢查 Python 3 與檔案系統'
}

finish_profile_batch() {
    local status=$1
    [[ -n $publish_stage ]] || return 0
    if (( status != 0 )) && [[ -n $publish_inode && $(stat -c '%d:%i' -- "$profiles/five") == "$publish_inode" ]]; then
        exchange_profile_dirs "$publish_stage" "$profiles/five" || {
            printf '無法還原訂閱，上一批保留於 %s\n' "$publish_stage" >&2
            return 1
        }
    fi
    publish_inode=''
    rm -rf -- "$publish_stage" || printf '暫存訂閱留待下次清理：%s\n' "$publish_stage" >&2
    publish_stage=''
}

site_block() {
    awk -v marker="$1:8443 {" '$0 == marker {inside=1} inside {print} inside && /^}/ {exit}' "$caddyfile"
}

fixed_subscription_block() {
    [[ $1 == *'handle_path /profiles/five/*'* ]] &&
        ! grep -Eq '^[[:space:]]+bind([[:space:]]|$)' <<<"$1"
}

enable_fixed_subscription() {
    local domain=$1 block bind_lines=''
    caddy_port_available 8443
    block=$(site_block "$domain")
    if ! fixed_subscription_block "$block"; then
        bind_lines=$(awk '$1 == "bind" { print }' <<<"$block")
        [[ $bind_lines =~ ^[[:space:]]+bind[[:space:]]+127\.0\.0\.1[[:space:]]*$ ]] ||
            fail '現有 Caddy 繫結配置需要手動核對，未更改固定訂閱入口'
    fi
    fw_open 8443/tcp subscription || fail '無法管理 HTTPS 訂閱的 UFW 規則'
    if [[ -n $bind_lines ]]; then
        awk -v marker="$domain:8443 {" '
          $0 == marker {inside=1} inside && /^}/ {inside=0}
          inside && /^[[:space:]]+bind[[:space:]]+127\.0\.0\.1[[:space:]]*$/ {next}
          {print}
        ' "$caddyfile" >"$scratch/Caddyfile"
        reload_site "$scratch/Caddyfile" fixed-subscription
    fi
    if ! ss -H -lntp '( sport = :8443 )' |
        awk '$4 ~ /^(\*|0\.0\.0\.0|\[::\]):8443$/ && /"caddy"/ {found=1} END {exit !found}'; then
        fail '未確認 Caddy 在 TCP 8443 對外監聽，正在恢復原配置'
    fi
    auth_required "$domain" /profiles/five/all.sub
}

parse_five_ports() {
    local value=$1 port
    ports=(auto auto auto auto auto)
    used=' '
    [[ -n $value ]] || return 0
    [[ $value =~ ^(auto|[1-9][0-9]{0,4})(,(auto|[1-9][0-9]{0,4})){4}$ ]] ||
        fail '請輸入五個埠，自動項可用 auto'
    IFS=, read -ra ports <<<"$value"
    for port in "${ports[@]}"; do
        [[ $port != auto ]] || continue
        port_number "$port" && [[ $used != *" $port "* ]] || fail '埠無效或重複'
        used+="$port "
    done
}

pick_port() {
    local flag port rows attempt reserved
    case "$1" in tcp) flag=-lnt ;; udp) flag=-lnu ;; *) fail '未知傳輸協議' ;; esac
    shift
    reserved=" $* "
    for ((attempt=0; attempt<100; attempt++)); do
        port=$((10000 + (RANDOM * 32768 + RANDOM) % 55536))
        [[ $reserved != *" $port "* ]] || continue
        rows=$(ss -H "$flag" "( sport = :$port )") || return 1
        if [[ -z $rows ]]; then printf '%s\n' "$port"; return; fi
    done
    fail '未找到可用隨機埠'
}

reality_target_ready() {
    local probe sni="${2:-$1}"
    probe=$(timeout 8 openssl s_client -connect "$1:443" -servername "$sni" \
        -verify_hostname "$sni" -verify_return_error -tls1_3 -alpn h2 </dev/null 2>/dev/null) || return 1
    [[ $probe == *'ALPN protocol: h2'* ]]
}

set_node_aliases() {
    local region='' i config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
    if [[ -s $config_home/jc/region ]]; then
        IFS= read -r region <"$config_home/jc/region" || true
    elif [[ -s $config_home/lauritz-duo/region ]]; then
        IFS= read -r region <"$config_home/lauritz-duo/region" || true
    elif [[ -r $config_home/jc/region.auto ]]; then
        region=$(sed -n '3s/,.*//p' "$config_home/jc/region.auto")
    fi
    region=$(printf '%s' "$region" | tr -d '[:cntrl:]' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | cut -c1-60)
    aliases=(VLESS-REALITY VMess-WS Hysteria2 TUIC AnyTLS)
    for i in "${!aliases[@]}"; do
        if [[ -n $region ]]; then aliases[i]+="-$region"; fi
        encoded_aliases[i]=$(jq -nr --arg label "${aliases[i]}" '$label | @uri')
    done
}

domain_dns_ready() {
    local domain=$1 primary=$2 rr
    ip -j address show scope global >"$scratch/local-addresses" || return 1
    for rr in A AAAA; do
        dig -r +time=4 +tries=1 +noall +comments +answer "$domain." "$rr" >"$scratch/dns-$rr" || return 1
        grep -Eq 'status: NOERROR,' "$scratch/dns-$rr" || return 1
    done
    python3 - "$scratch" "$primary" <<'PY'
import ipaddress
import json
import sys
from pathlib import Path

work = Path(sys.argv[1])
known = {ipaddress.ip_address(sys.argv[2])}
for interface in json.loads((work / "local-addresses").read_bytes()):
    known.update(ipaddress.ip_address(item["local"]) for item in interface.get("addr_info", []) if item.get("local"))
answers = set()
for rr in ("A", "AAAA"):
    for line in (work / ("dns-" + rr)).read_text().splitlines():
        fields = line.split()
        if len(fields) >= 5 and fields[2:4] == ["IN", rr]:
            answers.add(ipaddress.ip_address(fields[4]))
print("DNS 解析：" + ", ".join(sorted(map(str, answers))))
sys.exit(0 if answers and answers <= known else 1)
PY
}

domain_certificate_ready() {
    local domain=$1 cert=$2 leaf keypub served
    # 比對 Caddy 實際提供的受信任憑證與將寫入 sing-box 的磁碟憑證及私鑰。
    timeout 8 openssl s_client -connect 127.0.0.1:8443 -servername "$domain" \
        -verify_hostname "$domain" -verify_return_error -showcerts </dev/null >"$scratch/peer.pem" 2>/dev/null || return 1
    served=$(openssl x509 -in "$scratch/peer.pem" -noout -fingerprint -sha256) || return 1
    leaf=$(openssl x509 -in "$cert" -noout -fingerprint -sha256) || return 1
    [[ $served == "$leaf" ]] || return 1
    leaf=$(openssl x509 -in "$cert" -pubkey -noout) || return 1
    keypub=$(openssl pkey -in "${cert%.crt}.key" -pubout </dev/null) || return 1
    [[ $leaf == "$keypub" ]]
}

stage_domain_profiles() {
    local config=$1 domain=$2 cert=$3 stage=$4 dir="${1%/*}/profiles" label i
    jq --arg d "$domain" --arg cert "$cert" --arg key "${cert%.crt}.key" '
        .inbounds |= map(if .type=="vless" then . else
            .tls += {enabled:true,server_name:$d,certificate_path:$cert,key_path:$key} end)
    ' "$config" >"$stage/config.json" || return 1
    check "$stage/config.json" || return 1
    for label in "${kinds[@]}" all; do
        jq --arg d "$domain" '.outbounds |= map(
            if .type=="vmess" then .tls={enabled:true,server_name:$d} | .transport.headers.Host=$d
            elif (.type=="hysteria2" or .type=="tuic" or .type=="anytls") then
                .tls |= (del(.certificate_public_key_sha256,.insecure) + {enabled:true,server_name:$d})
            else . end)' "$dir/$label.json" >"$stage/$label.json" || return 1
        check "$stage/$label.json" || return 1
    done
    jq -Rres --arg d "$domain" '
        split("\n") | map(select(length>0)) |
        if length!=5 then error("節點連結不完整") else . end |
        to_entries[] | .key as $i | .value |
        if $i==0 and startswith("vless://") then .
        elif $i==1 and startswith("vmess://") then
            "vmess://" + (ltrimstr("vmess://") | @base64d | fromjson |
                . + {tls:"tls",sni:$d,host:$d} | tojson | @base64)
        elif startswith(["vless","vmess","hysteria2","tuic","anytls"][$i]+"://") and test("[?&]sni=[^&#]+") then
            sub("(?<sep>[?&])sni=[^&#]+"; "\(.sep)sni="+$d)
        else error("無法轉換節點連結") end
    ' "$dir/links.txt" >"$stage/links.txt" || return 1
    for i in "${!kinds[@]}"; do
        { sed -n "$((i+1))p" "$stage/links.txt" | base64 -w0 && printf '\n'; } >"$stage/${kinds[i]}.sub" || return 1
    done
    { base64 -w0 "$stage/links.txt" && printf '\n'; } >"$stage/all.sub"
}

recover_domain() {
    local pending=$1 file base
    local paths=()
    if [[ -e $pending/switching ]]; then
        mapfile -t paths <"$pending/paths" || return 1
        restore_five_files "$pending" "${paths[@]}" && restart_managed "$five" || return 1
    fi
    if [[ -f $pending/site-changing ]]; then
        put "$caddyfile" "$(stat -c %a "$pending/Caddyfile")" "$(stat -c %G "$pending/Caddyfile")" <"$pending/Caddyfile" || return 1
        if systemctl is-active --quiet caddy; then systemctl reload caddy || return 1; fi
    fi
    if [[ -f $pending/installed-caddy ]] && systemctl is-enabled --quiet caddy; then
        systemctl disable caddy || return 1
    fi
    if [[ -f $pending/caddy-inactive ]] && systemctl is-active --quiet caddy; then
        systemctl stop caddy || return 1
    fi
    while IFS= read -r base; do
        for file in "$base.pending" "$base"; do
            [[ ! -f $file ]] || fw_remove "$file" rollback || return 1
        done
    done <"$pending/new-rules"
    close_rotation "$pending" || return 1
    echo '已回退域名遷移，自簽節點沿用原設定。' >&2
}

migrate_domain() {
    local domain=$1 config primary stage pending backup cert label family file
    local files=()
    valid_domain "$domain"
    config=$(cfg "$five")
    local dir="${config%/*}/profiles"
    [[ -s ${config%/*}/local-tls.crt ]] && jq -e '
        (.inbounds|map(.type)|sort)==["anytls","hysteria2","tuic","vless","vmess"] and
        any(.inbounds[]; .type=="vmess" and .tls.enabled!=true)' "$config" >/dev/null ||
        fail '此操作只適用於現有的自簽五協定部署'
    systemctl is-active --quiet "$five" || fail '請先啟動原有自簽服務'
    primary=$(jq -er '[.outbounds[]|select(has("server_port"))|.server]|unique|select(length==1)|.[0]' "$dir/all.json") ||
        fail '無法確認目前公網節點位址'
    caddy_port_available 80
    caddy_port_available 8443
    printf '升級到 %s：保留五個埠、節點憑據與 REALITY 握手目標。\n' "$domain"
    echo 'VMess 將改用 WS + TLS，其他三個 TLS 節點改驗證域名憑證。完成後請重新匯入客戶端設定。'
    echo '需要時會安裝 DNS 工具與 Caddy，並啟動 Caddy。請先將域名直指 VPS，放行公網 TCP 80。'
    jc_confirm '確認驗證域名、申請憑證並升級？' N || { echo '已取消。'; return 2; }
    if ! command -v dig >/dev/null; then apt-get update && apt-get install -y dnsutils || fail '無法安裝 DNS 工具'; fi
    domain_dns_ready "$domain" "$primary" || fail 'A／AAAA 記錄必須全部指向本機或既有公網節點位址'

    stage="$scratch/domain"
    mkdir -m 700 "$stage" || fail '無法建立私有暫存目錄'
    files=("$config" "$dir/links.txt")
    for label in "${kinds[@]}" all; do files+=("$dir/$label.json" "$dir/$label.sub"); done
    pending="${config%/*}/domain-migration.pending"
    backup=$(mktemp -d "${config%/*}/.domain-before.XXXXXX")
    rotation_staging=$backup
    printf '%s\n' "${files[@]}" >"$backup/paths"
    local i
    for i in "${!files[@]}"; do private_put "$backup/$i" <"${files[i]}" || fail '無法備份節點設定'; done
    : >"$backup/new-rules"
    if [[ $fw_mode == smart ]]; then
        for family in 4 6; do
            file="$fw_dir/80-tcp-$family"
            if [[ ! -e $file && ! -e $file.pending ]]; then printf '%s\n' "$file" >>"$backup/new-rules"; fi
        done
    fi
    if ! systemctl is-active --quiet caddy; then touch "$backup/caddy-inactive"; fi
    domain_pending=$pending
    mv -T -- "$backup" "$pending" || fail '無法建立遷移記錄'
    rotation_staging=''
    if ! command -v caddy >/dev/null; then
        touch "$pending/installed-caddy" || fail '無法記錄套件安裝狀態'
        apt-get update && apt-get install -y caddy || fail '無法安裝 Caddy'
    fi
    cp -p -- "$caddyfile" "$pending/Caddyfile.tmp" && mv -T -- "$pending/Caddyfile.tmp" "$pending/Caddyfile" || fail '無法備份 Caddy 設定'
    if ! systemctl is-active --quiet caddy; then systemctl start caddy || fail 'Caddy 啟動失敗'; fi
    site "$domain"
    grep -qxF "$domain:8443 {" "$caddyfile" || fail '未找到可供發布固定訂閱的域名站點'
    preflight "$domain"
    domain_certificate_ready "$domain" "$cert" || fail '憑證鏈、域名、磁碟憑證或私鑰驗證失敗'
    stage_domain_profiles "$config" "$domain" "$cert" "$stage" || fail '候選設定或連結未通過驗證'
    domain_dns_ready "$domain" "$primary" || fail '簽發期間 DNS 記錄已變更，已取消切換'
    touch "$pending/switching" || fail '無法記錄切換狀態'
    for file in "${files[@]}"; do private_put "$file" <"$stage/${file##*/}" || fail '套用域名設定失敗'; done
    restart_managed "$five" || fail '五協定重啟或監聽驗證失敗'
    fw_commit || fail '無法保存簽證防火牆規則'
    close_rotation "$pending" || fail '無法提交域名遷移'
    domain_pending=''; site_backup=''
    echo '域名升級完成，五個節點埠已確認監聽。請刷新客戶端設定。'
}

five_deploy() {
    local domain=$1 host=$2 ports_text=$3 user=$4 cert private public short ws hp tp ap i port flag rows label
    local reality_target=${5:-} reality_name=$1 handshake_host=127.0.0.1 handshake_port=8443
    local preset_names="${6:-}" custom_sni="${7:-}" pin='' vmess_host='' hy2_sni='' tuic_sni='' anytls_sni='' extra
    local listen=0.0.0.0 uri_host=$2
    local aliases=() encoded_aliases=()
    local ports=() listeners=() used=' ' dir
    dir="$(dirname -- "$(cfg "$five")")/profiles"
    valid_node_address "$host"
    if [[ -n $reality_target ]]; then
        valid_domain "$reality_target"
        [[ $reality_target != "$domain" ]] || fail '自有域名請使用本機 REALITY 目標'
        reality_name=$reality_target handshake_host=$reality_target handshake_port=443
    fi
    if [[ $host == *:* ]]; then
        listen=::
        uri_host="[$host]"
    fi
    ensure_unused "$five"
    if [[ $domain == - ]]; then
        [[ -n $reality_target && -n $preset_names ]] || fail '請選擇 REALITY 目標和其餘四個協議的名稱'
        IFS=, read -r vmess_host hy2_sni tuic_sni anytls_sni extra <<<"$preset_names"
        [[ -z $extra ]] || fail '預設名稱應為四個域名'
        for label in "$vmess_host" "$hy2_sni" "$tuic_sni" "$anytls_sni"; do valid_domain "$label"; done
        dpkg-query -S "$core" >/dev/null || fail '請先安裝官方 sing-box 軟體包'
    else
        [[ -z $preset_names ]] || fail '預設名稱僅用於無自有域名模式'
        valid_domain "$domain"
    fi
    if [[ -n $custom_sni ]]; then
        [[ -n $reality_target ]] || fail '單獨設定 SNI 需要外部 REALITY 目標'
        valid_domain "$custom_sni"
        reality_name=$custom_sni
    fi
    if [[ -z $user ]]; then user=$(cat /proc/sys/kernel/random/uuid); fi
    [[ $user =~ ^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$ ]] || fail 'UUID 格式無效'
    parse_five_ports "$ports_text"
    if [[ -n $reality_target ]]; then
        if [[ $domain != - ]]; then
            for i in 0 1 4; do
            [[ ${ports[i]} != 8443 ]] || fail 'TCP 8443 預留給自有域名的 HTTPS 訂閱'
            done
        fi
        reality_target_ready "$reality_target" "$reality_name" ||
            fail "VPS 無法與 $reality_target 完成可信的 TLS 1.3 和 HTTP/2 握手，請換一個目標"
    fi
    for i in "${!kinds[@]}"; do
        flag=-lnt
        [[ ${protocols[i]} == udp ]] && flag=-lnu
        if [[ ${ports[i]} == auto ]]; then
            port=$(pick_port "${protocols[i]}" "${ports[@]}")
            ports[i]=$port
        fi
        port=${ports[i]}
        rows=$(ss -H "$flag" "( sport = :$port )")
        [[ -z $rows ]] || fail "埠 $port 已被佔用"
        listeners+=("$port/${protocols[i]}")
    done
    if [[ $domain != - ]]; then
        if [[ ${8:-} == yes ]]; then site "$domain"; fi
        preflight "$domain"
    fi
    for port in "${listeners[@]}"; do
        fw_open "$port" node || fail "無法管理 UFW 規則 $port"
    done
    if [[ $domain == - ]]; then
        new_service "$five"
        cert="$(dirname -- "$(cfg "$five")")/local-tls.crt"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
            -subj "/CN=$hy2_sni" -addext "subjectAltName=DNS:$hy2_sni,DNS:$tuic_sni,DNS:$anytls_sni" \
            -keyout "${cert%.crt}.key" -out "$cert" >/dev/null 2>&1
        pin=$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform der |
            openssl dgst -sha256 -binary | openssl enc -base64)
    fi
    reality_keys
    short=$(openssl rand -hex 4)
    ws=/$(openssl rand -hex 12)
    hp=$(openssl rand -hex 24)
    tp=$(openssl rand -hex 24)
    ap=$(openssl rand -hex 24)
    jq -n --args '$ARGS.positional | map(tonumber)' "${ports[@]}" >"$scratch/ports.json"
    DUO_UUID=$user DUO_KEY=$private DUO_SID=$short DUO_WS=$ws DUO_HP=$hp DUO_TP=$tp DUO_AP=$ap \
    jq -n --slurpfile ports "$scratch/ports.json" --arg domain "$domain" --arg host "$host" --arg listen "$listen" \
        --arg pin "$pin" --arg vmess_host "$vmess_host" --arg hy2 "$hy2_sni" --arg tuic "$tuic_sni" --arg anytls "$anytls_sni" \
        --arg pub "$public" --arg cert "$cert" --arg certkey "${cert%.crt}.key" \
        --arg reality_name "$reality_name" --arg handshake_host "$handshake_host" --argjson handshake_port "$handshake_port" '
      $ENV.DUO_UUID as $uuid | $ENV.DUO_KEY as $key | $ENV.DUO_SID as $sid | $ENV.DUO_WS as $ws |
      $ENV.DUO_HP as $hp | $ENV.DUO_TP as $tp | $ENV.DUO_AP as $ap |
      {enabled:true,server_name:$domain} as $tls |
      ($tls+{server_name:$reality_name}) as $reality_tls |
      ($tls+{certificate_path:$cert,key_path:$certkey}) as $cert_tls |
      def local_tls($name): {enabled:true,server_name:$name,certificate_public_key_sha256:[$pin]};
      def local_cert($name): $cert_tls+{server_name:$name};
      {type:"ws",path:$ws} as $transport |
      {uuid:$uuid,flow:"xtls-rprx-vision"} as $vision |
      [
        {type:"vless",users:[$vision],tls:($reality_tls+{reality:{enabled:true,private_key:$key,
          short_id:[$sid],handshake:{server:$handshake_host,server_port:$handshake_port}}})},
        ({type:"vmess",users:[{uuid:$uuid}],transport:$transport} + (if $pin == "" then {tls:$cert_tls} else {} end)),
        {type:"hysteria2",users:[{password:$hp}],tls:(if $pin == "" then $cert_tls else local_cert($hy2) end)},
        {type:"tuic",users:[{uuid:$uuid,password:$tp}],tls:((if $pin == "" then $cert_tls else local_cert($tuic) end)+{alpn:["h3"]})},
        {type:"anytls",users:[{password:$ap}],tls:(if $pin == "" then $cert_tls else local_cert($anytls) end)}
      ] as $ins |
      [
        ({type:"vless",tls:($reality_tls+{utls:{enabled:true,fingerprint:"chrome"},
          reality:{enabled:true,public_key:$pub,short_id:$sid}})}+$vision),
        ({type:"vmess",uuid:$uuid,security:"auto",alter_id:0} + (if $pin == "" then {transport:$transport,tls:$tls} else {transport:($transport+{headers:{Host:$vmess_host}})} end)),
        {type:"hysteria2",password:$hp,tls:(if $pin == "" then $tls else local_tls($hy2) end)},
        {type:"tuic",uuid:$uuid,password:$tp,tls:((if $pin == "" then $tls else local_tls($tuic) end)+{alpn:["h3"]})},
        {type:"anytls",password:$ap,tls:(if $pin == "" then $tls else local_tls($anytls) end)}
      ] as $outs |
      ["reality","vmess","hy2","tuic","anytls"] as $tags |
      {ins:[range(5) as $i | $ins[$i]+{listen:$listen,listen_port:$ports[0][$i]}],
       outs:[range(5) as $i | $outs[$i]+{tag:$tags[$i],server:$host,server_port:$ports[0][$i]}]}
    ' >"$scratch/five.json"
    jq '.ins' "$scratch/five.json" | server_doc >"$scratch/server.json"
    check "$scratch/server.json"
    set_node_aliases
    {
        reality_uri "$user" "$uri_host" "${ports[0]}" "$short" "${encoded_aliases[0]}" "$reality_name"
        printf 'vmess://'
        DUO_UUID=$user DUO_WS=$ws jq -cn --arg host "$host" --arg port "${ports[1]}" --arg sni "$domain" --arg ws_host "$vmess_host" --arg label "${aliases[1]}" \
            '{v:"2",ps:$label,add:$host,port:$port,id:$ENV.DUO_UUID,aid:"0",scy:"auto",net:"ws",
              type:"none",path:$ENV.DUO_WS} + (if $ws_host == "" then {tls:"tls",sni:$sni,host:$sni} else {tls:"",host:$ws_host} end)' | base64 -w0
        printf '\nhysteria2://%s@%s:%s?sni=%s&insecure=0#%s\n' "$hp" "$uri_host" "${ports[2]}" "${hy2_sni:-$domain}" "${encoded_aliases[2]}"
        printf 'tuic://%s:%s@%s:%s?sni=%s&alpn=h3#%s\n' "$user" "$tp" "$uri_host" "${ports[3]}" "${tuic_sni:-$domain}" "${encoded_aliases[3]}"
        printf 'anytls://%s@%s:%s?sni=%s#%s\n' "$ap" "$uri_host" "${ports[4]}" "${anytls_sni:-$domain}" "${encoded_aliases[4]}"
    } >"$scratch/links.txt"
    if [[ $domain != - ]]; then new_service "$five"; fi
    mkdir -m 700 "$dir"
    private_put "$dir/links.txt" <"$scratch/links.txt"
    for label in "${kinds[@]}" all; do
        jq --arg label "$label" --slurpfile five "$scratch/five.json" '
            ($five[0].outs | map(select($label=="all" or .tag==$label))) as $nodes |
            .outbounds = ([.outbounds[] | select(.tag=="PROXY") |
              .outbounds=($nodes|map(.tag)) | .default=$nodes[0].tag] +
              $nodes + [.outbounds[]|select(.tag=="DIRECT")]) |
            .experimental.cache_file |= (.path=("jc-five-"+$label+".db") | .cache_id=("jc-five-"+$label))
        ' "$template" | brand_five_json >"$dir/$label.json"
        check "$dir/$label.json"
        if [[ $label == all ]]; then
            base64 -w0 "$scratch/links.txt" >"$dir/$label.sub"
        else
            i=0
            while [[ ${kinds[i]} != "$label" ]]; do i=$((i+1)); done
            sed -n "$((i+1))p" "$scratch/links.txt" | base64 -w0 >"$dir/$label.sub"
        fi
        printf '\n' >>"$dir/$label.sub"
    done
    private_put "$(cfg "$five")" <"$scratch/server.json"
    if [[ $domain == - ]]; then
        unit_file "$five" ' CAP_DAC_READ_SEARCH' --no-caddy
    else
        unit_file "$five" ' CAP_DAC_READ_SEARCH'
    fi
    systemctl daemon-reload
    started+=("$five")
    systemctl start "$five"
    socket_ready "$five" "${listeners[@]}" || fail '未確認五個埠均由新服務監聽'
    systemctl enable "$five" && systemctl is-enabled --quiet "$five" ||
        fail '啟用五協議開機啟動失敗，正在回退本次安裝'
    fw_save_mode || fail '無法儲存 JC 防火牆管理模式'
    fw_commit || fail '無法儲存 JC 節點防火牆規則'
    site_backup=''
    for i in "${!kinds[@]}"; do
        printf '已監聽 %-8s %s%s%s\n' "${kinds[i]}" "$green" "${listeners[i]}" "$reset"
    done
    printf '客戶端配置與分享連結位於 %s\n' "$dir"
}

restore_five_files() {
    local backup=$1 i restored=true
    shift
    local paths=("$@")
    for i in "${!paths[@]}"; do
        private_put "${paths[i]}" <"$backup/$i" || restored=false
    done
    "$restored"
}

restore_five_port() {
    local restored=true
    restore_five_files "$port_backup" "${port_paths[@]}" || restored=false
    restart_managed "$five" || restored=false
    "$restored"
}

# 只在私有暫存目錄產生候選檔案，避免將憑據傳入命令列或輸出到終端。
stage_rotated_credentials() {
    python3 - "$@" <<'PY'
import base64
import json
import secrets
import sys
import uuid
from pathlib import Path

config, output = map(Path, sys.argv[1:3])
scope, *affected = sys.argv[3:]
profiles_dir = config.parent / "profiles"
types = {"reality": "vless", "vmess": "vmess", "hy2": "hysteria2", "tuic": "tuic", "anytls": "anytls"}

def load(path):
    return json.loads(path.read_text(encoding="utf-8"))

def save(name, doc):
    (output / name).write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

def require(condition):
    if not condition:
        raise ValueError("inconsistent profiles")

def encode(data):
    return base64.b64encode(data.encode("utf-8")).decode("ascii")

def prepare():
    server = load(config)
    links = (profiles_dir / "links.txt").read_text(encoding="utf-8").splitlines()
    require(len(links) == len(types))
    shared_uuid = str(uuid.uuid4())
    changes = {}
    for index, (label, kind) in enumerate(types.items()):
        if label not in affected:
            continue
        inbound, = [n for n in server["inbounds"] if n["type"] == kind]
        user, = inbound["users"]
        fields = {}
        if scope in ("uuid", "all") and kind in ("vless", "vmess", "tuic"):
            fields["uuid"] = shared_uuid
        if scope != "uuid" and kind in ("hysteria2", "tuic", "anytls"):
            fields["password"] = secrets.token_hex(24)
        previous = {key: user[key] for key in fields}
        require(fields and all(isinstance(v, str) and v for v in previous.values()))
        changes[kind] = previous, fields
        prefix = kind + "://"
        require(links[index].startswith(prefix))
        payload = links[index][len(prefix):]
        if kind == "vmess":
            vmess = json.loads(base64.b64decode(payload, validate=True))
            require(vmess["id"] == user["uuid"])
            vmess["id"] = shared_uuid
            links[index] = prefix + encode(json.dumps(vmess, ensure_ascii=False, separators=(",", ":")))
        else:
            # 僅替換使用者資訊；保留 IPv6 方括號、查詢參數與節點名稱。
            keys = ("uuid", "password") if kind == "tuic" else tuple(fields)
            auth, sep, endpoint = payload.partition("@")
            require(sep and auth == ":".join(user[key] for key in keys))
            links[index] = prefix + ":".join(fields.get(key, user[key]) for key in keys) + "@" + endpoint
        user.update(fields)
        (output / (label + ".sub")).write_text(encode(links[index] + "\n") + "\n")
    save("config.json", server)
    joined = "\n".join(links) + "\n"
    (output / "links.txt").write_text(joined, encoding="utf-8")
    (output / "all.sub").write_text(encode(joined) + "\n")
    for label in [*affected, "all"]:
        name = label + ".json"
        client = load(profiles_dir / name)
        for kind in changes if label == "all" else [types[label]]:
            node, = [n for n in client["outbounds"] if n["type"] == kind]
            previous, fields = changes[kind]
            require(all(node[key] == value for key, value in previous.items()))
            node.update(fields)
        save(name, client)

try:
    prepare()
except (OSError, ValueError, KeyError, TypeError, IndexError):
    sys.exit("輪替未套用：無法寫入候選檔案，或原有設定、連結與客戶端憑據不一致。")
PY
}

# 在同一檔案系統重新命名作為提交點，即使清理備份時中斷也不會誤回退。
close_rotation() {
    local pending=$1
    local retired
    retired=$(mktemp -d "${pending%/*}/.rotation-done.XXXXXX") || return 1
    mv -T -- "$pending" "$retired" || { rmdir "$retired"; return 1; }
    rm -rf -- "$retired" || printf '上次輪替的私有備份留待清理：%s\n' "$retired" >&2
}

recover_rotation() {
    local pending=$1 live="$profiles/five" candidate="$profiles/.singdeck-batch/next" original
    local paths=()
    IFS= read -r original <"$pending/published-inode" || return 1
    if [[ -n $original && $(stat -c '%d:%i' -- "$live") != "$original" ]]; then
        [[ $(stat -c '%d:%i' -- "$candidate") == "$original" ]] || return 1
        exchange_profile_dirs "$candidate" "$live" || return 1
    fi
    mapfile -t paths <"$pending/paths" || return 1
    (( ${#paths[@]} )) && restore_five_files "$pending" "${paths[@]}" && restart_managed "$five" || return 1
    close_rotation "$pending" || return 1
    echo '已回退到輪替前的憑據、服務設定與訂閱。' >&2
}

rotate_five_credentials() {
    local scope=$1 config dir domain label ext file backup pending i
    local affected=() files=() published=() names=()
    case "$scope" in
        uuid) affected=(reality vmess tuic) ;;
        hy2|tuic|anytls) affected=("$scope") ;;
        all) affected=("${kinds[@]}") ;;
        *) fail '輪替項目必須是 uuid、hy2、tuic、anytls 或 all' ;;
    esac
    config=$(cfg "$five")
    dir="${config%/*}/profiles"
    pending="${config%/*}/credential-rotation.pending"
    systemctl is-active --quiet "$five" || fail '請先啟動五協定服務'
    [[ -s $config && -s $dir/links.txt ]] || fail '請先完成五協定部署'
    for label in "${affected[@]}"; do
        case "$label" in
            reality) names+=(VLESS-REALITY) ;; vmess) names+=('VMess WS') ;;
            hy2) names+=('Hysteria 2') ;; tuic) names+=(TUIC) ;; anytls) names+=(AnyTLS) ;;
        esac
    done
    printf '需要更新客戶端憑據的節點：\n'
    printf '  · %s\n' "${names[@]}"
    echo '五協定服務會短暫重啟；輪替成功後，受影響節點的舊憑據將失效。'
    jc_confirm '確認輪替？' N || { echo '已取消輪替。'; return 0; }

    local stage="$scratch/rotation"
    mkdir -m 700 "$stage" || fail '無法建立私有暫存目錄'
    stage_rotated_credentials "$config" "$stage" "$scope" "${affected[@]}" || fail '憑據輪替準備失敗'
    domain=$(jq -r '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$config")
    check "$stage/config.json" || fail '新服務設定校驗失敗'
    files=("$config" "$dir/links.txt")
    for label in "${affected[@]}" all; do
        check "$stage/$label.json" || fail '新客戶端設定校驗失敗'
        for ext in json sub; do
            file="$label.$ext"
            files+=("$dir/$file")
            if [[ -f $profiles/five/$file ]]; then
                valid_domain "$domain"
                auth_required "$domain" "/profiles/five/$file"
                published+=("$file")
            fi
        done
    done

    [[ ! -e $pending && ! -L $pending ]] || fail '尚有待回復的輪替'
    backup=$(mktemp -d "${config%/*}/.credential-backup.XXXXXX") || fail '無法建立備份'
    rotation_staging=$backup
    printf '%s\n' "${files[@]}" >"$backup/paths" || fail '無法記錄備份'
    for i in "${!files[@]}"; do private_put "$backup/$i" <"${files[i]}" || fail '無法備份現有設定'; done
    if [[ -d $profiles/five ]]; then
        stat -c '%d:%i' -- "$profiles/five" >"$backup/published-inode" || fail '無法識別已發布的訂閱批次'
    else
        printf '\n' >"$backup/published-inode" || fail '無法記錄發布狀態'
    fi
    rotation_pending=$pending
    mv -T -- "$backup" "$pending" || fail '無法啟動憑據交易'
    rotation_staging=''
    for file in "${files[@]}"; do
        private_put "$file" <"$stage/${file##*/}" || fail '更新節點設定失敗，正在回退'
    done
    restart_managed "$five" || fail '新憑據啟動或監聽檢查失敗，正在回退'
    publish_profile_batch "$stage" "$domain" false "${published[@]}"
    close_rotation "$pending" || fail '無法提交憑據輪替'
    rotation_pending='' publish_inode=''
    finish_profile_batch 0
    echo '輪替完成。請刷新原訂閱，或從「客戶端與訂閱」重新匯入連結或 QR Code。'
}


change_five_port() {
    local kind=$1 new_port=$2 i old_port config dir type link authority flag transport rows domain file label ext
    local links=() files=() published=()
    for i in "${!kinds[@]}"; do
        [[ ${kinds[i]} != "$kind" ]] || break
    done
    [[ ${kinds[i]} == "$kind" ]] || fail '未知五協議節點'
    port_number "$new_port" || fail '埠必須在 1–65535 之間'
    systemctl is-active --quiet "$five" || fail '請先啟動五協議服務'
    config=$(cfg "$five")
    dir="$(dirname -- "$config")/profiles"
    old_port=$(jq -er --argjson i "$i" '.inbounds[$i].listen_port' "$config")
    if [[ $old_port == "$new_port" ]]; then printf '當前已使用埠 %s。\n' "$new_port"; return; fi
    jq -e --argjson port "$new_port" 'all(.inbounds[]; .listen_port != $port)' "$config" >/dev/null ||
        fail '其他 JC 節點已使用該埠'
    transport=${protocols[i]}
    if [[ $transport == tcp && $new_port == 8443 ]] &&
        jq -e '(.inbounds[0].tls.reality.handshake.server != "127.0.0.1") and any(.inbounds[]; .type == "vmess" and .tls.enabled == true)' "$config" >/dev/null; then
        fail 'TCP 8443 預留給自有域名的 HTTPS 訂閱'
    fi
    flag=-lnt
    if [[ $transport == udp ]]; then flag=-lnu; fi
    rows=$(ss -H "$flag" "( sport = :$new_port )")
    [[ -z $rows ]] || fail "埠 $new_port/${protocols[i]} 已被佔用"

    mkdir "$scratch/port"
    jq --argjson i "$i" --argjson port "$new_port" '.inbounds[$i].listen_port = $port' "$config" >"$scratch/port/config.json"
    check "$scratch/port/config.json"
    mapfile -t links <"$dir/links.txt"
    [[ ${#links[@]} == ${#kinds[@]} ]] || fail '五協議連結檔案不完整'
    link=${links[i]}
    if [[ $kind == vmess ]]; then
        [[ $link == vmess://* ]] || fail 'VMess 連結格式無效'
        links[i]=$(printf '%s\n' "${link#vmess://}" | jq -Rer --arg old "$old_port" --arg port "$new_port" '
            @base64d | fromjson | if (.port | tostring) == $old then .port=$port else error("埠不一致") end |
            "vmess://" + (tojson | @base64)')
    else
        type=$kind
        case "$kind" in reality) type=vless ;; hy2) type=hysteria2 ;; esac
        authority=${link%%\?*}
        [[ $link == "$type://"*"?"* && ${authority##*:} == "$old_port" ]] || fail '分享連結的協議或埠不一致'
        links[i]="${authority%:*}:$new_port?${link#*\?}"
    fi
    printf '%s\n' "${links[@]}" >"$scratch/port/links.txt"
    printf '%s\n' "${links[i]}" | base64 -w0 >"$scratch/port/$kind.sub"
    base64 -w0 "$scratch/port/links.txt" >"$scratch/port/all.sub"
    printf '\n' >>"$scratch/port/$kind.sub"
    printf '\n' >>"$scratch/port/all.sub"
    domain=$(jq -r '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$config")
    files=("$config" "$dir/links.txt")
    for label in "$kind" all; do
        jq --arg type "${node_types[i]}" --argjson old "$old_port" --argjson port "$new_port" '
            def match_node: .type == $type;
            if ([.outbounds[] | select(match_node and .server_port == $old)] | length) != 1 then
                error("客戶端配置埠不一致")
            else .outbounds |= map(if match_node then .server_port=$port else . end) end
        ' "$dir/$label.json" >"$scratch/port/$label.json"
        check "$scratch/port/$label.json"
        for ext in json sub; do
            files+=("$dir/$label.$ext")
            file="$profiles/five/$label.$ext"
            if [[ -f $file ]]; then
                valid_domain "$domain"
                auth_required "$domain" "/profiles/five/$label.$ext"
                published+=("$label.$ext")
            fi
        done
    done

    local backup
    backup=$(mktemp -d "$(dirname -- "$config")/port-before.XXXXXX")
    printf '%s\n' "${files[@]}" >"$backup/paths"
    for i in "${!files[@]}"; do private_put "$backup/$i" <"${files[i]}"; done
    port_paths=("${files[@]}")
    fw_open "$new_port/$transport" node || fail "無法管理 UFW 規則 $new_port/$transport"
    port_backup=$backup
    private_put "$config" <"$scratch/port/config.json"
    restart_managed "$five" || fail '新埠啟動或監聽檢查失敗，正在回退'
    for file in "${files[@]:1}"; do
        private_put "$file" <"$scratch/port/${file##*/}" || fail '更新客戶端配置失敗，正在回退'
    done
    publish_profile_batch "$scratch/port" "$domain" false "${published[@]}"
    port_backup='' publish_inode=''
    finish_profile_batch 0
    fw_commit || fail '節點埠已更新，無法提交 UFW 記錄，將在下次操作時檢查'
    if [[ $fw_mode == smart ]]; then fw_prune "$old_port/$transport"; fi
    printf '%s 埠已從 %s 改為 %s/%s。備份位於 %s\n' "$kind" "$old_port" "$new_port" "$transport" "$backup"
    echo '請核對雲防火牆，從客戶端重新匯入受影響的節點並複測。'
    if [[ $kind == reality ]]; then
        if [[ -n ${domain:-} && -r $caddyfile ]] && fixed_subscription_block "$(site_block "$domain")"; then
            echo '固定 HTTPS 訂閱地址仍使用 TCP 8443，請在客戶端重新整理訂閱。'
        else
            echo '若訂閱使用 REALITY 入口，請在「客戶端與訂閱」→「釋出五協議單節點及聚合訂閱」檢視並更新訂閱地址。'
        fi
    fi
}

enable_dual_profiles() {
    local other=$1 config dir domain primary v4 v6 backup
    config=$(cfg "$five"); dir="${config%/*}/profiles"
    domain=$(jq -er '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$config") ||
        fail '雙棧 HTTPS 訂閱需要自有域名'
    valid_domain "$domain"
    fixed_subscription_block "$(site_block "$domain")" && [[ -s $profiles/five/all.yaml ]] ||
        fail '請先在「客戶端與訂閱」選 6 啟用固定 HTTPS 入口'
    systemctl is-active --quiet "$five" || fail '請先啟動五協定服務'
    primary=$(jq -er '[.outbounds[] | select(has("server_port")) | .server] | unique |
        if length==1 then .[0] else error("節點位址不一致") end' "$dir/all.json") || fail '無法讀取主要位址'
    if [[ $primary == *:* ]]; then v6=$primary; v4=$other; else v4=$primary; v6=$other; fi
    valid_ip "$v4"
    [[ $v6 == *:* ]] || fail '請輸入與目前節點不同位址族的公網位址'
    valid_node_address "$v6"
    jq -e '.inbounds | length==5 and all(.[]; .listen=="0.0.0.0" or .listen=="::")' "$config" >/dev/null ||
        fail '現有節點使用自訂監聽，請先核對設定'
    printf 'IPv4 節點：%s\nIPv6 節點：%s\n' "$v4" "$v6"
    echo '將開放五個既有埠的雙棧監聽；若需要調整監聽，服務會短暫重啟。請核對兩族的雲端防火牆與 DNS。'
    jc_confirm '確認啟用或更新雙棧訂閱？' N || { echo '已取消。'; return 0; }
    local status
    status=$(curl --noproxy '*' --max-time 8 --resolve "$domain:8443:[::1]" -sS -o /dev/null -w '%{http_code}' \
        "https://$domain:8443/profiles/five/all.yaml") && [[ $status == 401 ]] ||
        fail '固定 HTTPS 入口未能透過 IPv6 驗證憑證與訂閱認證'
    if ! dual_listeners_ready "$config" 2>/dev/null; then
        jq '.inbounds[].listen = "::"' "$config" >"$scratch/dual-config.json"
        check "$scratch/dual-config.json" || fail '雙棧服務設定無效'
        backup=$(mktemp -d "${config%/*}/listen-before.XXXXXX")
        private_put "$backup/0" <"$config" || fail '無法備份監聽設定'
        printf '%s\n' "$config" >"$backup/paths"
        port_paths=("$config"); port_backup=$backup
        private_put "$config" <"$scratch/dual-config.json" && restart_managed "$five" || fail '切換雙棧監聽失敗，正在回退'
    fi
    publish_profile_batch "$dir" "$domain" true --dual "$v4" "$v6"
    port_backup='' publish_inode=''
    finish_profile_batch 0
    printf 'IPv4 訂閱：https://%s:8443/profiles/five/ipv4.yaml\nIPv6 訂閱：https://%s:8443/profiles/five/ipv6.yaml\n' "$domain" "$domain"
}

change_five_address() {
    local requested=$1 config dir old host bind domain uri old_uri label ext i link authority file scheme
    local links=() files=() published=() dual_args=()
    local primary v4 v6
    config=$(cfg "$five")
    dir="$(dirname -- "$config")/profiles"
    [[ -s $config && -s $dir/all.json ]] || fail '請先完成五協議安裝'
    old=$(jq -er '[.outbounds[] | select(has("server_port")) | .server] | unique |
        if length == 1 then .[0] else error("節點地址不一致") end' "$dir/all.json")
    host=$requested
    case "$requested" in
        --ipv4|--ipv6) host=$(detect_public_address "${requested: -1}") || exit 1 ;;
    esac
    valid_node_address "$host"
    primary=$old
    if dual_profiles_exist; then
        v4=$(published_family_address 4) && v6=$(published_family_address 6) || fail '無法讀取雙棧訂閱位址'
        if [[ $host == *:* ]]; then old=$v6; v6=$host; else old=$v4; v4=$host; fi
        dual_args=(--dual "$v4" "$v6")
    fi
    if [[ $host == "$old" ]]; then printf '節點已使用 %s。\n' "$host"; return; fi
    bind=0.0.0.0; uri=$host; old_uri=$old
    if [[ $host == *:* ]]; then bind=::; uri="[$host]"; fi
    if [[ $old == *:* ]]; then old_uri="[$old]"; fi
    if (( ${#dual_args[@]} )); then
        dual_listeners_ready "$config" || fail '五協定雙棧監聽未就緒'
    else
        jq -e --arg bind "$bind" '.inbounds | length == 5 and all(.[]; .listen == $bind)' "$config" >/dev/null ||
            fail '當前五協議監聽未配置為所選地址族。請先配置相應監聽，再重新整理節點地址'
    fi
    printf '原節點地址 %s\n新節點地址 %s\n' "$old" "$host"
    printf '將更新連結及已發布訂閱，請確認新地址可從公網訪問。\n'
    jc_confirm '確認重新整理？' || { echo '已取消重新整理。'; return; }

    if (( ${#dual_args[@]} )) && [[ $primary == *:* && $host != *:* || $primary != *:* && $host == *:* ]]; then
        domain=$(jq -er '.inbounds[] | select(.type=="vmess") | .tls.server_name' "$config")
        publish_profile_batch "$dir" "$domain" true "${dual_args[@]}"
        publish_inode=''
        finish_profile_batch 0
        echo '雙棧訂閱已更新，請在客戶端刷新原網址。'
        return
    fi
    mkdir "$scratch/address"
    mapfile -t links <"$dir/links.txt"
    [[ ${#links[@]} == ${#kinds[@]} ]] || fail '五協議連結檔案不完整'
    for i in "${!kinds[@]}"; do
        label=${kinds[i]}
        link=${links[i]}
        if [[ $label == vmess ]]; then
            [[ $link == vmess://* ]] || fail 'VMess 連結格式無效'
            links[i]=$(printf '%s\n' "${link#vmess://}" | jq -Rer --arg old "$old" --arg host "$host" '
                @base64d | fromjson | if .add == $old then .add=$host else error("節點地址不一致") end |
                "vmess://" + (tojson | @base64)')
        else
            scheme=$label
            case "$label" in reality) scheme=vless ;; hy2) scheme=hysteria2 ;; esac
            authority=${link%%\?*}
            [[ $link == "$scheme://"*"@"*"?"* && ${authority##*@} == "$old_uri:"* ]] ||
                fail '分享連結的協議或地址不一致'
            links[i]="${authority%@*}@$uri:${authority##*:}?${link#*\?}"
        fi
        { printf '%s\n' "${links[i]}" | base64 -w0; printf '\n'; } >"$scratch/address/$label.sub"
    done
    printf '%s\n' "${links[@]}" >"$scratch/address/links.txt"
    { base64 -w0 "$scratch/address/links.txt"; printf '\n'; } >"$scratch/address/all.sub"

    domain=$(jq -r '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$config")
    files=("$dir/links.txt")
    for label in "${kinds[@]}" all; do
        jq -e --arg old "$old" --arg host "$host" --arg label "$label" '
            [.outbounds[] | select(has("server_port"))] as $nodes |
            if ($nodes | length) != (if $label == "all" then 5 else 1 end) or
               any($nodes[]; .server != $old) then error("客戶端配置地址不一致")
            else .outbounds |= map(if has("server_port") then .server=$host else . end) end
        ' "$dir/$label.json" >"$scratch/address/$label.json"
        check "$scratch/address/$label.json"
        for ext in json sub; do
            files+=("$dir/$label.$ext")
            file="$profiles/five/$label.$ext"
            if [[ -f $file ]]; then
                valid_domain "$domain"
                auth_required "$domain" "/profiles/five/$label.$ext"
                published+=("$label.$ext")
            fi
        done
    done

    local backup
    backup=$(mktemp -d "$(dirname -- "$config")/address-before.XXXXXX")
    printf '%s\n' "${files[@]}" >"$backup/paths"
    for i in "${!files[@]}"; do private_put "$backup/$i" <"${files[i]}"; done
    address_paths=("${files[@]}")
    address_backup=$backup
    for file in "${files[@]}"; do
        private_put "$file" <"$scratch/address/${file##*/}" || fail '更新客戶端配置失敗，正在回退'
    done
    publish_profile_batch "$scratch/address" "$domain" false "${dual_args[@]}" "${published[@]}"
    address_backup='' publish_inode=''
    finish_profile_batch 0
    printf '節點地址已重新整理。備份位於 %s\n' "$backup"
    echo '請重新匯入節點或重新整理訂閱，並核對訂閱域名的 A/AAAA 記錄。'
}

print_link() { printf '%s%s%s\n' "$yellow" "$1" "$reset"; }

brand_five_json() {
    jq --arg vless "${aliases[0]}" --arg vmess "${aliases[1]}" --arg hy2 "${aliases[2]}" \
        --arg tuic "${aliases[3]}" --arg anytls "${aliases[4]}" '
        {vless:$vless,vmess:$vmess,hysteria2:$hy2,tuic:$tuic,anytls:$anytls} as $names |
        (.outbounds | map(select($names[.type]) | {key:.tag,value:$names[.type]}) | from_entries) as $tags |
        def alias: $tags[.] // .;
        .outbounds |= map(
            if .tag == "PROXY" and .type == "selector" then
                .outbounds |= map(alias) | .default |= alias
            else .tag |= alias end
        )
    ' "$@"
}

refresh_five_aliases() {
    local dir=$1 i label link
    local links=()
    mapfile -t links <"$dir/links.txt"
    [[ ${#links[@]} == ${#aliases[@]} ]] || fail '五協議連結檔案不完整'
    for i in "${!aliases[@]}"; do
        link=${links[i]}
        if [[ $link == vmess://* ]]; then
            links[i]=$(printf '%s\n' "${link#vmess://}" | jq -Rer --arg label "${aliases[i]}" '
                "vmess://" + (@base64d | fromjson | .ps=$label | tojson | @base64)
            ')
        else
            links[i]="${link%#*}#${encoded_aliases[i]}"
        fi
    done
    printf '%s\n' "${links[@]}" >"$scratch/jc-links.txt"
    for i in "${!kinds[@]}" all; do
        if [[ $i == all ]]; then label=all; else label=${kinds[i]}; fi
        brand_five_json "$dir/$label.json" >"$scratch/$label.json"
        {
            if [[ $label == all ]]; then cat "$scratch/jc-links.txt"
            else printf '%s\n' "${links[i]}"; fi | base64 -w0
            printf '\n'
        } >"$scratch/$label.sub"
    done
    for label in "${kinds[@]}" all; do
        local ext
        for ext in json sub; do
            if ! cmp -s "$scratch/$label.$ext" "$dir/$label.$ext"; then
                private_put "$dir/$label.$ext" <"$scratch/$label.$ext"
            fi
        done
    done
    if ! cmp -s "$scratch/jc-links.txt" "$dir/links.txt"; then
        private_put "$dir/links.txt" <"$scratch/jc-links.txt"
    fi
}

show_qr() {
    print_link "$1"
    if command -v qrencode >/dev/null; then printf '%s' "$1" | qrencode -t ANSIUTF8 -m 2; fi
}

share_picker() {
    local base=$1 selection i
    shift
    local links=("$@")
    while true; do
        printf '\n %s%s節點分享%s  %s選擇要顯示的連結與 QR Code%s\n' "$bold" "$accent" "$reset" "$muted" "$reset"
        for i in "${!aliases[@]}"; do
            printf ' %s%d%s  %s\n' "$accent" "$((i+1))" "$reset" "${aliases[i]}"
        done
        printf ' %s6%s  複製全部連結\n' "$accent" "$reset"
        if [[ -n $base ]]; then printf ' %s7%s  聚合訂閱 QR Code\n' "$accent" "$reset"; fi
        printf ' %s0%s  返回\n' "$accent" "$reset"
        IFS= read -r -p '選擇節點 [Enter 返回]：' selection || return 0
        case "$selection" in
            0|'') return 0 ;;
            6) printf '\n%s\n' '全部節點連結（含憑據）'; printf '%s\n' "${links[@]}" ;;
            [1-5])
                i=$((selection-1))
                printf '\n %s%s%s\n' "$bold" "${aliases[i]}" "$reset"
                show_qr "${links[i]}"
                if [[ -n $base ]]; then
                    printf '訂閱      '; print_link "$base/${kinds[i]}.sub"
                    printf 'sing-box  '; print_link "$base/${kinds[i]}.json"
                fi ;;
            7) if [[ -n $base ]]; then show_qr "$base/all.sub"; else echo '請選擇清單中的編號。'; fi ;;
            *) printf '請選擇清單中的編號。\n' >&2 ;;
        esac
    done
}

five_share() {
    local domain hash auth port reality_port url dir block prefix=/profiles/five
    dir="$(dirname -- "$(cfg "$five")")/profiles"
    local i=0 link label ext handshake fixed=false
    local picker=false links=()
    if [[ ${1:-} == --publish && ${JC_MENU_ACTIVE:-} == 1 && -t 0 && -t 1 ]]; then picker=true; fi
    local published=()
    local aliases=() encoded_aliases=()
    set_node_aliases
    domain=$(jq -r '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$(cfg "$five")")
    if [[ -z $domain ]]; then
        [[ ${1:-} != --publish ]] || fail '無自有域名模式請使用本地配置匯出'
        refresh_five_aliases "$dir"
        local fingerprint
        mapfile -t links <"$dir/links.txt"
        if [[ ${1:-} == --v2rayn ]]; then
            echo '相容連結會讓 TUIC 和 AnyTLS 跳過伺服器憑證驗證。請僅在確認風險後匯入。'
            jc_confirm '產生相容連結？' N || return 0
            fingerprint=$(openssl x509 -in "$(dirname -- "$dir")/local-tls.crt" -outform DER |
                sha256sum | cut -d' ' -f1) || fail '無法讀取伺服器憑證指紋'
            links[2]="${links[2]%#*}&pinSHA256=$fingerprint#${links[2]##*#}"
            links[3]="${links[3]%#*}&allow_insecure=1#${links[3]##*#}"
            links[4]="${links[4]%#*}&insecure=1#${links[4]##*#}"
            echo 'HY2 連結包含憑證指紋。請用 v2rayN 匯入後分別測試連線。'
        else
            printf '建議透過 SSH 下載並匯入 %s/all.json；HY2、TUIC 與 AnyTLS 已固定伺服器公鑰。\n' "$dir"
            echo 'VLESS、VMess 可直接匯入連結。若使用其他三項的 QR Code，請在客戶端設定伺服器憑證。'
        fi
        printf '五協議節點連結與二維碼（含憑據）\n'
        for link in "${links[@]}"; do
            printf '\n[%s]\n' "${aliases[i]}"
            show_qr "$link"
            i=$((i+1))
        done
        printf '\n全部節點連結（每行一個）\n'
        for link in "${links[@]}"; do print_link "$link"; done
        printf '\n本地 sing-box 配置（透過 SSH 下載）\n'
        for i in "${!kinds[@]}"; do
            printf '  %-25s %s/%s.json\n' "${aliases[i]}" "$dir" "${kinds[i]}"
        done
        printf '  五協議聚合：%s/all.json\n' "$dir"
        printf '  伺服器憑證：%s/local-tls.crt\n' "$(dirname -- "$dir")"
        echo '本模式透過本地配置匯入。HTTPS 單節點和聚合訂閱請使用自有域名模式。'
        return
    fi
    [[ ${1:-} != --v2rayn ]] || fail '相容連結僅用於無自有域名模式'
    valid_domain "$domain"
    reality_port=$(jq -er '.inbounds[0].listen_port' "$(cfg "$five")")
    port_number "$reality_port" || fail 'REALITY 埠無效'
    handshake=$(jq -er '.inbounds[0].tls.reality.handshake.server' "$(cfg "$five")")
    block=''
    if [[ -r $caddyfile ]]; then block=$(site_block "$domain"); fi
    if [[ $handshake != 127.0.0.1 || ${2:-} == --fixed ]] || fixed_subscription_block "$block"; then
        fixed=true
    fi
    port=$reality_port
    if $fixed; then port=8443; fi
    url="https://$domain"
    if [[ $port != 443 ]]; then url+=":$port"; fi
    refresh_five_aliases "$dir"
    if [[ ${1:-} == --publish ]]; then
        if [[ $block != *"handle_path $prefix/*"* ]]; then
            [[ $(grep -cxF "$domain:8443 {" "$caddyfile") == 1 ]] || fail '未找到唯一的 8443 站點'
            auth_block
            cat >"$scratch/block" <<CADDY
    handle_path $prefix/* {
        $auth {
            lax $hash
        }
        header Cache-Control "no-store"
        root * $profiles/five
        file_server
    }
CADDY
            awk -v marker="$domain:8443 {" -v block="$scratch/block" '
              {print} $0 == marker {while ((getline line < block) > 0) print line}
            ' "$caddyfile" >"$scratch/Caddyfile"
            reload_site "$scratch/Caddyfile"
        fi
        for label in "${kinds[@]}" all; do
            for ext in json sub; do
                test -s "$dir/$label.$ext"
                auth_required "$domain" "$prefix/$label.$ext"
                published+=("$label.$ext")
            done
        done
        if $fixed; then enable_fixed_subscription "$domain"; fi
        publish_profile_batch "$dir" "$domain" "$fixed" "${published[@]}"
        if $fixed; then
            fw_commit || fail '無法儲存 HTTPS 訂閱防火牆規則'
            echo '固定訂閱入口使用 TCP 8443。請核對雲防火牆並從外網驗證 HTTPS 訂閱。'
        fi
        site_backup='' publish_inode=''
        finish_profile_batch 0
    fi
    printf '%s連結和二維碼含節點憑據，請勿公開分享。%s\n' "$yellow" "$reset"
    if ! $picker; then
        while IFS= read -r link; do
            label=${kinds[i]}
            printf '\n%s[%s]%s\n' "$accent" "${aliases[i]}" "$reset"
            show_qr "$link"
            if [[ ${1:-} == --publish ]]; then
                printf '訂閱 '; print_link "$url$prefix/$label.sub"
                printf 'sing-box '; print_link "$url$prefix/$label.json"
            fi
            i=$((i+1))
        done <"$dir/links.txt"
        printf '\n%s全部節點連結%s\n' "$accent" "$reset"
        while IFS= read -r link; do print_link "$link"; done <"$dir/links.txt"
    fi
    if [[ ${1:-} == --publish ]]; then
        printf '\n%s聚合訂閱，使用者名稱 lax%s\n' "$accent" "$reset"
        if $picker; then print_link "$url$prefix/all.sub"; else show_qr "$url$prefix/all.sub"; fi
        if $fixed; then
            printf 'Mihomo YAML 訂閱 '; print_link "$url$prefix/all.yaml"
            if dual_profiles_exist; then
                printf 'IPv4 訂閱 '; print_link "$url$prefix/ipv4.yaml"
                printf 'IPv6 訂閱 '; print_link "$url$prefix/ipv6.yaml"
            fi
        else
            echo '要取得可在換埠後繼續重新整理的 Mihomo 訂閱，請選擇「啟用固定 HTTPS 訂閱入口」。'
        fi
        printf '聚合 sing-box JSON '; print_link "$url$prefix/all.json"
        if $fixed && [[ $handshake == 127.0.0.1 ]]; then
            local legacy_url="https://$domain"
            if [[ $reality_port != 443 ]]; then legacy_url+=":$reality_port"; fi
            printf '當前 REALITY 入口（舊訂閱可繼續使用） '; print_link "$legacy_url$prefix/all.sub"
        fi
    fi
    if $picker; then
        mapfile -t links <"$dir/links.txt"
        share_picker "$url$prefix" "${links[@]}"
    fi
}

five_certificate_path() {
    jq -er 'first(.inbounds[] | select(.type == "hysteria2") |
        .tls.certificate_path | strings | select(length > 0))' "$1"
}

five_certificate() {
    local config cert
    config=$(cfg "$five")
    [[ -s $config ]] || fail '請先完成五協議部署'
    cert=$(five_certificate_path "$config") || fail '配置裡沒有可讀取的 TLS 憑證路徑'
    [[ -r $cert ]] || fail '找不到配置使用的 TLS 憑證檔案'
    printf '憑證檔案：%s\n' "$cert"
    openssl x509 -in "$cert" -noout -subject -issuer -startdate -enddate ||
        fail '無法讀取憑證資訊'
    if ! openssl x509 -in "$cert" -noout -checkend 0 >/dev/null; then
        fail '本機 TLS 憑證已過期'
    fi
    if openssl x509 -in "$cert" -noout -checkend 1209600 >/dev/null; then
        printf '%s\n' '本機憑證距離到期超過 14 天。'
    else
        printf '%s\n' '本機憑證將在 14 天內到期。'
    fi
}

five_check() {
    local config
    config=$(cfg "$five")
    [[ -s $config ]] || fail '請先完成五協議部署'
    [[ -x $core ]] || fail '找不到 sing-box 核心'
    check "$config" || fail '服務端配置校驗失敗'
    printf '%s\n' '當前服務端配置透過 sing-box check。'
}

health_listeners() {
    local config=$1 pid=$2 i port flag rows result
    local names=(VLESS-REALITY 'VMess WS' 'Hysteria 2' TUIC AnyTLS)
    for i in "${!node_types[@]}"; do
        port=$(jq -er --arg type "${node_types[i]}" '
            [.inbounds[] | select(.type==$type) | .listen_port] |
            select(length==1) | .[0] | numbers' "$config" 2>/dev/null) || port=''
        if ! port_number "$port"; then
            printf '%s %s：埠設定無效或缺少\n' "${names[i]}" "${protocols[i]^^}"
            continue
        fi
        flag=-lntp
        if [[ ${protocols[i]} == udp ]]; then flag=-lnup; fi
        if ! rows=$(ss -H "$flag" "( sport = :$port )" 2>/dev/null); then result=無法讀取監聽
        elif [[ -z $rows ]]; then result=未監聽
        elif [[ -z $pid ]]; then result=有監聽但無法確認服務歸屬
        elif [[ $rows == *"pid=$pid,"* ]]; then result=服務已監聽
        else result=未找到屬於此服務的監聽
        fi
        # Tab 後只放本機詳細資料；分享摘要只取前面的固定狀態文字。
        printf '%s %s：%s\t埠 %s\n' "${names[i]}" "${protocols[i]^^}" "$result" "$port"
    done
}

health_certificate() {
    local cert dates start end now days
    cert=$(five_certificate_path "$1" 2>/dev/null) &&
        dates=$(openssl x509 -in "$cert" -noout -startdate -enddate 2>/dev/null) &&
        start=$(date -u -d "$(sed -n 's/^notBefore=//p' <<<"$dates")" +%s 2>/dev/null) &&
        end=$(date -u -d "$(sed -n 's/^notAfter=//p' <<<"$dates")" +%s 2>/dev/null) ||
        { echo 'TLS 憑證：無法讀取有效期間'; return; }
    now=$(date +%s)
    days=$(( (end - now + 86399) / 86400 ))
    if (( now < start )); then echo 'TLS 憑證：尚未生效'
    elif (( now >= end )); then echo 'TLS 憑證：已過期'
    elif (( days <= 14 )); then printf 'TLS 憑證：即將到期（剩餘 %d 天）\n' "$days"
    else printf 'TLS 憑證：有效（剩餘 %d 天）\n' "$days"; fi
}

# 只探測本機 Caddy，保留 TLS 憑證驗證與 SNI。回應、密碼與原始錯誤不進入報告。
health_https() {
    local domain=$1 addr=$2 file=$3 name=$4 code
    local args=(--noproxy '*' --connect-timeout 2 --max-time 5 -sS
        --resolve "$domain:8443:$addr" "https://$domain:8443/profiles/five/$file")
    if ! code=$(curl -q "${args[@]}" -D "$work/headers" -o /dev/null -w '%{http_code}' 2>/dev/null); then
        printf '%s：本機 HTTPS／TLS 連線失敗\n' "$name"; return
    fi
    if [[ $code != 401 ]] || ! grep -Eiq '^www-authenticate:[[:space:]]*Basic([[:space:]]|$)' "$work/headers"; then
        printf '%s：異常，匿名請求未收到 Basic 認證挑戰\n' "$name"; return
    fi
    if [[ ! -s $profiles/five/$file ]]; then
        printf '%s：匿名已拒絕，但發布檔案缺漏或為空\n' "$name"; return
    fi
    if [[ -z $auth ]]; then
        printf '%s：匿名已拒絕（401），帳密下載尚未驗證\n' "$name"; return
    fi
    if ! code=$(printf 'Authorization: Basic %s\n' "$auth" |
        curl -q "${args[@]}" -H @- -o "$work/body" -w '%{http_code}' 2>/dev/null); then
        printf '%s：認證下載連線失敗\n' "$name"
    elif [[ $code == 401 || $code == 403 ]]; then printf '%s：帳密遭拒\n' "$name"
    elif [[ $code == 200 ]] && cmp -s "$work/body" "$profiles/five/$file"; then
        printf '%s：匿名已拒絕（401），帳密下載成功（200）且內容一致\n' "$name"
    else printf '%s：下載狀態或內容異常\n' "$name"; fi
}

health_subscriptions() (
    local config=$1 mode=$2 domain block family address file auth='' pass='' work
    local all_json="${config%/*}/profiles/all.json"
    domain=$(jq -r '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$config" 2>/dev/null) ||
        { echo '訂閱：無法讀取設定'; return; }
    if [[ -z $domain && -f ${config%/*}/local-tls.crt ]] && ! dual_profiles_exist; then
        echo 'HTTPS／雙棧訂閱：自簽部署，使用本機匯出'; return
    fi
    if ! (valid_domain "$domain") >/dev/null 2>&1; then echo 'HTTPS／雙棧訂閱：訂閱網域設定無效'; return; fi
    block=$(site_block "$domain" 2>/dev/null) || block=''
    if [[ $block != *'handle_path /profiles/five/*'* && ! -e $profiles/five/all.sub ]] && ! dual_profiles_exist; then
        echo 'HTTPS／雙棧訂閱：尚未發布'; return
    fi
    work=$(mktemp -d) || { echo '訂閱：無法建立私有暫存目錄'; return; }
    trap 'rm -rf -- "$work"' EXIT
    if [[ $mode == --login ]]; then
        if IFS= read -rs -p '訂閱密碼（隱藏輸入，Enter 略過）：' pass && [[ -n $pass ]]; then
            auth=$(printf 'lax:%s' "$pass" | base64 -w0)
        fi
        unset pass
        printf '\n' >&2
    fi
    health_https "$domain" 127.0.0.1 all.sub 'HTTPS 認證（本機 Caddy）'
    if ! dual_profiles_exist; then echo '雙棧 Mihomo：尚未啟用'; return; fi
    if fixed_subscription_block "$block" && dual_listeners_ready "$config" >/dev/null 2>&1; then
        echo '雙棧監聽：五個節點均已就緒'
    else echo '雙棧監聽：固定入口或雙棧監聽未就緒'; fi
    for family in 4 6; do
        file="ipv$family.yaml"
        if address=$(published_family_address "$family" 2>/dev/null) &&
            { printf '# SingDeck IPv%s %s\n' "$family" "$address" && render_mihomo "$all_json" "$address"; } >"$work/expected" 2>/dev/null &&
            cmp -s "$work/expected" "$profiles/five/$file"; then
            printf 'Mihomo IPv%s：五節點與群組內容一致\n' "$family"
        else
            printf 'Mihomo IPv%s：檔案缺漏、位址或內容異常\n' "$family"
        fi
        if [[ $family == 4 ]]; then address=127.0.0.1; else address='[::1]'; fi
        health_https "$domain" "$address" "$file" "HTTPS IPv$family"
    done
)

five_health() {
    local mode=${1:-} config state pid='' stopped=false
    config=$(cfg "$five")
    state=$(systemctl show -p ActiveState --value "$five" 2>/dev/null) || state=unknown
    case "$state" in
        active) echo '五協定服務：運行中'
            pid=$(systemctl show -p MainPID --value "$five" 2>/dev/null) || pid=''
            if [[ ! $pid =~ ^[1-9][0-9]*$ || $(readlink "/proc/$pid/exe" 2>/dev/null) != "$core" ]]; then pid=''; fi ;;
        inactive|failed) echo '五協定服務：已停止或啟動失敗'; stopped=true ;;
        activating|deactivating|reloading) echo '五協定服務：狀態切換中' ;;
        *) echo '五協定服務：無法查詢' ;;
    esac
    if [[ -s $config ]]; then
        if [[ -x $core ]] && check "$config" >/dev/null 2>&1; then echo '服務設定：通過校驗'
        else echo '服務設定：無法通過校驗'; fi
        health_listeners "$config" "$pid"
        health_certificate "$config"
        health_subscriptions "$config" "$mode"
    else
        echo '部署：找不到五協定設定，節點、憑證及訂閱未檢查'
        stopped=false
    fi
    echo '公網 DNS、雲端防火牆與外部客戶端握手：待外部驗證'
    if $stopped; then return 3; fi
    return 0
}

five_control() {
    [[ -s $(cfg "$five") ]] || fail '請先完成五協議部署'
    case $1 in
        start)
            five_check
            restart_managed "$five" start || fail '啟動或監聽檢查失敗，請檢視執行日誌'
            echo '五協定服務已啟動，監聽檢查通過。' ;;
        restart)
            five_check
            restart_managed "$five" || fail '重啟或監聽檢查失敗，請檢視執行日誌'
            printf '%s\n' '五協議服務已重啟，節點埠均已監聽。' ;;
        stop)
            systemctl stop "$five" || fail '停止五協議服務失敗'
            printf '%s\n' '五協議服務已停止。' ;;
    esac
}

five_summary() {
    local brief=${1:-} config rows domain cert expiry now days cert_state='' cert_color='' port handshake block
    config=$(cfg "$five")
    if [[ $brief != --brief ]]; then
        rows=$(jq -er '
            {"vless":"REALITY","vmess":"VMess WS","hysteria2":"Hysteria 2","tuic":"TUIC","anytls":"AnyTLS"} as $names |
            .inbounds[] | select($names[.type] and (.listen_port | type == "number")) |
            [$names[.type], (if .type == "hysteria2" or .type == "tuic" then "UDP" else "TCP" end),
             .listen_port, (if .type == "vless" then
                (.tls.server_name // "" | select(test("^[A-Za-z0-9.-]*$")))
             else "" end)] | @tsv
        ' "$config" 2>/dev/null) || { echo ' 無法讀取五協議節點配置。'; return; }
        local name transport sni
        if [[ ${JC_MENU_ACTIVE:-} == 1 ]]; then
            printf ' %s協定         傳輸  連線埠%s\n' "$muted" "$reset"
        fi
        while IFS=$'\t' read -r name transport port sni; do
            if [[ ${JC_MENU_ACTIVE:-} == 1 ]]; then
                printf ' %-12s %s%-4s%s  %s' "$name" "$muted" "$transport" "$reset" "$port"
            else
                printf ' %-12s %s %s' "$name" "$transport" "$port"
            fi
            if [[ -n $sni ]]; then printf '   SNI: %s' "$sni"; fi
            printf '\n'
        done <<<"$rows"
    fi

    domain=$(jq -r '.inbounds[] | select(.type=="vmess") | .tls.server_name // empty' "$config")
    cert=$(five_certificate_path "$config") || cert=''
    if [[ -r $cert ]] && expiry=$(openssl x509 -in "$cert" -enddate -noout 2>/dev/null) &&
        expiry=$(date -u -d "${expiry#notAfter=}" +%s 2>/dev/null); then
        now=$(date -u +%s)
        if (( expiry <= now )); then
            printf ' TLS 憑證     %s已過期%s\n' "$red" "$reset"
        else
            days=$(( (expiry - now + 86399) / 86400 ))
            if (( days <= 14 )); then
                cert_state=即將到期; cert_color=$yellow
            else
                cert_state=有效; cert_color=$green
            fi
            printf ' TLS 憑證     %s%s%s%s · 剩餘 %s 天%s\n' "$cert_color" "$cert_state" "$reset" "${muted:-}" "$days" "$reset"
        fi
    else
        printf ' TLS 憑證     %s無法讀取有效期%s\n' "$yellow" "$reset"
    fi

    block=''
    if [[ -r $caddyfile ]] && (valid_domain "$domain") >/dev/null 2>&1; then
        block=$(site_block "$domain")
    fi
    if [[ $block == *'handle_path /profiles/five/*'* &&
        -s $profiles/five/all.json && -s $profiles/five/all.sub ]]; then
        port=$(jq -r '.inbounds[] | select(.type=="vless") | .listen_port' "$config")
        handshake=$(jq -r '.inbounds[] | select(.type=="vless") | .tls.reality.handshake.server' "$config")
        if fixed_subscription_block "$block"; then
            if [[ $brief == --brief ]]; then
                printf ' HTTPS 訂閱   %s已發布（固定入口）%s\n' "$green" "$reset"
            else
                printf ' HTTPS 訂閱   %s已發布 · TCP 8443（固定入口）%s\n' "$green" "$reset"
            fi
        elif [[ $handshake == 127.0.0.1 ]]; then
            if [[ $brief == --brief ]]; then
                printf ' HTTPS 訂閱   %s已發布%s\n' "$green" "$reset"
            else
                printf ' HTTPS 訂閱   %s已發布 · TCP %s%s\n' "$green" "$port" "$reset"
            fi
        else
            printf ' HTTPS 訂閱   %s固定入口未啟用%s\n' "${yellow:-}" "$reset"
        fi
    else
        printf ' HTTPS 訂閱   %s尚未發布%s\n' "${muted:-}" "$reset"
    fi
}

help_text() {
    cat <<'HELP'
SingDeck
  packages [--no-caddy] [--restart-managed] [--version VERSION]
  uninstall
  site DOMAIN
  firewall-status
  firewall-cleanup
  status [DOMAIN]
  five DOMAIN|- IP [--ports P1,P2,P3,P4,P5] [--uuid UUID] [--reality-target DOMAIN] [--reality-sni DOMAIN] [--preset-names HOST,HY2,TUIC,ANYTLS] [--template FILE] [--prepare-site yes]
  five-share [--publish [--fixed]|--v2rayn]
  five-port PROTOCOL PORT
  five-rotate uuid|hy2|tuic|anytls|all
  five-domain DOMAIN
  five-control start|restart|stop
  five-certificate
  five-check
  five-health [--login]
  five-dual OTHER_FAMILY_IP
  five-address IP|--ipv4|--ipv6
HELP
}

command_name=${1:---help}
case "$command_name" in --help|-h) help_text; exit 0;; esac
if [[ $command_name == five-service ]]; then printf '%s\n' "$five"; exit 0; fi
shift
[[ $OSTYPE == linux* && $EUID == 0 ]] || fail '請在 Ubuntu/Debian VPS 的 root 會話中執行'
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/ui.sh"
if [[ ${JC_MENU_ACTIVE:-} == 1 ]]; then jc_ui_theme menu; else jc_ui_theme command; fi
if [[ $command_name == reality-probe ]]; then
    [[ $# == 1 || $# == 2 ]] || fail '缺少 REALITY 目標域名'
    valid_domain "$1"
    if [[ $# == 2 ]]; then valid_domain "$2"; fi
    reality_target_ready "$@"
    exit
fi
if [[ $command_name == detect-address ]]; then
    [[ $# == 1 ]] || fail '缺少地址族'
    detect_public_address "$1"
    exit
fi
if [[ $command_name == five-summary ]]; then
    [[ $# == 0 || ( $# == 1 && $1 == --brief ) ]] || fail '用法 five-summary [--brief]'
    five_summary "$@"
    exit
fi
case "$command_name" in
    five-certificate) [[ $# == 0 ]] || fail '用法 five-certificate'; five_certificate; exit ;;
    five-health)
        [[ $# == 0 || ( $# == 1 && $1 == --login ) ]] || fail '用法 five-health [--login]'
        five_health "$@"; exit ;;
    five-check) [[ $# == 0 ]] || fail '用法 five-check'; five_check; exit ;;
esac
exec 9>/run/lock/sing-box-yg-plus.lock
flock -n 9 || fail '另一個 JC 操作正在執行'
scratch=$(mktemp -d)
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/firewall.sh"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
fw_load_mode
pending="$(dirname -- "$(cfg "$five")")/credential-rotation.pending"
if [[ -d $pending ]]; then
    recover_rotation "$pending" || fail "上次輪替回退未完成，私有備份位於 $pending"
fi
pending="$(dirname -- "$(cfg "$five")")/domain-migration.pending"
if [[ -d $pending ]]; then
    recover_domain "$pending" || fail "上次域名遷移回退未完成，私有備份位於 $pending"
fi
case "$command_name" in
    site|five|five-domain|five-port|uninstall|firewall-cleanup) fw_recover ;;
    five-share) if [[ ${1:-} == --publish ]]; then fw_recover; fi ;;
esac
case "$command_name" in
    firewall-status) [[ $# == 0 ]] || fail '用法 firewall-status'; fw_report ;;
    firewall-cleanup)
        [[ $# == 0 ]] || fail '用法 firewall-cleanup'
        [[ ! -e $(cfg "$five") ]] || fail '請先解除安裝 JC 節點'
        fw_prune ;;
    pick-port) [[ $# -ge 1 ]] || fail '缺少傳輸協議'; pick_port "$@";;
    validate-install)
        [[ $# -ge 2 && $# -le 4 ]] || fail '缺少域名或公網節點地址'
        if [[ $1 != - ]]; then valid_domain "$1"; fi
        valid_node_address "$2"
        parse_five_ports "${3:-}"
        if [[ -n ${4:-} ]]; then
            [[ $4 =~ ^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$ ]] || fail 'UUID 格式無效'
        fi ;;
    packages) packages "$@";;
    uninstall) [[ $# == 0 ]] || fail '用法 uninstall'; uninstall;;
    site)
        [[ $# == 1 ]] || fail '用法 site DOMAIN'
        site "$1"
        fw_commit || fail '無法儲存憑證防火牆規則'
        site_backup='';;
    status)
        [[ $# -le 1 ]] || fail '用法 status [DOMAIN]'
        systemctl --no-pager show "$five" caddy -p Id -p ActiveState -p UnitFileState -p ExecStart || true
        pid=$(systemctl show -p MainPID --value "$five" 2>/dev/null) || pid=0
        ss -lntup | awk -v pid="$pid" 'NR == 1 || (pid > 0 && $0 ~ ("pid=" pid ","))'
        ip -6 addr show scope global
        if (( $# )); then valid_domain "$1"; getent ahosts "$1"; site_curl "$1" / -fsS; printf '\n'; fi;;
    five-share)
        [[ $# == 0 || ( $# == 1 && ( $1 == --publish || $1 == --v2rayn ) ) ||
           ( $# == 2 && $1 == --publish && $2 == --fixed ) ]] ||
            fail '用法 five-share [--publish [--fixed]|--v2rayn]'
        five_share "$@";;
    five-dual) [[ $# == 1 ]] || fail '用法 five-dual OTHER_FAMILY_IP'; enable_dual_profiles "$1";;
    five-domain)
        [[ $# == 1 ]] || fail '用法 five-domain DOMAIN'
        migrate_domain "$1";;
    five-address) [[ $# == 1 ]] || fail '用法 five-address IP|--ipv4|--ipv6'; change_five_address "$1";;
    five-port) [[ $# == 2 ]] || fail '用法 five-port PROTOCOL PORT'; change_five_port "$@";;
    five-rotate) [[ $# == 1 ]] || fail '用法 five-rotate uuid|hy2|tuic|anytls|all'; rotate_five_credentials "$1";;
    five-control)
        [[ $# == 1 && ( $1 == start || $1 == restart || $1 == stop ) ]] || fail '用法 five-control start|restart|stop'
        five_control "$1" ;;
    five)
        [[ $# -ge 2 ]] || fail '缺少域名或公網節點地址'
        host=$1; arg=$2; port_text=''; uuid_text=''; reality_target=''; preset_names=''; reality_sni=''; prepare_site=''
        shift 2
        while (( $# )); do
            [[ $# -ge 2 ]] || fail "缺少 $1 的值"
            case "$1" in
                --template) template=$2;;
                --ports) port_text=$2;;
                --uuid) uuid_text=$2;;
                --reality-target) reality_target=$2;;
                --preset-names) preset_names=$2;;
                --reality-sni) reality_sni=$2;;
                --prepare-site) [[ $2 == yes && $host != - ]] || fail '憑證準備需要自有域名'; prepare_site=$2;;
                *) fail "未知引數 $1";;
            esac
            shift 2
        done
        five_deploy "$host" "$arg" "$port_text" "$uuid_text" "$reality_target" "$preset_names" "$reality_sni" "$prepare_site";;
    *) fail "未知命令 $command_name";;
esac
