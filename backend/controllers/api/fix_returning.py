import re

# 修复 message_controller.go
with open('message_controller.go', 'r') as f:
    content = f.read()

# 添加 logs import (如果不存在)
if '"github.com/beego/beego/v2/core/logs"' not in content:
    content = content.replace(
        'import (\n\t"database/sql"',
        'import (\n\t"database/sql"\n\n\t"github.com/beego/beego/v2/core/logs"'
    )

# 修复第一个 RETURNING (CreateConversation中的)
content = re.sub(
    r'(INSERT INTO conversations.*?)\n\t+RETURNING id',
    r'\1',
    content,
    flags=re.DOTALL
)

# 修复第二个 RETURNING (SendMessage中的)  
content = re.sub(
    r'(INSERT INTO messages.*?VALUES\s*\([^)]+\))\s*\n\t+RETURNING id, sent_at',
    r'\1',
    content,
    flags=re.DOTALL
)

with open('message_controller.go', 'w') as f:
    f.write(content)

print("✅ message_controller.go 修复完成")
