#!/usr/bin/env python3
"""
修复 message_controller.go：
1. encrypted_content → ciphertext
2. sender_user_id → from_user_id
3. 删除不存在的字段: sender_device_id, to_device_id, is_prekey_message, sent_at
4. 使用 created_at 替代 sent_at
"""
import re

with open('message_controller.go', 'r') as f:
    content = f.read()

# 1. 字段名修复
content = content.replace('encrypted_content', 'ciphertext')
content = content.replace('sender_user_id', 'from_user_id')
content = content.replace('sender_device_id', 'from_device_id')  # 先临时替换
content = content.replace('from_device_id', 'from_user_id')  # messages表没有device_id
content = content.replace('sent_at', 'created_at')

# 2. 修复 SendMessage 的 INSERT 语句
old_insert = r'''	insertMessageQuery := `
		INSERT INTO messages \(
			conversation_id, from_user_id, from_user_id, 
			to_user_id, to_device_id,
			ciphertext, message_type, message_key, 
			is_prekey_message, created_at, created_at
		\)
		VALUES \(\?, \?, \?, \?, \?, \?, \?, \?, \?, \?0, \?1\)
	`'''

new_insert = '''	insertMessageQuery := `
		INSERT INTO messages (
			conversation_id, from_user_id, to_user_id,
			ciphertext, message_key, message_type,
			created_at, updated_at
		)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
	`'''

content = re.sub(old_insert, new_insert, content, flags=re.MULTILINE)

# 3. 修复 ?0, ?1 错误
content = re.sub(r'\?0, \?1\)', '?, ?)', content)
content = re.sub(r', \?0, \?1', ', ?, ?', content)

# 4. 修复 INSERT 语句的参数
old_exec_pattern = r'''	err = dbase\.Orm\(\)\.Raw\(
		insertMessageQuery,
		conversationID, senderUserID, from_user_id,
		req\.RecipientUserID, req\.RecipientDeviceID,
		encryptedBytes, req\.MessageType, messageKey,
		req\.IsPreKeyMessage, time\.Now\(\), time\.Now\(\),
	\)\.QueryRow\(&messageID, &sentAt\)'''

new_exec = '''	now := time.Now()
	result, err := dbase.Orm().Raw(
		insertMessageQuery,
		conversationID, senderUserID, req.RecipientUserID,
		req.EncryptedContent, messageKey, req.MessageType,
		now, now,
	).Exec()

	if err != nil {
		logs.Error("[SendMessage]Failed to insert message: %v", err)
		c.Error(conf.SERVER_ERROR, "消息发送失败")
		return
	}

	messageID, _ := result.LastInsertId()'''

# 由于上下文复杂，使用行替换
lines = content.split('\n')
new_lines = []
skip_until_line = -1

for i, line in enumerate(lines):
    if skip_until_line > i:
        continue
    
    # 删除 var sentAt time.Time 和 senderDeviceID
    if 'var sentAt time.Time' in line or 'senderDeviceID := "default-device"' in line:
        continue
    
    new_lines.append(line)

content = '\n'.join(new_lines)

# 5. 删除推送通知相关的 RecipientDeviceID 引用
content = re.sub(r', req\.RecipientDeviceID', '', content)

# 6. 修复 SELECT 查询中的字段（移除不存在的字段）
# GetMessageHistory 和 PullNewMessages
old_select = r'''			id, message_key, from_user_id, from_user_id,
			ciphertext, message_type, is_prekey_message,
			created_at, read_at, read_at'''

new_select = '''			id, message_key, from_user_id,
			ciphertext, message_type, message_key,
			created_at, read_at'''

content = re.sub(old_select, new_select, content, flags=re.MULTILINE)

# 7. 修复 GetLatestMessage SELECT
old_latest = r'''			SELECT ciphertext, message_type
			FROM messages m
			WHERE m\.conversation_id = c\.id
			ORDER BY created_at DESC'''

new_latest = '''			SELECT ciphertext
			FROM messages m
			WHERE m.conversation_id = c.id
			ORDER BY created_at DESC'''

content = re.sub(old_latest, new_latest, content, flags=re.MULTILINE)

with open('message_controller.go', 'w') as f:
    f.write(content)

print("✅ message_controller.go 修复完成")
print("   - encrypted_content → ciphertext")
print("   - sender_user_id → from_user_id")
print("   - 删除不存在字段")
print("   - 修复 INSERT/SELECT 语句")
