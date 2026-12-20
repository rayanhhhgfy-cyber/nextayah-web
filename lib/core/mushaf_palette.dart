import 'package:flutter/material.dart';

/// Printed-mushaf visual identity: warm ivory paper on a deep emerald
/// backdrop in light mode; deep ink-green paper (never a pure-black void)
/// in dark mode. Shared by the mushaf page, its overlays and the navbar so
/// the whole reading surface reads as one physical object.
class MushafPalette {
  final Color backdropTop;
  final Color backdropBottom;
  final Color paper;
  final Color paperShade;
  final Color ink;
  final Color inkSoft;
  final Color gold;
  final Color goldBright;
  final Color emerald;
  final Color headerFill;
  final Color headerFillDeep;
  final bool isDark;

  const MushafPalette._({
    required this.backdropTop,
    required this.backdropBottom,
    required this.paper,
    required this.paperShade,
    required this.ink,
    required this.inkSoft,
    required this.gold,
    required this.goldBright,
    required this.emerald,
    required this.headerFill,
    required this.headerFillDeep,
    required this.isDark,
  });

  static const MushafPalette light = MushafPalette._(
    // Reference-photo identity: cream page on cream, green ornaments.
    backdropTop: Color(0xFFFDFBF2),
    backdropBottom: Color(0xFFF7F3E4),
    paper: Color(0xFFFDFBF2),
    paperShade: Color(0xFFF3EEDC),
    ink: Color(0xFF111111),
    inkSoft: Color(0xFF2E7D32),
    gold: Color(0xFF2E7D32),
    goldBright: Color(0xFF43A047),
    emerald: Color(0xFF2E7D32),
    headerFill: Color(0xFF43A047),
    headerFillDeep: Color(0xFF2E7D32),
    isDark: false,
  );

  static const MushafPalette dark = MushafPalette._(
    backdropTop: Color(0xFF07271B),
    backdropBottom: Color(0xFF03130C),
    paper: Color(0xFF18261E),
    paperShade: Color(0xFF101B14),
    ink: Color(0xFFF2E7C9),
    inkSoft: Color(0xFFB7A67E),
    gold: Color(0xFFC9A227),
    goldBright: Color(0xFFE3C565),
    emerald: Color(0xFF10B981),
    headerFill: Color(0xFF20392A),
    headerFillDeep: Color(0xFF2A4A35),
    isDark: true,
  );

  static MushafPalette of(bool isDark) => isDark ? dark : light;

  /// Juz (part) number for a Madani mushaf page (1..604).
  static int juzForPage(int page) {
    const starts = [
      1, 22, 42, 62, 82, 102, 121, 142, 162, 182, //
      201, 222, 242, 262, 282, 302, 322, 342, 362, 382, //
      402, 422, 442, 462, 482, 502, 522, 542, 562, 582,
    ];
    var juz = 1;
    for (var i = 0; i < starts.length; i++) {
      if (page >= starts[i]) juz = i + 1;
    }
    return juz;
  }
}
