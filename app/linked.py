"""関連システム（linked）：請求系のログイン認証基盤を使う、教材用の最小の連携書類システム。

請求系のセッションを1度だけ確かめて、自分のセッション（ls_...）に引き換える。
main ブランチでは、引き換えたあとのセッションは請求系の状態と無関係に有効のまま（層4の欠如）。
"""
import os
import secrets

from fastapi import FastAPI, HTTPException, Request

from common import SEED, bearer, db, post_json, token_hash

SERVICE = "jusnity-auth-relay-lab-linked"
BILLING_URL = os.environ.get("BILLING_URL", "http://billing:8000")

app = FastAPI(title="Lab linked system (fictional)")


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) AS n FROM linked_documents").fetchone()["n"]
    return {"service": SERVICE, "seed": SEED if n >= 3 else "loading"}


@app.post("/linked/session")
def open_session(request: Request):
    """請求系のセッションのトークンを受け取り、関連システムのセッションに引き換える。"""
    parent = bearer(request)
    status, info = post_json(
        f"{BILLING_URL}/auth/introspect",
        {"token": parent},
        headers={"X-Service-Key": os.environ.get("LINKED_SERVICE_KEY", "")},
    )
    if status != 200 or not isinstance(info, dict) or info.get("active") is not True:
        raise HTTPException(status_code=401, detail="billing session is not active")
    tok = "ls_" + secrets.token_urlsafe(24)
    with db() as conn:
        conn.execute(
            "INSERT INTO linked_sessions (token_hash, office_id) VALUES (%s, %s)",
            (token_hash(tok), info["office_id"]),
        )
    return {"token": tok, "login_id": info["login_id"]}


@app.get("/linked/api/documents")
def documents(request: Request):
    tok = bearer(request)
    with db() as conn:
        # 層4の欠如：請求系でパスワードを初期化しても、ここで引き換えたセッションは使えたまま
        sess = conn.execute(
            """SELECT ls.office_id, o.login_id FROM linked_sessions ls JOIN offices o ON o.id = ls.office_id
                WHERE ls.token_hash = %s""",
            (token_hash(tok),),
        ).fetchone()
        if not sess:
            raise HTTPException(status_code=401, detail="invalid linked session")
        docs = conn.execute(
            "SELECT id, title, body FROM linked_documents WHERE office_id = %s ORDER BY id", (sess["office_id"],)
        ).fetchall()
    return {"login_id": sess["login_id"], "documents": docs}
