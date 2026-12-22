-- ============================================================================
-- 021_rollback_devices_type_unique.sql  （MySQL / MariaDB 方言）
--
-- 迁移 021 的回滚，只在第三步执行之后、要换回旧二进制之前使用。
-- 第三步之前回滚不需要任何 SQL，直接换回旧二进制。
--
-- ⚠️⚠️ 会删除 devices 里的行。执行前必须备份 devices 表，并得到确认。
--
-- 旧二进制按 (user_id, device_type) 取一行，同类型有多行会出错，所以先删到只剩一行再加回唯一键。
-- 新增的三列和 uk_devices_user_install 留着，旧二进制不读。
-- 索引名与第三步删掉的保持一致。
-- ============================================================================

-- 同一用户同一类型只留最近更新的一行
DELETE d FROM devices d
JOIN devices k ON k.user_id = d.user_id AND k.device_type = d.device_type
 AND (k.updated_at > d.updated_at OR (k.updated_at = d.updated_at AND k.id > d.id));

ALTER TABLE devices ADD UNIQUE KEY uk_user_device_type (user_id, device_type);
