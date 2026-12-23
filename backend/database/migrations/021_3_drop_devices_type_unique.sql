-- ============================================================================
-- 021_3_drop_devices_type_unique.sql  （MySQL / MariaDB 方言）
--
-- 迁移 021 第三步：新二进制上线并通过健康检查之后执行。
--
-- ⚠️ 执行须知：
--   1. 不能提前到换二进制之前：旧二进制靠这个唯一键防止并发注册出两行。
--   2. 可以重复执行：按 (user_id, device_type) 这两列找唯一键，不论叫什么名字，已经没有就什么都不做。
--   3. 执行之后要换回旧二进制，必须先按 ../rollback/021_devices_type_unique.sql 处理。
--   4. 本脚本仅供人工执行，执行前要得到确认。
-- ============================================================================

-- 按列找，不认名字。找不到时 @type_unique 是 NULL
SET @type_unique := (
  SELECT index_name FROM (
    SELECT index_name, GROUP_CONCAT(column_name ORDER BY seq_in_index) AS cols
    FROM information_schema.statistics
    WHERE table_schema = DATABASE() AND table_name = 'devices' AND non_unique = 0
    GROUP BY index_name
  ) AS k WHERE cols = 'user_id,device_type' LIMIT 1
);
SET @sql_drop_type_unique := IF(@type_unique IS NULL, 'SELECT 1', CONCAT('ALTER TABLE devices DROP INDEX `', @type_unique, '`'));
PREPARE stmt FROM @sql_drop_type_unique;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
