#!/usr/bin/env bash
set -euo pipefail
umask 077

installed=false
action=''
if [[ ${1:-} == --installed ]]; then
    installed=true
    shift
    action=${1:-}
    if (( $# > 1 )) || [[ -n $action && $action != --check && $action != --rollback ]]; then
        printf '用法：sd [--rollback]\n' >&2
        exit 2
    fi
    dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    IFS= read -r revision <"$dir/revision"
else
    revision=${1:-main}
    if (( $# > 1 )); then
        printf '用法：bootstrap.sh [完整 Git 提交 SHA]\n' >&2
        exit 2
    fi
fi
if [[ $revision != main && ! $revision =~ ^[0-9a-f]{40}$ ]]; then
    printf '用法：bootstrap.sh [完整 Git 提交 SHA]\n' >&2
    exit 2
fi

if (( EUID != 0 )); then printf '請在 VPS 的 root 會話中執行。\n' >&2; exit 1; fi

if ! $installed; then
    if ! command -v curl >/dev/null; then
        printf '缺少依賴：curl\n' >&2
        exit 1
    fi
    printf '正在下載 SingDeck（%.7s）…\n' "$revision"
    source_url="https://raw.githubusercontent.com/LauritzWu/singdeck/$revision"
    dir=$(mktemp -d)
    trap 'rm -rf -- "$dir"' EXIT
    mkdir "$dir/lib"
    for file in manager.sh client-template.json lib/firewall.sh lib/launcher.sh lib/ui.sh; do
        curl -fsSL --retry 2 --connect-timeout 8 --max-time 25 "$source_url/$file" -o "$dir/$file"
    done
    if [[ -f ${BASH_SOURCE[0]:-} ]]; then
        cp -- "${BASH_SOURCE[0]}" "$dir/bootstrap.sh"
    else
        curl -fsSL --retry 2 --connect-timeout 8 --max-time 25 "$source_url/bootstrap.sh" -o "$dir/bootstrap.sh"
    fi
    printf '%s\n' "$revision" >"$dir/revision"
fi
(cd "$dir" && sha256sum --status --strict -c <<'SHA256'
0cf03e26d7308cd9f95130959f8e332df8860524cedfd848bb31dd8ceade87af  manager.sh
d96d8e1440c7b53ef47625820c77fe58c95a4ff0cef1f989d68c53ff099a7d7b  client-template.json
ffa7c81ee975ffa48710f7ebc727162dc8d1885e1dede5fbc3b8926301b417be  lib/firewall.sh
be1ef357a808c5f4490c82f2292501528fcd7e23cccc82169453638de2c58645  lib/launcher.sh
42ed3d67c41c3ed29ea0f2d41d477b66738f0924cda9b60cc0dc51d1f86dd1bf  lib/ui.sh
SHA256
) || { printf 'JC 程式校驗失敗，請重新安裝該版本。\n' >&2; exit 1; }
if [[ $action == --check ]]; then exit 0; fi
source "$dir/lib/launcher.sh"
if [[ $action == --rollback ]]; then
    jc_switch_bundle --rollback
    exit
fi
source "$dir/lib/firewall.sh"
source "$dir/lib/ui.sh"

duo() {
    JC_MENU_ACTIVE=1 bash "$dir/manager.sh" "$@" </dev/tty
}
five_service=$(bash "$dir/manager.sh" five-service)

pause_menu() {
    read -r -p '按 Enter 返回選單：' </dev/tty || true
}

choose_preset_name() {
    local -n chosen_name=$1
    local selection i
    shift
    local candidates=("$@")
    for i in "${!candidates[@]}"; do option "$((i + 1))" "${candidates[i]}"; done
    choose
    [[ $selection =~ ^[1-9]$ ]] && (( selection <= ${#candidates[@]} )) || return 1
    chosen_name=${candidates[selection-1]}
}

choose_preset_reality() {
    local -n target=$1
    local selection candidate i preferred='' auto=false
    shift
    if [[ ${1:-} == --auto ]]; then auto=true; shift; fi
    local candidates=("$@")
    if ! $auto; then
        heading 'VLESS · REALITY 握手目標'
        for i in "${!candidates[@]}"; do option "$((i + 1))" "${candidates[i]}"; done
        option 9 '自動探測可用目標'
        while true; do
            choose
            case "$selection" in
                0) return 1 ;;
                9) preferred=''; break ;;
                [1-8]) preferred=${candidates[selection-1]}; break ;;
                *) echo '無效選項。' ;;
            esac
        done
    fi
    if [[ -n $preferred ]]; then
        if duo reality-probe "$preferred"; then
            target=$preferred
            return 0
        fi
        printf '%s 未透過探測，自動嘗試其他目標。\n' "$preferred"
    fi
    for candidate in "${candidates[@]}"; do
        [[ $candidate != "$preferred" ]] || continue
        printf '正在探測 %s…\n' "$candidate"
        if duo reality-probe "$candidate"; then
            target=$candidate
            return 0
        fi
    done
    echo '候選站點均未透過探測。請檢查 VPS 出站 TCP 443 和 DNS。'
    return 2
}

five_deployed() {
    [[ -e /etc/$five_service/config.json || -e /etc/systemd/system/$five_service.service ]]
}

self_signed_export_menu() {
    local selection
    option 1 '檢視公鑰固定 JSON 與一般節點連結（預設）'
    option 2 '產生 v2rayN 相容連結與 QR Code（需明確確認）'
    option 3 '稍後檢視'
    choose
    case "$selection" in
        1) duo five-share || return 1 ;;
        2) duo five-share --v2rayn || return 1 ;;
    esac
}

quick_install() {
    local domain ip ports='' uuid version='' port protocol resolved reality_target='' target_index candidate
    local mode=1 reality_sni='' preset_names='' preset_name automatic=false
    local reality_args=()
    local preset_values=() package_args=()
    local reality_targets=(aws.amazon.com www.microsoft.com www.cloudflare.com www.amazon.com dl.google.com www.samsung.com www.intel.com)
    local protocol_ports=() protocol_labels=('VLESS / REALITY (TCP)' 'VMess WS (TCP)' 'Hysteria 2 (UDP)' 'TUIC (UDP)' 'AnyTLS (TCP)')
    local selection port_mode index
    local transports=(tcp tcp udp udp tcp)
    if five_deployed; then
        echo '已檢測到五協議配置。請到 4 管理服務，或到 5 檢視節點與訂閱。'
        return 0
    fi

    heading '一鍵安裝 sing-box · 五協議'
    printf '%s\n' 'REALITY / VMess WS + TLS / Hysteria 2 / TUIC / AnyTLS' \
        '公信憑證模式需要將站點域名解析到 VPS，並放行公網 TCP 80。'
    heading '1/5  官方核心'
    option 1 '使用已安裝的官方核心；新機安裝 APT 穩定版'
        option 2 '指定官方 APT 版本（執行中的 JC 服務會短暫重啟）'
    choose
    case "$selection" in
        0) return 0 ;;
        1) ;;
        2)
            apt-cache madison sing-box || true
            read -r -p '完整 APT 版本號（0 返回）：' version </dev/tty || return 1
            [[ $version != 0 ]] || return 0
            [[ $version =~ ^[0-9][0-9A-Za-z.+:~\-]*$ ]] || { echo '版本號格式無效。'; return 1; } ;;
        *) echo '無效選項。'; return 1 ;;
    esac
    heading '2/5  域名和憑證'
    option 1 '自有域名與公信憑證'
    option 2 '無自有域名 · 全自動自籤'
    choose
    case "$selection" in
        0) return 0 ;;
        1|2) mode=$selection ;;
        *) echo '無效選項。'; return 1 ;;
    esac
    if [[ $mode == 2 ]]; then
        domain=-
        package_args=(--no-caddy)
        option 1 '全自動（優先 IPv4，失敗時嘗試 IPv6）'
        option 2 '高階調整（手動填寫 IPv4 / IPv6，按協議選站點）'
        choose
        case "$selection" in
            0) return 0 ;;
            1)
                automatic=true
                reality_args=(--auto)
                ip=$(duo detect-address 4 2>/dev/null) || ip=$(duo detect-address 6 2>/dev/null) ||
                    { echo '無法自動檢測公網 IP，請返回模式二並選擇高階調整。'; return 1; }
                preset_values=(www.bing.com www.bing.com www.bing.com www.bing.com)
                ;;
            2) ;;
            *) echo '無效選項。'; return 1 ;;
        esac
        choose_preset_reality reality_target "${reality_args[@]}" apple.com "${reality_targets[@]}" || {
            [[ $? == 1 ]] && return 0
            return 1
        }
        if ! $automatic; then
            printf '已選 REALITY 目標與 SNI：%s\n' "$reality_target"
            for protocol in 'VMess WS Host' 'Hysteria 2 SNI' 'TUIC SNI' 'AnyTLS SNI'; do
                heading "$protocol"
                choose_preset_name preset_name www.bing.com www.microsoft.com www.cloudflare.com www.amazon.com || return 0
                preset_values+=("$preset_name")
            done
        fi
        preset_names=$(IFS=,; printf '%s' "${preset_values[*]}")
    else
        heading 'REALITY 握手目標'
        option 1 '使用自己的域名作為 REALITY 目標'
        option 2 '從常用站點手動選擇 REALITY 目標'
        option 3 '自動探測並選擇常用 REALITY 目標'
        option 4 '手動輸入其他 REALITY 目標域名'
        choose
        case "$selection" in
            0) return 0 ;;
            1) ;;
            2)
                heading 'REALITY 握手目標'
                for target_index in "${!reality_targets[@]}"; do
                    option "$((target_index + 1))" "${reality_targets[target_index]}"
                done
                choose
                case "$selection" in
                    0) return 0 ;;
                    [1-7]) reality_target=${reality_targets[selection-1]} ;;
                    *) echo '無效選項。'; return 1 ;;
                esac
                ;;
            3)
                echo '正在從 VPS 探測候選站點的 TLS 1.3 和 HTTP/2…'
                for candidate in "${reality_targets[@]}"; do
                    if duo reality-probe "$candidate"; then
                        reality_target=$candidate
                        break
                    fi
                done
                [[ -n $reality_target ]] || { echo '暫未找到可用目標，請重試或手動選擇。'; return 1; }
                ;;
            4)
                read -r -p 'REALITY 目標域名（0 返回）：' reality_target </dev/tty || return 1
                [[ $reality_target != 0 ]] || return 0
                read -r -p "REALITY SNI（Enter 使用 $reality_target，0 返回）：" reality_sni </dev/tty || return 1
                [[ $reality_sni != 0 ]] || return 0
                duo reality-probe "$reality_target" "${reality_sni:-$reality_target}" ||
                    { echo '目標未透過 TLS 1.3 和 HTTP/2 檢查。'; return 1; }
                ;;
            *) echo '無效選項。'; return 1 ;;
        esac
        if [[ -n $reality_target ]]; then
            printf 'REALITY 握手目標 %s:443 · REALITY SNI %s\n' "$reality_target" "${reality_sni:-$reality_target}"
            echo '請填寫自己的站點域名，用於另外四個協議的 TLS 憑證和 HTTPS 訂閱。'
        fi
        read -r -p '自己的站點域名（0 返回）：' domain </dev/tty || return 1
        [[ $domain != 0 ]] || return 0
        [[ $domain =~ ^[a-z0-9][a-z0-9.-]*\.[a-z][a-z0-9-]*$ ]] || { echo '請輸入有效的小寫域名。'; return 1; }
        if [[ $domain == "$reality_target" ]]; then
            echo '站點域名和外部目標相同，請選擇選項 1 使用本機 REALITY 目標。'
            return 1
        fi
    fi
    port_mode=1
    if ! $automatic; then
        read -r -p 'VPS 公網 IPv4 或 IPv6（0 返回）：' ip </dev/tty || return 1
        [[ $ip != 0 ]] || return 0
        heading '3/5  五協議埠'
        option 1 '自動選擇五個可用埠'
        option 2 '手動指定五個埠'
        choose
        case "$selection" in
            0) return 0 ;;
            1|2) port_mode=$selection ;;
            *) echo '無效選項。'; return 1 ;;
        esac
        if [[ $port_mode == 2 ]]; then
            echo '每項 Enter 自動選擇 10000–65535 內的可用埠，輸入 0 返回。'
        fi
    fi
    duo validate-install "$domain" "$ip" || return 1
    for index in "${!protocol_labels[@]}"; do
        protocol=${protocol_labels[index]}
        port=''
        if [[ $port_mode == 2 ]]; then
            while true; do
                read -r -p "$yellow$protocol 埠：$reset" port </dev/tty || return 1
                [[ $port != 0 ]] || return 0
                [[ -n $port ]] || break
                if [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )); then
                    if [[ " ${protocol_ports[*]} " != *" $port "* ]]; then break; fi
                    echo '這個埠已填寫，請換一個。'
                else
                    echo '請輸入 1–65535，或按 Enter 自動選擇。'
                fi
            done
        fi
        if [[ -z $port ]]; then
            port=$(duo pick-port "${transports[index]}" "${protocol_ports[@]}") || return 1
            if ! $automatic; then printf '  %s 已自動選定：%s%s%s\n' "$protocol" "$green" "$port" "$reset"; fi
        fi
        protocol_ports+=("$port")
    done
    ports=$(IFS=,; printf '%s' "${protocol_ports[*]}")
    if $automatic; then
        read -r uuid </proc/sys/kernel/random/uuid || return 1
    else
        heading '4/5  節點憑據'
        option 1 '自動生成 UUID（Enter 預設）'
        option 2 '自定義 UUID'
        choose
        case "$selection" in
            0) return 0 ;;
            1) read -r uuid </proc/sys/kernel/random/uuid || return 1 ;;
            2)
                read -r -p "${yellow}請輸入 UUID（0 返回）：$reset" uuid </dev/tty || return 1
                [[ $uuid != 0 ]] || return 0
                [[ -n $uuid ]] || { echo 'UUID 不能為空。'; return 1; } ;;
            *) echo '無效選項。'; return 1 ;;
        esac
    fi
    duo validate-install "$domain" "$ip" "$ports" "$uuid" || return 1
    printf '已確認 UUID：%s%s%s\n' "$green" "$uuid" "$reset"
    heading '5/5  確認安裝'
    if [[ $mode == 2 ]]; then
        printf '無自有域名 · 節點地址 %s\nREALITY %s:443 · SNI %s\n' "$ip" "$reality_target" "$reality_target"
        printf 'VMess WS Host %s\nHysteria 2 SNI %s\nTUIC SNI %s\nAnyTLS SNI %s\n' "${preset_values[@]}"
        echo 'VMess WS 不啟用 TLS。後三個協議使用公鑰固定，請匯入 sing-box JSON。'
    else
        printf '站點域名 %s · 節點地址 %s\n' "$domain" "$ip"
        if [[ -n $reality_target ]]; then
            printf 'REALITY %s:443 · SNI %s。HTTPS 訂閱使用自有域名 TCP 8443。\n' \
                "$reality_target" "${reality_sni:-$reality_target}"
        fi
    fi
    for protocol in "${!protocol_labels[@]}"; do
        port=${protocol_ports[protocol]}
        printf '  %s：%s%s%s\n' "${protocol_labels[protocol]}" "$yellow" "$port" "$reset"
    done
    duo firewall-status || return 1
    option 1 '智慧管理本機 UFW（預設）'
    option 2 '手動管理防火牆'
    choose
    local JC_FIREWALL_MODE=smart
    case "$selection" in
        1) ;;
        2) JC_FIREWALL_MODE=manual ;;
        *) return 0 ;;
    esac
    export JC_FIREWALL_MODE
    jc_confirm '開始安裝？' </dev/tty || return 0
    if [[ $mode == 1 ]] && ! certificate_ready "$domain"; then
        resolved=$(timeout 5 getent ahosts "$domain" | awk '$2 == "STREAM" && !seen[$1]++ {print $1}') || resolved=''
        if [[ -z $resolved ]]; then
            printf '%s域名 %s 尚未解析到可用地址。請檢查 A/AAAA 記錄後重試。%s\n' "$red" "$domain" "$reset" >&2
            return 1
        fi
        printf '當前 DNS 解析結果（應指向這臺 VPS）\n%s\n' "$resolved"
    fi
    if [[ -n $version ]]; then
        duo packages "${package_args[@]}" --restart-managed --version "$version" || return 1
    elif [[ ! -x /usr/bin/sing-box ]] || { [[ $mode == 1 ]] && ! command -v caddy >/dev/null; }; then
        duo packages "${package_args[@]}" || return 1
    fi
    local target_args=()
    if [[ -n $reality_target ]]; then target_args=(--reality-target "$reality_target"); fi
    if [[ -n $reality_sni ]]; then target_args+=(--reality-sni "$reality_sni"); fi
    if [[ $mode == 2 ]]; then target_args+=(--preset-names "$preset_names"); fi
    if [[ $mode == 1 ]]; then target_args+=(--prepare-site yes); fi
    duo five "$domain" "$ip" --ports "$ports" --uuid "$uuid" "${target_args[@]}" || return 1
    printf '\n%s五協議安裝成功 · 本機監聽已確認 · 已啟用開機啟動%s\n' "$green" "$reset"
    echo '請在雲防火牆放行上面列出的 TCP/UDP 埠，再從客戶端逐條驗證。'
    if [[ $mode == 2 ]]; then
        self_signed_export_menu || return 1
    else
        option 1 '檢視節點連結和配置檔案（含憑據）'
        option 2 '稍後在客戶端與訂閱選單檢視'
        choose
        if [[ $selection == 1 ]]; then duo five-share || return 1; fi
    fi
}

jc_ui_theme menu

heading() { printf '\n %s▏ %s%s%s\n' "$title" "$bold" "$1" "$reset"; }
option() { printf ' %s%s%s  %s%s%s\n' "$accent" "$1" "$reset" "${3:-$ink}" "$2" "$reset"; }
choose() {
    read -r -p "${muted}請選擇 [Enter 預設 1，${1:-0 返回}]：$reset" selection </dev/tty || exit 1
    selection=${selection:-1}
}

address_menu() {
    local selection address
    heading '重新整理節點地址'
    option 1 '檢測公網 IPv4'
    option 2 '檢測公網 IPv6'
    option 3 '手動輸入公網地址'
    choose
    case "$selection" in
        0) return ;;
        1) address=--ipv4 ;;
        2) address=--ipv6 ;;
        3)
            read -r -p '公網 IPv4 或 IPv6（0 返回）：' address </dev/tty || return
            [[ $address != 0 ]] || return ;;
        *) echo '無效選項。'; return ;;
    esac
    duo five-address "$address" || true
}

self_signed_deployment() {
    [[ -s /etc/$five_service/local-tls.crt ]] &&
        jq -e 'any(.inbounds[]; .type=="vmess" and .tls.enabled!=true)' "/etc/$five_service/config.json" >/dev/null 2>&1
}

domain_wizard() {
    local domain
    heading '自簽部署升級為自有域名'
    read -r -p '輸入直指本機的域名（Enter 返回）：' domain </dev/tty || return
    [[ -n $domain && $domain != 0 ]] || return 0
    if duo five-domain "$domain"; then
        if jc_confirm '現在發布固定 HTTPS 與 Mihomo 訂閱（TCP 8443）？' N </dev/tty; then
            duo five-share --publish --fixed || echo '節點已升級，可在「客戶端與訂閱 → 6」重試發布。'
        fi
    fi
}
client_menu() {
    local selection
    while true; do
        heading '客戶端與訂閱'
        option 1 '檢視節點連結和配置檔案'
        option 2 '釋出五協議單節點及聚合訂閱'
        option 3 '檢視五協議客戶端驗收步驟'
        option 4 '重新整理節點地址（IPv4 / IPv6）'
        if self_signed_deployment; then
            option 5 'v2rayN 相容連結與二維碼（自籤模式）'
        elif [[ -s /etc/$five_service/config.json ]]; then
            option 6 '啟用固定 HTTPS 訂閱入口（含 Mihomo YAML，TCP 8443）'
            option 7 '啟用雙棧 Mihomo 訂閱（IPv4 與 IPv6）'
        fi
        choose
        case "$selection" in
            0) return ;;
            1)
                if [[ -s /etc/$five_service/profiles/links.txt ]]; then duo five-share || true
                else echo '請先完成五協議安裝。'; fi ;;
            2) duo five-share --publish || echo '釋出未完成，請檢查上方資訊。' ;;
            3) printf '%s\n' '匯入五協議節點連結，或將 sing-box JSON 匯入客戶端。' \
                   '逐條切換為活動節點並開啟網頁，確認連線和出口地址。' ;;
            4) address_menu ;;
            5) duo five-share --v2rayn || true ;;
            6) duo five-share --publish --fixed || echo '固定入口未啟用，請檢查上方資訊。' ;;
            7)
                local primary other
                primary=$(jq -er '[.outbounds[] | select(has("server_port")) | .server] | unique | select(length==1) | .[0]' \
                    "/etc/$five_service/profiles/all.json") || { echo '請先完成節點部署。'; continue; }
                printf '目前主要節點位址：%s\n' "$primary"
                if [[ $primary == *:* ]]; then other=IPv4; else other=IPv6; fi
                read -r -p "另一個公網 $other 位址（0 返回）：" other </dev/tty || return
                [[ $other == 0 ]] || duo five-dual "$other" || true ;;
            *) echo '無效選項。' ;;
        esac
    done
}

firewall_menu() {
    while true; do
        heading '本機與雲防火牆'
        option 1 '檢視本機監聽和 UFW 狀態'
        option 2 '向已啟用的 UFW 新增 TCP 80/443、UDP 443'
        option 3 '按協議指定單個埠或埠範圍'
        option 4 '放開全部本機入站（需明確確認）'
        choose
        case "$selection" in
            0) return ;;
            3|4)
                if ! command -v ufw >/dev/null || ! LC_ALL=C ufw status | grep -q '^Status: active'; then
                    echo '需要已啟用的 UFW。雲防火牆請在服務商後臺配置。'
                    continue
                fi
                if [[ "$selection" == 4 ]]; then
                    read -r -p '所有監聽服務都將暴露。輸入 OPEN-ALL 確認：' answer </dev/tty || return
                    if [[ "$answer" == OPEN-ALL ]]; then
                        ufw insert 1 allow in from any comment 'JC open all' || true
                    fi
                else
                    read -r -p '埠和協議（如 8444/tcp 或 20000:20009/udp，0 返回）：' rule </dev/tty || return
                    if [[ "$rule" =~ ^[0-9]{1,5}(:[0-9]{1,5})?/(tcp|udp)$ ]]; then ufw allow "$rule" || true; fi
                fi ;;
            1)
                duo firewall-status || true
                ss -lntup '( sport = :22 or sport = :80 or sport = :443 or sport = :8443 )' || true
                if command -v ufw >/dev/null; then LC_ALL=C ufw status verbose || true; fi
                echo '雲防火牆請在服務商後臺放行相同埠。' ;;
            2)
                if ! command -v ufw >/dev/null || ! LC_ALL=C ufw status | grep -q '^Status: active'; then
                    echo '未發現正在執行的 UFW。請按實際防火牆和雲平臺配置處理。'
                    continue
                fi
                if jc_confirm '新增三條入站規則？' </dev/tty; then
                    ufw allow 80/tcp && ufw allow 443/tcp && ufw allow 443/udp && LC_ALL=C ufw status || true
                fi ;;
            *) echo '無效選項。' ;;
        esac
    done
}

core_menu() {
    while true; do
        heading '官方 sing-box 核心'
        option 1 '重新整理並檢視已安裝版本和 APT 候選版本'
        option 2 '安裝或升級官方穩定版'
        option 3 '安裝指定的官方 APT 版本'
        choose
        case "$selection" in
            0) return ;;
            1) apt-get update && apt-cache policy sing-box || true ;;
            3)
                apt-cache madison sing-box || true
                read -r -p '輸入完整版本號（0 返回）：' version </dev/tty || return
                [[ "$version" == 0 || -z "$version" ]] && continue
                if jc_confirm '切換版本並重啟執行中的 JC 服務（連線會短暫中斷）？' </dev/tty; then
                    duo packages --restart-managed --version "$version" || true
                fi ;;
            2)
                if jc_confirm '安裝或升級 APT 穩定版（執行中的 JC 服務會短暫重啟）？' </dev/tty; then
                    duo packages --restart-managed || true
                fi ;;
            *) echo '無效選項。' ;;
        esac
    done
}

install_shortcut() {
    local alias_path="${jc_launcher%/*}/sd"
    jc_install_launcher "$dir" "$installed" || return 1
    if [[ -L $alias_path && $(readlink -- "$alias_path") == jc ]]; then
        return 0
    fi
    if [[ -e $alias_path || -L $alias_path ]] || ! ln -sT -- jc "$alias_path"; then
        printf '無法安裝快捷命令 %s。已有同名命令時可使用 jc 開啟 SingDeck。\n' "$alias_path" >&2
        return 1
    fi
    echo 'sd 快捷命令已安裝。'
}

init_tools() {
    local missing=() pair package tool
    for pair in jq:jq qrencode:qrencode openssl:openssl iproute2:ss util-linux:flock python3:python3; do
        package=${pair%:*}; tool=${pair#*:}
        command -v "$tool" >/dev/null || missing+=("$package")
    done
    if (( ${#missing[@]} )); then
        apt-get update &&
            apt-get install -y "${missing[@]}" || return 1
    fi
    install_shortcut || printf '%s\n' '快捷命令安裝未全部完成，仍可繼續使用本次選單。' >&2
}

remove_sd_shortcut() {
    local alias_path="${jc_launcher%/*}/sd"
    if [[ ! -L $alias_path || $(readlink -- "$alias_path") != jc ]]; then
        echo '未發現由 SingDeck 安裝的 sd 快捷命令。'
        return 1
    fi
    rm -- "$alias_path"
}

shortcut_menu() {
    while true; do
        heading '管理 SingDeck 快捷命令'
        option 1 '安裝 sd 快捷命令'
        option 2 '解除安裝 sd 快捷命令（節點服務繼續執行）'
        choose
        case "$selection" in
            0) return ;;
            1) install_shortcut || true ;;
            2)
                if jc_confirm '解除安裝 sd 快捷命令？' </dev/tty; then
                    remove_sd_shortcut && echo 'sd 快捷命令已解除安裝。'
                fi ;;
            *) echo '無效選項。' ;;
        esac
    done
}



region_file="${XDG_CONFIG_HOME:-$HOME/.config}/jc/region"
legacy_region_file="${XDG_CONFIG_HOME:-$HOME/.config}/lauritz-duo/region"

set_region() {
    local value
    read -r -p '伺服器地區（例如 Los Angeles, US；auto 恢復自動；0 返回）：' value </dev/tty || return
    [[ "$value" != 0 && -n "$value" ]] || return 0
    if [[ "$value" == auto ]]; then
        rm -f -- "$region_file" "${region_file}.auto" "$legacy_region_file"
        return
    fi
    if [[ "$value" =~ [[:cntrl:]] || ${#value} -gt 100 ]]; then
        echo '請輸入不超過 100 字的地區名稱。'
        return 1
    fi
    mkdir -p "$(dirname "$region_file")" && printf '%s\n' "$value" > "$region_file"
}

detect_region() {
    local cache="${region_file}.auto" key=$1 now stamp cached_key cached_value payload value
    now=$(date +%s)
    if [[ -r "$cache" ]]; then
        { IFS= read -r stamp; IFS= read -r cached_key; IFS= read -r cached_value; } < "$cache" || true
        if [[ "${stamp:-}" =~ ^[0-9]{1,12}$ && "${cached_key:-}" == "$key" ]] &&
            (( now >= stamp && now - stamp < 86400 )); then
            printf '%s' "${cached_value:-}"
            return
        fi
    fi
    payload=$(curl --noproxy '*' -4 -fsS --connect-timeout 2 --max-time 3 https://ipwho.is/ 2>/dev/null) ||
        payload=$(curl --noproxy '*' -6 -fsS --connect-timeout 2 --max-time 3 https://ipwho.is/ 2>/dev/null) || payload=''
    value=$(jq -er '
        select(.success == true) |
        [.city, .region, .country, .connection.isp] |
        reduce (.[] | strings | select(length > 0)) as $part
          ([]; if index($part) == null then . + [$part] else . end) |
        join(", ")
    ' <<<"$payload" 2>/dev/null) || value=''
    value=$(printf '%s' "$value" | tr -d '[:cntrl:]' | cut -c1-160)
    mkdir -p "$(dirname "$cache")" &&
        printf '%s\n%s\n%s\n' "$now" "$key" "$value" > "$cache" || true
    printf '%s' "$value"
}

vps_summary() {
    local mode=$1 os ipv4 ipv6 region kernel state autostart state_color
    os=$(awk -F= '$1=="PRETTY_NAME" {print substr($0,index($0,"=")+1); exit}' /etc/os-release 2>/dev/null || true)
    os=${os#\"}; os=${os%\"}
    state='未安裝'
    state_color=''
    autostart=''
    if systemctl is-active --quiet "$five_service" 2>/dev/null; then
        state='執行中'
        state_color=$green
    elif [[ -s /etc/$five_service/config.json ]]; then
        state='未執行'
        state_color=$yellow
    fi
    if [[ $state != 未安裝 ]]; then
        autostart=' · 開機啟動未啟用'
        if systemctl is-enabled --quiet "$five_service" 2>/dev/null; then autostart=' · 開機啟動已啟用'; fi
    fi

    if [[ $mode == brief ]]; then
        printf ' %s系統%s         %s\n' "$muted" "$reset" "${os:-未知}"
        printf ' %ssing-box     %s%s%s%s%s\n' "$muted" "${state_color:-$ink}" "$state" "$muted" "$autostart" "$reset"
        return
    fi

    region=''
    if [[ -r "$region_file" ]]; then IFS= read -r region < "$region_file" || true
    elif [[ -r "$legacy_region_file" ]]; then IFS= read -r region < "$legacy_region_file" || true; fi
    ipv4=$(ip -o -4 addr show scope global 2>/dev/null | awk '{sub(/\/.*/,"",$4); printf "%s%s", sep,$4; sep="  "}' || true)
    ipv6=$(ip -o -6 addr show scope global 2>/dev/null | awk '$0 !~ / tentative | dadfailed / {sub(/\/.*/,"",$4); printf "%s%s",sep,$4; sep="  "}' || true)
    if [[ -z "$region" ]]; then region=$(detect_region "$ipv4 | $ipv6"); fi
    region=$(printf '%s' "$region" | tr -d '[:cntrl:]')
    kernel=''
    if [[ -x /usr/bin/sing-box ]]; then
        kernel=$(/usr/bin/sing-box version 2>/dev/null | sed -n '1p' || true)
        kernel=${kernel#sing-box version }
    fi
    heading '主機資訊'
    printf '  %s版本%s    %s\n' "$muted" "$reset" "$revision"
    printf '  %s主機%s    %s\n  %s系統%s    %s · %s\n' "$muted" "$reset" "$(hostname)" "$muted" "$reset" "${os:-未知}" "$(uname -m)"
    printf '  %s核心%s    %s\n  %ssing-box%s %s\n' "$muted" "$reset" "$(uname -r)" "$muted" "$reset" "${kernel:-未安裝}"
    heading '網路與服務'
    printf '  %sIPv4%s    %s\n  %sIPv6%s    %s\n' "$muted" "$reset" "${ipv4:-未偵測到}" "$muted" "$reset" "${ipv6:-未偵測到}"
    printf '  %s地區%s    %s\n  %s服務%s    %s%s%s%s\n' "$muted" "$reset" "${region:-未知}" "$muted" "$reset" "$state_color" "$state" "$reset" "$autostart"
}

show_deployment() {
    vps_summary detail
    if [[ -s /etc/$five_service/config.json ]]; then
        heading '五協議節點 · 配置埠'
        duo five-summary || true
    fi
}

follow_service_log() {
    trap ':' INT
    journalctl -u "$five_service.service" -n 20 --no-pager -f || true
    trap - INT
}

logs_menu() {
    local selection
    while true; do
        heading '執行日誌'
        option 1 '最近 50 條 sing-box 日誌'
        option 2 '實時跟隨 sing-box 日誌（Ctrl+C 返回）'
        option 3 '最近 50 條 Caddy 日誌'
        choose
        case "$selection" in
            0) return ;;
            1) journalctl -u "$five_service.service" -n 50 --no-pager || true; pause_menu ;;
            2) follow_service_log ;;
            3) journalctl -u caddy.service -n 50 --no-pager || true; pause_menu ;;
            *) echo '無效選項。' ;;
        esac
    done
}

status_menu() {
    local selection
    while true; do
        heading '服務狀態'
        option 1 '檢視服務狀態和本機監聽'
        option 2 '檢視五協議最近 50 條執行日誌'
        option 3 '實時跟隨五協議日誌（Ctrl+C 返回）'
        choose
        case "$selection" in
            0) return ;;
            1)
                show_deployment
                heading '本機監聽'
                duo status || true
                pause_menu ;;
            2) journalctl -u "$five_service.service" -n 50 --no-pager || true; pause_menu ;;
            3) follow_service_log ;;
            *) echo '無效選項。' ;;
        esac
    done
}

deployment_health_menu() {
    local snapshot status selection mode='' line
    while true; do
        heading '部署健檢'
        status=0
        if [[ -n $mode ]]; then snapshot=$(duo five-health --login) || status=$?
        else snapshot=$(duo five-health) || status=$?; fi
        if [[ $status != 0 && $status != 3 ]]; then
            echo '健檢未能完成。'; pause_menu; return
        fi
        printf '%s\n' "$snapshot"
        while true; do
            option 1 '顯示可複製的已遮蔽摘要'
            option 2 '輸入訂閱密碼並重新驗證下載'
            if [[ $status == 3 ]]; then
                option 3 '查看最近 50 筆服務日誌（僅本機）'
                option 4 '啟動五協定服務並重新健檢'
            fi
            option 0 '返回主選單'
            IFS= read -r -p '輸入編號 [Enter 返回]：' selection </dev/tty || return 0
            case "$selection" in
                0|'') return 0 ;;
                1)
                    printf '\n----- SingDeck 已遮蔽診斷摘要 -----\n'
                    while IFS= read -r line; do printf '%s\n' "${line%%$'\t'*}"; done <<<"$snapshot"
                    printf '%s\n\n' '----- 摘要結束 -----' ;;
                2) mode=--login; break ;;
                3) if [[ $status == 3 ]]; then journalctl -u "$five_service.service" -n 50 --no-pager || true
                   else echo '無效選項。'; fi ;;
                4) if [[ $status == 3 ]]; then duo five-control start || true; mode=''; break
                   else echo '無效選項。'; fi ;;
                *) echo '無效選項。' ;;
            esac
        done
    done
}

service_menu() {
    local selection kind port verb command
    local port_kinds=(reality vmess hy2 tuic anytls)
    while true; do
        heading '服務管理'
        option 1 '啟動或恢復五協議服務'
        option 2 '啟用五協議開機啟動（已有部署）'
        option 3 '更換單個五協議節點的埠'
        option 4 '重啟五協議服務'
        option 5 '停止五協議服務'
        option 6 '輪替節點憑據'
        if self_signed_deployment; then option 7 '自簽部署升級為自有域名'; fi
        choose
        case "$selection" in
            0) return ;;
            1) systemctl start "$five_service" && echo '五協議服務已啟動。' ;;
            3)
                heading '選擇要換埠的協議'
                option 1 'REALITY (TCP)'
                option 2 'VMess WS (TCP)'
                option 3 'Hysteria 2 (UDP)'
                option 4 'TUIC (UDP)'
                option 5 'AnyTLS (TCP)'
                choose
                [[ $selection == [1-5] ]] || continue
                kind=${port_kinds[selection-1]}
                read -r -p '新埠（0 返回）：' port </dev/tty || return
                [[ $port != 0 ]] || continue
                printf '請先在雲防火牆放行新埠。應用時五協議服務會短暫重啟。\n'
                if jc_confirm '確認切換埠？' </dev/tty; then duo five-port "$kind" "$port" || true; fi ;;
            2)
                if jc_confirm '啟用五協議開機啟動？' </dev/tty; then
                    if systemctl is-active --quiet "$five_service"; then
                        systemctl enable "$five_service" && echo '已啟用五協議開機啟動。'
                    else echo '請先啟動五協議服務。'; fi
                fi ;;
            6)
                heading '輪替節點憑據'
                option 1 '共用 UUID（VLESS-REALITY、VMess、TUIC）'
                option 2 'Hysteria 2 密碼'
                option 3 'TUIC 密碼'
                option 4 'AnyTLS 密碼'
                option 5 '全部節點的 UUID 與密碼'
                choose
                local scopes=(uuid hy2 tuic anytls all)
                [[ $selection == [1-5] ]] || continue
                duo five-rotate "${scopes[selection-1]}" || true
                pause_menu ;;
            7) if self_signed_deployment; then domain_wizard; else echo '僅適用於自簽部署。'; fi ;;
            4|5)
                verb=重啟 command=restart
                if [[ $selection == 5 ]]; then verb=停止 command=stop; fi
                printf '%s會中斷節點連線，請確認當前 SSH 連線獨立於這些節點。\n' "$verb"
                if jc_confirm "確認${verb}？" </dev/tty; then duo five-control "$command" || true; pause_menu; fi ;;
            *) echo '無效選項。' ;;
        esac
    done
}

script_update_menu() {
    local channel=stable chosen selection current target label next digest
    if [[ ! -f $jc_root/.managed-by-jc || ! -r $jc_root/active ]]; then
        echo '請先在系統工具補齊本機管理入口。'
        return
    fi
    if [[ -e $jc_root/update-channel ]]; then
        IFS= read -r channel <"$jc_root/update-channel" || channel=unknown
    fi
    heading '檢查與更新 SingDeck 腳本'
    printf '  追蹤頻道  %s\n' "$channel"
    option 1 '檢查目前追蹤的頻道'
    option 2 '追蹤正式版（stable）並檢查'
    option 3 '追蹤 UI 測試分支（ui/compact-terminal）並檢查'
    choose
    case "$selection" in
        0) return ;;
        1) chosen=$channel ;;
        2) chosen=stable ;;
        3) chosen=ui ;;
        *) echo '無效選項。'; return ;;
    esac
    if [[ $chosen != stable && $chosen != ui ]]; then
        echo '未知的更新頻道，請重新選擇正式版或 UI 測試分支。'
        return
    fi
    if [[ $chosen != "$channel" ]]; then
        jc_save_channel "$chosen" || { echo '無法儲存追蹤頻道。' >&2; return; }
        printf '已儲存追蹤頻道：%s\n' "$chosen"
    fi
    IFS= read -r current <"$jc_root/active" && jc_bundle_id_valid "$current" || {
        echo '無法辨識已安裝的版本。' >&2; return
    }
    target=$(jc_update_target "$chosen") || { echo '無法取得有效的版本索引，請稍後重試。' >&2; return; }
    IFS=$'\t' read -r label next digest <<<"$target"
    printf '  已安裝    %s\n  頻道版本  %s（%s）\n' "${current%-*}" "$label" "$next"
    if [[ ${current##*-} == "$digest" ]]; then echo '目前腳本內容與此頻道相同。'; return; fi
    echo '切換頻道可能回到較舊版本。更新管理入口後可執行 sd --rollback 回退。'
    jc_confirm '下載並切換到此版本？' N </dev/tty || return 0
    if jc_apply_update "$next" "$digest" "$current"; then
        echo '更新完成。執行 sd 開啟新版本。'
        exit 0
    fi
    echo '更新未完成，請重新檢查目前版本。' >&2
}

tools_menu() {
    local selection
    while true; do
        heading '系統工具'
        option 1 '檢視或更新官方核心'
        option 2 '安裝或解除安裝 sd 快捷命令'
        option 3 '手動覆蓋伺服器地區'
        option 4 '檢視全部命令'
        option 5 '補齊快捷命令和基礎元件'
        option 6 '完整解除安裝 sing-box 和 SingDeck'
        option 7 '檢查與更新 SingDeck 腳本'
        choose
        case "$selection" in
            0) return ;;
            1) core_menu ;;
            2) shortcut_menu ;;
            3) set_region || true ;;
            4) duo --help ;;
            5)
                if jc_confirm '補齊快捷命令和缺失的基礎元件？' </dev/tty; then init_tools || true; fi ;;
            6)
                if duo uninstall; then
                    printf '\n%s\n' '如需裝回本次執行的版本，請複製下面兩行。' "revision=$revision" \
                        's=$(curl -fsSL -m 25 "https://raw.githubusercontent.com/LauritzWu/singdeck/$revision/bootstrap.sh") && bash -c "$s" -- "$revision"'
                    exit 0
                fi ;;
            7) script_update_menu ;;
            *) echo '無效選項。' ;;
        esac
    done
}

home_width() {
    local size rows columns
    size=$(stty size 2>/dev/null </dev/tty) || size=''
    read -r rows columns <<< "$size"
    [[ "$columns" =~ ^[1-9][0-9]{0,3}$ ]] || columns=${COLUMNS:-80}
    [[ "$columns" =~ ^[1-9][0-9]{0,3}$ ]] || columns=80
    if (( columns > 66 )); then columns=66; fi
    printf '%s' "$columns"
}

home_overview() {
    vps_summary brief
    if [[ -s /etc/$five_service/config.json ]]; then
        duo five-summary --brief || printf ' %s無法讀取節點狀態%s\n' "$yellow" "$reset"
    fi
}

home_section() {
    local LC_ALL=C.UTF-8 label=$1 width=$2 rule
    printf -v rule '%*s' "$((width > 2 * ${#label} + 4 ? width - 2 * ${#label} - 4 : 0))" ''
    printf '\n %s%s%s%s  %s%s%s\n' "$bold" "$title" "$label" "$reset" "$sketch" "${rule// /─}" "$reset"
}

home_banner() {
    local width=$1
    printf '\n %s%sSingDeck%s  %s/ VPS 控制台%s\n' "$bold" "$accent" "$reset" "$muted" "$reset"
    printf ' %sbuild %.7s%s\n' "$muted" "$revision" "$reset"
    if [[ $2 == startup ]] && (( width >= 42 )) && [[ ${JC_BANNER:-} != plain ]]; then
        printf '%s' "$sketch"
        cat <<'SHEPHERD'
         ⣴⣦
        ⣰⣿⣿⡆⢀⣴
       ⣼⣿⣿⢸⣧⣾⣿
      ⣴⣟⠿⢿⣼⣿⣏⣿⣄⡀
     ⣼⡿⣿⢿⣿⣭⣧⣏⠿⢁⣼⣇⡄
    ⣼⠿⡇⢹⣾⣿⢿⡿⠿⠾⣝⡻⢷⣕⣄⢀
   ⣸⣧⣄⡤⢟⣵⠟⠉⠠ ⣠⣈⣥⣾⣿⣿⣿⣿⣗⡄
  ⣴⣿⣿⣿⠁ ⡤ ⢤⣤⣤⣝⣿⣿⣿⣿⣿⣿⣿⡟⠁
 ⢸⣏⣩⠟⠻⣧⣄⡙⠷⣄ ⢈⣿⣿⠛⠛⠛⠛⠋⠁
⠐⡿⣋⡁⡀⠐⠌⠛⠷⣶⣾⠁⢐⠁⣿
 ⠈⠉⠙⠛⠓⠶⢤⣀⣈⠻⣴⡈⢰⡟
         ⠉⠓ ⠙⠘⠁
SHEPHERD
        printf '%s' "$reset"
    fi
    home_section '運行概況' "$width"
    home_overview
}

home_menu() {
    local deployed=$1 width=$2 label='一鍵安裝 sing-box' cells=17 padding
    if $deployed; then label='部署概況'; cells=8; fi
    if (( width < 28 )) && ! $deployed; then label='一鍵安裝'; cells=8; fi
    home_section '節點與服務' "$width"
    padding=$((width - cells - 12))
    if (( padding < 0 )); then padding=0; fi
    printf ' %s%s1  %s%s%s  %sEnter%*s%s\n' "$focus" "$accent" "$ink" "$bold" "$label" "$accent" "$padding" '' "$reset"
    local accent=$muted
    option 2 '執行日誌'
    option 3 '服務狀態'
    option 4 '服務管理'
    option 5 '客戶端與訂閱'
    home_section '維護工具' "$width"
    option 6 '網路與防火牆'
    option 7 '系統工具'
    option 8 'TLS 憑證檢查'
    option 9 '部署健檢'
    printf '\n'
    option 0 '退出' "$muted"
    printf '\n'
}

finish_menu() {
    local status=$?
    if [[ -n $terminal_reset ]]; then printf '%s' "$terminal_reset" || true; fi
    if ! $installed; then rm -rf -- "$dir"; fi
    return "$status"
}

trap finish_menu EXIT
export SYSTEMD_COLORS=0
printf '%s' "$ink"
if ! $installed; then init_tools; fi

home_view=startup
while true; do
    width=$(home_width)
    home_banner "$width" "$home_view"
    home_view=return
    deployed=false
    if five_deployed; then deployed=true; fi
    home_menu "$deployed" "$width"
    IFS= read -r -p " ${accent}›${reset} 輸入編號  " selection </dev/tty || exit 0
    selection=${selection:-1}
    case "$selection" in
        1)
            if $deployed; then show_deployment
            else quick_install || echo '安裝未完成，請檢視上面的報錯。'; fi
            pause_menu ;;
        2) logs_menu ;;
        3) status_menu ;;
        4) service_menu ;;
        5) client_menu ;;
        6) firewall_menu ;;
        7) tools_menu ;;
        8) heading 'TLS 憑證檢查'; duo five-certificate || true; pause_menu ;;
        9) deployment_health_menu ;;
        0) exit 0 ;;
        *) printf '%s\n' '無效選項。' >&2 ;;
    esac
done
