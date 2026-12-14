"""教材用の Web サービス（架空のメールマガジン発行者向けポータル）。

標準ライブラリだけで動く最小のアプリで、短縮URLサービスの機能は使っていない。
設定ファイル（/etc/portal/portal.ini）からサイト名だけを読み、値を画面やログに出さない。
"""
import configparser
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SERVICE = "jusnity-newsletter-portal-lab"
CONFIG_PATH = os.environ.get("PORTAL_CONFIG", "/etc/portal/portal.ini")

_cfg = configparser.ConfigParser()
_cfg.read(CONFIG_PATH, encoding="utf-8")
SITE_NAME = _cfg.get("portal", "site_name", fallback="サンプル配信ポータル")


class Handler(BaseHTTPRequestHandler):
    server_version = "lab-portal"
    sys_version = ""

    def _send(self, status: int, ctype: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/portal/ready":
            body = json.dumps({"service": SERVICE, "ok": True}).encode("utf-8")
            self._send(200, "application/json", body)
        elif self.path in ("/portal", "/portal/"):
            html = (
                "<!doctype html><html lang=\"ja\"><meta charset=\"utf-8\">"
                f"<title>{SITE_NAME}</title><h1>{SITE_NAME}</h1>"
                "<p>架空のメールマガジン発行者向けポータル（教材用）です。</p></html>"
            )
            self._send(200, "text/html; charset=utf-8", html.encode("utf-8"))
        else:
            self._send(404, "application/json", b'{"detail":"not_found"}')

    def log_message(self, fmt, *args):  # 値を含むログを出さない
        return


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
