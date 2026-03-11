<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta name="description" content="Bat Talk 隐私政策">
    <title>隐私政策 — Bat Talk</title>
    <link rel="icon" href="/static/img/favicon.ico" type="image/x-icon">
    <link rel="stylesheet" href="/static/css/style.css">
</head>
<body>
    <nav>
        <div class="wrap">
            <a href="/" class="logo"><img src="/static/img/logo.png" alt="Bat Talk" class="logo-icon">Bat Talk</a>
            <ul class="nav-links">
                <li><a href="/">首页</a></li>
                <li><a href="/privacy" class="active">隐私</a></li>
                <li><a href="/terms">条款</a></li>
                <li><a href="#" class="nav-download" id="navDownloadBtn">下载</a></li>
            </ul>
        </div>
    </nav>

    <div class="doc">
        <h1>隐私政策</h1>
        <p class="meta">更新于 2026-02-06</p>

        <section>
            <h2>概述</h2>
            <p>Bat Talk 的设计核心是隐私保护。我们采用端到端加密，服务器无法读取你的消息内容。本政策说明我们收集哪些数据、为什么收集、以及如何保护它们。</p>
        </section>

        <section>
            <h2>我们收集的数据</h2>

            <h3>账号信息</h3>
            <ul>
                <li>手机号码 — 用于注册和登录验证</li>
                <li>用户名和头像 — 可选，用于展示</li>
                <li>设备标识 — 用于多设备管理和推送</li>
            </ul>

            <h3>加密相关</h3>
            <ul>
                <li>你的公钥会上传到服务器，用于其他用户与你建立加密会话</li>
                <li>你的私钥永远不会离开你的设备</li>
            </ul>

            <h3>运行数据</h3>
            <ul>
                <li>登录时间和 IP 地址 — 用于安全防护</li>
                <li>崩溃日志 — 用于修复稳定性问题</li>
            </ul>
        </section>

        <section>
            <h2>我们不收集的数据</h2>
            <div class="highlight-box">
                <p>消息内容 — 端到端加密，服务器只转发密文，无法解密</p>
            </div>
            <div class="highlight-box">
                <p>通讯录 — 不会上传或读取你的联系人列表</p>
            </div>
            <div class="highlight-box">
                <p>位置信息 — 不追踪、不记录你的地理位置</p>
            </div>
        </section>

        <section>
            <h2>端到端加密</h2>
            <p>所有消息在发送方设备上加密，只有接收方设备能解密。服务器中转的是密文，即使服务端被入侵也无法还原消息原文。</p>
            <p>加密方案：X25519 ECDH 密钥交换 + HKDF-SHA256 密钥派生 + AES-256-GCM 对称加密。</p>
        </section>

        <section>
            <h2>数据用途</h2>
            <p>收集的数据仅用于：</p>
            <ul>
                <li>提供消息转发和推送通知服务</li>
                <li>账号管理和安全验证</li>
                <li>改进产品稳定性</li>
                <li>防止滥用</li>
            </ul>
        </section>

        <section>
            <h2>数据存储</h2>
            <ul>
                <li>加密消息在服务器临时缓存用于离线转发，送达后定期清理</li>
                <li>账号信息存储在加密数据库中</li>
                <li>数据存储于中国大陆境内，符合相关法规</li>
            </ul>
        </section>

        <section>
            <h2>数据共享</h2>
            <p>我们不会向任何第三方出售、出租或交换你的个人信息。</p>
            <p>仅在以下情况可能披露有限信息：法律强制要求（法院传票、监管命令）、保护合法权益、防止人身伤害的紧急情况。</p>
        </section>

        <section>
            <h2>你的权利</h2>
            <ul>
                <li>访问 — 查看我们存储的你的信息</li>
                <li>更正 — 修改不准确的信息</li>
                <li>删除 — 注销账号并清除数据</li>
                <li>导出 — 获取你的数据副本</li>
            </ul>
            <p>如需行使上述权利，请联系 <a href="mailto:support@example.com">support@example.com</a></p>
        </section>

        <section>
            <h2>年龄限制</h2>
            <p>Bat Talk 不面向 13 岁以下用户。如发现未达年龄要求的账号，将立即删除。</p>
        </section>

        <section>
            <h2>政策变更</h2>
            <p>本政策可能更新。重大变更会通过应用内通知告知。</p>
        </section>

        <section>
            <h2>联系</h2>
            <p>对本政策有疑问：<a href="https://bat-talk.example.com">bat-talk.example.com</a></p>
        </section>
    </div>

    <footer>
        <div class="wrap">
            <p>&copy; 2026 Bat Talk</p>
            <div class="footer-links">
                <a href="/privacy">隐私政策</a>
                <a href="/terms">服务条款</a>
            </div>
        </div>
    </footer>
    <!-- Download Modal -->
    <div class="modal-overlay" id="downloadModal">
        <div class="modal-box">
            <div class="modal-header">
                <span class="modal-title">下载 Bat Talk</span>
                <button class="modal-close" id="modalClose">&times;</button>
            </div>
            <div class="modal-body">
                <a href="https://apps.apple.com/sg/app/bat-talk/id6758876134" target="_blank" class="modal-dl-item">
                    <div class="modal-dl-icon modal-dl-icon-ios">
                        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" width="28" height="28"><path d="M18.71 19.5c-.83 1.24-1.71 2.45-3.05 2.47-1.34.03-1.77-.79-3.29-.79-1.53 0-2 .77-3.27.82-1.31.05-2.3-1.32-3.14-2.53C4.25 17 2.94 12.45 4.7 9.39c.87-1.52 2.43-2.48 4.12-2.51 1.28-.02 2.5.87 3.29.87.78 0 2.26-1.07 3.8-.91.65.03 2.47.26 3.64 1.98-.09.06-2.17 1.28-2.15 3.81.03 3.02 2.65 4.03 2.68 4.04-.03.07-.42 1.44-1.38 2.83M13 3.5c.73-.83 1.94-1.46 2.94-1.5.13 1.17-.34 2.35-1.04 3.19-.69.85-1.83 1.51-2.95 1.42-.15-1.15.41-2.35 1.05-3.11z"/></svg>
                    </div>
                    <div class="modal-dl-info">
                        <div class="modal-dl-name">iOS 下载</div>
                        <div class="modal-dl-desc">App Store · iPhone / iPad</div>
                    </div>
                    <svg class="modal-dl-arrow" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="16" height="16"><path d="M9 18l6-6-6-6"/></svg>
                </a>
                <a href="https://bat-talk.example.com/static/apk/app-release.apk" target="_blank" class="modal-dl-item">
                    <div class="modal-dl-icon modal-dl-icon-android">
                        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor" width="28" height="28"><path d="M17.523 0.073l-1.5 2.6a6.99 6.99 0 0 0-3.023-.673 6.99 6.99 0 0 0-3.023.673l-1.5-2.6a.25.25 0 0 0-.433.25l1.47 2.547A7 7 0 0 0 5 9h14a7 7 0 0 0-4.514-6.177L15.956.323a.25.25 0 0 0-.433-.25zM9 6.5a.5.5 0 1 1 0-1 .5.5 0 0 1 0 1zm6 0a.5.5 0 1 1 0-1 .5.5 0 0 1 0 1zM2 10a1 1 0 0 0-1 1v6a1 1 0 0 0 2 0v-6a1 1 0 0 0-1-1zm20 0a1 1 0 0 0-1 1v6a1 1 0 0 0 2 0v-6a1 1 0 0 0-1-1zM5 10v9.5A1.5 1.5 0 0 0 6.5 21H8v2a1 1 0 0 0 2 0v-2h4v2a1 1 0 0 0 2 0v-2h1.5A1.5 1.5 0 0 0 19 19.5V10H5z"/></svg>
                    </div>
                    <div class="modal-dl-info">
                        <div class="modal-dl-name">Android 下载</div>
                        <div class="modal-dl-desc">APK · 直接安装</div>
                    </div>
                    <svg class="modal-dl-arrow" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" width="16" height="16"><path d="M9 18l6-6-6-6"/></svg>
                </a>
            </div>
        </div>
    </div>

    <script>
        const btn = document.getElementById('navDownloadBtn');
        const modal = document.getElementById('downloadModal');
        const closeBtn = document.getElementById('modalClose');

        btn.addEventListener('click', function(e) {
            e.preventDefault();
            modal.classList.add('modal-visible');
        });

        closeBtn.addEventListener('click', function() {
            modal.classList.remove('modal-visible');
        });

        modal.addEventListener('click', function(e) {
            if (e.target === modal) {
                modal.classList.remove('modal-visible');
            }
        });

        document.addEventListener('keydown', function(e) {
            if (e.key === 'Escape') modal.classList.remove('modal-visible');
        });
    </script>
</body>
</html>
