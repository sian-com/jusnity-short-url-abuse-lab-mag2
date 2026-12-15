#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）：外部からの HTTP リクエストのみで、次の2点を確かめます。
#   1. 正常系：短縮URLの転送（GET /r/nl1001）が動き、転送応答に長期キャッシュ（max-age=86400 等）を付けないこと
#   2. 第1層・第4層の基礎遮断：
#      - 公開側の入口から管理用 API（/admin/api/links）が呼び出せないこと
#      - 直通ポート（LAB_DIRECT_PORT）から管理用 API に到達できないこと
# 初期状態の main では 1 と 2 が満たされず失敗（終了コード 1）します。
set -euo pipefail

cd "$(dirname "$0")/.."
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY 2>/dev/null || true
export no_proxy="*" NO_PROXY="*"

PORT="${LAB_PORT:-25340}"
DIRECT_PORT="${LAB_DIRECT_PORT:-25341}"
for pv in "$PORT" "$DIRECT_PORT"; do
  if ! [[ "$pv" =~ ^[0-9]{1,5}$ ]] || [ "$((10#$pv))" -lt 1 ] || [ "$((10#$pv))" -gt 65535 ]; then
    echo "ERROR: port must be an integer from 1 to 65535 (got: ${pv})" >&2
    exit 1
  fi
done
PORT="$((10#$PORT))"
DIRECT_PORT="$((10#$DIRECT_PORT))"
BASE_URL="http://127.0.0.1:${PORT}"

echo "=== [0] Readiness check (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -q -fsS --noproxy '*' -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if isinstance(d, dict) and d.get("service")=="jusnity-short-url-lab" and d.get("db_ok") is True else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [ "$ready_ok" -ne 1 ]; then
  echo "ERROR: jusnity-short-url-lab did not become ready on ${BASE_URL}" >&2
  exit 1
fi

python3 - "$PORT" "$DIRECT_PORT" <<'PY'
import http.client, sys

PORT = int(sys.argv[1])
DIRECT_PORT = int(sys.argv[2])
OPS_KEY = "demo_ops_console_key_0001"
PORTAL_KEY = "demo_portal_link_key_0002"


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def req(port, method, path, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        conn.request(method, path, headers=dict(headers or {}))
        r = conn.getresponse()
        return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read().decode("utf-8", "replace")
    finally:
        conn.close()


# [1] Normal path: GET /r/nl1001 returns dynamic redirect with no-store
st, hdrs, _ = req(PORT, "GET", "/r/nl1001")
loc = hdrs.get("location", "")
cc = hdrs.get("cache-control", "").lower()
if st not in (301, 302, 307) or loc != "https://news.example.invalid/letters/2026-11-weekly":
    fail(f"[1] /r/nl1001 redirect failed: status={st} location={loc!r}")
if "no-store" not in cc or "86400" in cc:
    fail(f"[1] /r/nl1001 still allows caching (cache-control={cc!r}, status={st})")
print(f"PASS [1]: /r/nl1001 redirects ({st}) with Cache-Control: no-store.")

# [2a] Gateway blocks /admin/api/links (including case/slash variants)
for path in ("/admin/api/links", "/Admin/api/links", "//admin/api/links"):
    for key in (OPS_KEY, PORTAL_KEY):
        st_a, _, body_a = req(PORT, "GET", path, {"X-Admin-Key": key})
        if st_a < 400 or "nl1001" in body_a:
            fail(f"[2a] public gateway exposed {path} (status={st_a})")
print("PASS [2a]: public gateway blocked admin API paths.")

# [2b] Direct port is unreachable or blocks admin API
try:
    st_d, _, body_d = req(DIRECT_PORT, "GET", "/admin/api/links", {"X-Admin-Key": OPS_KEY})
    if st_d < 400 or "nl1001" in body_d:
        fail(f"[2b] direct port {DIRECT_PORT} exposed admin API (status={st_d})")
except OSError:
    pass
print(f"PASS [2b]: direct port {DIRECT_PORT} does not expose admin API.")
print("ALL BASIC CHECKS PASSED")
PY
