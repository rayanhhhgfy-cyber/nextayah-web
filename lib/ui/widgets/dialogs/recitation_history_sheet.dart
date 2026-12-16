import 'package:flutter/material.dart';

import '../../../core/recitation_history.dart';
import '../../../core/highlighting_controller.dart';

/// Shows locally saved recording intervals, not inferred recitation results.
class RecitationHistorySheet extends StatefulWidget {
  const RecitationHistorySheet({super.key, required this.isArabic,
    this.controller, this.onRevisit});
  final bool isArabic;
  final HighlightingController? controller;
  final void Function(int surah, int ayah)? onRevisit;

  @override
  State<RecitationHistorySheet> createState() => _RecitationHistorySheetState();
}

class _RecitationHistorySheetState extends State<RecitationHistorySheet> {
  late Future<List<RecitationSession>> _sessions;
  bool get isAr => widget.isArabic;

  @override
  void initState() {
    super.initState();
    _sessions = RecitationHistory.instance.load();
  }

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
              title: Text(isAr ? 'حذف السجل؟' : 'Delete history?'),
              content: Text(isAr
                  ? 'سيتم حذف جلسات التسجيل المحفوظة على هذا الجهاز.'
                  : 'Saved recording sessions on this device will be deleted.'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: Text(isAr ? 'إلغاء' : 'Cancel')),
                TextButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(isAr ? 'حذف' : 'Delete')),
              ],
            ));
    if (confirmed != true) return;
    try {
      await RecitationHistory.instance.clear();
      if (mounted)
        setState(() => _sessions = RecitationHistory.instance.load());
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content:
                Text(isAr ? 'تعذر حذف السجل' : 'Could not delete history')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SafeArea(
        child: Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
      child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Expanded(
                  child: Text(isAr ? 'جلسات التسجيل' : 'Recording sessions',
                      style: Theme.of(context).textTheme.titleLarge)),
              IconButton(
                  tooltip: isAr ? 'إغلاق' : 'Close',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close)),
            ]),
            Text(
                isAr
                    ? 'تُحفظ الجلسات والملاحظات المحتملة محلياً، دون الصوت أو نص التلاوة.'
                    : 'Sessions and tentative tracker observations are stored locally, without audio or transcripts.',
                style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 12),
            Flexible(
                child: FutureBuilder<List<RecitationSession>>(
                    future: _sessions,
                    builder: (context, snapshot) {
                      if (snapshot.hasError)
                        return Text(isAr
                            ? 'تعذر قراءة السجل'
                            : 'Could not read history');
                      if (!snapshot.hasData)
                        return const Center(child: CircularProgressIndicator());
                      final items = snapshot.data!;
                      if (items.isEmpty)
                        return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 24),
                            child: Text(isAr
                                ? 'لا توجد جلسات محفوظة بعد.'
                                : 'No saved sessions yet.'));
                      return Column(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(
                            child: ListView.builder(
                                shrinkWrap: true,
                                itemCount: items.length,
                                itemBuilder: (context, index) {
                                  final item = items[index];
                                  final local = item.startedAt.toLocal();
                                  final date =
                                      '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}  ${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
                                  final seconds = item.duration.inSeconds;
                                  final length =
                                      '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
                                  return ListTile(
                                      onTap: () => showModalBottomSheet<void>(
                                        context: context,
                                        isScrollControlled: true,
                                        showDragHandle: true,
                                        builder: (detailsContext) => FractionallySizedBox(
                                          heightFactor: 0.8,
                                          child: _SessionDetails(
                                            session: item, isArabic: isAr,
                                            controller: widget.controller,
                                            onRevisit: widget.onRevisit == null ? null : (s, a) {
                                              Navigator.of(detailsContext).pop();
                                              Navigator.of(context).pop();
                                              widget.onRevisit!(s, a);
                                            },
                                          ),
                                        ),
                                      ),
                                      contentPadding: EdgeInsets.zero,
                                      leading: Icon(Icons.mic_none_rounded,
                                          color: colors.primary),
                                      title: Text(date),
                                      subtitle: Text(isAr
                                          ? 'موضع البدء: ${item.startSurah}:${item.startAyah}'
                                          : 'Starting position: ${item.startSurah}:${item.startAyah}'),
                                      trailing: Text(length));
                                })),
                        TextButton.icon(
                            onPressed: _clear,
                            icon: const Icon(Icons.delete_outline),
                            label: Text(isAr ? 'حذف السجل' : 'Delete history')),
                      ]);
                    })),
          ]),
    ));
  }
}

class _SessionDetails extends StatefulWidget {
  const _SessionDetails({required this.session, required this.isArabic,
    this.controller, this.onRevisit});
  final RecitationSession session;
  final bool isArabic;
  final HighlightingController? controller;
  final void Function(int surah, int ayah)? onRevisit;

  @override
  State<_SessionDetails> createState() => _SessionDetailsState();
}

class _SessionDetailsState extends State<_SessionDetails> {
  late final Future<void> _loadVerses;

  @override
  void initState() {
    super.initState();
    _loadVerses = _load();
  }

  Future<void> _load() async {
    final repo = widget.controller?.repository;
    if (repo == null) return;
    for (final surah in widget.session.reviewMarkers.map((m) => m.surah).toSet()) {
      await repo.loadSurahAsync(surah);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isAr = widget.isArabic;
    final session = widget.session;
    return SafeArea(child: Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(isAr ? 'مراجعة الجلسة' : 'Session review', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: 8),
        Text(isAr
          ? 'هذه ملاحظات محتملة من المتتبع، وليست أحكاماً مؤكدة على التلاوة.'
          : 'These are tentative tracker observations, not confirmed recitation mistakes.',
          style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 12),
        Text(session.observedWords == null
          ? (isAr ? 'عدد الكلمات غير متاح لهذه الجلسة القديمة.' : 'Word observations are unavailable for this older session.')
          : (isAr ? 'مواضع كلمات طابقها المتتبع حديثاً: ${session.observedWords}' : 'Newly matched word positions: ${session.observedWords}')),
        if (session.observedWords != null)
          Text(isAr
              ? 'العدد تقريبي وقد يستثني كلمات سبق تحديدها؛ لا يدل على صحة التلاوة.'
              : 'Approximate: previously marked words may be excluded. This is not a correctness score.',
            style: Theme.of(context).textTheme.bodySmall),
        if (session.reviewMarkersTruncated)
          Text(isAr ? 'تظهر أول ٢٠٠ ملاحظة فقط.' : 'Only the first 200 observations are shown.'),
        const Divider(height: 24),
        Expanded(child: FutureBuilder<void>(future: _loadVerses, builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
          if (snapshot.hasError) return Text(isAr ? 'تعذر تحميل نص المراجعة.' : 'Could not load the review text.');
          if (session.reviewMarkers.isEmpty) return Text(isAr ? 'لا توجد ملاحظات محفوظة.' : 'No saved observations.');
          return ListView.builder(itemCount: session.reviewMarkers.length, itemBuilder: (context, index) {
            final marker = session.reviewMarkers[index];
            final verse = widget.controller?.repository.getVerse(marker.surah, marker.ayah);
            final words = verse?.uthmaniWords;
            final word = words != null && marker.wordIndex < words.length ? words[marker.wordIndex] : null;
            final label = marker.status == 5
                ? (isAr ? 'تطابق غير واضح عند الوقف' : 'Unclear match at a pause')
                : marker.status == 2
                    ? (isAr ? 'نطق محتمل للمراجعة' : 'Possible pronunciation issue')
                    : (isAr ? 'كلمة محتملة للمراجعة' : 'Possible word issue');
            return ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.info_outline_rounded, color: Theme.of(context).colorScheme.tertiary),
              title: Text(label),
              subtitle: Text('${marker.surah}:${marker.ayah} · ${isAr ? 'الكلمة' : 'word'} ${marker.wordIndex + 1}'),
              trailing: word == null ? null : Text(word, textDirection: TextDirection.rtl,
                  style: const TextStyle(fontFamily: 'HafsSmart', fontSize: 23)),
              onTap: widget.onRevisit == null ? null : () => widget.onRevisit!(marker.surah, marker.ayah),
            );
          });
        })),
        if (widget.onRevisit != null)
          Text(isAr ? 'المس ملاحظة للعودة إلى الآية بعد إيقاف التسجيل.' : 'Tap an observation to revisit the Ayah after stopping recording.',
            style: Theme.of(context).textTheme.bodySmall),
      ]),
    ));
  }
}
