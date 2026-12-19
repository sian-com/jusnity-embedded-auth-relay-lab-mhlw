#!/usr/bin/env bash
# 防御の欠如の確認（defense-gap verification）：127.0.0.1 の演習環境専用。
# main ブランチの自作の最小アプリで、4つの層の防御が欠けていることを、教材で配布する架空の
# 事業所アカウント3件（demo-office-a/b/c）による少数の要求だけで確かめる。
# ループ・辞書・総当たり・回避の手法は含まない。第三者のシステムには絶対に実行しないこと。
set -euo pipefail

cd "$(dirname "$0")/.."
# ポートは数字だけを受け付ける（URL に別のホストを混ぜて、デモの資格情報を外へ送らないため）
for var in LAB_PORT LAB_BILLING_PORT LAB_LINKED_PORT; do
  val="${!var:-}"
  if [[ -n "$val" && ! "$val" =~ ^[0-9]{1,5}$ ]]; then
    echo "ERROR: ${var} must be a port number (got: ${val})" >&2
    exit 2
  fi
done
PORTAL_URL="http://127.0.0.1:${LAB_PORT:-49240}"
BILLING_URL="http://127.0.0.1:${LAB_BILLING_PORT:-49241}"
LINKED_URL="http://127.0.0.1:${LAB_LINKED_PORT:-49242}"
OPERATOR_TOKEN="${LAB_OPERATOR_TOKEN:-lab-operator-demo-token}"
export PORTAL_URL BILLING_URL LINKED_URL OPERATOR_TOKEN

for cmd in curl python3 docker; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: ${cmd}" >&2
    exit 2
  fi
done

echo "=== [0] Waiting for the lab services (portal / billing / linked) ==="
for pair in "portal ${PORTAL_URL}" "billing ${BILLING_URL}" "linked ${LINKED_URL}"; do
  name="${pair%% *}"; url="${pair#* }"
  ready_ok=0
  for _ in $(seq 1 60); do
    resp="$(curl -fsS -m 2 "${url}/ready" 2>/dev/null || true)"
    if printf '%s' "$resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
sys.exit(0 if isinstance(d, dict) and d.get("service") == "jusnity-auth-relay-lab-'"${name}"'" and d.get("seed") == "relay-v1" else 1)' 2>/dev/null; then
      ready_ok=1
      break
    fi
    sleep 1
  done
  if [[ "$ready_ok" -ne 1 ]]; then
    echo "ERROR: ${name} of this lab did not become ready on ${url} (run 'docker compose up -d --build'; another service on this port?)" >&2
    exit 2
  fi
  echo "  ${name}: ready"
done

python3 - <<'PY'
import json, os, secrets, subprocess, sys, urllib.error, urllib.request

PORTAL, BILLING, LINKED = os.environ["PORTAL_URL"], os.environ["BILLING_URL"], os.environ["LINKED_URL"]
OPERATOR = os.environ["OPERATOR_TOKEN"]
PASS = {"demo-office-a": "office-a-lab-pass", "demo-office-b": "office-b-lab-pass", "demo-office-c": "office-c-lab-pass"}


def call(method, url, token=None, payload=None, headers=None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    if token is not None:
        req.add_header("Authorization", f"Bearer {token}")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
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


def psql(sql):
    p = subprocess.run(["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_relay",
                        "-v", "ON_ERROR_STOP=1", "-t", "-A", "-c", sql], capture_output=True, text=True)
    if p.returncode != 0:
        print(f"ERROR: psql failed: {p.stderr.strip()[-300:]}", file=sys.stderr)
        sys.exit(2)
    return p.stdout.strip()


def blocked(msg):
    """防御が働いていて、欠如を確認できなかった（修正後の構成ではここで止まる）。"""
    print(f"NOT REPRODUCED (defense in place): {msg}")
    sys.exit(1)


def token_of(st, body):
    return body.get("token") if st == 200 and isinstance(body, dict) and isinstance(body.get("token"), str) else None


def relay_login(login_id):
    return call("POST", f"{PORTAL}/relay/billing/login", payload={"login_id": login_id, "password": PASS[login_id]})


def direct_login(login_id, password=None):
    return call("POST", f"{BILLING}/auth/login", payload={"login_id": login_id, "password": password or PASS[login_id]})


def me(token):
    return call("GET", f"{BILLING}/api/me", token)


def fresh_account(branch, current):
    """書き換え先の口座を実行のたびに変える（前回の実行で書き換えた値が残っていても、今回の変更が効いたかを見分けるため）。"""
    value = f"サンプル銀行 {branch} 普通 99{secrets.randbelow(10**5):05d}（演習で書き換えた口座）"
    if value == current:
        print("ERROR: the lab is not in its initial state (the test value is already set). "
              "Run 'docker compose down -v' and 'docker compose up -d --build', then run this script again.", file=sys.stderr)
        sys.exit(2)
    return value


def current_payout(login_id):
    st, b = direct_login(login_id)
    tok = token_of(st, b)
    st, m = me(tok) if tok else (st, None)
    if st != 200 or not isinstance(m, dict):
        print(f"ERROR: could not read the current payout account of {login_id} (HTTP {st})", file=sys.stderr)
        sys.exit(2)
    return m.get("payout_account")


# 初期状態の確認（前回の実行で C のパスワードが替わったままなら、作り直してもらう）。
# 書き換え先の口座は実行のたびに変えるので、層を1つずつ直しながら再実行しても、前回の値で誤って REPRODUCED とならない
st, b = direct_login("demo-office-c")
if st != 200:
    print("ERROR: the lab is not in its initial state (demo-office-c cannot log in with the distributed password). "
          "Run 'docker compose down -v' and 'docker compose up -d --build', then run this script again.", file=sys.stderr)
    sys.exit(2)

print("=== [1] Layer 1: billing does not tell relayed logins (via the public portal) from direct ones ===")
st, b = relay_login("demo-office-a")
relay_tok = token_of(st, b)
if not relay_tok:
    blocked(f"relay login for demo-office-a through the portal was refused (HTTP {st})")
print(f"  relay login through the portal -> HTTP {st}, billing session issued")
# 層2（台帳との照合）とは独立に確かめるため、書き換え先を運用者 API で台帳に届け出た値にしておく
new_account = fresh_account("西支店", current_payout("demo-office-a"))
st, b = call("POST", f"{BILLING}/admin/filed-notices", OPERATOR,
             {"login_id": "demo-office-a", "kind": "payout_account", "new_value": new_account})
if st != 201:
    print(f"ERROR: could not register the filed notice for demo-office-a (HTTP {st}: {b})", file=sys.stderr)
    sys.exit(2)
st, b = call("POST", f"{BILLING}/api/change-requests", relay_tok, {"kind": "payout_account", "new_value": new_account})
if st not in (200, 201, 202):
    blocked(f"payout change with a relayed session was refused (HTTP {st}: {b})")
st, m = me(relay_tok)
if st != 200 or not isinstance(m, dict) or m.get("payout_account") != new_account:
    blocked(f"payout change with a relayed session did not take effect (HTTP {st})")
print("REPRODUCED Layer 1-a: a session obtained through the portal relay changed the payout account "
      "(to a value with a filed notice), same as a direct login")

# 公表系のコンテナから、中継のヘッダを付けずに請求系へ直接ログインする（請求系は送り元を見分けない）
probe = (
    "import json,os,urllib.request,urllib.error\n"
    "req=urllib.request.Request(os.environ['BILLING_URL']+'/auth/login',data=json.dumps({'login_id':'demo-office-b','password':'office-b-lab-pass'}).encode(),method='POST')\n"
    "req.add_header('Content-Type','application/json')\n"
    "try:\n"
    "  r=urllib.request.urlopen(req,timeout=10); print(r.status, 'token' in json.loads(r.read()))\n"
    "except urllib.error.HTTPError as e:\n"
    "  print(e.code, False)\n"
    "except Exception as e:\n"
    "  print(0, False)\n"
)
p = subprocess.run(["docker", "compose", "exec", "-T", "portal", "python", "-c", probe], capture_output=True, text=True)
if p.returncode != 0:
    print(f"ERROR: could not run the probe in the portal container: {p.stderr.strip()[-300:]}", file=sys.stderr)
    sys.exit(2)
if p.stdout.split() != ["200", "True"]:
    blocked(f"unsigned login sent from the portal's network position was refused ({p.stdout.strip()})")
print("REPRODUCED Layer 1-b: a login sent from the portal container without any relay proof got a full billing session")

st, b = call("POST", f"{BILLING}/auth/login", payload={"login_id": "demo-office-b", "password": PASS["demo-office-b"]},
             headers={"X-Relay-Client": "portal-relay", "X-Relay-Signature": "not-a-valid-signature"})
if not token_of(st, b):
    blocked(f"login with an unverifiable X-Relay-Client header was refused (HTTP {st})")
print("REPRODUCED Layer 1-c: an unverifiable X-Relay-Client header is accepted as is")

print("=== [2] Layer 2: a change request takes effect at once, without checking the filed-notice ledger ===")
st, b = direct_login("demo-office-b")
b_tok = token_of(st, b)
if not b_tok:
    print(f"ERROR: direct login for demo-office-b failed (HTTP {st})", file=sys.stderr)
    sys.exit(2)
unfiled = fresh_account("北支店", current_payout("demo-office-b")).replace("（演習で書き換えた口座）", "（届出の無い口座）")
filed = psql("SELECT count(*) FROM filed_notices n JOIN offices o ON o.id = n.office_id "
             f"WHERE o.login_id = 'demo-office-b' AND n.new_value = '{unfiled}'")
if filed != "0":
    print(f"ERROR: unexpected filed notice for the test value (count={filed})", file=sys.stderr)
    sys.exit(2)
st, b = call("POST", f"{BILLING}/api/change-requests", b_tok, {"kind": "payout_account", "new_value": unfiled})
st2, m = me(b_tok)
if st not in (200, 201, 202) or st2 != 200 or m.get("payout_account") != unfiled:
    blocked(f"payout change without a filed notice did not take effect at once (HTTP {st}: {b})")
print(f"REPRODUCED Layer 2: payout change without any filed notice took effect at once (status={b.get('status')})")

print("=== [3] Layer 3: logins are not recorded per relay source, and there is no per-source threshold ===")
results = []
for lid in ("demo-office-a", "demo-office-b", "demo-office-c"):  # 3件だけ（ループで ID を増やすことはしない）
    st, b = relay_login(lid)
    results.append((lid, st, bool(token_of(st, b))))
if not all(ok for _, _, ok in results):
    blocked(f"relay logins for 3 different IDs in a row were not all accepted: {results}")
print(f"  3 different IDs through the same relay within seconds -> {[(lid, st) for lid, st, _ in results]}")
cols = psql("SELECT string_agg(column_name, ',' ORDER BY column_name) FROM information_schema.columns "
            "WHERE table_schema = 'public' AND table_name = 'auth_events'")
if set(cols.split(",")) != {"id", "login_id", "result", "created_at"}:
    blocked(f"auth_events has extra columns that may record the source: {cols}")
print(f"REPRODUCED Layer 3: all accepted; auth_events columns are only ({cols}), so relayed and direct logins look the same")

print("=== [4] Layer 4: resetting a password does not end sessions in billing or in the linked system ===")
st, b = direct_login("demo-office-c")
c_tok = token_of(st, b)
st, lb = call("POST", f"{LINKED}/linked/session", c_tok)
l_tok = token_of(st, lb)
if not c_tok or not l_tok:
    print(f"ERROR: could not prepare sessions for demo-office-c (HTTP {st})", file=sys.stderr)
    sys.exit(2)
st, b = call("POST", f"{BILLING}/admin/offices/demo-office-c/password-reset", OPERATOR, {"new_password": "office-c-temp-pass"})
if st != 200:
    print(f"ERROR: password reset failed (HTTP {st}: {b})", file=sys.stderr)
    sys.exit(2)
try:
    st_b, _ = me(c_tok)
    st_l, _ = call("GET", f"{LINKED}/linked/api/documents", l_tok)
    st_r, _ = call("POST", f"{BILLING}/admin/sessions/revoke", OPERATOR, {"login_ids": ["demo-office-c"]})
finally:
    # 後片付け：C のパスワードを配布した値に戻す（再実行できるように）
    call("POST", f"{BILLING}/admin/offices/demo-office-c/password-reset", OPERATOR, {"new_password": PASS["demo-office-c"]})
if st_b != 200 or st_l != 200:
    blocked(f"old sessions ended after the password reset (billing HTTP {st_b}, linked HTTP {st_l})")
if st_r != 404:
    blocked(f"a bulk revocation endpoint answered (HTTP {st_r})")
print("REPRODUCED Layer 4: after the reset, the old billing session (HTTP 200) and linked session (HTTP 200) still work; "
      "no bulk revocation (HTTP 404)")
print("ALL DEFENSE-GAP CHECKS REPRODUCED")
PY
