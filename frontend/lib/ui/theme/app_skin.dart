import 'package:flutter/material.dart';

enum SkinKind {
  classic,
  darkTech,
  stellarGray,
}

class SkinMeta extends ThemeExtension<SkinMeta> {
  final SkinKind kind;

  const SkinMeta({required this.kind});

  @override
  SkinMeta copyWith({SkinKind? kind}) {
    return SkinMeta(kind: kind ?? this.kind);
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
  static const Color _stellarTop = Color(0xFF171A21);
  static const Color _stellarBottom = Color(0xFF0F1117);
  static const Color _stellarSurface = Color(0xFF1E222B);
  static const Color _stellarSurfaceStrong = Color(0xFF252A34);
  static const Color _stellarAccent = Color(0xFFD0D4DF);
  static const Color _stellarPrimary = Color(0xFF8A93A6);
  static const Color _stellarText = Color(0xFFF2F4F8);
  static const Color _stellarMuted = Color(0xFFACB3C2);

  static const LinearGradient pageBackground = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [_bgTop, _bgBottom],
  );
  static const List<Color> _avatarPalette = [
    Color(0xFF4A90E2),
    Color(0xFF50BFA5),
    Color(0xFFF5A623),
    Color(0xFFE96B8A),
    Color(0xFF8B7CF6),
    Color(0xFF5BB0F7),
    Color(0xFF7CCB5A),
    Color(0xFFF08A5D),
  ];

  static Color avatarColorFromSeed(String seed) {
    if (seed.isEmpty) return _avatarPalette.first;
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return _avatarPalette[hash % _avatarPalette.length];
  }

  static Color avatarForegroundColor(Color backgroundColor) {
    final brightness = ThemeData.estimateBrightnessForColor(backgroundColor);
    return brightness == Brightness.dark
        ? Colors.white
        : const Color(0xFF0B1220);
  }

  static ThemeData defaultLightTheme() {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: Colors.blueGrey,
      brightness: Brightness.light,
    ).copyWith(
      surface: const Color(0xFFF1F3F6),
      surfaceContainerHighest: const Color(0xFFE5E9EE),
      outlineVariant: const Color(0xFFD2D8E0),
    );

    return ThemeData(
      colorScheme: colorScheme,
      scaffoldBackgroundColor: const Color(0xFFECEFF3),
      useMaterial3: true,
      appBarTheme: AppBarTheme(
        centerTitle: true,
        elevation: 0,
        backgroundColor: const Color(0xFFECEFF3),
        foregroundColor: colorScheme.onSurface,
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(kind: SkinKind.classic),
      ],
    );
  }

  static ThemeData defaultDarkTheme() {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: Colors.blueGrey,
      brightness: Brightness.dark,
    ).copyWith(
      surface: const Color(0xFF1A1D23),
      surfaceContainerHighest: const Color(0xFF242932),
      outlineVariant: const Color(0xFF323844),
    );

    return ThemeData(
      colorScheme: colorScheme,
      scaffoldBackgroundColor: const Color(0xFF15181D),
      useMaterial3: true,
      appBarTheme: AppBarTheme(
        centerTitle: true,
        elevation: 0,
        backgroundColor: const Color(0xFF15181D),
        foregroundColor: colorScheme.onSurface,
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(kind: SkinKind.classic),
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
      scaffoldBackgroundColor: _bgTop,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        backgroundColor: _bgTop,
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
      cardTheme: CardThemeData(
        color: _surfaceStrong.withOpacity(0.75),
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(kind: SkinKind.darkTech),
      ],
    );
  }

  static ThemeData stellarGrayTheme() {
    const colorScheme = ColorScheme(
      brightness: Brightness.dark,
      primary: _stellarPrimary,
      onPrimary: Color(0xFFF7F8FB),
      primaryContainer: Color(0xFF313746),
      onPrimaryContainer: _stellarText,
      secondary: _stellarAccent,
      onSecondary: Color(0xFF181C24),
      secondaryContainer: Color(0xFF2A303D),
      onSecondaryContainer: _stellarText,
      error: Color(0xFFFF8888),
      onError: Color(0xFF3B0000),
      errorContainer: Color(0xFF522323),
      onErrorContainer: Color(0xFFFFDEDE),
      surface: _stellarSurface,
      onSurface: _stellarText,
      surfaceContainerHighest: _stellarSurfaceStrong,
      onSurfaceVariant: _stellarMuted,
      outline: Color(0xFF4B5466),
      outlineVariant: Color(0xFF363D4B),
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: Color(0xFFE4E7EE),
      onInverseSurface: Color(0xFF1B1F27),
      inversePrimary: Color(0xFF6A7388),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: _stellarTop,
      fontFamily: 'Avenir Next',
      appBarTheme: const AppBarTheme(
        centerTitle: false,
        elevation: 0,
        backgroundColor: _stellarTop,
        foregroundColor: _stellarText,
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: _stellarSurface,
        indicatorColor: _stellarAccent.withOpacity(0.12),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final color = states.contains(WidgetState.selected)
              ? _stellarText
              : _stellarMuted;
          return TextStyle(
            color: color,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            color: states.contains(WidgetState.selected)
                ? _stellarAccent
                : _stellarMuted,
          );
        }),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: _stellarSurfaceStrong,
        contentTextStyle: const TextStyle(color: _stellarText),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: _stellarSurfaceStrong.withOpacity(0.82),
        hintStyle: const TextStyle(color: _stellarMuted),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: _stellarAccent.withOpacity(0.08)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: BorderSide(color: _stellarAccent.withOpacity(0.08)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(18),
          borderSide: const BorderSide(color: _stellarAccent, width: 1.3),
        ),
      ),
      cardTheme: CardThemeData(
        color: _stellarSurfaceStrong.withOpacity(0.82),
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
      extensions: const <ThemeExtension<dynamic>>[
        SkinMeta(kind: SkinKind.stellarGray),
      ],
    );
  }

  static Widget background({required Widget child}) {
    return Builder(
      builder: (context) {
        final kind =
            Theme.of(context).extension<SkinMeta>()?.kind ?? SkinKind.classic;
        if (kind == SkinKind.classic) {
          return child;
        }

        if (kind == SkinKind.stellarGray) {
          return Stack(
            children: [
              const Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [_stellarTop, _stellarBottom],
                    ),
                  ),
                ),
              ),
              const Positioned.fill(
                child: CustomPaint(
                  painter: _StarFieldPainter(),
                ),
              ),
              child,
            ],
          );
        }

        return Stack(
          children: [
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(gradient: pageBackground),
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
    final kind = theme.extension<SkinMeta>()?.kind ?? SkinKind.classic;
    if (kind == SkinKind.classic) {
      return BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withOpacity(0.5),
        ),
      );
    }

    if (kind == SkinKind.stellarGray) {
      return BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            theme.colorScheme.surface.withOpacity(0.76),
            theme.colorScheme.surfaceContainerHighest.withOpacity(0.72),
          ],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: theme.colorScheme.secondary.withOpacity(0.14),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.24),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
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

class _StarFieldPainter extends CustomPainter {
  const _StarFieldPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final starPaint = Paint()..style = PaintingStyle.fill;
    final glowPaint = Paint()..style = PaintingStyle.fill;
    const stars = 56;

    for (int i = 0; i < stars; i++) {
      final x = (i * 73.0) % size.width;
      final y = (i * 149.0) % size.height;
      final radius = 0.9 + (i % 4) * 0.3;
      final alpha = 0.12 + (i % 5) * 0.08;

      glowPaint.color = const Color(0xFFAEB6C8).withOpacity(alpha * 0.38);
      canvas.drawCircle(Offset(x, y), radius * 3.2, glowPaint);

      starPaint.color = const Color(0xFFDDE2EE).withOpacity(alpha);
      canvas.drawCircle(Offset(x, y), radius, starPaint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
