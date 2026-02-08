-- 为历史库补充 users.username 唯一索引（幂等）
-- 注意：若历史数据中已有重复用户名，创建唯一索引会失败，需要先清理重复数据。

SET @idx_exists := (
  SELECT COUNT(1)
  FROM information_schema.statistics
  WHERE table_schema = DATABASE()
    AND table_name = 'users'
    AND index_name = 'uk_users_username'
);

SET @sql := IF(
  @idx_exists = 0,
  'CREATE UNIQUE INDEX uk_users_username ON users(username)',
  'SELECT 1'
);

PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
