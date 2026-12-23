#!/bin/bash

# ==========================================
# 多设备端到端测试脚本（规格：docs/multi-device-implementation.md）
#
# 用法：bash backend/tests/test_multi_device.sh
#       BASE_URL=http://127.0.0.1:18080/api/v1 bash backend/tests/test_multi_device.sh
#       PYTHON=/path/to/python3 bash backend/tests/test_multi_device.sh
#
# 前提：后端已启动、已执行迁移 021 到 023、app.conf 里显式写了 require_device_id = false（默认是 true）。只在测试库上跑，会留下测试账号。
# 需要装有 websockets（13 以上）和 cryptography 的 python3。
# 任一步失败都以非 0 退出。不打印 token 和密码。
# ==========================================

set -euo pipefail

export BASE_URL="${BASE_URL:-http://localhost:8080/api/v1}"

for py in "${PYTHON:-}" python3 /opt/homebrew/bin/python3 /opt/homebrew/bin/python3.1? /usr/bin/python3; do
  if [ -n "$py" ] && "$py" -c 'import cryptography, websockets.asyncio.client' 2>/dev/null; then
    exec "$py" "$(cd "$(dirname "$0")" && pwd)/multi_device_e2e.py"
  fi
done
echo "没有找到装有 websockets 和 cryptography 的 python3，请用 PYTHON=... 指定" >&2
exit 1
