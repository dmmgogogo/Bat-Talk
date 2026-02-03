import re

files = ['message_controller.go', 'session_controller.go']

for filename in files:
    with open(filename, 'r') as f:
        content = f.read()
    
    # 添加 logs import
    if '"github.com/beego/beego/v2/core/logs"' not in content:
        content = re.sub(
            r'(import \(\n)',
            r'\1\t"github.com/beego/beego/v2/core/logs"\n',
            content
        )
    
    # 移除 database/sql import
    content = re.sub(r'\s*"database/sql"\n', '\n', content)
    
    # 添加 orm import (如果不存在)
    if '"github.com/beego/beego/v2/client/orm"' not in content:
        content = re.sub(
            r'(import \(\n)',
            r'\1\t"github.com/beego/beego/v2/client/orm"\n',
            content
        )
    
    # 移除所有 RETURNING 子句
    content = re.sub(r'\s+RETURNING [^\n]+', '', content)
    
    # 修复 sql.ErrNoRows
    content = content.replace('sql.ErrNoRows', 'orm.ErrNoRows')
    
    with open(filename, 'w') as f:
        f.write(content)
    
    print(f"✅ {filename} 修复完成")
