import 'package:material_ui/material_ui.dart';

/// OurLock design system (see `design-system/ourlock/MASTER.md`):
/// deep-water navy blues with an emerald accent, Swiss-minimal
/// surfaces, Lexend headings
/// with Source Sans 3 body, 4/8dp spacing rhythm, motion tokens shared
/// by every transition (150/250/400 ms, easeOut curves). All colors
/// are semantic [ColorScheme] tokens — screens never hardcode hex,
/// except status colors below, which meet 4.5:1 on both themes.
abstract final class AppTheme {
  static const navy = Color(0xFF0F172A);
  static const royalBlue = Color(0xFF1E3A8A);
  static const emerald = Color(0xFF047857);
  static const emeraldBright = Color(0xFF34D399);
  static const success = Color(0xFF027A48);
  static const warning = Color(0xFFB54708);

  static const fast = Duration(milliseconds: 150);
  static const medium = Duration(milliseconds: 250);
  static const slow = Duration(milliseconds: 400);

  static ThemeData light() => _build(_lightScheme, const Color(0xFFF8FAFC));
  static ThemeData dark() => _build(_darkScheme, const Color(0xFF020617));

  static const _lightScheme = ColorScheme(
    brightness: Brightness.light,
    primary: navy,
    onPrimary: Colors.white,
    primaryContainer: Color(0xFFE8ECF1),
    onPrimaryContainer: navy,
    secondary: royalBlue,
    onSecondary: Colors.white,
    secondaryContainer: Color(0xFFDBEAFE),
    onSecondaryContainer: royalBlue,
    tertiary: emerald,
    onTertiary: Colors.white,
    tertiaryContainer: Color(0xFFD1FAE5),
    onTertiaryContainer: Color(0xFF064E3B),
    error: Color(0xFFDC2626),
    onError: Colors.white,
    errorContainer: Color(0xFFFEE2E2),
    onErrorContainer: Color(0xFF7F1D1D),
    surface: Colors.white,
    onSurface: Color(0xFF020617),
    surfaceContainerHighest: Color(0xFFE8ECF1),
    onSurfaceVariant: Color(0xFF475569),
    outline: Color(0xFF94A3B8),
    outlineVariant: Color(0xFFE2E8F0),
    inverseSurface: navy,
    onInverseSurface: Color(0xFFF1F5F9),
    inversePrimary: Color(0xFFCBD5E1),
    shadow: Color(0xFF0F172A),
    scrim: Color(0xFF020617),
  );

  static const _darkScheme = ColorScheme(
    brightness: Brightness.dark,
    primary: Color(0xFFE8ECF1),
    onPrimary: navy,
    primaryContainer: Color(0xFF1E293B),
    onPrimaryContainer: Color(0xFFE8ECF1),
    secondary: Color(0xFF93C5FD),
    onSecondary: navy,
    secondaryContainer: royalBlue,
    onSecondaryContainer: Color(0xFFDBEAFE),
    tertiary: emeraldBright,
    onTertiary: Color(0xFF052E22),
    tertiaryContainer: Color(0xFF064E3B),
    onTertiaryContainer: Color(0xFFA7F3D0),
    error: Color(0xFFF87171),
    onError: Color(0xFF450A0A),
    errorContainer: Color(0xFF7F1D1D),
    onErrorContainer: Color(0xFFFEE2E2),
    surface: navy,
    onSurface: Color(0xFFF1F5F9),
    surfaceContainerHighest: Color(0xFF1E293B),
    onSurfaceVariant: Color(0xFFA8B3C5),
    outline: Color(0xFF475569),
    outlineVariant: Color(0xFF1E293B),
    inverseSurface: Color(0xFFF1F5F9),
    onInverseSurface: navy,
    inversePrimary: navy,
    shadow: Colors.black,
    scrim: Colors.black,
  );

  static TextTheme _textTheme(ColorScheme scheme) {
    const headings = 'Lexend';
    const body = 'SourceSans3';
    return TextTheme(
      headlineSmall: const TextStyle(
        fontFamily: headings,
        fontSize: 24,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.3,
        height: 1.25,
      ),
      titleLarge: const TextStyle(
        fontFamily: headings,
        fontSize: 20,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.2,
        height: 1.3,
      ),
      titleMedium: const TextStyle(
        fontFamily: headings,
        fontSize: 16,
        fontWeight: FontWeight.w600,
        height: 1.35,
      ),
      titleSmall: const TextStyle(
        fontFamily: headings,
        fontSize: 14,
        fontWeight: FontWeight.w600,
        height: 1.4,
      ),
      bodyLarge: const TextStyle(fontFamily: body, fontSize: 16, height: 1.5),
      bodyMedium: const TextStyle(fontFamily: body, fontSize: 15, height: 1.5),
      bodySmall: TextStyle(
        fontFamily: body,
        fontSize: 13,
        height: 1.45,
        color: scheme.onSurfaceVariant,
      ),
      labelLarge: const TextStyle(
        fontFamily: headings,
        fontSize: 14,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.2,
      ),
      labelMedium: const TextStyle(
        fontFamily: headings,
        fontSize: 12,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.4,
      ),
      labelSmall: const TextStyle(
        fontFamily: headings,
        fontSize: 11,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.8,
      ),
    ).apply(bodyColor: scheme.onSurface, displayColor: scheme.onSurface);
  }

  static ThemeData _build(ColorScheme scheme, Color scaffold) {
    final textTheme = _textTheme(scheme);
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      textTheme: textTheme,
      scaffoldBackgroundColor: scaffold,
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        backgroundColor: scaffold,
        foregroundColor: scheme.onSurface,
        titleTextStyle: textTheme.titleLarge,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        margin: EdgeInsets.zero,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size.fromHeight(52),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          textStyle: const TextStyle(
            fontFamily: 'Lexend',
            fontSize: 16,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          textStyle: const TextStyle(
            fontFamily: 'Lexend',
            fontSize: 15,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        shape: const StadiumBorder(),
        side: BorderSide(color: scheme.outlineVariant),
        labelStyle: textTheme.labelMedium,
      ),
      listTileTheme: ListTileThemeData(
        iconColor: scheme.onSurfaceVariant,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: scheme.secondary, width: 1.5),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _FadeSlideTransitionsBuilder(),
          TargetPlatform.iOS: _FadeSlideTransitionsBuilder(),
        },
      ),
    );
  }
}

class _FadeSlideTransitionsBuilder extends PageTransitionsBuilder {
  const _FadeSlideTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
    );
    return FadeTransition(
      opacity: curved,
      child: SlideTransition(
        position: Tween(
          begin: const Offset(0, 0.04),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      ),
    );
  }
}

/// Staggered entrance: fade + rise, delayed by [index] × 45 ms.
/// Renders statically when the system asks for reduced motion.
class FadeSlideIn extends StatelessWidget {
  const FadeSlideIn({super.key, required this.child, this.index = 0});

  final Widget child;
  final int index;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AppTheme.medium + Duration(milliseconds: 45 * index),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, 14 * (1 - t)),
          child: child,
        ),
      ),
      child: child,
    );
  }
}
