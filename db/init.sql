-- 教材用の架空データだけを入れる（実在の事業所・口座・連絡先は使わない）。
-- 請求系（billing）と関連システム（linked）が使う DB。公表系（portal）は DB に接続しない。

CREATE ROLE relay_app LOGIN PASSWORD 'relay_app_demo_pass';

-- 事業所アカウント（請求系の認証基盤が持つ）
CREATE TABLE offices (
    id              serial PRIMARY KEY,
    login_id        text NOT NULL UNIQUE,
    name            text NOT NULL,
    password_hash   text NOT NULL,
    payout_account  text NOT NULL,
    contact_email   text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now()
);

-- 請求系のセッション（トークンは SHA-256 の値だけを持つ）
CREATE TABLE sessions (
    id          serial PRIMARY KEY,
    token_hash  text NOT NULL UNIQUE,
    office_id   integer NOT NULL REFERENCES offices(id),
    created_at  timestamptz NOT NULL DEFAULT now(),
    expires_at  timestamptz NOT NULL
);

-- 請求の一覧（架空）
CREATE TABLE claims (
    id          serial PRIMARY KEY,
    office_id   integer NOT NULL REFERENCES offices(id),
    period      text NOT NULL,
    amount_yen  integer NOT NULL,
    status      text NOT NULL
);

-- 支払先・連絡先の変更申請
CREATE TABLE change_requests (
    id          serial PRIMARY KEY,
    office_id   integer NOT NULL REFERENCES offices(id),
    kind        text NOT NULL CHECK (kind IN ('payout_account', 'contact_email')),
    new_value   text NOT NULL,
    status      text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- 届出の台帳（窓口で受理した変更の届出。教材用の架空データ）
CREATE TABLE filed_notices (
    id          serial PRIMARY KEY,
    office_id   integer NOT NULL REFERENCES offices(id),
    kind        text NOT NULL CHECK (kind IN ('payout_account', 'contact_email')),
    new_value   text NOT NULL,
    filed_at    timestamptz NOT NULL DEFAULT now()
);

-- ログインの記録
CREATE TABLE auth_events (
    id          bigserial PRIMARY KEY,
    login_id    text NOT NULL,
    result      text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- 関連システム（linked）が自分で持つセッション
CREATE TABLE linked_sessions (
    id          serial PRIMARY KEY,
    token_hash  text NOT NULL UNIQUE,
    office_id   integer NOT NULL REFERENCES offices(id),
    created_at  timestamptz NOT NULL DEFAULT now()
);

-- 関連システムの書類（架空）
CREATE TABLE linked_documents (
    id          serial PRIMARY KEY,
    office_id   integer NOT NULL REFERENCES offices(id),
    title       text NOT NULL,
    body        text NOT NULL
);

-- パスワードは教材で配布する架空の値（office-a-lab-pass など）を PBKDF2 でハッシュ化したもの
INSERT INTO offices (login_id, name, password_hash, payout_account, contact_email) VALUES
  ('demo-office-a', 'サンプル事業所A（架空）',
   'pbkdf2_sha256$60000$5a1e0a01$fb26fff58459f3cf6c7a9fb5e8ff81b1096ee93f6675bd90c0ffa0f2e1090dfd',
   'サンプル銀行 本店 普通 0000101', 'office-a@example.invalid'),
  ('demo-office-b', 'サンプル事業所B（架空）',
   'pbkdf2_sha256$60000$5a1e0b02$5be7676636358ee8f5fb28be1e7aa27d01b405bbbf11e7f47517549aa7db6b78',
   'サンプル銀行 本店 普通 0000201', 'office-b@example.invalid'),
  ('demo-office-c', 'サンプル事業所C（架空）',
   'pbkdf2_sha256$60000$5a1e0c03$805c29c37fdf1f2f9087bd6e909dc480ee10785ff86a9c6cd6203e46692e1a23',
   'サンプル銀行 本店 普通 0000301', 'office-c@example.invalid');

INSERT INTO claims (office_id, period, amount_yen, status) VALUES
  (1, '2026-10', 120000, '支払済み'),
  (1, '2026-11', 118000, '審査中'),
  (2, '2026-11', 98000, '審査中'),
  (3, '2026-11', 143000, '審査中');

-- 台帳：B は支払先の変更、C は連絡先の変更を届け出ている
INSERT INTO filed_notices (office_id, kind, new_value) VALUES
  (2, 'payout_account', 'サンプル銀行 東支店 普通 0000202'),
  (3, 'contact_email', 'office-c-new@example.invalid');

INSERT INTO linked_documents (office_id, title, body) VALUES
  (1, '連携書類 A-1', '架空の連携書類（事業所A）'),
  (2, '連携書類 B-1', '架空の連携書類（事業所B）'),
  (3, '連携書類 C-1', '架空の連携書類（事業所C）');

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO relay_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO relay_app;
