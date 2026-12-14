-- 教材用の架空データ（短縮URLサービス、main：脆弱構成）
-- 転送先はすべて予約ドメイン（.invalid）で、外部には届かない。

CREATE ROLE link_app LOGIN PASSWORD 'link_app_demo_pass';

-- 管理用の認証情報
CREATE TABLE admin_keys (
    id           SERIAL PRIMARY KEY,
    key_id       TEXT NOT NULL,
    secret_plain TEXT NOT NULL,            -- 脆弱点（層3）：値を平文で保存している
    label        TEXT NOT NULL DEFAULT '',
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    revoked_at   TIMESTAMPTZ
);

-- 短縮URL（一覧の項目：短縮URL・転送先URL・タイトル・タグ・作成日・クリック数）
-- 脆弱点（層2）：作成した鍵・作成元・接続元の列がない
CREATE TABLE short_links (
    code        TEXT PRIMARY KEY,
    target_url  TEXT NOT NULL,
    title       TEXT NOT NULL DEFAULT '',
    tags        TEXT NOT NULL DEFAULT '',
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    click_count INTEGER NOT NULL DEFAULT 0,
    is_active   BOOLEAN NOT NULL DEFAULT TRUE
);

-- 短縮URLごとの作成・転送先変更・無効化の記録表。
-- 脆弱点（層2）：表は用意されているが、main のアプリは一度も書き込まない。
CREATE TABLE link_events (
    event_id     BIGSERIAL PRIMARY KEY,
    link_code    TEXT,
    event_type   TEXT,
    actor_key_id TEXT,
    source       TEXT,
    client_addr  TEXT,
    old_target   TEXT,
    new_target   TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO admin_keys (key_id, secret_plain, label, created_at) VALUES
    ('ops-console', 'demo_ops_console_key_0001', '運用チーム用', '2026-10-01 09:00:00+09'),
    ('portal-link', 'demo_portal_link_key_0002', '旧連携用（Web サービスの設定に同居）', '2026-10-01 09:00:00+09');

INSERT INTO short_links (code, target_url, title, tags, created_at, click_count, is_active) VALUES
    ('nl1001', 'https://news.example.invalid/letters/2026-11-weekly', '週刊サンプル通信 11月号', 'newsletter,weekly', '2026-11-04 10:00:00+09', 152, TRUE),
    ('nl1002', 'https://events.example.invalid/tickets/winter-meetup', '冬のサンプル交流会 チケット案内', 'ticket,event', '2026-11-12 12:30:00+09', 88, TRUE),
    ('nl1003', 'https://help.example.invalid/faq/unsubscribe', '配信停止の手順', 'help', '2026-11-20 15:00:00+09', 41, TRUE),
    ('nl1004', 'https://shop.example.invalid/campaign/2026-12', '12月のサンプルキャンペーン', 'campaign', '2026-12-01 09:00:00+09', 230, TRUE),
    -- 漏えいした鍵で作られた架空の不審な短縮URL（main では作成記録がないため、他と区別できない）
    ('xq7a91', 'https://unknown-dest-a.example.invalid/l', 'お知らせ', '', '2026-12-06 21:14:00+09', 64, TRUE),
    ('xq7b52', 'https://unknown-dest-b.example.invalid/l', 'ご確認のお願い', '', '2026-12-07 08:02:00+09', 51, TRUE),
    ('xq7c33', 'https://unknown-dest-c.example.invalid/l', '', '', '2026-12-09 19:45:00+09', 37, TRUE);

-- 脆弱点（層2）：アプリのロールが表の所有者で、記録表を含めて更新・削除ができる
ALTER TABLE admin_keys OWNER TO link_app;
ALTER TABLE short_links OWNER TO link_app;
ALTER TABLE link_events OWNER TO link_app;
