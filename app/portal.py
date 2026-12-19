"""公表系（portal）：事業所の情報を公開する、教材用の最小の公開サイト。

請求系（billing）のログイン認証基盤を「搭載」しており、/relay/billing/login で
事業所の ID・パスワードを請求系へ中継する。DB には接続しない。
main ブランチでは、中継元を名乗るヘッダ（X-Relay-Client）を付けるだけで、請求系はそれを確かめない（層1の欠如）。
"""
import json
import os

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from common import SEED, post_json

SERVICE = "jusnity-auth-relay-lab-portal"
BILLING_URL = os.environ.get("BILLING_URL", "http://billing:8000")
RELAY_CLIENT_ID = os.environ.get("RELAY_CLIENT_ID", "portal-relay")

# 公開している事業所の情報（架空）
PUBLIC_OFFICES = [
    {"code": "A", "name": "サンプル事業所A（架空）", "area": "東京都サンプル区", "phone": "090-0000-0001"},
    {"code": "B", "name": "サンプル事業所B（架空）", "area": "東京都サンプル区", "phone": "090-0000-0002"},
    {"code": "C", "name": "サンプル事業所C（架空）", "area": "東京都サンプル市", "phone": "090-0000-0003"},
]

app = FastAPI(title="Lab public directory (fictional)")


@app.get("/ready")
def ready():
    return {"service": SERVICE, "seed": SEED}


@app.get("/api/offices")
def offices():
    return {"offices": PUBLIC_OFFICES}


@app.post("/relay/billing/login")
async def relay_login(request: Request):
    """事業所のログインを請求系へ中継する（公表系に搭載した請求系のログイン）。"""
    try:
        payload = json.loads(await request.body() or b"null")
    except ValueError:
        return JSONResponse({"detail": "invalid json"}, status_code=400)
    if not isinstance(payload, dict):
        return JSONResponse({"detail": "invalid body"}, status_code=400)
    body = {"login_id": payload.get("login_id"), "password": payload.get("password")}
    status, data = post_json(f"{BILLING_URL}/auth/login", body, headers={"X-Relay-Client": RELAY_CLIENT_ID})
    return JSONResponse(data, status_code=status)
