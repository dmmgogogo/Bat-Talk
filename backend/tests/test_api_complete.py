#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import requests
import json
import re

BASE_URL = "http://localhost:8080/api/v1"

def test_send_sms():
    """测试发送短信验证码"""
    print("🔹 测试：发送短信验证码")
    resp = requests.post(
        f"{BASE_URL}/auth/send-sms",
        json={"phone_number": "13900139000"}
    )
    print(f"状态码: {resp.status_code}")
    data = resp.json()
    print(f"响应: {json.dumps(data, ensure_ascii=False, indent=2)}")
    
    # 提取验证码
    message = data.get("data", {}).get("message", "")
    match = re.search(r'开发环境：(\d{6})', message)
    code = match.group(1) if match else None
    print(f"✅ 验证码: {code}\n")
    return code

def test_verify_sms(phone, code):
    """测试验证短信并注册"""
    print("🔹 测试：验证短信并注册")
    resp = requests.post(
        f"{BASE_URL}/auth/verify-sms",
        json={
            "phone_number": phone,
            "code": code,
            "username": "testuser002"
        }
    )
    print(f"状态码: {resp.status_code}")
    data = resp.json()
    print(f"响应: {json.dumps(data, ensure_ascii=False, indent=2)}")
    
    token = data.get("data", {}).get("token")
    print(f"✅ Token: {token[:50]}..." if token else "❌ 注册失败")
    print()
    return token

def test_login(phone, code):
    """测试登录"""
    print("🔹 测试：登录")
    resp = requests.post(
        f"{BASE_URL}/auth/login",
        json={
            "phone_number": phone,
            "code": code
        }
    )
    print(f"状态码: {resp.status_code}")
    data = resp.json()
    print(f"响应: {json.dumps(data, ensure_ascii=False, indent=2)}\n")
    return data.get("data", {}).get("token")

if __name__ == "__main__":
    print("=" * 60)
    print("🚀 开始测试 API")
    print("=" * 60 + "\n")
    
    # 1. 发送验证码
    code = test_send_sms()
    
    if code:
        # 2. 验证并注册
        token = test_verify_sms("13900139000", code)
        
        # 3. 再次发送验证码用于登录
        code2 = test_send_sms()
        
        # 4. 登录
        if code2:
            token2 = test_login("13900139000", code2)
    
    print("=" * 60)
    print("✅ 测试完成")
    print("=" * 60)
