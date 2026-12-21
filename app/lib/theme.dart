import 'package:material_ui/material_ui.dart';

/// Maru means a wooden floor: warm neutrals, pine green, and amber for attention.
const pine = Color(0xFF1F5C4D);
const amber = Color(0xFFD9822B);

const _avatarColors = [
  Color(0xFF2F6F5E),
  Color(0xFFB4532A),
  Color(0xFF3B6EA8),
  Color(0xFF8A5A9E),
  Color(0xFFA8842C),
  Color(0xFF4C7A34),
  Color(0xFFA6435E),
  Color(0xFF4D6472),
];

Color avatarColor(int i) => _avatarColors[i % _avatarColors.length];

ThemeData maruTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(
    seedColor: pine,
    brightness: brightness,
    primary: dark ? const Color(0xFF7CC4AE) : pine,
    tertiary: dark ? const Color(0xFFF0A75A) : amber,
    primaryContainer: dark ? const Color(0xFF2C443C) : const Color(0xFFDCE8E0),
    onPrimaryContainer: dark ? const Color(0xFFDCEFE7) : const Color(0xFF14392F),
    surface: dark ? const Color(0xFF1B1D1B) : const Color(0xFFFFFEFB),
    surfaceContainerLow: dark ? const Color(0xFF232622) : const Color(0xFFF5F1E8),
    outlineVariant: dark ? const Color(0xFF383C37) : const Color(0xFFE4DDCF),
  );
  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    visualDensity: VisualDensity.compact,
    dividerTheme: DividerThemeData(color: scheme.outlineVariant, space: 1, thickness: 1),
    tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 400)),
    inputDecorationTheme: const InputDecorationTheme(border: OutlineInputBorder()),
    snackBarTheme: const SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      width: 420,
    ),
  );
}
