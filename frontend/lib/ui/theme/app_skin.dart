import 'dart:math' as math;
import 'package:flutter/material.dart';

class SkinMeta extends ThemeExtension<SkinMeta> {
  final bool isDarkTech;

  const SkinMeta({required this.isDarkTech});

  @override
  SkinMeta copyWith({bool? isDarkTech}) {
    return SkinMeta(isDarkTech: isDarkTech ?? this.isDarkTech);
  }

  @override
  SkinMeta lerp(covariant ThemeExtension<SkinMeta>? other, double t) {
    if (other is! SkinMeta) return this;
    return t < 0.5 ? this : other;
  }
}

class AppSkin {
  static const Color _bgTop = Color(0xFF0A1328);
  static const Color _bgBottom = Color(0xFF050A17);
  static const Color _surface = Color(0xFF101D36);
  static const Color _surfaceStrong = Color(0xFF162646);
  static const Color _accent = Color(0xFF00C8FF);
  static const Color _accentStrong = Color(0xFF008CFF);
  static const Color _text = Color(0xFFE6F1FF);
  static const Color _muted = Color(0xFF9FB4D8);

  static const LinearGradient pageBackground = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [_bgTop, _bgBottom],
  );

  static ThemeData defaultLightTheme() {
    return ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.blue,
        brightness: Brightness.light,
      ),
      useMaterial3: true,
      appBarTheme: const AppBarTheme(
        centerTitle: true,
        elevation: 0,
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(isDarkTech: false),
      ],
    );
  }

  static ThemeData defaultDarkTheme() {
    return ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.blue,
        brightness: Brightness.dark,
      ),
      useMaterial3: true,
      appBarTheme: const AppBarTheme(
        centerTitle: true,
        elevation: 0,
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(isDarkTech: false),
      ],
    );
  }

  static ThemeData darkTechTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.dark,
      primary: _accentStrong,
      onPrimary: Color(0xFFEAF9FF),
      primaryContainer: Color(0xFF183765),
      onPrimaryContainer: _text,
      secondary: _accent,
      onSecondary: Color(0xFF022030),
      secondaryContainer: Color(0xFF12334A),
      onSecondaryContainer: _text,
      error: Color(0xFFFF7A8A),
      onError: Color(0xFF2B0005),
      errorContainer: Color(0xFF4B1C24),
      onErrorContainer: Color(0xFFFFDADF),
      surface: _surface,
      onSurface: _text,
      surfaceContainerHighest: _surfaceStrong,
      onSurfaceVariant: _muted,
      outline: Color(0xFF34547F),
      outlineVariant: Color(0xFF243958),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: Color(0xFFD9E8FF),
      onInverseSurface: Color(0xFF11213B),
      inversePrimary: Color(0xFF345FA0),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _bgBottom,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        backgroundColor: Colors.transparent,
        foregroundColor: _text,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _surface,
        indicatorColor: _accentStrong.withOpacity(0.2),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final color = states.contains(WidgetState.selected)
              ? _text
              : _muted.withOpacity(0.85);
          return TextStyle(
            color: color,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected) ? _accent : _muted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: _surfaceStrong,
        contentTextStyle: const TextStyle(color: _text),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _surfaceStrong.withOpacity(0.75),
        hintStyle: const TextStyle(color: _muted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: _accent.withOpacity(0.08)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: _accent.withOpacity(0.08)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: const BorderSide(color: _accent, width: 1.4),
        ),
      ),
      cardTheme: CardTheme(
        color: _surfaceStrong.withOpacity(0.75),
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(isDarkTech: true),
      ],
    );
  }

  static Widget background({required Widget child}) {
    return Builder(
      builder: (context) {
        final isDarkTech =
            Theme.of(context).extension<SkinMeta>()?.isDarkTech ?? false;
        if (!isDarkTech) {
          return child;
        }

        return Stack(
          children: [
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(gradient: pageBackground),
              ),
            ),
            const Positioned.fill(
              child: CustomPaint(
                painter: _TechGridPainter(
                  lineColor: Color(0x1426A2FF),
                ),
              ),
            ),
            child,
          ],
        );
      },
    );
  }

  static BoxDecoration panelDecoration(BuildContext context) {
    final theme = Theme.of(context);
    final isDarkTech = theme.extension<SkinMeta>()?.isDarkTech ?? false;
    if (!isDarkTech) {
      return BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withOpacity(0.5),
        ),
      );
    }

    return BoxDecoration(
      color: theme.colorScheme.surface.withOpacity(0.58),
      borderRadius: BorderRadius.circular(18),
      border: Border.all(
        color: theme.colorScheme.secondary.withOpacity(0.18),
      ),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withOpacity(0.2),
          blurRadius: 16,
          offset: const Offset(0, 6),
        ),
      ],
    );
  }
}

class _TechGridPainter extends CustomPainter {
  final Color lineColor;

  const _TechGridPainter({required this.lineColor});

  @override
  void paint(Canvas canvas, Size size) {
    const grid = 44.0;
    final paint = Paint()
      ..color = lineColor
      ..strokeWidth = 1;

    for (double x = 0; x < size.width; x += grid) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += grid) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }

    final pointPaint = Paint()
      ..color = lineColor.withOpacity(0.8)
      ..style = PaintingStyle.fill;

    for (double x = grid / 2; x < size.width; x += grid * 2) {
      final y = (math.sin(x / 55) + 1) * 42 + 100;
      canvas.drawCircle(Offset(x, y), 1.8, pointPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _TechGridPainter oldDelegate) {
    return oldDelegate.lineColor != lineColor;
  }
}
