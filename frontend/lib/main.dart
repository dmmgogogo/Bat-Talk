import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:logger/logger.dart';
import 'package:url_launcher/url_launcher.dart';
import 'ui/screens/auth/login_screen.dart';
import 'ui/screens/auth/key_gate_screen.dart';
import 'ui/screens/home/home_screen.dart';
import 'ui/i18n/app_language_provider.dart';
import 'ui/i18n/app_text.dart';
import 'ui/theme/app_skin.dart';
import 'ui/theme/theme_skin_provider.dart';
import 'ui/screens/chat/chat_screen.dart';
import 'ui/screens/groups/group_chat_screen.dart';
import 'config/app_config.dart';
import 'providers/friend_provider.dart';
import 'services/local_content_cleaner.dart';
import 'services/message_cache_service.dart';
import 'services/signal_protocol_service.dart';
import 'services/key_migration/identity_key_gate.dart';
import 'services/websocket_service.dart';
import 'services/auth_service.dart';
import 'services/device_identity.dart';
import 'services/call_service.dart';
import 'services/push_token_service.dart';
import 'services/update_service.dart';
import 'ui/screens/call/incoming_call_overlay.dart';
import 'utils/debug_log_buffer.dart';

/// 全局导航键，用于在任何地方访问导航
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
final _pushTapRouter = _PushTapRouter();

class _PushTapRouter {
  static const MethodChannel _channel = MethodChannel('secure_chat/push');
  bool _initialized = false;
  Map<String, dynamic>? _pendingPayload;
  int _retryCount = 0;
  static const int _maxRetry = 10;

  void init() {
    if (_initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onNotificationTap') {
        final args = call.arguments;
        if (args is! Map) return;
        final payload = args.map((key, value) => MapEntry('$key', value));
        DebugLogBuffer.instance.add('[PushTap] onNotificationTap: $payload');
        openFromPayload(payload);
      }
      // onPushTokenRefresh 由 PushTokenService 内部的 setMethodCallHandler 处理，
      // 但同一 channel 只能有一个 handler，所以这里统一分发
      if (call.method == 'onPushTokenRefresh') {
        final token = call.arguments as String?;
        if (token != null && token.trim().isNotEmpty) {
          DebugLogBuffer.instance.add('[PushToken] onPushTokenRefresh received');
          PushTokenService().handleNativeTokenRefresh(token.trim());
        }
      }
      // 原生 APNs / FCM 注册失败，记一笔便于排查"设备没有 push token"的现场
      if (call.method == 'onPushTokenError') {
        DebugLogBuffer.instance
            .add('[PushToken] onPushTokenError: ${call.arguments}');
      }
    });
  }

  Future<void> consumeInitialTap() async {
    try {
      final data =
          await _channel.invokeMethod<dynamic>('getInitialNotificationTap');
      if (data is! Map) return;
      final payload = data.map((key, value) => MapEntry('$key', value));
      DebugLogBuffer.instance.add('[PushTap] initial tap: $payload');
      openFromPayload(payload);
    } catch (_) {
      // ignore
    }
  }

  void flushPending() {
    final payload = _pendingPayload;
    if (payload == null) return;
    DebugLogBuffer.instance.add('[PushTap] flush pending: $payload');
    if (_open(payload)) {
      _pendingPayload = null;
      _retryCount = 0;
      return;
    }
    _retryFlush();
  }

  void _retryFlush() {
    if (_pendingPayload == null) return;
    if (_retryCount >= _maxRetry) {
      DebugLogBuffer.instance.add('[PushTap] give up pending payload');
      return;
    }
    _retryCount++;
    Future<void>.delayed(const Duration(milliseconds: 300), flushPending);
  }

  void openFromPayload(Map<String, dynamic> payload) {
    if (!_open(payload)) {
      _pendingPayload = payload;
      _retryCount = 0;
      _retryFlush();
    }
  }

  bool _open(Map<String, dynamic> payload) {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    if (token == null || token.toString().isEmpty) return false;
    // 本机身份钥未就绪（停在迁移询问页）：不进聊天页、不连 WS
    if (!SignalProtocolService().isIdentityKeyReady) return false;

    final type = payload['type']?.toString();

    // 来电推送：只需确保 WebSocket 重连，来电 offer 会通过 WS 投递
    // IncomingCallManager 会自动弹出来电弹窗
    if (type == 'call' || type == 'voice_call') {
      DebugLogBuffer.instance.add('[PushTap] call type, ensuring WS reconnect');
      WebSocketService().connect();
      return true;
    }

    // 群消息 → 跳转群聊页
    if (type == 'group_message') {
      final groupId = _asInt(payload['group_id']);
      if (groupId == null || groupId <= 0) return false;
      final nav = navigatorKey.currentState;
      if (nav == null) return false;
      nav.push(
        MaterialPageRoute(
          builder: (context) => GroupChatScreen(groupId: groupId),
        ),
      );
      return true;
    }

    // 好友类推送 → 好友页（friend_accepted 落在好友列表，其余落在「新的好友」）
    if (type == 'friend_request' ||
        type == 'friend_accepted' ||
        type == 'friend_rejected') {
      final navContext = navigatorKey.currentContext;
      final nav = navigatorKey.currentState;
      if (navContext == null || nav == null) return false;

      final ProviderContainer container;
      try {
        container = ProviderScope.containerOf(navContext, listen: false);
      } catch (_) {
        // ProviderScope 尚未就绪，交给 pending 重试
        return false;
      }

      final tab =
          type == 'friend_accepted' ? FriendsTab.list : FriendsTab.requests;
      final intent = FriendsTabIntent(tab);

      // 通话中/来电响铃中一律不清栈：CallScreen 和来电弹窗都挂在 root navigator 上，
      // popUntil 会把它们弹掉，但 CallScreen.dispose 并不挂断、来电弹窗被弹掉也不会接听/拒接，
      // 结果是 PeerConnection 和麦克风还开着却再没有挂断入口，主叫方一直等到超时。
      // 这里只写意图不清栈：栈底的 HomeScreen 已经切到好友页，用户自己结束通话退出后就能看到，
      // 通话不被打断，跳转意图也不丢。
      if (CallService().state == CallState.idle) {
        // 栈上可能压着聊天页/设置页，先回到根路由，否则用户看不到底栏切换。
        // 但遇到 PopupRoute（DialogRoute / ModalBottomSheetRoute 都是它的子类）要停下来：
        // popUntil 内部走 pop() 而非 maybePop()，PopScope(canPop:false) 拦不住，
        // 强制升级弹窗那种「不可关闭」的弹窗会被推送强行关掉且本进程内不再弹出。
        nav.popUntil((route) => route.isFirst || route is PopupRoute);
      }

      // flushPending 可能在 build 阶段被调用（didChangeDependencies），
      // 此时改 provider 会抛异常，延后一个微任务再写入
      final attempt = _retryCount;
      Future.microtask(() {
        try {
          container.read(friendsTabIntentProvider.notifier).state = intent;
        } catch (e) {
          // 写入失败（容器已 dispose 等）时不能就这么算了：此时栈已清空，
          // 用户看到的是「点了通知却什么都没发生」。放回 pending 走重试。
          DebugLogBuffer.instance
              .add('[PushTap] write friend intent failed: $e');
          _pendingPayload = payload;
          // _open 已返回 true，flushPending 会把 _retryCount 清零，这里手动接回，
          // 否则容器持续异常时会无限重试
          _retryCount = attempt;
          _retryFlush();
        }
      });
      return true;
    }

    // 私聊消息（含 type 为空/null 的兜底）
    final isMessage =
        type == null || type.isEmpty || type == 'message' || type == 'chat';
    if (!isMessage) return false;

    final contactId = _asInt(payload['from_user_id']);
    if (contactId == null || contactId <= 0) return false;

    final conversationId = _asInt(payload['conversation_id']);
    final fromDisplayName = payload['from_display_name']?.toString().trim() ?? '';
    final fromUsername = payload['from_username']?.toString().trim() ?? '';
    final contactName = fromDisplayName.isNotEmpty
        ? fromDisplayName
        : (fromUsername.isNotEmpty ? fromUsername : 'User $contactId');

    final nav = navigatorKey.currentState;
    if (nav == null) return false;

    nav.push(
      MaterialPageRoute(
        builder: (context) => ChatScreen(
          conversationId: conversationId,
          contactId: contactId,
          contactName: contactName,
        ),
      ),
    );
    return true;
  }

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }
}

void main() {
  // 通过 Zone 拦截所有 print() 输出，统一写入内存日志缓冲区
  // 所有初始化代码都必须在 Zone 内部，确保 Flutter 引擎绑定在自定义 Zone
  runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();

      // 初始化 Hive 本地存储
      await Hive.initFlutter();

      // 并行打开所有 Hive Box + 日期格式化（大幅减少串行等待）
      await Future.wait([
        Hive.openBox(AppConfig.userBox),
        Hive.openBox(AppConfig.settingsBox),
        Hive.openBox(AppConfig.keysBox),
        Hive.openBox(AppConfig.sessionsBox),
        DeviceIdentity.loadDeviceModel(),
        initializeDateFormatting('en_US', null),
        initializeDateFormatting('zh_CN', null),
        initializeDateFormatting('ja_JP', null),
      ]);

      unawaited(MessageCacheService.removeLegacyBoxes());
      await LocalContentCleaner.resume();

      DebugLogBuffer.instance.add('🚀 App starting (${AppConfig.appVersion})');

      runApp(
        const ProviderScope(
          child: SecureChatApp(),
        ),
      );
    },
    (error, stack) {
      // 未捕获的异常也写入日志缓冲区
      DebugLogBuffer.instance.add('❌ Uncaught: $error');
      DebugLogBuffer.instance.add(stack.toString());
    },
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        DebugLogBuffer.instance.add(line);
        parent.print(zone, line); // 同时输出到控制台，便于 flutter run / Xcode 看 log
      },
    ),
  );
}

class SecureChatApp extends ConsumerStatefulWidget {
  const SecureChatApp({super.key});

  @override
  ConsumerState<SecureChatApp> createState() => _SecureChatAppState();
}

class _SecureChatAppState extends ConsumerState<SecureChatApp>
    with WidgetsBindingObserver {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pushTapRouter.flushPending();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pushTapRouter.init();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pushTapRouter.flushPending();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _pushTapRouter.flushPending();
    }
  }

  @override
  Widget build(BuildContext context) {
    final skin = ref.watch(appThemeSkinProvider);
    final language = ref.watch(appLanguageProvider);

    final ThemeData lightTheme;
    final ThemeData darkTheme;
    final ThemeMode themeMode;

    switch (skin) {
      case AppThemeSkin.modernBusiness:
        lightTheme = AppSkin.modernBusinessLightTheme();
        darkTheme = AppSkin.modernBusinessDarkTheme();
        themeMode = ThemeMode.system;
        break;
      case AppThemeSkin.cream:
        // 奶油皮肤为独立浅色，不跟随系统明暗。
        lightTheme = AppSkin.creamTheme();
        darkTheme = AppSkin.creamTheme();
        themeMode = ThemeMode.light;
        break;
      case AppThemeSkin.graphitePurple:
        // 石墨宝紫为独立暗色，不跟随系统明暗。
        lightTheme = AppSkin.graphitePurpleTheme();
        darkTheme = AppSkin.graphitePurpleTheme();
        themeMode = ThemeMode.dark;
        break;
      case AppThemeSkin.sonar:
        // 声呐皮肤亮暗双主题，跟随系统明暗。
        lightTheme = AppSkin.sonarLightTheme();
        darkTheme = AppSkin.sonarDarkTheme();
        themeMode = ThemeMode.system;
        break;
      case AppThemeSkin.sonarWarm:
        // 声呐暖版为独立浅色，不跟随系统明暗。
        lightTheme = AppSkin.sonarWarmTheme();
        darkTheme = AppSkin.sonarWarmTheme();
        themeMode = ThemeMode.light;
        break;
      case AppThemeSkin.sonarMidnight:
        // 声呐午夜版为独立暗色，不跟随系统明暗。
        lightTheme = AppSkin.sonarMidnightTheme();
        darkTheme = AppSkin.sonarMidnightTheme();
        themeMode = ThemeMode.dark;
        break;
      case AppThemeSkin.classicBlue:
        // 经典蓝为独立浅色，不跟随系统明暗。
        lightTheme = AppSkin.classicBlueTheme();
        darkTheme = AppSkin.classicBlueTheme();
        themeMode = ThemeMode.light;
        break;
      case AppThemeSkin.classicNight:
        // 经典蓝夜间版（参照 Telegram 夜间模式），不跟随系统明暗。
        lightTheme = AppSkin.classicNightTheme();
        darkTheme = AppSkin.classicNightTheme();
        themeMode = ThemeMode.dark;
        break;
    }

    return MaterialApp(
      navigatorKey: navigatorKey, // 注册全局导航键
      title: 'Bat Talk',
      debugShowCheckedModeBanner: false,
      theme: lightTheme,
      darkTheme: darkTheme,
      themeMode: themeMode,
      locale: Locale(language.code),
      supportedLocales: const [
        Locale('en'),
        Locale('zh'),
        Locale('ja'),
      ],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: const AuthCheck(),
      routes: {
        '/login': (context) => const LoginScreen(),
        '/home': (context) => const HomeScreen(),
      },
    );
  }
}

/// 检查用户登录状态
class AuthCheck extends StatefulWidget {
  const AuthCheck({super.key});

  @override
  State<AuthCheck> createState() => _AuthCheckState();
}

class _AuthCheckState extends State<AuthCheck> {
  bool _isInitializing = true;
  KeyGateResult _keyGate = KeyGateResult.ready;
  bool _forceUpgrade = false;
  bool _shouldPromptUpgrade = false;
  bool _upgradePromptShown = false;
  String _upgradeMessage = '';
  String? _storeUrl;

  @override
  void initState() {
    super.initState();
    _initializeApp();
  }

  Future<void> _initializeApp() async {
    final startedAt = DateTime.now();
    final logger = createLogger();

    final upgradeResult = await UpdateService().checkForceUpgrade();
    _forceUpgrade = upgradeResult.forceUpgrade;
    _shouldPromptUpgrade = upgradeResult.updateAvailable;
    _upgradeMessage = (upgradeResult.message ?? '').trim();
    _storeUrl = upgradeResult.storeUrl;

    await _warmUpLocalNetworkPermission(logger);

    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    final userId = box.get('user_id');
    final bool isLoggedIn = token != null && token.isNotEmpty && userId != null;

    // ── 阶段1：仅初始化加密服务（关键路径，必须在显示 UI 前完成） ──
    if (isLoggedIn) {
      // 提前创建 AuthService 单例，确保 tokenRefreshStream 订阅在原生 token 回调前就已注册
      AuthService();

      final signalService = SignalProtocolService();

      // 初始化加密服务（轻量，仅设置 userId/deviceId）
      await signalService.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);

      // 登录闸门（ADR 0002）：本机有钥时与服务器比对指纹（限时，查不到就放行，
      // 连上 WS 后再查）；本机无钥（换机、重装、上次停在询问页时被杀）回询问页，
      // 不在这里生成新钥
      try {
        _keyGate = await IdentityKeyGate().onColdStart(
          onBackgroundError: (e) => logger.w('核对或上传身份公钥失败: $e'),
        );
      } catch (e) {
        // 不能卡在启动页。比对时发现 token 已失效（如重置成功但响应丢失）也走到这里：
        // 拦截器已清掉登录态并打开登录页
        logger.w('登录闸门中止: $e');
        _keyGate = IdentityKeyGate().localResult();
      }
      logger.i('加密服务初始化完成: user=$userId, gate=${_keyGate.name}');
    }
    final bool keyReady = isLoggedIn &&
        _keyGate == KeyGateResult.ready &&
        AuthService().isLoggedIn();

    // 保证启动动画有最短展示时长（但首次密钥生成已经很慢，只在快速路径时补齐）
    final elapsed = DateTime.now().difference(startedAt);
    const minSplash = Duration(milliseconds: 800);
    if (elapsed < minSplash) {
      await Future.delayed(minSplash - elapsed);
    }

    // 比对指纹时 token 失效会直接跳到登录页，本页已不在
    if (!mounted) return;

    // 先让 UI 渲染出来
    setState(() {
      _isInitializing = false;
    });

    if (_shouldPromptUpgrade) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showUpgradeDialog(force: _forceUpgrade);
      });
    }

    if (keyReady) {
      // 冷启动场景：用户点击通知启动 App
      _pushTapRouter.consumeInitialTap();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _pushTapRouter.flushPending();
      });
    }

    // ── 阶段2：延迟初始化（UI 已显示，后台完成网络连接） ──
    // 停在询问页、说明页、重置页时不连 WS，处理完由对应页面启动
    if (keyReady) {
      // 使用 addPostFrameCallback 确保首帧已渲染
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _initializeNetworkServices(logger);
        // 只刷新本地「是否已设密码」缓存，不强制跳转（老账号可继续只凭手机号登录）；
        // 「我的 → 密码」靠这个缓存决定要不要填旧密码。失败静默，下次启动再刷。
        AuthService().refreshHasPassword().catchError((Object e) {
          logger.w('刷新密码设置状态失败: $e');
          return true;
        });
      });
    }

  }

  Future<void> _warmUpLocalNetworkPermission(Logger logger) async {
    if (kIsWeb || !Platform.isIOS || AppConfig.isProduction) {
      return;
    }

    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      final req = await client.getUrl(Uri.parse(AppConfig.baseUrl));
      req.followRedirects = false;
      final resp = await req.close();
      await resp.drain();
      client.close(force: true);
      logger.i('已触发本地网络权限探测');
    } catch (e) {
      logger.i('本地网络权限探测完成: $e');
    }
  }

  /// 延迟初始化：WebSocket 连接、通话服务（不阻塞 UI 渲染）
  Future<void> _initializeNetworkServices(Logger logger) async {
    try {
      final wsService = WebSocketService();
      await wsService.connect();
      logger.i('WebSocket 自动连接成功');

      // 初始化通话服务（监听来电信令）
      final callService = CallService();
      callService.initialize();

      // 初始化来电弹窗管理器
      IncomingCallManager().initialize(navigatorKey);
      logger.i('通话服务已初始化');
    } catch (e) {
      logger.w('WebSocket 自动连接失败: $e');
    }

  }

  Future<void> _showUpgradeDialog({required bool force}) async {
    if (!mounted || _upgradePromptShown) return;
    _upgradePromptShown = true;
    await showDialog<void>(
      context: context,
      barrierDismissible: !force,
      builder: (_) => _UpgradeDialog(
        force: force,
        message: _upgradeMessage,
        storeUrl: _storeUrl,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isInitializing) {
      return const _BootSplashScreen();
    }

    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');

    // 如果有 token，进入主页（身份钥要先处理时进对应页面），否则进入登录页
    if (token != null && token.isNotEmpty) {
      return keyGateScreen(_keyGate) ?? const HomeScreen();
    } else {
      return const LoginScreen();
    }
  }
}

class _UpgradeDialog extends StatelessWidget {
  final bool force;
  final String message;
  final String? storeUrl;

  const _UpgradeDialog({
    required this.force,
    required this.message,
    required this.storeUrl,
  });

  Future<void> _openStore() async {
    final url = storeUrl;
    if (url == null || url.isEmpty) return;
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppText(AppLanguageNotifier.currentLanguage());
    final title = force ? t.t('upgrade_force_title') : t.t('upgrade_title');
    final body = message.trim().isNotEmpty
        ? message.trim()
        : (force ? t.t('upgrade_force_message') : t.t('upgrade_message'));

    return PopScope(
      canPop: !force,
      child: Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24),
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF0B1224),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: Colors.white10),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.42),
                blurRadius: 24,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.system_update_alt,
                  size: 42, color: Colors.white),
              const SizedBox(height: 10),
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                body,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 14),
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  if (!force)
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => Navigator.of(context).pop(),
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Colors.white24),
                          foregroundColor: Colors.white70,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                        ),
                        child: Text(t.t('upgrade_later')),
                      ),
                    ),
                  if (!force) const SizedBox(width: 10),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: _openStore,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF00C8FF),
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      child: Text(t.t('upgrade_now')),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BootSplashScreen extends StatefulWidget {
  const _BootSplashScreen();

  @override
  State<_BootSplashScreen> createState() => _BootSplashScreenState();
}

class _BootSplashScreenState extends State<_BootSplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _logoOpacity;
  late final Animation<double> _logoScale;
  late final Animation<double> _ringScale;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat(reverse: true);

    _logoOpacity = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.18, 1, curve: Curves.easeOut),
    );
    _logoScale = Tween<double>(begin: 0.88, end: 1.0).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
    );
    _ringScale = Tween<double>(begin: 0.3, end: 1.35).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: DecoratedBox(
        decoration: const BoxDecoration(
          color: Colors.black,
        ),
        child: Center(
          child: AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              return Stack(
                alignment: Alignment.center,
                children: [
                  Transform.scale(
                    scale: _ringScale.value,
                    child: Opacity(
                      opacity: (1 - _controller.value) * 0.28,
                      child: Container(
                        width: 210,
                        height: 210,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: const Color(0xFF00C8FF).withValues(alpha: 0.9),
                            width: 2,
                          ),
                        ),
                      ),
                    ),
                  ),
                  FadeTransition(
                    opacity: _logoOpacity,
                    child: Transform.scale(
                      scale: _logoScale.value,
                      child: Container(
                        width: 140,
                        height: 140,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.28),
                          borderRadius: BorderRadius.circular(24),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFF00C8FF).withValues(alpha: 0.22),
                              blurRadius: 38,
                              spreadRadius: 8,
                            ),
                          ],
                        ),
                        padding: const EdgeInsets.all(16),
                        child: Image.asset(
                          'assets/icon/app_icon.png',
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
