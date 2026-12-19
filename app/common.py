"""billing / linked / portal で共有する小さな補助関数（教材用・127.0.0.1 専用）。"""
import hashlib
import hmac
import json
import os
import secrets
import urllib.error
import urllib.request

from fastapi import HTTPException, Request

SEED = "relay-v1"
PBKDF2_ROUNDS = 60000


def db():
    import psycopg
    from psycopg.rows import dict_row

    return psycopg.connect(os.environ["DATABASE_URL"], autocommit=True, row_factory=dict_row)


def hash_password(password: str, salt_hex: str | None = None) -> str:
    salt_hex = salt_hex or secrets.token_hex(4)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), PBKDF2_ROUNDS).hex()
    return f"pbkdf2_sha256${PBKDF2_ROUNDS}${salt_hex}${digest}"


def check_password(password: str, stored: str) -> bool:
    try:
        algo, rounds, salt_hex, digest = stored.split("$")
    except ValueError:
        return False
    if algo != "pbkdf2_sha256":
        return False
    got = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), bytes.fromhex(salt_hex), int(rounds)).hex()
    return hmac.compare_digest(got, digest)


def token_hash(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def bearer(request: Request) -> str:
    """Authorization: Bearer <token> の値。無い・空なら 401。"""
    raw = request.headers.get("authorization", "")
    scheme, _, value = raw.partition(" ")
    value = value.strip()
    if scheme.lower() != "bearer" or not value:
        raise HTTPException(status_code=401, detail="login required")
    return value


def require_operator(request: Request) -> None:
    """運用者（管理）API の認証。固定のデモ用トークンと定数時間で比べる。"""
    expected = os.environ.get("OPERATOR_TOKEN", "")
    raw = request.headers.get("authorization", "")
    scheme, _, value = raw.partition(" ")
    given = value.strip().encode("utf-8", "replace")
    if not expected or scheme.lower() != "bearer" or not hmac.compare_digest(given, expected.encode("utf-8")):
        raise HTTPException(status_code=401, detail="operator token required")


def post_json(url: str, payload: dict, headers: dict | None = None, timeout: float = 5.0):
    """JSON を POST して (HTTP ステータス, 応答の JSON) を返す。"""
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(url, data=body, method="POST")
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw, status = r.read().decode("utf-8"), r.status
    except urllib.error.HTTPError as e:
        raw, status = e.read().decode("utf-8"), e.code
    try:
        return status, json.loads(raw) if raw else None
    except ValueError:
        return status, {"detail": raw[:200]}
