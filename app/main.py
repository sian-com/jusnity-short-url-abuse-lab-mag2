"""教材用の短縮URLサービス（main：脆弱構成）。

公開の転送口 GET /r/{code} と、管理用 API /admin/api/*（認証は X-Admin-Key ヘッダー）を提供する。
データはすべて架空で、転送先は予約ドメイン（.invalid）だけを使う。
"""
import os
import secrets
import string

import psycopg
from fastapi import APIRouter, Depends, FastAPI, Header, HTTPException
from fastapi.responses import JSONResponse, Response
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-short-url-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]
CODE_ALPHABET = string.ascii_letters + string.digits

app = FastAPI(title="lab short url service", docs_url=None, redoc_url=None, openapi_url=None)


def db() -> psycopg.Connection:
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


@app.get("/ready")
def ready():
    with db() as conn:
        conn.execute("SELECT 1")
    return {"service": SERVICE, "variant": VARIANT, "db_ok": True}


@app.get("/r/{code}")
def follow(code: str):
    with db() as conn:
        row = conn.execute(
            "UPDATE short_links SET click_count = click_count + 1 WHERE code = %s AND is_active RETURNING target_url",
            (code,),
        ).fetchone()
    if row is None:
        return JSONResponse({"detail": "not_found"}, status_code=404)
    # 脆弱点（層1）：恒久リダイレクト 301 に長期の Cache-Control を付けて返している。
    # ゲートウェイやブラウザが応答を保存するため、無効化しても保存済みの転送が使われ続ける。
    return Response(
        status_code=301,
        headers={"Location": row["target_url"], "Cache-Control": "public, max-age=86400"},
    )


def require_admin_key(x_admin_key: str | None = Header(default=None)) -> str:
    if not x_admin_key:
        raise HTTPException(status_code=401, detail="admin_key_required")
    with db() as conn:
        # 脆弱点（層3）：平文で保存した値と照合し、失効（revoked_at）を見ていない。
        row = conn.execute(
            "SELECT key_id FROM admin_keys WHERE secret_plain = %s ORDER BY id DESC LIMIT 1",
            (x_admin_key,),
        ).fetchone()
    if row is None:
        raise HTTPException(status_code=401, detail="invalid_admin_key")
    return row["key_id"]


# 脆弱点（層4）：管理用 API に接続元の制限がなく、公開側の入口からも直通口からも届く。
admin = APIRouter(prefix="/admin/api")


class LinkCreate(BaseModel):
    target_url: str = Field(min_length=1, max_length=2048)
    title: str = Field(default="", max_length=200)
    tags: str = Field(default="", max_length=200)


class LinkPatch(BaseModel):
    target_url: str = Field(min_length=1, max_length=2048)


@admin.get("/links")
def list_links(key_id: str = Depends(require_admin_key)):
    with db() as conn:
        rows = conn.execute(
            "SELECT code, target_url, title, tags, created_at, click_count, is_active "
            "FROM short_links ORDER BY created_at, code"
        ).fetchall()
    items = [{**r, "created_at": r["created_at"].isoformat()} for r in rows]
    return {"count": len(items), "items": items}


@admin.post("/links", status_code=201)
def create_link(body: LinkCreate, key_id: str = Depends(require_admin_key)):
    # 脆弱点（層2）：どの鍵で・どこから作られたかを残さない（link_events 表は用意されているが書かない）。
    for _ in range(5):
        code = "".join(secrets.choice(CODE_ALPHABET) for _ in range(7))
        with db() as conn:
            row = conn.execute(
                "INSERT INTO short_links (code, target_url, title, tags) VALUES (%s, %s, %s, %s) "
                "ON CONFLICT (code) DO NOTHING RETURNING code",
                (code, body.target_url, body.title, body.tags),
            ).fetchone()
        if row is not None:
            return {"code": code, "short_path": f"/r/{code}"}
    raise HTTPException(status_code=500, detail="code_generation_failed")


@admin.patch("/links/{code}")
def change_target(code: str, body: LinkPatch, key_id: str = Depends(require_admin_key)):
    # 脆弱点（層2）：変更前の転送先を残さずに上書きする。
    with db() as conn:
        row = conn.execute(
            "UPDATE short_links SET target_url = %s WHERE code = %s RETURNING code",
            (body.target_url, code),
        ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="not_found")
    return {"code": code, "target_url": body.target_url}


@admin.post("/links/{code}/disable")
def disable_link(code: str, key_id: str = Depends(require_admin_key)):
    with db() as conn:
        row = conn.execute(
            "UPDATE short_links SET is_active = FALSE WHERE code = %s RETURNING code",
            (code,),
        ).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="not_found")
    return {"code": code, "is_active": False}


@admin.post("/keys/{target_key_id}/rotate")
def rotate_key(target_key_id: str, key_id: str = Depends(require_admin_key)):
    new_secret = "lab_key_" + secrets.token_urlsafe(24)
    with db() as conn:
        if conn.execute("SELECT 1 FROM admin_keys WHERE key_id = %s LIMIT 1", (target_key_id,)).fetchone() is None:
            raise HTTPException(status_code=404, detail="not_found")
        # 旧い値に revoked_at を付けるが、照合側（require_admin_key）が見ていないため旧い値も通り続ける。
        conn.execute(
            "UPDATE admin_keys SET revoked_at = now() WHERE key_id = %s AND revoked_at IS NULL",
            (target_key_id,),
        )
        conn.execute(
            "INSERT INTO admin_keys (key_id, secret_plain, label) VALUES (%s, %s, %s)",
            (target_key_id, new_secret, "rotated"),
        )
    return {"key_id": target_key_id, "secret": new_secret}


app.include_router(admin)
