import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

export '../locale.dart';

const ink = Color(0xFF182D32);
const accent = Color(0xFF276B61);
const canvas = Color(0xFFF5F6F2);
const muted = Color(0xFF70817E);
const line = Color(0xFFE3E9E3);
const _mailFont = 'MailIsle Mail SC';
bool _mailFontRequested = false;

bool isDarkTheme(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark;

Color surfaceBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF16221E) : Colors.white;

Color subtleBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF111B18) : const Color(0xFFF8FAF6);

Color chatCanvasBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF0E1714) : const Color(0xFFEEF1EA);

Color selectedTileBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF1F362D) : const Color(0xFFEDF3E9);

Color softAccentBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF1B342B) : const Color(0xFFE8F3EA);

Color ownBubbleBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF1F4234) : const Color(0xFFD8EBCB);

Color warningBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF2E2317) : const Color(0xFFFFF3E6);

Color dangerBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF311B18) : const Color(0xFFFDF5F2);

Color chipBg(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF20302A) : const Color(0xFFF1F4EE);

Color borderLine(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF283A33) : line;

Color accentColor(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF5FC69A) : accent;

Color inkColor(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFFE4EFE9) : ink;

Color mutedColor(BuildContext context) =>
    isDarkTheme(context) ? const Color(0xFF9CB3A8) : muted;

Color parseHexColor(String hex, [Color fallback = accent]) {
  final cleaned = hex.trim().replaceFirst('#', '');
  if (cleaned.length == 6) {
    final value = int.tryParse('FF$cleaned', radix: 16);
    if (value != null) return Color(value);
  }
  return fallback;
}

String trCode(String localeCode, String zh, String en) =>
    localeCode == 'en' ? en : zh;

void preloadMailFont() {
  if (!kIsWeb || _mailFontRequested) return;
  _mailFontRequested = true;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final loader = FontLoader(_mailFont)
      ..addFont(rootBundle.load('fonts/mailisle-mail-sc.woff2'));
    loader.load().ignore();
  });
}

ThemeData mailTheme() => ThemeData(
  useMaterial3: true,
  brightness: Brightness.light,
  scaffoldBackgroundColor: canvas,
  colorScheme: ColorScheme.fromSeed(
    seedColor: accent,
    surface: Colors.white,
  ).copyWith(primary: accent, onSurface: ink),
  fontFamilyFallback: const [
    if (kIsWeb) 'MailIsle UI SC',
    if (kIsWeb) _mailFont,
    'PingFang SC',
    'Microsoft YaHei',
    'Noto Sans CJK SC',
  ],
  textTheme: const TextTheme(
    bodyMedium: TextStyle(fontSize: 14, color: ink, height: 1.55),
    titleLarge: TextStyle(
      fontSize: 23,
      fontWeight: FontWeight.w700,
      color: ink,
    ),
  ),
  dividerTheme: const DividerThemeData(color: line, thickness: 1, space: 1),
  appBarTheme: const AppBarTheme(
    backgroundColor: canvas,
    foregroundColor: ink,
    scrolledUnderElevation: 0,
  ),
  inputDecorationTheme: InputDecorationTheme(
    filled: true,
    fillColor: const Color(0xFFF6F8F5),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: line),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: line),
    ),
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  ),
  dialogTheme: DialogThemeData(
    backgroundColor: Colors.white,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
  ),
);

ThemeData darkMailTheme() {
  const darkCanvas = Color(0xFF0E1714);
  const darkSurface = Color(0xFF16221E);
  const darkInk = Color(0xFFE4EFE9);
  const darkLine = Color(0xFF283A33);
  const darkAccent = Color(0xFF5FC69A);
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: darkCanvas,
    colorScheme: ColorScheme.fromSeed(
      seedColor: darkAccent,
      brightness: Brightness.dark,
      surface: darkSurface,
    ).copyWith(primary: darkAccent, onSurface: darkInk),
    fontFamilyFallback: const [
      if (kIsWeb) 'MailIsle UI SC',
      if (kIsWeb) _mailFont,
      'PingFang SC',
      'Microsoft YaHei',
      'Noto Sans CJK SC',
    ],
    textTheme: const TextTheme(
      bodyMedium: TextStyle(fontSize: 14, color: darkInk, height: 1.55),
      titleLarge: TextStyle(
        fontSize: 23,
        fontWeight: FontWeight.w700,
        color: darkInk,
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: darkLine,
      thickness: 1,
      space: 1,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: darkCanvas,
      foregroundColor: darkInk,
      scrolledUnderElevation: 0,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xFF101916),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: darkLine),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: darkLine),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: darkSurface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    ),
  );
}

class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.size = 42});
  final double size;
  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/brand/mark.png',
    width: size,
    height: size,
    excludeFromSemantics: true,
  );
}

void showError(BuildContext context, Object error) =>
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(error.toString()),
        behavior: SnackBarBehavior.floating,
      ),
    );
