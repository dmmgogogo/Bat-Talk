-- ============================================================================
-- 024_devices_call_push.sql  （MySQL / MariaDB 方言）
--
-- 目的：记录每台设备能接哪种来电推送。只加列和索引，不改已有数据，不停机。
--   voip_token  iOS 的 PushKit token，非空表示用 VoIP 推送接来电
--               每次写入都要按它找出别的行并加锁，没有索引会锁全表。
--               不能建成 UNIQUE：没有 token 的行都是空串
--   call_push   来电推送协议版本，0 = 没有上报（旧版客户端），继续发原来的推送
--
-- ⚠️ 执行须知：
--   1. 必须在新二进制之前执行：新二进制读 devices 时会带上这两列，缺列会让设备接口和推送全部报错。
--      旧二进制不读这两列，可以照常运行。
--      出问题用 [push] 段的开关回滚，不要退回旧二进制：它不会清这两列。退回过的，再上线新二进制之前先执行
--        UPDATE devices SET voip_token = '', call_push = 0;
--   2. 可以重复执行，列和索引已存在时什么都不做。
--   3. 本脚本仅供人工执行，执行前要得到确认。
-- ============================================================================

SET @has_voip_token := (
  SELECT COUNT(1)
  FROM information_schema.columns
  WHERE table_schema = DATABASE()
    AND table_name = 'devices'
    AND column_name = 'voip_token'
);

SET @sql_voip_token := IF(
  @has_voip_token = 0,
  'ALTER TABLE devices ADD COLUMN voip_token VARCHAR(200) NOT NULL DEFAULT '''' COMMENT ''iOS 的 PushKit token；非空=用 VoIP 推送接来电''',
  'SELECT 1'
);
PREPARE stmt1 FROM @sql_voip_token;
EXECUTE stmt1;
DEALLOCATE PREPARE stmt1;

SET @has_call_push := (
  SELECT COUNT(1)
  FROM information_schema.columns
  WHERE table_schema = DATABASE()
    AND table_name = 'devices'
    AND column_name = 'call_push'
);

SET @sql_call_push := IF(
  @has_call_push = 0,
  'ALTER TABLE devices ADD COLUMN call_push TINYINT NOT NULL DEFAULT 0 COMMENT ''来电推送协议版本；0=没有上报''',
  'SELECT 1'
);
PREPARE stmt2 FROM @sql_call_push;
EXECUTE stmt2;
DEALLOCATE PREPARE stmt2;

SET @has_idx_voip_token := (
  SELECT COUNT(1)
  FROM information_schema.statistics
  WHERE table_schema = DATABASE()
    AND table_name = 'devices'
    AND index_name = 'idx_devices_voip_token'
);

SET @sql_idx_voip_token := IF(
  @has_idx_voip_token = 0,
  'CREATE INDEX idx_devices_voip_token ON devices (voip_token)',
  'SELECT 1'
);
PREPARE stmt3 FROM @sql_idx_voip_token;
EXECUTE stmt3;
DEALLOCATE PREPARE stmt3;
