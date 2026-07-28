-- 018: users 表新增登录密码相关字段
-- password_hash 为 NULL / '' 表示老用户尚未设置密码，是迁移状态的唯一标记
-- token_version 在改密码时自增，用于作废该用户所有旧 token
--
-- ⚠️ 执行须知
-- 1. 本项目 app.conf 中 SyncDB=false，Beego 不会自动建表/加列，本脚本必须手动执行。
-- 2. 执行前必须先 `DESC users;` 确认 password_hash 列是否已存在：
--    001_create_users.sql 里声明过 `password_hash VARCHAR(255) NOT NULL`，
--    若该列已存在且为 NOT NULL，则老行的值会是 ''（而非 NULL），
--    "password_hash IS NULL 表示未设密码"这一前提不成立，
--    必须先人工处理（改为 NULL DEFAULT NULL，或确认代码统一按空字符串判断）再执行本脚本。
-- 3. ADD COLUMN IF NOT EXISTS 需要 MariaDB 10.0+；重复执行不会报 Duplicate column。

ALTER TABLE users
  ADD COLUMN IF NOT EXISTS password_hash   VARCHAR(255) NULL DEFAULT NULL COMMENT 'bcrypt hash；NULL/空=未设置密码（老用户）',
  ADD COLUMN IF NOT EXISTS password_set_at DATETIME     NULL DEFAULT NULL COMMENT '密码最后设置时间',
  ADD COLUMN IF NOT EXISTS token_version   INT          NOT NULL DEFAULT 0 COMMENT '改密码后自增，用于作废旧 token';
