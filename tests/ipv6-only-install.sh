#!/usr/bin/env bash
set -euo pipefail

# 在拋棄式 CI 容器內執行真正的 curl、APT、dpkg 及管理入口。
# 專用 veth 只有 IPv6。主機轉送原始 TCP，HTTPS 仍由客戶端驗證上游憑證。
box=$(docker run -d --network none ubuntu:24.04 sleep infinity)
scratch=$(mktemp -d)
forwarders=()
cleanup() {
    docker rm -f "$box" >/dev/null
    for pid in "${forwarders[@]}"; do kill "$pid" 2>/dev/null || true; done
    rm -rf -- "$scratch"
}
trap cleanup EXIT
pid=$(docker inspect -f '{{.State.Pid}}' "$box")
guest_net() { nsenter -t "$pid" -n "$@"; }
link="sd${pid}"
ip link add "$link" type veth peer name sdguest netns "$pid"
ip link set "$link" up
guest_net sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.sdguest.disable_ipv6=0
guest_net ip link set sdguest up
guest_net ip -6 addr add fd53:64::ff/64 dev sdguest nodad
[[ -z $(guest_net ip -4 route show) ]]
if guest_net ip -4 route get 1.1.1.1; then exit 1; fi

relay() {
    local host=$1 address="fd53:64::$2" port=$3
    # 確認實際上游公告 IPv6 位址，再將測試容器的該主機名稱指向專用連線。
    dig +short AAAA "$host" | grep -q ':'
    ip -6 addr add "$address/64" dev "$link" nodad
    socat "TCP6-LISTEN:$port,bind=[$address],ipv6only=1,reuseaddr,fork" "TCP:$host:$port" &
    forwarders+=("$!")
    printf '%s %s\n' "$address" "$host" | docker exec -i "$box" tee -a /etc/hosts >/dev/null
}
relay archive.ubuntu.com 1 80
relay security.ubuntu.com 2 80
relay raw.githubusercontent.com 3 443
relay sing-box.app 4 443
relay deb.sagernet.org 5 443
relay gemfury.s3-accelerate.dualstack.amazonaws.com 6 443

awk '/^```bash$/{copy=1;next} copy && /^```$/{exit} copy{print}' README.md >"$scratch/install"
grep -Eq '^revision=[0-9a-f]{40}$' "$scratch/install"
docker cp "$scratch/install" "$box:/tmp/install"
# v1.5.3 模擬升級前就已安裝的本地管理入口。
git archive v1.5.3 bootstrap.sh manager.sh client-template.json lib |
    docker exec -i "$box" bash -ec 'mkdir /tmp/previous && tar -x -C /tmp/previous'
git rev-parse 'v1.5.3^{commit}' | docker exec -i "$box" tee /tmp/previous/revision >/dev/null

# 安裝含新選單的候選程式，讓 Release 與 UI 更新都從 sd 的正常入口進入。
git archive HEAD bootstrap.sh manager.sh client-template.json lib |
    docker exec -i "$box" bash -ec 'mkdir /tmp/candidate && tar -x -C /tmp/candidate'
git rev-parse HEAD | docker exec -i "$box" tee /tmp/candidate/revision >/dev/null

docker exec -i "$box" bash -se <<'GUEST'
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get -o APT::Update::Error-Mode=any update
apt-get install -y --no-install-recommends curl ca-certificates expect systemd
if curl --noproxy '*' -4fsS --connect-timeout 2 --max-time 4 https://raw.githubusercontent.com/; then exit 1; fi
command -v qrencode && exit 1
# 第一次安裝走 README 的原始指令並補齊依賴。
open_installer() {
    expect <<'EXPECT'
set timeout 180
spawn bash /tmp/install
expect {
    -re {\n 0  [^\r\n]+\r?\n} { send "0\r" }
    timeout { exit 124 }
    eof { exit 1 }
}
expect {
    eof { exit [lindex [wait] 3] }
    timeout { exit 124 }
}
EXPECT
}
open_installer
revision=$(sed -n 's/^revision=//p' /tmp/install)
root=/usr/local/lib/jc
active() { head -n1 "$root/active"; }
new=$(active)
[[ $(cat "$root/versions/$new/revision") == "$revision" ]]
command -v qrencode
sd --check
manager="$root/versions/$new/manager.sh"
bash "$manager" packages
dpkg-query -W -f='${db:Status-Status}\n' sing-box | grep -Fx installed
# 清掉快取後切換至相同版本，實際下載目前版本的回退套件。
apt-get clean
version=$(dpkg-query -W -f='${Version}' sing-box)
bash "$manager" packages --restart-managed --version "$version"

source /tmp/previous/lib/launcher.sh
jc_install_launcher /tmp/previous false
old=$(active)
[[ $old != "$new" ]]
sd --check
open_installer
[[ $(active) == "$new" ]]
sd --check
sd --rollback
[[ $(active) == "$old" ]]
sd --check
echo 'IPv6-only client: README install, APT packages, rollback download and launcher update passed'

source /tmp/candidate/lib/launcher.sh
# 即使頻道剛好與候選提交相同，也實際演練下載與切換。
printf '\n# CI 本機基準版本\n' >>/tmp/candidate/bootstrap.sh
jc_install_launcher /tmp/candidate false
candidate=$(active)
curl -fsSL --max-time 25 https://raw.githubusercontent.com/LauritzWu/singdeck/update-index/channels.json >/tmp/channels.json
export NO_COLOR=1
for scenario in cancel stable ui remembered; do
    choice=1
    if [[ $scenario == ui ]]; then choice=3; fi
    export choice scenario
    expect <<'EXPECT'
set timeout 180
spawn sd
expect {
    -re {\n 0  [^\r\n]+\r?\n} { send "7\r" }
    timeout { exit 124 }
    eof { exit 1 }
}
expect {
    -re {\n 7  [^\r\n]+SingDeck[^\r\n]*\r?\n} { send "7\r" }
    timeout { exit 124 }
    eof { exit 1 }
}
expect {
    -exact "ui/compact-terminal" { send "$env(choice)\r" }
    timeout { exit 124 }
    eof { exit 1 }
}
expect {
    -exact {[Y/N]} {
        if {$env(scenario) eq "cancel"} { send "\r" } else { send "y\r" }
    }
    timeout { exit 124 }
    eof { exit 1 }
}
if {$env(scenario) eq "cancel"} {
    expect {
        -re {\n 7  [^\r\n]+SingDeck[^\r\n]*\r?\n} { send "0\r" }
        timeout { exit 124 }
        eof { exit 1 }
    }
    expect {
        -re {\n 0  [^\r\n]+\r?\n} { send "0\r" }
        timeout { exit 124 }
        eof { exit 1 }
    }
}
expect {
    eof { exit [lindex [wait] 3] }
    timeout { exit 124 }
}
EXPECT
    if [[ $scenario == cancel ]]; then
        [[ $(active) == "$candidate" && ! -e $root/update-channel ]]
        continue
    fi
    channel=stable
    if [[ $scenario == ui || $scenario == remembered ]]; then channel=ui; fi
    expected=$(jq -er --arg c "$channel" '.[$c] | .revision+"-"+.sha256' /tmp/channels.json)
    [[ $(active) == "$expected" ]]
    sd --check
    sd --rollback
    [[ $(active) == "$candidate" ]]
    sd --check
done
[[ $(cat "$root/update-channel") == ui ]]
echo 'IPv6-only sd menu: stable and UI downloads, channel persistence and both rollbacks passed'
GUEST
