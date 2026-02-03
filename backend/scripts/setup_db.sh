#!/bin/bash

# ==========================================
# 数据库配置脚本
# ==========================================

set -e

echo "🚀 开始配置 PostgreSQL 数据库..."

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# 数据库配置（从 app.conf 读取）
DB_HOST="127.0.0.1"
DB_PORT="5432"
DB_USER="postgres"
DB_NAME="secure_chat"

# 1. 检查 PostgreSQL 是否运行
echo -e "\n${YELLOW}📋 检查 PostgreSQL 服务状态...${NC}"
if pg_isready -h $DB_HOST -p $DB_PORT > /dev/null 2>&1; then
    echo -e "${GREEN}✅ PostgreSQL 正在运行${NC}"
else
    echo -e "${RED}❌ PostgreSQL 未运行${NC}"
    echo -e "${YELLOW}请先启动 PostgreSQL 服务：${NC}"
    echo "   brew services start postgresql@14"
    exit 1
fi

# 2. 检查数据库是否存在
echo -e "\n${YELLOW}📋 检查数据库是否存在...${NC}"
if psql -h $DB_HOST -p $DB_PORT -U $DB_USER -lqt | cut -d \| -f 1 | grep -qw $DB_NAME; then
    echo -e "${YELLOW}⚠️  数据库 '$DB_NAME' 已存在${NC}"
    read -p "是否要删除并重新创建？(y/N): " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}🗑️  删除现有数据库...${NC}"
        psql -h $DB_HOST -p $DB_PORT -U $DB_USER postgres -c "DROP DATABASE IF EXISTS $DB_NAME;"
        echo -e "${GREEN}✅ 数据库已删除${NC}"
    else
        echo -e "${YELLOW}⏭️  跳过数据库创建${NC}"
        exit 0
    fi
fi

# 3. 创建数据库
echo -e "\n${YELLOW}📦 创建数据库 '$DB_NAME'...${NC}"
psql -h $DB_HOST -p $DB_PORT -U $DB_USER postgres -c "CREATE DATABASE $DB_NAME;"
echo -e "${GREEN}✅ 数据库创建成功${NC}"

# 4. 执行初始化脚本
echo -e "\n${YELLOW}🔧 初始化数据库表结构...${NC}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
psql -h $DB_HOST -p $DB_PORT -U $DB_USER $DB_NAME -f "$SCRIPT_DIR/init_db.sql"

# 5. 验证表是否创建成功
echo -e "\n${YELLOW}🔍 验证表结构...${NC}"
TABLE_COUNT=$(psql -h $DB_HOST -p $DB_PORT -U $DB_USER $DB_NAME -t -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';")
echo -e "${GREEN}✅ 成功创建 $TABLE_COUNT 个表${NC}"

# 6. 显示表列表
echo -e "\n${YELLOW}📋 数据库表列表：${NC}"
psql -h $DB_HOST -p $DB_PORT -U $DB_USER $DB_NAME -c "\dt"

# 7. 完成
echo -e "\n${GREEN}🎉 数据库配置完成！${NC}"
echo -e "\n${YELLOW}📝 连接信息：${NC}"
echo "   Host:     $DB_HOST"
echo "   Port:     $DB_PORT"
echo "   Database: $DB_NAME"
echo "   User:     $DB_USER"

echo -e "\n${YELLOW}🚀 现在可以启动应用了：${NC}"
echo "   cd backend"
echo "   go run main.go"

exit 0
