#!/usr/bin/env bash
# 由隔離網路的 Caddy 整合測試載入，沿用真實的 sing-box 與 HTTPS。
export CURL_CA_BUNDLE="$XDG_DATA_HOME/caddy/pki/authorities/local/root.crt"
export SSL_CERT_FILE="$CURL_CA_BUNDLE"
for ((attempt=0; attempt<60; attempt++)); do
    [[ -s $CURL_CA_BUNDLE ]] && curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1 >/dev/null 2>&1 && break
    sleep .25
done
[[ -s $CURL_CA_BUNDLE ]]
dig() {
    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
    if [[ ${!#} == A ]]; then printf 'node.example. 60 IN A 1.1.1.1\n'
    elif [[ -n ${test_aaaa:-} ]]; then printf 'node.example. 60 IN AAAA %s\n' "$test_aaaa"; fi
}
eval "$(declare -f reload_site | sed '1s/reload_site/reload_real/')"
reload_site() {
    # 保留實際網站產生、驗證與 reload，僅將 ACME CA 改成隔離的 Caddy CA。
    sed -i 's/issuer acme {/issuer internal {/; /disable_tlsalpn_challenge/d' "$1"
    reload_real "$@"
}
preflight() {
    site_curl "$1" / -fsS -o /dev/null
    find_cert "$1" "$XDG_DATA_HOME/caddy/certificates"
}
migrate() (
    scratch=$(mktemp -d "$test_dir/domain.XXXXXX")
    trap cleanup EXIT
    migrate_domain "$domain"
)
node="$test_dir/node"
snapshot() { sha256sum "$node/config.json" "$node/profiles/"* "$node/local-tls."* "$caddyfile"; }
before=$(snapshot)
cp -a "$node" "$test_dir/original"
original_pid=$(cat "$test_dir/core.pid")
if migrate <<< ''; then exit 1; fi
if (test_aaaa=2606:4700::1234; migrate <<<y); then exit 1; fi
[[ $(snapshot) == "$before" && $(cat "$test_dir/core.pid") == "$original_pid" ]]
if (wait_for_certificate() { return 1; }; migrate <<<y); then exit 1; fi
[[ $(snapshot) == "$before" && $(cat "$test_dir/core.pid") == "$original_pid" ]]
# 即使 Caddy 能透過 HTTPS，也不可套用不配對的磁碟私鑰。
if (
    preflight() {
        find_cert "$1" "$XDG_DATA_HOME/caddy/certificates"
        cp "$cert" "$scratch/unmatched.crt"
        cp "$node/local-tls.key" "$scratch/unmatched.key"
        cert="$scratch/unmatched.crt"
    }
    migrate <<<y
); then exit 1; fi
[[ $(snapshot) == "$before" && $(cat "$test_dir/core.pid") == "$original_pid" ]]

# 確認新設定套用後失敗，連同舊服務、站點與全部客戶端檔案一起恢復。
if (
    eval "$(declare -f restart_managed | sed '1s/restart_managed/restart_real/')"
    restart_managed() {
        cmp -s "$node/config.json" "$test_dir/original/config.json" || return 1
        restart_real "$@"
    }
    migrate <<<y
); then exit 1; fi
[[ $(snapshot) == "$before" && ! -e $node/domain-migration.pending ]]
socket_ready "$five" 4443/tcp 20002/tcp 20003/udp 20004/udp 20005/tcp
if (restart_managed() { kill -KILL "$BASHPID"; }; migrate <<<y); then exit 1; fi
[[ -d $node/domain-migration.pending ]]
recover_domain "$node/domain-migration.pending"
[[ $(snapshot) == "$before" ]]

migrate <<<y
[[ ! -e $node/domain-migration.pending ]]
python3 - "$test_dir/original" "$node" "$domain" <<'PY'
import base64
import json
import sys
from pathlib import Path
from urllib.parse import urlsplit, parse_qs

old, new = map(Path, sys.argv[1:3])
domain = sys.argv[3]
load = lambda p: json.loads(p.read_bytes())
a, b = load(old / "config.json"), load(new / "config.json")
assert a["inbounds"][0] == b["inbounds"][0]
assert len(a["inbounds"]) == len(b["inbounds"]) == 5
for x, y in zip(a["inbounds"], b["inbounds"]):
    for k in ("listen", "listen_port", "users", "type", "transport"):
        assert x.get(k) == y.get(k), k
    if y["type"] != "vless":
        assert y["tls"]["server_name"] == domain
        assert Path(y["tls"]["certificate_path"]).is_file()
        assert Path(y["tls"]["key_path"]).is_file()
old_links = (old / "profiles/links.txt").read_text().splitlines()
links = (new / "profiles/links.txt").read_text().splitlines()
assert len(links) == 5 and old_links[0] == links[0]
for label, x, y in zip(("reality","vmess","hy2","tuic","anytls"), old_links, links):
    assert base64.b64decode((new / "profiles" / (label+".sub")).read_bytes()).decode() == y+"\n"
    if label == "vmess":
        src, dst = [json.loads(base64.b64decode(v[8:])) for v in (x,y)]
        assert dst == dict(src, tls="tls", host=domain, sni=domain)
    elif label != "reality":
        assert urlsplit(x).netloc == urlsplit(y).netloc
        assert parse_qs(urlsplit(y).query)["sni"] == [domain]
    single = [n for n in load(new / "profiles" / (label+".json"))["outbounds"] if "server_port" in n]
    assert len(single) == 1 and single[0] in load(new / "profiles/all.json")["outbounds"]
    if label != "reality":
        tls = single[0]["tls"]
        assert tls["enabled"] and tls["server_name"] == domain and not tls.get("insecure")
        assert "certificate_public_key_sha256" not in tls
assert base64.b64decode((new / "profiles/all.sub").read_bytes()) == (new / "profiles/links.txt").read_bytes()
PY
for port in 20002 20005; do
    timeout 5 openssl s_client -connect "127.0.0.1:$port" -servername "$domain" -verify_hostname "$domain" \
        -verify_return_error </dev/null >/dev/null 2>&1
done
[[ ! -e $profiles/five/all.yaml ]]
password=$(openssl rand -hex 16)
five_share --publish --fixed <<<"$password"$'\n'"$password" >"$test_dir/migration-published"
grep -Fq "https://$domain:8443$prefix/all.yaml" "$test_dir/migration-published"
[[ $(request "$secondary" "$prefix/all.yaml" -o /dev/null -w '%{http_code}') == 401 ]]
request "$secondary" "$prefix/all.yaml" -f -u "lax:$password" -o "$test_dir/migrated.yaml"
mihomo -t -d "$test_dir" -f "$test_dir/migrated.yaml"
echo 'Domain migration: DNS, local CA issuance, TLS, unchanged credentials, rollback and fixed Mihomo passed'
