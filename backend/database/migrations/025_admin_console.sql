-- ============================================================================
-- 025_admin_console.sql  （MySQL / MariaDB 方言）
--
-- 目的：管理后台（docs/admin-console.md）。只加列和表，不改已有数据，不停机。
--   users.banned_at                 封禁时间，NULL=未封禁。不用 is_active，那是注销在用的
--   users.must_change_password      1=当前密码是后台生成的一次性密码，改掉之前不能用其他接口
--   users.temp_password_expires_at  一次性密码的过期时间
--   users.ban_base_tv               不为空时，token_version 从这个值起的自增都是封禁造成的，解封后客户端据此保留本机记录
--   admin_upgrade_settings          版本升级设置，只有 id=1 一行；没有这一行时用配置文件 [upgrade] 的值
--   admin_audit_logs                后台操作记录，程序只插入，不修改、不删除
--
-- ⚠️ 执行须知：
--   1. 必须在新二进制之前执行：新二进制读 users 时会带上这四列，缺列会让登录等接口全部报错。
--      旧二进制不读这些列和表，可以照常运行。
--   2. 可以重复执行，列和表已存在时什么都不做。
--   3. 换回旧二进制后封禁和一次性密码的限制不再生效（被封禁的账号能重新登录）。
--   4. 本脚本仅供人工执行，执行前要得到确认。
-- ============================================================================

SET @has_banned_at := (
  SELECT COUNT(1) FROM information_schema.columns
  WHERE table_schema = DATABASE() AND table_name = 'users' AND column_name = 'banned_at'
);
SET @sql_banned_at := IF(
  @has_banned_at = 0,
  'ALTER TABLE users ADD COLUMN banned_at DATETIME NULL COMMENT ''封禁时间；NULL=未封禁''',
  'SELECT 1'
);
PREPARE stmt1 FROM @sql_banned_at;
EXECUTE stmt1;
DEALLOCATE PREPARE stmt1;

SET @has_must_change := (
  SELECT COUNT(1) FROM information_schema.columns
  WHERE table_schema = DATABASE() AND table_name = 'users' AND column_name = 'must_change_password'
);
SET @sql_must_change := IF(
  @has_must_change = 0,
  'ALTER TABLE users ADD COLUMN must_change_password TINYINT(1) NOT NULL DEFAULT 0 COMMENT ''1=当前是后台生成的一次性密码，必须先修改''',
  'SELECT 1'
);
PREPARE stmt2 FROM @sql_must_change;
EXECUTE stmt2;
DEALLOCATE PREPARE stmt2;

SET @has_temp_expires := (
  SELECT COUNT(1) FROM information_schema.columns
  WHERE table_schema = DATABASE() AND table_name = 'users' AND column_name = 'temp_password_expires_at'
);
SET @sql_temp_expires := IF(
  @has_temp_expires = 0,
  'ALTER TABLE users ADD COLUMN temp_password_expires_at DATETIME NULL COMMENT ''一次性密码的过期时间''',
  'SELECT 1'
);
PREPARE stmt3 FROM @sql_temp_expires;
EXECUTE stmt3;
DEALLOCATE PREPARE stmt3;

SET @has_ban_base := (
  SELECT COUNT(1) FROM information_schema.columns
  WHERE table_schema = DATABASE() AND table_name = 'users' AND column_name = 'ban_base_tv'
);
SET @sql_ban_base := IF(
  @has_ban_base = 0,
  'ALTER TABLE users ADD COLUMN ban_base_tv INT NULL COMMENT ''封禁前的 token_version；NULL=最近的自增不只是封禁''',
  'SELECT 1'
);
PREPARE stmt4 FROM @sql_ban_base;
EXECUTE stmt4;
DEALLOCATE PREPARE stmt4;

CREATE TABLE IF NOT EXISTS admin_upgrade_settings (
  id INT NOT NULL PRIMARY KEY COMMENT '恒为 1',
  force_upgrade TINYINT(1) NOT NULL DEFAULT 0,
  min_ios_version VARCHAR(32) NOT NULL DEFAULT '',
  min_android_version VARCHAR(32) NOT NULL DEFAULT '',
  min_macos_version VARCHAR(32) NOT NULL DEFAULT '',
  app_store_url VARCHAR(500) NOT NULL DEFAULT '',
  play_store_url VARCHAR(500) NOT NULL DEFAULT '',
  message VARCHAR(500) NOT NULL DEFAULT '',
  released_ios_version VARCHAR(32) NOT NULL DEFAULT '' COMMENT '管理员填的已发布版本，只用来核对最低版本，不下发',
  released_android_version VARCHAR(32) NOT NULL DEFAULT '',
  released_macos_version VARCHAR(32) NOT NULL DEFAULT '',
  updated_at DATETIME NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS admin_audit_logs (
  id BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
  action VARCHAR(32) NOT NULL COMMENT 'login_success, login_failed, logout, logout_all, ban_user, unban_user, reset_password, confirm_failed, update_upgrade',
  ip VARCHAR(45) NOT NULL,
  target VARCHAR(100) NOT NULL DEFAULT '' COMMENT '操作对象，如 user:12 用户名',
  before_value TEXT NOT NULL COMMENT '改动前，JSON；没有为空串',
  after_value TEXT NOT NULL COMMENT '改动后，JSON；没有为空串',
  created_at DATETIME NOT NULL
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
