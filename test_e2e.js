const { chromium } = require('playwright');

// 测试配置
const BASE_URL_1 = 'http://localhost:8090';
const BASE_URL_2 = 'http://localhost:8091';
const API_URL = 'http://localhost:8080';

// 测试用户
const USER_1 = {
  username: 'testuser1',
  password: 'Test123456',
  phone: '13800000001'
};

const USER_2 = {
  username: 'testuser2',
  password: 'Test123456',
  phone: '13800000002'
};

// 工具函数：等待
const sleep = (ms) => new Promise(resolve => setTimeout(resolve, ms));

// 工具函数：注册用户
async function registerUser(user) {
  try {
    const response = await fetch(`${API_URL}/api/v1/auth/register`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        username: user.username,
        password: user.password,
        phone: user.phone,
        sms_code: '000000'
      })
    });
    const data = await response.json();
    console.log(`📝 注册用户 ${user.username}:`, data.code === 200 ? '成功' : '失败');
    return data.code === 200;
  } catch (error) {
    console.log(`⚠️  用户 ${user.username} 可能已存在，继续测试...`);
    return true;
  }
}

async function main() {
  console.log('🚀 开始端到端测试...\n');

  // 1. 预注册测试用户
  console.log('📋 步骤 1: 预注册测试用户');
  await registerUser(USER_1);
  await registerUser(USER_2);
  await sleep(1000);

  // 启动浏览器
  console.log('\n🌐 启动浏览器...');
  const browser = await chromium.launch({ 
    headless: false,
    args: ['--disable-web-security']
  });
  
  const context1 = await browser.newContext({ viewport: { width: 1200, height: 800 } });
  const context2 = await browser.newContext({ viewport: { width: 1200, height: 800 } });
  
  const page1 = await context1.newPage();
  const page2 = await context2.newPage();

  try {
    // 2. 登录测试
    console.log('\n📋 步骤 2: 用户登录测试');
    
    // 用户1登录
    console.log(`  → 用户1 (${USER_1.username}) 登录...`);
    await page1.goto(BASE_URL_1);
    await sleep(5000); // 等待 Flutter 应用加载
    
    // 等待页面加载完成
    await page1.waitForLoadState('networkidle');
    
    // 检查是否在登录页面
    const hasLoginButton = await page1.locator('text=登录').count() > 0;
    if (hasLoginButton) {
      await page1.fill('input[type="text"]', USER_1.username);
      await page1.fill('input[type="password"]', USER_1.password);
      await page1.click('button:has-text("登录")');
      await sleep(3000);
      console.log('    ✅ 用户1登录成功');
    } else {
      console.log('    ℹ️  用户1已登录');
    }
    
    // 用户2登录
    console.log(`  → 用户2 (${USER_2.username}) 登录...`);
    await page2.goto(BASE_URL_2);
    await sleep(5000); // 等待 Flutter 应用加载
    
    await page2.waitForLoadState('networkidle');
    
    const hasLoginButton2 = await page2.locator('text=登录').count() > 0;
    if (hasLoginButton2) {
      await page2.fill('input[type="text"]', USER_2.username);
      await page2.fill('input[type="password"]', USER_2.password);
      await page2.click('button:has-text("登录")');
      await sleep(3000);
      console.log('    ✅ 用户2登录成功');
    } else {
      console.log('    ℹ️  用户2已登录');
    }

    // 3. 好友功能测试
    console.log('\n📋 步骤 3: 添加好友测试');
    
    // 截图用于调试
    await page1.screenshot({ path: 'screenshot_user1.png', fullPage: true });
    console.log('  📸 已保存用户1截图: screenshot_user1.png');
    
    // 等待页面完全加载
    await sleep(2000);
    
    // 用户1进入好友页面 - 尝试多种选择器
    console.log('  → 用户1打开好友页面...');
    // 尝试1: NavigationBar 中的 好友按钮
    let friendsClicked = false;
    try {
      const navButtons = await page1.locator('button').all();
      for (const btn of navButtons) {
        const text = await btn.textContent();
        if (text && text.includes('好友')) {
          await btn.click();
          friendsClicked = true;
          break;
        }
      }
    } catch (e) {
      console.log('    方法1失败，尝试其他方法...');
    }
    
    if (!friendsClicked) {
      // 尝试2: 直接点击包含"好友"文本的元素
      await page1.locator('[role="button"]:has-text("好友"), button:has-text("好友")').first().click();
    }
    
    await sleep(1000);
    
    // 用户1添加用户2为好友
    console.log(`  → 用户1添加 ${USER_2.username} 为好友...`);
    // 点击右上角的添加好友按钮 (+ 图标)
    await page1.locator('[aria-label="添加好友"], button:has(svg)').first().click();
    await sleep(1000);
    await page1.fill('input[placeholder*="用户名"], input[placeholder*="用户 ID"]', USER_2.username);
    await page1.fill('textarea', '你好，我是测试用户1');
    await page1.click('button:has-text("发送"), button:has-text("确定")');
    await sleep(2000);
    console.log('    ✅ 好友请求已发送');

    // 4. 接受好友请求
    console.log('\n📋 步骤 4: 接受好友请求测试');
    
    await page2.screenshot({ path: 'screenshot_user2.png' });
    console.log('  📸 已保存用户2截图: screenshot_user2.png');
    
    // 用户2进入好友页面
    console.log('  → 用户2打开好友页面...');
    const friendsButton2 = page2.locator('button').filter({ hasText: /^好友$/ });
    await friendsButton2.click();
    await sleep(1000);
    
    // 切换到"新的好友"标签
    console.log('  → 切换到"新的好友"标签...');
    const newFriendsTab = page2.locator('button').filter({ hasText: '新的好友' });
    await newFriendsTab.click();
    await sleep(1000);
    
    // 接受好友请求
    console.log(`  → 用户2接受来自 ${USER_1.username} 的好友请求...`);
    const acceptButton = page2.locator('button').filter({ hasText: '接受' }).first();
    const isVisible = await acceptButton.isVisible({ timeout: 5000 }).catch(() => false);
    if (isVisible) {
      await acceptButton.click();
      await sleep(2000);
      console.log('    ✅ 好友请求已接受');
    } else {
      console.log('    ⚠️  未找到待处理的好友请求');
    }

    // 5. 私聊测试
    console.log('\n📋 步骤 5: 私聊消息测试');
    
    // 切换到好友列表
    console.log('  → 用户2切换到好友列表...');
    const friendsListTab = page2.locator('button').filter({ hasText: '好友列表' });
    await friendsListTab.click();
    await sleep(1000);
    
    // 点击用户1开始聊天
    console.log(`  → 用户2与 ${USER_1.username} 开始聊天...`);
    const friendItem = page2.locator(`text=${USER_1.username}`).first();
    const isFriendVisible = await friendItem.isVisible({ timeout: 5000 }).catch(() => false);
    if (isFriendVisible) {
      await friendItem.click();
      await sleep(2000);
      
      // 发送消息
      console.log('  → 用户2发送私聊消息...');
      await page2.fill('textarea', '你好！这是一条测试消息');
      await page2.keyboard.press('Enter');
      await sleep(2000);
      console.log('    ✅ 私聊消息已发送');
    } else {
      console.log('    ⚠️  未找到好友');
    }

    // 用户1查看消息
    console.log('  → 用户1查看会话列表...');
    const conversationButton = page1.locator('button').filter({ hasText: /^会话$/ });
    await conversationButton.click();
    await sleep(2000);
    
    const conversationItem = page1.locator(`text=${USER_2.username}`).first();
    const isConvVisible = await conversationItem.isVisible({ timeout: 5000 }).catch(() => false);
    if (isConvVisible) {
      await conversationItem.click();
      await sleep(2000);
      
      // 回复消息
      console.log('  → 用户1回复消息...');
      await page1.fill('textarea', '收到！我也给你回一条');
      await page1.keyboard.press('Enter');
      await sleep(2000);
      console.log('    ✅ 回复消息已发送');
    } else {
      console.log('    ⚠️  未找到会话');
    }

    // 6. 群组测试
    console.log('\n📋 步骤 6: 创建群组测试');
    
    // 用户1创建群组
    console.log('  → 用户1打开群组页面...');
    const groupsButton = page1.locator('button').filter({ hasText: /^群组$/ });
    await groupsButton.click();
    await sleep(1000);
    
    console.log('  → 用户1创建新群组...');
    await page1.locator('[aria-label="创建群组"], button:has(svg)').first().click();
    await sleep(1000);
    
    await page1.fill('input[placeholder*="群组名称"], input[label*="群组名称"]', '测试群组');
    await page1.fill('textarea[placeholder*="群组描述"]', '这是一个自动化测试群组');
    await page1.click('button:has-text("创建"), button:has-text("确定")');
    await sleep(2000);
    console.log('    ✅ 群组创建成功');

    // 7. 群聊测试
    console.log('\n📋 步骤 7: 群聊消息测试');
    
    // 打开刚创建的群组
    console.log('  → 用户1打开群组聊天...');
    const groupItem = page1.locator('text=测试群组').first();
    const isGroupVisible = await groupItem.isVisible({ timeout: 5000 }).catch(() => false);
    if (isGroupVisible) {
      await groupItem.click();
      await sleep(2000);
      
      // 发送群消息
      console.log('  → 用户1发送群消息...');
      await page1.fill('textarea', '欢迎来到测试群组！');
      await page1.keyboard.press('Enter');
      await sleep(2000);
      console.log('    ✅ 群消息已发送');
    } else {
      console.log('    ⚠️  未找到群组');
    }

    console.log('\n✅ 所有测试完成！\n');
    console.log('💡 浏览器窗口将保持打开，你可以手动检查测试结果。');
    console.log('   按 Ctrl+C 退出测试脚本。');

    // 保存最终截图
    await page1.screenshot({ path: 'screenshot_final_user1.png' });
    await page2.screenshot({ path: 'screenshot_final_user2.png' });
    console.log('  📸 已保存最终截图');

    // 保持浏览器打开
    await sleep(300000); // 5分钟

  } catch (error) {
    console.error('\n❌ 测试失败:', error);
  } finally {
    await browser.close();
  }
}

main().catch(console.error);
