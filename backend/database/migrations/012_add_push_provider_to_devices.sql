-- 为历史库补充 devices.push_provider / devices.push_token 字段（幂等）

SET @has_push_provider := (
  SELECT COUNT(1)
  FROM information_schema.columns
  WHERE table_schema = DATABASE()
    AND table_name = 'devices'
    AND column_name = 'push_provider'
);

SET @sql_push_provider := IF(
  @has_push_provider = 0,
  'ALTER TABLE devices ADD COLUMN push_provider VARCHAR(20) NOT NULL DEFAULT ''auto'' AFTER device_type',
  'SELECT 1'
);
PREPARE stmt1 FROM @sql_push_provider;
EXECUTE stmt1;
DEALLOCATE PREPARE stmt1;

SET @has_push_token := (
  SELECT COUNT(1)
  FROM information_schema.columns
  WHERE table_schema = DATABASE()
    AND table_name = 'devices'
    AND column_name = 'push_token'
);

SET @sql_push_token := IF(
  @has_push_token = 0,
  'ALTER TABLE devices ADD COLUMN push_token VARCHAR(500) NULL AFTER push_provider',
  'SELECT 1'
);
PREPARE stmt2 FROM @sql_push_token;
EXECUTE stmt2;
DEALLOCATE PREPARE stmt2;

SET @has_idx_push_provider := (
  SELECT COUNT(1)
  FROM information_schema.statistics
  WHERE table_schema = DATABASE()
    AND table_name = 'devices'
    AND index_name = 'idx_devices_push_provider'
);

SET @sql_idx_push_provider := IF(
  @has_idx_push_provider = 0,
  'CREATE INDEX idx_devices_push_provider ON devices(push_provider)',
  'SELECT 1'
);
PREPARE stmt3 FROM @sql_idx_push_provider;
EXECUTE stmt3;
DEALLOCATE PREPARE stmt3;
