"""比對輪替前後的服務與客戶端資料；斷言只顯示欄位，不輸出憑據。"""
import base64
import json
import sys
from pathlib import Path
from urllib.parse import urlsplit

before, after = map(Path, sys.argv[1:3])
scope = sys.argv[3]
labels = ["reality", "vmess", "hy2", "tuic", "anytls"]
affected = {"uuid": {"reality", "vmess", "tuic"}, "all": set(labels)}.get(scope, {scope})

def load(path):
    return json.loads(path.read_bytes())

original = load(before / "config.json")
updated = load(after / "config.json")
links = (after / "profiles/links.txt").read_text().splitlines()
old_links = (before / "profiles/links.txt").read_text().splitlines()
assert len(links) == len(old_links) == len(labels)
aggregate = load(after / "profiles/all.json")
uuids, passwords = set(), set()
for label, old, new, link, old_link in zip(labels, original["inbounds"], updated["inbounds"], links, old_links):
    user = new["users"][0]
    node, = [n for n in aggregate["outbounds"] if n["type"] == new["type"]]
    single, = [n for n in load(after / "profiles" / (label + ".json"))["outbounds"] if n["type"] == new["type"]]
    assert node == single
    for key in ("uuid", "password"):
        if key not in user:
            continue
        changed = label in affected and (scope == "all" or (key == "uuid") == (scope == "uuid"))
        assert (old["users"][0][key] != user[key]) == changed, (label, key)
        assert user[key] == node[key], (label, key)
        (uuids if key == "uuid" else passwords).add(user[key])
        old["users"][0][key] = user[key]
    assert (link != old_link) == (label in affected)
    if label == "vmess":
        data = json.loads(base64.b64decode(link[8:]))
        assert data["id"] == user["uuid"] and data["path"] == node["transport"]["path"]
    else:
        uri = urlsplit(link)
        assert uri.username == user.get("uuid", user.get("password"))
        if label == "tuic":
            assert uri.password == user["password"]
        assert link.split("@", 1)[1] == old_link.split("@", 1)[1]
    assert base64.b64decode((after / "profiles" / (label + ".sub")).read_bytes()).decode() == link + "\n"
assert original == updated
assert len(uuids) == 1 and len(passwords) == 3
assert base64.b64decode((after / "profiles/all.sub").read_bytes()) == (after / "profiles/links.txt").read_bytes()
