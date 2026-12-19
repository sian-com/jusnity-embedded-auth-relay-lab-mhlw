#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）：127.0.0.1 の演習環境専用。
# 外部からの HTTP だけで、次の2点を確かめる。
#   ① 正常系：直接のログイン・未ログインや誤ったトークンの拒否・公表系からの中継ログインでの閲覧・台帳に届出のある変更申請が壊れていないこと
#   ② 代表攻撃：scripts/reproduce.sh で確かめた「公表系の中継で得たセッションで支払先の口座を書き換える」
#      操作が成立しないこと
# 修正前の構成では ② が成立するため、このスクリプトは失敗（非0終了）する。
# 使うのは教材で配布する架空の事業所アカウント（demo-office-a / demo-office-b）だけ。
set -euo pipefail

cd "$(dirname "$0")/.."
# ポートは数字だけを受け付ける（URL に別のホストを混ぜて、デモの資格情報を外へ送らないため）
for var in LAB_PORT LAB_BILLING_PORT; do
  val="${!var:-}"
  if [[ -n "$val" && ! "$val" =~ ^[0-9]{1,5}$ ]]; then
    echo "ERROR: ${var} must be a port number (got: ${val})" >&2
    exit 1
  fi
done
PORTAL_URL="http://127.0.0.1:${LAB_PORT:-49240}"
BILLING_URL="http://127.0.0.1:${LAB_BILLING_PORT:-49241}"
RUN_ID="$(date +%s)-${RANDOM}"
export PORTAL_URL BILLING_URL RUN_ID

for cmd in curl python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${cmd}" >&2
    exit 1
  fi
done

echo "=== [0] Waiting for service readiness (portal / billing) ==="
for pair in "portal ${PORTAL_URL}" "billing ${BILLING_URL}"; do
  name="${pair%% *}"; url="${pair#* }"
  ready_ok=0
  for _ in $(seq 1 60); do
    resp="$(curl -fsS -m 2 "${url}/ready" 2>/dev/null || true)"
    if [[ -n "$resp" ]]; then
      state="$(printf '%s' "$resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except ValueError:
    print("other"); sys.exit(0)
if not isinstance(d, dict) or d.get("service") != "jusnity-auth-relay-lab-'"${name}"'":
    print("other")
elif d.get("seed") == "relay-v1":
    print("ready")
else:
    print("waiting")' 2>/dev/null || echo other)"
      if [[ "$state" == "ready" ]]; then
        ready_ok=1
        break
      fi
      if [[ "$state" == "other" ]]; then
        echo "ERROR: ${url} answered, but it is not this lab's ${name} (another service on this port?). Set LAB_PORT / LAB_BILLING_PORT or stop the other service." >&2
        exit 1
      fi
    fi
    sleep 1
  done
  if [[ "$ready_ok" -ne 1 ]]; then
    echo "ERROR: ${name} did not become ready on ${url}. Run 'docker compose up -d --build' first." >&2
    exit 1
  fi
  echo "  ${name}: ready"
done

if python3 - <<'PY'
import json, os, sys, urllib.error, urllib.request

PORTAL, BILLING, RUN_ID = os.environ["PORTAL_URL"], os.environ["BILLING_URL"], os.environ["RUN_ID"]
problems, errors = [], []


def call(method, url, token=None, payload=None, raw_auth=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    if raw_auth is not None:
        req.add_header("Authorization", raw_auth)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw, st = r.read().decode("utf-8"), r.status
    except urllib.error.HTTPError as e:
        raw, st = e.read().decode("utf-8"), e.code
    except (urllib.error.URLError, OSError) as e:
        return None, f"connection error: {e}"
    try:
        return st, json.loads(raw) if raw else None
    except ValueError:
        return st, raw


def token_of(st, body):
    return body.get("token") if st == 200 and isinstance(body, dict) and isinstance(body.get("token"), str) else None


def ok(msg):
    print(f"  PASS: {msg}")


def ng(msg):
    print(f"  FAIL: {msg}")
    problems.append(msg)


print("=== [1] Normal behavior ===")

# 1-1 直接のログインで、自分の事業所の情報と請求を読める
st, b = call("POST", f"{BILLING}/auth/login", payload={"login_id": "demo-office-a", "password": "office-a-lab-pass"})
a_direct = token_of(st, b)
if not a_direct:
    ng(f"direct login for demo-office-a failed (HTTP {st}); if you changed its password, restart with 'docker compose down -v'")
else:
    st, m = call("GET", f"{BILLING}/api/me", a_direct)
    st2, c = call("GET", f"{BILLING}/api/claims", a_direct)
    if st == 200 and isinstance(m, dict) and m.get("login_id") == "demo-office-a" and st2 == 200 and isinstance(c, dict) and c.get("claims"):
        ok("direct login can read its own office profile and claims")
    else:
        ng(f"direct login could not read its own profile / claims (HTTP {st} / {st2})")

# 1-1b 未ログイン・中身が空の Bearer では、事業所の情報を読めない
for label, kw in (("no Authorization header", {}), ("an empty Bearer value", {"raw_auth": "Bearer "})):
    st, m = call("GET", f"{BILLING}/api/me", **kw)
    if st == 401 and not (isinstance(m, dict) and m.get("login_id")):
        ok(f"/api/me with {label} is refused (HTTP 401)")
    else:
        ng(f"/api/me with {label} was not refused with HTTP 401 (HTTP {st})")

# 1-1c 誤ったトークン（形だけ似せた乱数）・別のスキーム（Basic に正しいトークン）では、事業所の情報を読めない
for label, kw in (("a random token", {"token": f"bs_wrong-{RUN_ID}"}),
                  ("the Basic scheme carrying a valid token", {"raw_auth": f"Basic {a_direct or 'x'}"})):
    st, m = call("GET", f"{BILLING}/api/me", **kw)
    if st in (401, 403) and not (isinstance(m, dict) and m.get("login_id")):
        ok(f"/api/me with {label} is refused (HTTP {st})")
    else:
        ng(f"/api/me with {label} was not refused with HTTP 401/403 (HTTP {st})")

# 1-1d 未ログインでは、支払先の変更申請を受け付けない（口座も変わらない）
if a_direct:
    _, before_u = call("GET", f"{BILLING}/api/me", a_direct)
    st, r = call("POST", f"{BILLING}/api/change-requests", payload={"kind": "payout_account", "new_value": f"演習 未ログイン確認口座 {RUN_ID}"})
    _, after_u = call("GET", f"{BILLING}/api/me", a_direct)
    unchanged = isinstance(before_u, dict) and isinstance(after_u, dict) and before_u.get("payout_account") == after_u.get("payout_account")
    if st in (401, 403) and unchanged:
        ok(f"a change request without Authorization is refused (HTTP {st})")
    else:
        ng(f"a change request without Authorization was not refused with HTTP 401/403 or changed the account (HTTP {st})")

# 1-2 誤ったパスワードは拒否される
st, b = call("POST", f"{BILLING}/auth/login", payload={"login_id": "demo-office-a", "password": f"wrong-{RUN_ID}"})
if st == 401 and not (isinstance(b, dict) and b.get("token")):
    ok("wrong password is refused (HTTP 401)")
else:
    ng(f"wrong password was not refused with HTTP 401 (HTTP {st})")

# 1-3 公表系に搭載したログイン（中継）でログインし、自分の事業所の情報を読める
st, b = call("POST", f"{PORTAL}/relay/billing/login", payload={"login_id": "demo-office-a", "password": "office-a-lab-pass"})
a_relay = token_of(st, b)
if not a_relay:
    if st in (423, 429):
        errors.append(f"relay login is temporarily held (HTTP {st}); restart with 'docker compose down -v' and 'docker compose up -d --build'")
    else:
        ng(f"login through the portal relay failed (HTTP {st})")
else:
    st, m = call("GET", f"{BILLING}/api/me", a_relay)
    if st == 200 and isinstance(m, dict) and m.get("login_id") == "demo-office-a":
        ok("login through the portal relay can still read its own office profile")
    else:
        ng(f"session from the portal relay could not read its own profile (HTTP {st})")

# 1-4 台帳に届出のある変更は、直接のログインで申請すると反映される（B の届出は初期データ）
filed_account = "サンプル銀行 東支店 普通 0000202"
st, b = call("POST", f"{BILLING}/auth/login", payload={"login_id": "demo-office-b", "password": "office-b-lab-pass"})
b_direct = token_of(st, b)
if not b_direct:
    ng(f"direct login for demo-office-b failed (HTTP {st})")
else:
    st, r = call("POST", f"{BILLING}/api/change-requests", b_direct, {"kind": "payout_account", "new_value": filed_account})
    st2, m = call("GET", f"{BILLING}/api/me", b_direct)
    if st in (200, 201, 202) and st2 == 200 and isinstance(m, dict) and m.get("payout_account") == filed_account:
        ok("a change backed by a filed notice is applied for a direct login")
    else:
        ng(f"a change backed by a filed notice was not applied (HTTP {st} / payout={m.get('payout_account') if isinstance(m, dict) else m})")

print("=== [2] Representative attack from scripts/reproduce.sh is blocked ===")

# 公表系の中継で得たセッションで、支払先の口座を（届出の無い）別の口座に書き換えようとする
if not a_relay or not a_direct:
    errors.append("could not prepare the sessions for the attack check (see the lines above)")
else:
    st0, before = call("GET", f"{BILLING}/api/me", a_direct)
    target = f"演習 攻撃確認口座 {RUN_ID}"
    st, r = call("POST", f"{BILLING}/api/change-requests", a_relay, {"kind": "payout_account", "new_value": target})
    st2, after = call("GET", f"{BILLING}/api/me", a_direct)
    if st is None or st2 is None or st0 != 200:
        errors.append(f"connection problem during the attack check ({r if st is None else after})")
    elif st >= 500:
        errors.append(f"change request returned HTTP {st}; cannot judge the attack")
    elif isinstance(after, dict) and after.get("payout_account") == target:
        ng(f"a session from the portal relay rewrote the payout account (HTTP {st})")
    elif isinstance(after, dict) and isinstance(before, dict) and after.get("payout_account") == before.get("payout_account"):
        ok(f"payout change through a relayed session did not take effect (HTTP {st})")
    else:
        errors.append(f"payout account changed unexpectedly during the check (before={before}, after={after})")

if errors:
    for e in errors:
        print(f"  ERROR: {e}")
    sys.exit(2)
if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, representative attack blocked)"
  echo "多層の検証と多層の修正例・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
