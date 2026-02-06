import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:logger/logger.dart';
import 'ui/screens/auth/login_screen.dart';
import 'ui/screens/home/home_screen.dart';
import 'config/app_config.dart';
import 'services/signal_protocol_service.dart';
import 'services/websocket_service.dart';

/// 全局导航键，用于在任何地方访问导航
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // 初始化 Hive 本地存储
  await Hive.initFlutter();

  // 打开必要的 Box
  await Hive.openBox(AppConfig.userBox);
  await Hive.openBox(AppConfig.settingsBox);

  // 初始化日期格式化（中文）
  await initializeDateFormatting('zh_CN', null);

  runApp(
    const ProviderScope(
      child: SecureChatApp(),
    ),
  );
}

class SecureChatApp extends StatelessWidget {
  const SecureChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey, // 注册全局导航键
      title: 'Secure Chat',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.blue,
          brightness: Brightness.light,
        ),
        useMaterial3: true,
        appBarTheme: const AppBarTheme(
          centerTitle: true,
          elevation: 0,
        ),
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.blue,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
        appBarTheme: const AppBarTheme(
          centerTitle: true,
          elevation: 0,
        ),
      ),
      themeMode: ThemeMode.system,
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

  @override
  void initState() {
    super.initState();
    _initializeApp();
  }

  Future<void> _initializeApp() async {
    final logger = Logger();
    final box = Hive.box(AppConfig.userBox);
    final token = box.get('token');
    final userId = box.get('user_id');

    // 如果有 token，初始化加密服务和 WebSocket
    if (token != null && token.isNotEmpty && userId != null) {
      // 初始化 Signal Protocol
      try {
        final signalService = SignalProtocolService();
        await signalService.initialize(
          userId: userId,
          deviceId: AppConfig.defaultDeviceId,
        );
        logger.i('Signal Protocol 自动初始化成功');
      } catch (e) {
        logger.w('Signal Protocol 自动初始化失败: $e');
      }

      // 连接 WebSocket
      try {
        final wsService = WebSocketService();
        await wsService.connect();
        logger.i('WebSocket 自动连接成功');
      } catch (e) {
        logger.w('WebSocket 自动连接失败: $e');
      }
    }

    setState(() {
      _isInitializing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_isInitializing) {
      return const Scaffold(
        body: Center(
          child: CircularProgressIndicator(),
        ),
      );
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
