"""請求系（billing）：ログイン認証基盤と、請求・支払先の変更申請を持つ教材用の最小アプリ。

この認証基盤は、公表系（portal）のログイン中継と、関連システム（linked）からも使われる。
main ブランチには、教材として次の防御の欠如を意図的に残している（127.0.0.1 の演習環境専用）。
  層1：公表系から中継されたログインと、利用者の直接のログインを区別しない（中継元の確認も無い）
  層2：支払先・連絡先の変更申請が、届出の台帳と照合されずに即時に有効になる
  層3：ログインの記録に中継元が無く、中継元ごとの閾値も無い
  層4：パスワードを初期化しても、請求系・関連システムのセッションが失効しない（一括失効の手段も無い）
"""
import os
import secrets

from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel, Field

from common import SEED, bearer, check_password, db, hash_password, require_operator, token_hash

SERVICE = "jusnity-auth-relay-lab-billing"
SESSION_MINUTES = 60

app = FastAPI(title="Lab billing system (fictional)")


class LoginIn(BaseModel):
    login_id: str = Field(min_length=1, max_length=64)
    password: str = Field(min_length=1, max_length=128)


class ChangeIn(BaseModel):
    kind: str = Field(pattern=r"^(payout_account|contact_email)$")
    new_value: str = Field(min_length=1, max_length=200)


class OfficeIn(BaseModel):
    login_id: str = Field(pattern=r"^[a-z0-9][a-z0-9-]{2,63}$")
    password: str = Field(min_length=8, max_length=128)
    name: str = Field(min_length=1, max_length=100)
    payout_account: str = Field(min_length=1, max_length=200)
    contact_email: str = Field(min_length=3, max_length=200)


class NoticeIn(BaseModel):
    login_id: str = Field(min_length=1, max_length=64)
    kind: str = Field(pattern=r"^(payout_account|contact_email)$")
    new_value: str = Field(min_length=1, max_length=200)


class ResetIn(BaseModel):
    new_password: str = Field(min_length=8, max_length=128)


class IntrospectIn(BaseModel):
    token: str = Field(min_length=1, max_length=200)


def current_session(request: Request) -> dict:
    tok = bearer(request)
    with db() as conn:
        row = conn.execute(
            """SELECT s.id AS session_id, o.id AS office_id, o.login_id, o.name, o.payout_account, o.contact_email
                 FROM sessions s JOIN offices o ON o.id = s.office_id
                WHERE s.token_hash = %s AND s.expires_at > now()""",
            (token_hash(tok),),
        ).fetchone()
    if not row:
        raise HTTPException(status_code=401, detail="invalid or expired session")
    return row


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) AS n FROM offices WHERE login_id LIKE 'demo-office-%%'").fetchone()["n"]
    return {"service": SERVICE, "seed": SEED if n >= 3 else "loading"}


@app.post("/auth/login")
def login(body: LoginIn):
    with db() as conn:
        office = conn.execute(
            "SELECT id, login_id, password_hash FROM offices WHERE login_id = %s", (body.login_id,)
        ).fetchone()
        ok = bool(office) and check_password(body.password, office["password_hash"])
        # 層3の欠如：誰（どの中継元）から来たログインかを記録しない
        conn.execute(
            "INSERT INTO auth_events (login_id, result) VALUES (%s, %s)",
            (body.login_id, "success" if ok else "failure"),
        )
        if not ok:
            raise HTTPException(status_code=401, detail="invalid login_id or password")
        # 層1の欠如：中継されたログインも直接のログインも、同じ権限のセッションになる
        tok = "bs_" + secrets.token_urlsafe(24)
        conn.execute(
            "INSERT INTO sessions (token_hash, office_id, expires_at) VALUES (%s, %s, now() + make_interval(mins => %s))",
            (token_hash(tok), office["id"], SESSION_MINUTES),
        )
    return {"token": tok, "login_id": office["login_id"], "expires_in": SESSION_MINUTES * 60}


@app.post("/auth/logout")
def logout(request: Request):
    tok = bearer(request)
    with db() as conn:
        conn.execute("DELETE FROM sessions WHERE token_hash = %s", (token_hash(tok),))
    return {"status": "logged_out"}


@app.post("/auth/introspect")
def introspect(body: IntrospectIn, request: Request):
    """関連システム（linked）だけが使う、セッションの確認。サービス間の共有キーが必要。"""
    key = os.environ.get("LINKED_SERVICE_KEY", "")
    given = request.headers.get("x-service-key", "").encode("utf-8", "replace")
    if not key or not secrets.compare_digest(given, key.encode("utf-8")):
        raise HTTPException(status_code=401, detail="service key required")
    with db() as conn:
        row = conn.execute(
            """SELECT s.id AS session_id, s.office_id, o.login_id FROM sessions s JOIN offices o ON o.id = s.office_id
                WHERE s.token_hash = %s AND s.expires_at > now()""",
            (token_hash(body.token),),
        ).fetchone()
    if not row:
        return {"active": False}
    return {"active": True, **row}


@app.get("/api/me")
def me(request: Request):
    s = current_session(request)
    return {k: s[k] for k in ("login_id", "name", "payout_account", "contact_email")}


@app.get("/api/claims")
def claims(request: Request):
    s = current_session(request)
    with db() as conn:
        rows = conn.execute(
            "SELECT id, period, amount_yen, status FROM claims WHERE office_id = %s ORDER BY id", (s["office_id"],)
        ).fetchall()
    return {"login_id": s["login_id"], "claims": rows}


@app.post("/api/change-requests")
def create_change(body: ChangeIn, request: Request):
    s = current_session(request)
    with db() as conn:
        # 層2の欠如：届出の台帳（filed_notices）と照合せずに、申請をそのまま反映する
        conn.execute(f"UPDATE offices SET {body.kind} = %s WHERE id = %s", (body.new_value, s["office_id"]))
        row = conn.execute(
            "INSERT INTO change_requests (office_id, kind, new_value, status) VALUES (%s, %s, %s, 'applied') RETURNING id",
            (s["office_id"], body.kind, body.new_value),
        ).fetchone()
    return {"id": row["id"], "kind": body.kind, "status": "applied"}


@app.get("/api/change-requests")
def list_changes(request: Request):
    s = current_session(request)
    with db() as conn:
        rows = conn.execute(
            "SELECT id, kind, new_value, status FROM change_requests WHERE office_id = %s ORDER BY id", (s["office_id"],)
        ).fetchall()
    return {"login_id": s["login_id"], "change_requests": rows}


# ---- 運用者（管理）API：OPERATOR_TOKEN が必要 ----

@app.post("/admin/offices", status_code=201)
def create_office(body: OfficeIn, request: Request):
    require_operator(request)
    with db() as conn:
        exists = conn.execute("SELECT 1 FROM offices WHERE login_id = %s", (body.login_id,)).fetchone()
        if exists:
            raise HTTPException(status_code=409, detail="login_id already exists")
        row = conn.execute(
            """INSERT INTO offices (login_id, name, password_hash, payout_account, contact_email)
               VALUES (%s, %s, %s, %s, %s) RETURNING id""",
            (body.login_id, body.name, hash_password(body.password), body.payout_account, body.contact_email),
        ).fetchone()
    return {"office_id": row["id"], "login_id": body.login_id}


@app.post("/admin/filed-notices", status_code=201)
def register_notice(body: NoticeIn, request: Request):
    """窓口で受理した届出を台帳に登録する。"""
    require_operator(request)
    with db() as conn:
        office = conn.execute("SELECT id FROM offices WHERE login_id = %s", (body.login_id,)).fetchone()
        if not office:
            raise HTTPException(status_code=404, detail="office not found")
        row = conn.execute(
            "INSERT INTO filed_notices (office_id, kind, new_value) VALUES (%s, %s, %s) RETURNING id",
            (office["id"], body.kind, body.new_value),
        ).fetchone()
    return {"notice_id": row["id"]}


@app.post("/admin/offices/{login_id}/password-reset")
def reset_password(login_id: str, body: ResetIn, request: Request):
    require_operator(request)
    with db() as conn:
        # 層4の欠如：パスワードだけを替え、発行済みのセッション（請求系・関連システム）はそのまま
        cur = conn.execute(
            "UPDATE offices SET password_hash = %s WHERE login_id = %s", (hash_password(body.new_password), login_id)
        )
        if cur.rowcount != 1:
            raise HTTPException(status_code=404, detail="office not found")
    return {"login_id": login_id, "status": "password_reset"}
