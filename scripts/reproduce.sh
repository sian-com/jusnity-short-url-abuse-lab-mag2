#!/usr/bin/env bash
# main（脆弱構成）で4層の不備を再現する。127.0.0.1 の教材環境だけを対象にし、転送先へは接続しない。
set -euo pipefail

cd "$(dirname "$0")/.."
export LAB_PORT="${LAB_PORT:-25340}"

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 が必要です" >&2
  exit 1
fi

python3 - <<'PY'
import configparser
import http.client
import json
import os
import pathlib
import subprocess
import sys
import time

PORT = int(os.environ.get("LAB_PORT", "25340"))
DIRECT_PORT = int(os.environ.get("LAB_DIRECT_PORT", "25341"))
SERVICE = "jusnity-short-url-lab"
PORTAL_SERVICE = "jusnity-newsletter-portal-lab"
OPS_KEY = "demo_ops_console_key_0001"
SEED_CODES = {"nl1001", "nl1002", "nl1003", "nl1004", "xq7a91", "xq7b52", "xq7c33"}


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def req(method, path, headers=None, body=None, port=PORT):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        data = json.dumps(body).encode("utf-8") if body is not None else None
        hdrs = dict(headers or {})
        if data is not None:
            hdrs["Content-Type"] = "application/json"
        conn.request(method, path, body=data, headers=hdrs)
        r = conn.getresponse()
        return r.status, {k.lower(): v for k, v in r.getheaders()}, r.read().decode("utf-8", "replace")
    finally:
        conn.close()


def dc(*args):
    p = subprocess.run(["docker", "compose", *args], capture_output=True, text=True, timeout=120,
                       stdin=subprocess.DEVNULL)
    if p.returncode != 0:
        fail(f"docker compose {' '.join(args[:3])} failed rc={p.returncode}: {p.stderr.strip()[-300:]}")
    return p.stdout


def jload(text, label):
    try:
        return json.loads(text)
    except Exception:
        fail(f"{label}: JSON ではない応答: {text[:200]}")


def psql(sql):
    return dc("exec", "-T", "db", "psql", "-U", "postgres", "-d", "link_service", "-t", "-A",
              "-v", "ON_ERROR_STOP=1", "-c", sql).strip()


# コンテナ内（社内相当）から短縮URLサービスへ送る要求。結果を JSON で返す。
CLIENT_PY = r'''
import json, sys, urllib.request, urllib.error
method, url, key, body = sys.argv[1:5]
req = urllib.request.Request(url, method=method, data=(body.encode() if body else None))
if key:
    req.add_header("X-Admin-Key", key)
if body:
    req.add_header("Content-Type", "application/json")
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **kw):
        return None
opener = urllib.request.build_opener(NoRedirect)
try:
    r = opener.open(req, timeout=5)
    out = {"status": r.status, "headers": {k.lower(): v for k, v in r.headers.items()}, "body": r.read().decode()}
except urllib.error.HTTPError as e:
    out = {"status": e.code, "headers": {k.lower(): v for k, v in e.headers.items()}, "body": e.read().decode()}
except Exception as e:
    out = {"status": -1, "headers": {}, "body": "", "error": type(e).__name__}
print(json.dumps(out, ensure_ascii=False))
'''


def from_container(service, method, url, key="", body=None):
    out = dc("exec", "-T", service, "python3", "-c", CLIENT_PY, method, url, key,
             json.dumps(body) if body is not None else "")
    return jload(out.strip().splitlines()[-1], f"{service} {method} {url}")


print(f"=== [0] 起動待ち（http://127.0.0.1:{PORT}/ready） ===")
ready = False
for _ in range(40):
    try:
        st, _, body = req("GET", "/ready")
        d = json.loads(body) if st == 200 else {}
        if d.get("service") == SERVICE and d.get("db_ok") is True:
            st2, _, body2 = req("GET", "/portal/ready")
            if st2 == 200 and json.loads(body2).get("service") == PORTAL_SERVICE:
                ready = True
                break
    except Exception:
        pass
    time.sleep(1)
if not ready:
    fail(f"{SERVICE} が 127.0.0.1:{PORT} で応答しません（別のサービスが同じポートにいないか確認してください）")
print("OK: 短縮URLサービスと Web サービス（ポータル）が起動しています")

print("=== [1] 前提：Web サービスの設定ファイルに短縮URLの管理キーが平文で同居している（層3） ===")
cfg = configparser.ConfigParser()
cfg.read("portal/config/portal.ini", encoding="utf-8")
leaked = cfg.get("shortener", "admin_api_key", fallback="")
if not leaked:
    fail("portal/config/portal.ini に管理キーが見つかりません")
in_container = dc("exec", "-T", "portal", "python3", "-c",
                  "import configparser;c=configparser.ConfigParser();c.read('/etc/portal/portal.ini',encoding='utf-8');"
                  "print(c.get('shortener','admin_api_key',fallback=''))").strip()
if in_container != leaked:
    fail("ポータルのコンテナ内の設定に同じ管理キーがありません")
print(f"REPRODUCED: ポータルの設定（/etc/portal/portal.ini）に管理キー {leaked[:9]}… が平文で置かれている")

print("=== [2] 層4：漏れた鍵で、公開側の入口・直通口・Web サービスのコンテナから管理用 API に届く ===")
st, _, body = req("GET", "/admin/api/links", {"X-Admin-Key": leaked})
if st != 200:
    fail(f"公開側の入口からの一覧取得が 200 になりません（{st}）")
lst = jload(body, "public list")
codes = {x.get("code") for x in lst.get("items", [])}
if not SEED_CODES <= codes:
    fail("一覧に初期データの短縮URLがそろっていません")
need = {"code", "target_url", "title", "tags", "created_at", "click_count"}
if not all(need <= set(x) for x in lst["items"]):
    fail("一覧に転送先・タグ・クリック数などの項目がありません")
st_d, _, body_d = req("GET", "/admin/api/links", {"X-Admin-Key": leaked}, port=DIRECT_PORT)
if st_d != 200 or not SEED_CODES <= {x.get("code") for x in jload(body_d, "direct list").get("items", [])}:
    fail(f"直通口 127.0.0.1:{DIRECT_PORT} からの一覧取得が成功しません（{st_d}）")
r = from_container("portal", "GET", "http://shortener:8000/admin/api/links", leaked)
if r["status"] != 200:
    fail(f"Web サービスのコンテナから管理用 API に届きません（{r['status']}）")
print(f"REPRODUCED: 公開側の入口・直通口・ポータルから、全 {lst['count']} 件の転送先・タグ・クリック数を取得できた")

print("=== [3] 層2：漏れた鍵で作った短縮URL・転送先の書き換えが、作成記録にも変更履歴にも残らない ===")
ev_before = int(psql("SELECT count(*) FROM link_events"))
st, _, body = req("POST", "/admin/api/links", {"X-Admin-Key": leaked},
                   {"target_url": "https://unknown-dest-lab.example.invalid/landing", "title": "お知らせ", "tags": ""})
if st != 201:
    fail(f"公開側の入口から短縮URLを作れません（{st}）")
code = jload(body, "create").get("code", "")
if not code.isalnum():
    fail("作成した短縮URLのコードが返りません")
orig = psql("SELECT target_url FROM short_links WHERE code = 'nl1003'")
st1, _, _ = req("PATCH", "/admin/api/links/nl1003", {"X-Admin-Key": leaked},
                 {"target_url": "https://unknown-dest-lab.example.invalid/changed"})
st2, _, _ = req("PATCH", "/admin/api/links/nl1003", {"X-Admin-Key": leaked}, {"target_url": orig})
if st1 != 200 or st2 != 200:
    fail(f"既存の短縮URLの転送先を書き換えられません（{st1}, {st2}）")
ev_after = int(psql("SELECT count(*) FROM link_events"))
cols = set(psql("SELECT string_agg(column_name, ',') FROM information_schema.columns "
                "WHERE table_name = 'short_links'").split(","))
if ev_after != ev_before:
    fail(f"link_events に記録が増えています（{ev_before} -> {ev_after}）")
if cols & {"created_by_key_id", "created_via", "created_by"}:
    fail(f"short_links に作成者の列があります: {cols}")
can_delete = dc("exec", "-T", "shortener", "python3", "-c",
                "import os,psycopg\n"
                "with psycopg.connect(os.environ['DATABASE_URL']) as c:\n"
                "    c.execute('DELETE FROM link_events WHERE false')\n"
                "    print('DELETE_OK')").strip()
if can_delete != "DELETE_OK":
    fail("アプリのロールで link_events を削除できる状態ではありません")
print(f"REPRODUCED: 作成した /r/{code} と nl1003 の書き換え（往復）について link_events は {ev_before} -> {ev_after} 件、"
      "short_links に作成者の列なし、アプリのロールは記録表を削除できる")

print("=== [4] 層1：無効化しても、ゲートウェイに保存された 301 で転送先へ遷移し続ける ===")
first = req("GET", f"/r/{code}")
second = req("GET", f"/r/{code}")
for i, (st, h, _) in enumerate((first, second), 1):
    if st != 301 or h.get("location") != "https://unknown-dest-lab.example.invalid/landing":
        fail(f"{i} 回目の転送が 301 になりません（{st} {h.get('location')}）")
    if "max-age=86400" not in h.get("cache-control", ""):
        fail(f"{i} 回目の転送に長期の Cache-Control がありません")
if second[1].get("x-lab-cache") != "HIT":
    fail(f"2 回目の転送がゲートウェイのキャッシュから返っていません（{second[1].get('x-lab-cache')}）")
st, _, body = req("POST", f"/admin/api/links/{code}/disable", {"X-Admin-Key": OPS_KEY})
if st != 200 or jload(body, "disable").get("is_active") is not False:
    fail(f"無効化の API が成功しません（{st}）")
active = psql(f"SELECT is_active FROM short_links WHERE code = '{code}'")
if active != "f":
    fail("DB 上で無効化されていません")
after = req("GET", f"/r/{code}")
if after[0] != 301 or after[1].get("location") != "https://unknown-dest-lab.example.invalid/landing":
    fail(f"無効化後の転送が止まっています（{after[0]}）")
direct = req("GET", f"/r/{code}", port=DIRECT_PORT)
if direct[0] != 404:
    fail(f"アプリ自身は無効化を反映しているはずですが {direct[0]} でした")
print(f"REPRODUCED: DB では無効（is_active=f）・アプリ直通では 404 なのに、公開側の入口では 301 が返り続ける"
      f"（X-Lab-Cache={after[1].get('x-lab-cache')}）")

print("=== [5] 層3：漏れた鍵を再発行しても、旧い値が通り続ける。DB にも平文で残る ===")
st, _, body = req("POST", "/admin/api/keys/portal-link/rotate", {"X-Admin-Key": OPS_KEY})
if st != 200:
    fail(f"鍵の再発行が成功しません（{st}）")
new_secret = jload(body, "rotate").get("secret", "")
st_old, _, _ = req("GET", "/admin/api/links", {"X-Admin-Key": leaked})
st_new, _, _ = req("GET", "/admin/api/links", {"X-Admin-Key": new_secret})
if st_old != 200 or st_new != 200:
    fail(f"再発行後の照合が想定と違います（旧={st_old} 新={st_new}）")
dump = dc("exec", "-T", "db", "pg_dump", "-U", "postgres", "--data-only", "link_service")
if leaked not in dump or new_secret not in dump:
    fail("DB に鍵の値が平文で残っていません")
print("REPRODUCED: 再発行後も旧い値で 200、旧い値・新しい値とも DB に平文で保存されている")

print("ALL VULNERABILITY REPRODUCTION CHECKS PASSED")
PY
