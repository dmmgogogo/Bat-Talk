-- 018: users 表新增登录密码相关字段
-- password_hash 为 NULL 表示老用户尚未设置密码，是迁移状态的唯一标记
-- token_version 在改密码时自增，用于作废该用户所有旧 token

ALTER TABLE users
  ADD COLUMN password_hash   VARCHAR(255) NULL DEFAULT NULL COMMENT 'bcrypt hash；NULL=未设置密码（老用户）',
  ADD COLUMN password_set_at DATETIME     NULL DEFAULT NULL COMMENT '密码最后设置时间',
  ADD COLUMN token_version   INT          NOT NULL DEFAULT 0 COMMENT '改密码后自增，用于作废旧 token';
