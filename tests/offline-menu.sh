#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Offline menu assertion failed at line $LINENO: $BASH_COMMAND" >&2' ERR

test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/bundle/lib" "$test_dir/config/jc" "$test_dir/bin"
cp bootstrap.sh manager.sh client-template.json "$test_dir/bundle/"
cp lib/{firewall,launcher,ui}.sh "$test_dir/bundle/lib/"
printf '%s\n' 1111111111111111111111111111111111111111 >"$test_dir/bundle/revision"
for command in curl apt-get; do
    cat >"$test_dir/bin/$command" <<'BASH'
#!/usr/bin/env bash
printf '%s\n' "$0" >>"$JC_NETWORK_LOG"
exit 97
BASH
    chmod +x "$test_dir/bin/$command"
done
export PATH="$test_dir/bin:$PATH" XDG_CONFIG_HOME="$test_dir/config" NO_COLOR=1
export JC_NETWORK_LOG="$test_dir/network"
run_menu() {
    local columns=$1 input=$2
    printf '%s\n' "$input" |
        timeout 15 script -qec "stty rows 24 cols $columns -echo && bash '$test_dir/bundle/bootstrap.sh' --installed" /dev/null
}

run_menu 96 0 >"$test_dir/wide"
run_menu 36 0 >"$test_dir/narrow"
(
    source <(sed -n '/^home_section() {$/,/^finish_menu() {$/p' bootstrap.sh | sed '$d')
    heading() { printf '\n%s\n' "$1"; }
    option() { printf ' %s  %s\n' "$1" "$2"; }
    source lib/ui.sh
    jc_ui_theme menu
    home_menu true 66
) >"$test_dir/deployed"
for layout in wide narrow deployed; do
    numbers=$(sed -nE 's/^ ([0-9])  [^0-9]*$/\1/p' "$test_dir/$layout" | paste -sd ' ')
    [[ $numbers == '1 2 3 4 5 6 7 8 9 0' ]]
done
grep -Eq '^ 1  部署概況  Enter +$' "$test_dir/deployed"
grep -Fq 'SingDeck' "$test_dir/narrow"
grep -Fq '⣴⣦' "$test_dir/wide"
if grep -Fq '⣴⣦' "$test_dir/narrow"; then exit 1; fi
if grep -Eq '完整解除安裝|IPv6' "$test_dir/wide" || grep -Fq $'\033[' "$test_dir/wide"; then
    exit 1
fi

run_menu 96 $'9\n1\n0\n0' >"$test_dir/health"
grep -Fq '9  部署健檢' "$test_dir/health"
grep -Fq -- '----- 摘要結束 -----' "$test_dir/health"
grep -Fq '待外部驗證' "$test_dir/health"
# 驗證停止狀態下只有使用者選擇才讀日誌或啟動；摘要使用同一次檢查的安全欄位。
{
    declare -p test_dir
    sed -n '/^deployment_health_menu() {$/,/^}$/p' bootstrap.sh
    cat <<'BASH'
five_service=sing-box-jc-five
heading() { echo "$1"; }
option() { echo "$1 $2"; }
duo() {
    if [[ $1 == five-control ]]; then
        [[ $2 == start ]] && touch "$test_dir/started"
        return
    fi
    printf 'VLESS-REALITY TCP：未監聽\t埠 32419\n'
    if [[ ! -f $test_dir/started ]]; then echo '五協定服務：已停止或啟動失敗'; return 3; fi
    echo '五協定服務：運行中'
}
journalctl() { echo 'local-log-canary'; }
deployment_health_menu
BASH
} >"$test_dir/health-menu.sh"
printf '3\n1\n4\n0\n' | timeout 15 script -qec "bash '$test_dir/health-menu.sh'" /dev/null >"$test_dir/stopped"
grep -Fq 'local-log-canary' "$test_dir/stopped"
grep -Fq '服務：運行中' "$test_dir/stopped"
summary=$(sed -n '/^----- SingDeck 已遮蔽診斷摘要/,/^----- 摘要結束/p' "$test_dir/stopped")
[[ $summary == *'VLESS-REALITY TCP：未監聽'* && $summary != *'32419'* && $summary != *'local-log-canary'* ]]

run_menu 96 $'2\n0\n7\n0\n0' >"$test_dir/tools"
[[ $(grep -Fc '⣴⣦' "$test_dir/tools") == 1 ]]
[[ $(grep -Fc 'build 1111111' "$test_dir/tools") == 3 ]]
[[ $(grep -Fc '運行概況' "$test_dir/tools") == 3 ]]
grep -Fq '3  最近 50 條 Caddy 日誌' "$test_dir/tools"
grep -Fq '6  完整解除安裝 sing-box 和 SingDeck' "$test_dir/tools"

run_menu 96 $'\n0\n\n0' >"$test_dir/default-one"
grep -Fq '› 輸入編號' "$test_dir/default-one"
grep -Fq '一鍵安裝 sing-box · 五協議' "$test_dir/default-one"

NO_COLOR='' TERM=xterm-256color COLORTERM=truecolor JC_THEME=light run_menu 96 0 >"$test_dir/light"
grep -Fq $'\033[38;2;41;39;35m服務狀態' "$test_dir/light"

NO_COLOR='' TERM=xterm-256color COLORTERM='' JC_THEME=dark run_menu 48 0 >"$test_dir/colored"
grep -Fq $'\033[38;5;254m服務狀態' "$test_dir/colored"
grep -Fq $'\033[0m\033[38;5;254m' "$test_dir/colored"
grep -Fq $'\033[38;5;249m3' "$test_dir/colored"
grep -Fq $'\033[38;5;249m' "$test_dir/colored"

NO_COLOR='' TERM=xterm-256color COLORTERM=truecolor JC_THEME=dark run_menu 96 0 >"$test_dir/dark"
grep -Fq $'\033[38;2;224;229;240m' "$test_dir/dark"
grep -Fq $'\033[38;2;163;173;195m' "$test_dir/dark"
grep -Fq $'\033[38;2;115;217;236m' "$test_dir/dark"

grep -Fq $'\033[38;2;197;173;255m節點與服務' "$test_dir/dark"
grep -Fq $'\033[48;2;32;55;69m\033[38;2;115;217;236m1' "$test_dir/dark"

python3 - "$test_dir/dark" <<'PY'
import re
import sys
import unicodedata
with open(sys.argv[1], encoding="utf-8") as stream:
    row = next(line.rstrip("\r\n") for line in stream if "一鍵安裝 sing-box" in line)
assert row.index("\x1b[48;2;32;55;69m") < row.index("1  ") < row.index("Enter")
assert not re.search(r"\x1b\[(?:0|49)m", row[row.index("1  "):row.index("Enter")])
assert re.search(r"Enter +\x1b\[0m", row)
visible = re.sub(r"\x1b\[[0-9;]*m", "", row)
assert sum(2 if unicodedata.east_asian_width(c) in ("W", "F") else 1 for c in visible) == 65
PY

JC_BANNER=plain run_menu 96 0 >"$test_dir/plain"
grep -Eq 'SingDeck +/ VPS 控制台' "$test_dir/plain"
if grep -Fq '⣴⣦' "$test_dir/plain"; then exit 1; fi
[[ ! -e $JC_NETWORK_LOG ]]

printf '\n%s\n' 'SingDeck home · 96 columns'
cat "$test_dir/wide"
printf '\n%s\n' 'SingDeck home · 36 columns'
cat "$test_dir/narrow"
echo 'Offline menu width, shortcuts, banner and colors passed'
