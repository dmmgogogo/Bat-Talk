import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:logger/logger.dart';
import 'ui/screens/auth/login_screen.dart';
import 'ui/screens/home/home_screen.dart';
import 'ui/i18n/app_language_provider.dart';
import 'ui/theme/app_skin.dart';
import 'ui/theme/theme_skin_provider.dart';
import 'ui/screens/chat/chat_screen.dart';
import 'config/app_config.dart';
import 'services/signal_protocol_service.dart';
import 'services/websocket_service.dart';
import 'services/call_service.dart';
import 'ui/screens/call/incoming_call_overlay.dart';
import 'utils/debug_log_buffer.dart';

/// 全局导航键，用于在任何地方访问导航
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

void main() {
  // 通过 Zone 拦截所有 print() 输出，写入内存日志缓冲区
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
        initializeDateFormatting('en_US', null),
        initializeDateFormatting('zh_CN', null),
        initializeDateFormatting('ja_JP', null),
      ]);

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
        parent.print(zone, line); // 正常输出到控制台（flutter run 可见）
        DebugLogBuffer.instance.add(line); // 同时写入内存缓冲区
      },
    ),
  );
}

class SecureChatApp extends ConsumerWidget {
  const SecureChatApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final skin = ref.watch(appThemeSkinProvider);
    final language = ref.watch(appLanguageProvider);

    final ThemeData lightTheme;
    final ThemeData darkTheme;
    final ThemeMode themeMode;

    switch (skin) {
      case AppThemeSkin.darkTech:
        lightTheme = AppSkin.darkTechTheme();
        darkTheme = AppSkin.darkTechTheme();
        themeMode = ThemeMode.dark;
        break;
      case AppThemeSkin.stellarGray:
        lightTheme = AppSkin.stellarGrayTheme();
        darkTheme = AppSkin.stellarGrayTheme();
        themeMode = ThemeMode.dark;
        break;
      case AppThemeSkin.classic:
        lightTheme = AppSkin.defaultLightTheme();
        darkTheme = AppSkin.defaultDarkTheme();
        themeMode = ThemeMode.system;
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
  static const MethodChannel _pushChannel = MethodChannel('secure_chat/push');
  bool _pushHandlerBound = false;

  @override
  void initState() {
    super.initState();
    _bindPushTapHandler();
    _initializeApp();
  }

  @override
  void dispose() {
    if (_pushHandlerBound) {
      _pushChannel.setMethodCallHandler(null);
      _pushHandlerBound = false;
    }
    super.dispose();
  }

  Future<void> _initializeApp() async {
    final startedAt = DateTime.now();
    final logger = createLogger();
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    final userId = box.get('user_id');
    final bool isLoggedIn = token != null && token.isNotEmpty && userId != null;

    // ── 阶段1：仅初始化加密服务（关键路径，必须在显示 UI 前完成） ──
    if (isLoggedIn) {
      final signalService = SignalProtocolService();

      // 初始化加密服务（轻量，仅设置 userId/deviceId）
      await signalService.initialize(
          userId: userId, deviceId: AppConfig.defaultDeviceId);

      // 检查本地是否已有密钥对
      final keysBox = Hive.box(AppConfig.keysBox);
      final hasKeyPair = keysBox.get('local_keypair') != null;

      if (!hasKeyPair) {
        // 首次使用：只生成身份密钥对并上传，PreKey 延迟到后台生成
        logger.i('未检测到本地密钥对，生成新的 X25519 密钥对...');
        final sessionsBox = Hive.box(AppConfig.sessionsBox);
        await sessionsBox.clear();
        await signalService.initializeKeys(deviceId: AppConfig.defaultDeviceId);
        logger.i('X25519 密钥对已生成并上传公钥到服务器');
      } else {
        logger.i('加密服务初始化成功（密钥对已存在）');
      }
    }

    // 保证启动动画有最短展示时长（但首次密钥生成已经很慢，只在快速路径时补齐）
    final elapsed = DateTime.now().difference(startedAt);
    const minSplash = Duration(milliseconds: 800);
    if (elapsed < minSplash) {
      await Future.delayed(minSplash - elapsed);
    }

    // 先让 UI 渲染出来
    setState(() {
      _isInitializing = false;
    });

    if (isLoggedIn) {
      // 冷启动场景：用户点击通知启动 App
      _consumeInitialPushTap();
    }

    // ── 阶段2：延迟初始化（UI 已显示，后台完成网络连接） ──
    if (isLoggedIn) {
      // 使用 addPostFrameCallback 确保首帧已渲染
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _initializeNetworkServices(logger);
      });
    }
  }

  void _bindPushTapHandler() {
    _pushChannel.setMethodCallHandler((call) async {
      if (call.method != 'onNotificationTap') return;
      final args = call.arguments;
      if (args is! Map) return;
      final payload = args.map((key, value) => MapEntry('$key', value));
      _openChatFromPushPayload(payload);
    });
    _pushHandlerBound = true;
  }

  Future<void> _consumeInitialPushTap() async {
    try {
      final data =
          await _pushChannel.invokeMethod<dynamic>('getInitialNotificationTap');
      if (data is! Map) return;
      final payload = data.map((key, value) => MapEntry('$key', value));
      _openChatFromPushPayload(payload);
    } catch (_) {
      // ignore
    }
  }

  void _openChatFromPushPayload(Map<String, dynamic> payload) {
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    if (token == null || token.toString().isEmpty) {
      return;
    }

    final type = payload['type']?.toString() ?? '';
    if (type != 'message') {
      return;
    }

    final contactId = _asInt(payload['from_user_id']);
    if (contactId == null || contactId <= 0) {
      return;
    }
    final conversationId = _asInt(payload['conversation_id']);
    final contactName =
        payload['from_username']?.toString().trim().isNotEmpty == true
            ? payload['from_username'].toString()
            : 'User $contactId';

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final nav = navigatorKey.currentState;
      if (nav == null) return;
      nav.push(
        MaterialPageRoute(
          builder: (context) => ChatScreen(
            conversationId: conversationId,
            contactId: contactId,
            contactName: contactName,
          ),
        ),
      );
    });
  }

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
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

  @override
  Widget build(BuildContext context) {
    if (_isInitializing) {
      return const _BootSplashScreen();
    }

    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');

    // 如果有 token，进入主页，否则进入登录页
    if (token != null && token.isNotEmpty) {
      return const HomeScreen();
    } else {
      return const LoginScreen();
    }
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
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color(0xFF050A17),
              Color(0xFF0A1328),
            ],
          ),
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
                            color: const Color(0xFF00C8FF).withOpacity(0.9),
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
                          color: Colors.black.withOpacity(0.28),
                          borderRadius: BorderRadius.circular(24),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFF00C8FF).withOpacity(0.22),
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
