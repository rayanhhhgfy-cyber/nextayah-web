import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../audio/quran_audio_service.dart';
import '../../../core/clip_player.dart';
import '../../../core/highlighting_controller.dart';
import '../../../core/word_voice_store.dart';
import 'dialog_base.dart';

/// Tap a yellow/red word: exactly what the mistake was (expected vs
/// heard, letter or haraka). Long-press: same sheet focused on voice
/// comparison — your recorded word vs the sheikh's recitation.
class MistakeCompareDialog extends StatefulWidget {
  final String word;
  final WordMistake mistake;
  final int surah;
  final int ayah;
  final int wordIndex;
  final bool compareFirst;

  const MistakeCompareDialog({
    super.key,
    required this.word,
    required this.mistake,
    required this.surah,
    required this.ayah,
    required this.wordIndex,
    this.compareFirst = false,
  });

  static void show(
    BuildContext context, {
    required String word,
    required WordMistake mistake,
    required int surah,
    required int ayah,
    required int wordIndex,
    bool compareFirst = false,
  }) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => MistakeCompareDialog(
        word: word,
        mistake: mistake,
        surah: surah,
        ayah: ayah,
        wordIndex: wordIndex,
        compareFirst: compareFirst,
      ),
    ).then((_) => QuranAudioService.instance.stop());
  }

  @override
  State<MistakeCompareDialog> createState() => _MistakeCompareDialogState();
}

class _MistakeCompareDialogState extends State<MistakeCompareDialog> {
  bool _playingOwn = false;
  bool _ownError = false;
  Timer? _ownTimer;

  /// Bumped on every play/stop so a slow decode finishing after the
  /// user already stopped (or tapped the sheikh) cannot flip the UI
  /// back to "playing".
  int _playGeneration = 0;

  @override
  void dispose() {
    _ownTimer?.cancel();
    stopWavClip();
    super.dispose();
  }

  /// Phoneme strings encode madd length by repetition (وووو = long
  /// و) and use special glyphs (ۥ ۦ ں ۾ ٱ ٰ). Rendered raw they read
  /// as garbled Arabic, so collapse them to ordinary readable text:
  /// one madd letter, normal glyphs, no tatweel, single diacritics.
  static String _clean(String s) {
    var out = s
        .replaceAll('ۥ', 'و')
        .replaceAll('ۦ', 'ي')
        .replaceAll('ں', 'ن')
        .replaceAll('۾', 'م')
        .replaceAll('ٱ', 'ا')
        .replaceAll('ٰ', 'ا')
        .replaceAll('ـ', '')
        .trim();
    // Collapse repeated madd letters (ا و ي ى آ) to a single letter.
    out = out.replaceAllMapped(
      RegExp(r'([اويىآ])\1+'),
      (m) => m.group(1)!,
    );
    // Collapse duplicated diacritics (e.g. ّّ, ُُ) to one.
    out = out.replaceAllMapped(
      RegExp(r'([\u064B-\u0652])\1+'),
      (m) => m.group(1)!,
    );
    return out.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  void _stopOwn() {
    _playGeneration++;
    _ownTimer?.cancel();
    stopWavClip();
    if (mounted && _playingOwn) setState(() => _playingOwn = false);
  }

  /// Plays the reader's own clip through the WebAudio bridge
  /// (clip_player): just_audio web cannot play StreamAudioSource,
  /// which is why this was silent on iPhone Safari. Tapping again
  /// while playing stops it.
  Future<void> _toggleOwn(Uint8List clip) async {
    if (_playingOwn) {
      _stopOwn();
      return;
    }
    QuranAudioService.instance.stop();
    final generation = ++_playGeneration;
    setState(() {
      _playingOwn = true;
      _ownError = false;
    });
    final durationSec = await playWavClip(clip);
    if (!mounted || generation != _playGeneration) return;
    if (durationSec == null) {
      setState(() {
        _playingOwn = false;
        _ownError = true;
      });
      return;
    }
    _ownTimer?.cancel();
    _ownTimer = Timer(
      Duration(milliseconds: (durationSec * 1000).round() + 150),
      () {
        if (mounted && generation == _playGeneration) {
          setState(() => _playingOwn = false);
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.mistake;
    final key = QuranCoordinate.packWordKey(
        widget.surah, widget.ayah, widget.wordIndex);
    final clip = WordVoiceStore.instance.clipFor(key);
    return AppBottomSheet(
      maxHeightFactor: 0.7,
      builder: (context, c, isAr, isDark) => Padding(
        padding: const EdgeInsets.fromLTRB(18, 8, 18, 30),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.word,
              textAlign: TextAlign.center,
              textDirection: TextDirection.rtl,
              style: TextStyle(
                  fontFamily: 'cairo',
                  fontSize: 32,
                  fontWeight: FontWeight.bold,
                  color: c.text),
            ),
            const SizedBox(height: 6),
            Text(
              m.isRed
                  ? (isAr
                      ? 'الكلمة قُرئت كلمة مختلفة عن المكتوب'
                      : 'A different word was read')
                  : m.isHaraka
                      ? (isAr
                          ? 'خطأ في الحركات (التشكيل) — الكلمة بنفسجية'
                          : 'Harakat (vowel) mistake on the red letters')
                      : (isAr
                          ? 'النظام غير متأكد من هذه الكلمة (أصفر) — قد يكون لم يسمعها جيداً'
                          : 'Unsure (yellow): the system may not have heard this word well'),
              textAlign: TextAlign.center,
              style: TextStyle(color: c.textSecondary, fontSize: 14),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: _box(
                    c,
                    label: isAr ? 'المتوقع' : 'Expected',
                    value: _clean(m.expectedPhonemes).isEmpty
                        ? widget.word
                        : _clean(m.expectedPhonemes),
                    color: c.primary,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _box(
                    c,
                    label: isAr ? 'ما سمعه النظام' : 'Heard',
                    value: _clean(m.heardPhonemes).isEmpty
                        ? (isAr
                            ? 'لم تُسمع — تخطّيتها أو لم تصل'
                            : 'Not heard — skipped')
                        : _clean(m.heardPhonemes),
                    color: c.red,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: clip == null ? null : () => _toggleOwn(clip),
                    icon: Icon(_playingOwn
                        ? Icons.stop_rounded
                        : Icons.record_voice_over_rounded),
                    label: Text(_playingOwn
                        ? (isAr ? 'إيقاف' : 'Stop')
                        : (isAr ? 'صوتك' : 'Your voice')),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: () {
                      _stopOwn();
                      QuranAudioService.instance.playWord(
                        surah: widget.surah,
                        ayah: widget.ayah,
                        wordIndex: widget.wordIndex,
                      );
                    },
                    icon: const Icon(Icons.volume_up_rounded),
                    label: Text(isAr ? 'الشيخ' : 'Sheikh'),
                  ),
                ),
              ],
            ),
            if (_ownError) ...[
              const SizedBox(height: 10),
              Text(
                isAr
                    ? 'تعذّر تشغيل صوتك — جرّب مرة أخرى.'
                    : 'Could not play your voice — try again.',
                textAlign: TextAlign.center,
                style: TextStyle(color: c.red, fontSize: 12.5),
              ),
            ],
            if (clip == null) ...[
              const SizedBox(height: 10),
              Text(
                isAr
                    ? 'لا يوجد تسجيل لصوتك لهذه الكلمة بعد — اقرأها أثناء التتبع وسيُحفظ صوتك.'
                    : 'No recording of your voice for this word yet.',
                textAlign: TextAlign.center,
                style: TextStyle(color: c.muted, fontSize: 12.5),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _box(dynamic c,
      {required String label, required String value, required Color color}) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        children: [
          Text(label,
              style: TextStyle(
                  color: color, fontSize: 12, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Text(
            value,
            textDirection: TextDirection.rtl,
            textAlign: TextAlign.center,
            style: TextStyle(
                fontSize: 20, fontWeight: FontWeight.bold, color: c.text),
          ),
        ],
      ),
    );
  }
}
