-- ============================================================================
-- 021_1_add_devices_install_id.sql  （MySQL / MariaDB 方言）
--
-- 迁移 021 第一步，共三步，不停机：
--   第一步（本文件）：换二进制之前执行。旧二进制不读这些列，可以照常运行。
--   第二步：换成新二进制，健康检查通过。没有 SQL。
--   第三步：执行 021_3_drop_devices_type_unique.sql，紧跟第二步，不要隔太久。
-- 回滚见 ../rollback/021_devices_type_unique.sql。
--
-- 目的：同一账号可以有多台同类型设备。新版设备的行按 (user_id, install_id) 定位；
--       旧版行保持 install_id IS NULL，仍按 (user_id, device_type) 定位。唯一键对 NULL 不生效。
--
-- ⚠️ 执行须知：
--   1. 必须在新二进制之前执行：新二进制读 devices 时会带上这三列，缺列会让设备接口和推送全部报错。
--   2. 020 的 idx_devices_push_token 必须已经建好。新二进制每次写推送 token 都会按 token 加锁查询，
--      没有索引会锁全表。自查：SHOW INDEX FROM devices WHERE Key_name = 'idx_devices_push_token';
--   3. 可以重复执行，列和索引已存在时什么都不做。
--   4. 本脚本仅供人工执行，执行前要得到确认。
-- ============================================================================

SET @sql_install_id := IF(
  (SELECT COUNT(1) FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = 'devices' AND column_name = 'install_id') = 0,
  'ALTER TABLE devices ADD COLUMN install_id CHAR(32) NULL COMMENT ''客户端生成的设备号；NULL=旧版客户端的行''',
  'SELECT 1'
);
PREPARE stmt FROM @sql_install_id;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @sql_session_version := IF(
  (SELECT COUNT(1) FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = 'devices' AND column_name = 'session_version') = 0,
  'ALTER TABLE devices ADD COLUMN session_version INT NOT NULL DEFAULT 0 COMMENT ''移除设备时自增，作废它的 token''',
  'SELECT 1'
);
PREPARE stmt FROM @sql_session_version;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @sql_identity_fp := IF(
  (SELECT COUNT(1) FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = 'devices' AND column_name = 'identity_fp') = 0,
  'ALTER TABLE devices ADD COLUMN identity_fp VARCHAR(16) NOT NULL DEFAULT '''' COMMENT ''这台设备最近一次证明持有的身份公钥指纹''',
  'SELECT 1'
);
PREPARE stmt FROM @sql_identity_fp;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @sql_user_install := IF(
  (SELECT COUNT(1) FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = 'devices' AND index_name = 'uk_devices_user_install') = 0,
  'ALTER TABLE devices ADD UNIQUE KEY uk_devices_user_install (user_id, install_id)',
  'SELECT 1'
);
PREPARE stmt FROM @sql_user_install;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
