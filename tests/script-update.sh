#!/usr/bin/env bash
set -euo pipefail

source lib/launcher.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
jc_root="$work/local"
jc_launcher="$work/jc"
old=1111111111111111111111111111111111111111
new=2222222222222222222222222222222222222222
mkdir -p "$work"/{source,remote}
cp -r bootstrap.sh manager.sh client-template.json lib "$work/source/"
printf '%s\n' "$old" >"$work/source/revision"
jc_install_launcher "$work/source" false
old_id=$(head -n1 "$jc_root/active")
cp -r "$work/source" "$work/remote/$new"
printf '\n# 測試候選版本\n' >>"$work/remote/$new/bootstrap.sh"
digest=$(sha256sum <"$work/remote/$new/bootstrap.sh")
digest=${digest%% *}
jc_update_fetch() { cat "$work/remote/$1"; }

mkdir "$work/remote/update-index"
index="$work/remote/update-index/channels.json"
jq -n --arg r "$new" --arg h "$digest" '{schema:1,stable:{label:"v1.5.4",revision:$r,sha256:$h},
    ui:{label:"ui/compact-terminal",revision:$r,sha256:$h}}' >"$index"
[[ $(jc_update_target stable) == $'v1.5.4\t'"$new"$'\t'"$digest" ]]
[[ $(jc_update_target ui) == $'ui/compact-terminal\t'"$new"$'\t'"$digest" ]]
for invalid in '' '{}' '{"schema":1,"stable":{"label":"v1.5.4","revision":"main","sha256":"bad"}}'; do
    printf '%s' "$invalid" >"$index"
    if jc_update_target stable >/dev/null 2>&1; then exit 1; fi
done

# 下載中斷、入口雜湊不符、模組損毀及過期的選單都不能變更目前或上次版本。
cp "$jc_root/active" "$work/before"
rejected() {
    if jc_apply_update "$new" "$1" "$2"; then echo 'Invalid update succeeded' >&2; exit 1; fi
    cmp "$work/before" "$jc_root/active"
    [[ -z $(find "$jc_root/versions" -name '.update.*' -print -quit) ]]
}
rejected "$(printf '%064d' 0)" "$old_id"
mv "$work/remote/$new/lib/ui.sh" "$work/ui"
rejected "$digest" "$old_id"
echo damaged >"$work/remote/$new/lib/ui.sh"
rejected "$digest" "$old_id"
mv "$work/ui" "$work/remote/$new/lib/ui.sh"
rejected "$digest" stale
jc_apply_update "$new" "$digest" "$old_id"
[[ $(head -n1 "$jc_root/active") == "$new-$digest" ]]
"$jc_launcher" --check
jc_save_channel ui
jc_switch_bundle --rollback
[[ $(head -n1 "$jc_root/active") == "$old_id" && $(cat "$jc_root/update-channel") == ui ]]
echo 'Update index validation, failed downloads, checksum rejection, concurrent switch and rollback passed'
