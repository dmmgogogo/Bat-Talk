#!/usr/bin/env python3
import re

file_path = 'message_controller.go'

with open(file_path, 'r') as f:
    content = f.read()

# 1. 修复字段名: recipient_user_id → to_user_id
content = content.replace('recipient_user_id', 'to_user_id')
content = content.replace('recipient_device_id', 'to_device_id')

# 2. 修复 UpdateMessageStatus 中的 ANY() 语法
old_update_section = '''	switch req.Status {
	case "delivered":
		updateQuery = `
			UPDATE messages 
			SET delivered_at = ? 
			WHERE id = ANY(?) 
			AND to_user_id = ? 
			AND delivered_at IS NULL
		`
	case "read":
		updateQuery = `
			UPDATE messages 
			SET read_at = ?, delivered_at = COALESCE(delivered_at, ?)
			WHERE id = ANY(?) 
			AND to_user_id = ? 
			AND read_at IS NULL
		`
	default:
		c.Error(conf.PARAMS_ERROR, "无效的状态")
		return
	}

	result, err := dbase.Orm().Raw(updateQuery, now, req.MessageIDs, userID).Exec()'''

new_update_section = '''	switch req.Status {
	case "delivered":
		// MySQL: 使用 IN 代替 ANY
		placeholders := make([]string, len(req.MessageIDs))
		for i := range placeholders {
			placeholders[i] = "?"
		}
		updateQuery = fmt.Sprintf(`
			UPDATE messages 
			SET delivered_at = ? 
			WHERE id IN (%s) 
			AND to_user_id = ? 
			AND delivered_at IS NULL
		`, strings.Join(placeholders, ","))
	case "read":
		placeholders := make([]string, len(req.MessageIDs))
		for i := range placeholders {
			placeholders[i] = "?"
		}
		updateQuery = fmt.Sprintf(`
			UPDATE messages 
			SET read_at = ?, delivered_at = COALESCE(delivered_at, ?)
			WHERE id IN (%s) 
			AND to_user_id = ? 
			AND read_at IS NULL
		`, strings.Join(placeholders, ","))
	default:
		c.Error(conf.PARAMS_ERROR, "无效的状态")
		return
	}

	// 构建参数列表
	args := []interface{}{now}
	if req.Status == "read" {
		args = append(args, now)
	}
	for _, id := range req.MessageIDs {
		args = append(args, id)
	}
	args = append(args, userID)

	result, err := dbase.Orm().Raw(updateQuery, args...).Exec()'''

content = content.replace(old_update_section, new_update_section)

# 3. 确保有 strings import
if 'import (' in content and '"strings"' not in content:
    content = content.replace('import (', 'import (\n\t"strings"')

with open(file_path, 'w') as f:
    f.write(content)

print("✅ message_controller.go 修复完成")
print("   - recipient_user_id → to_user_id")
print("   - recipient_device_id → to_device_id")
print("   - ANY(?) → IN (?...)")
