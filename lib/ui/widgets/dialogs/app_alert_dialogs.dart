import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../../core/app_state.dart';
import 'dialog_base.dart';

// ══════════════════════════════════════════════════════════════════════════════
// 1. PERMISSION REASON & PROMPT DIALOG
// ══════════════════════════════════════════════════════════════════════════════

enum PermissionReason { tracking, voiceSearch }

/// Dialog prompting user to grant microphone permissions.
class PermissionDialog extends StatelessWidget {
  final PermissionReason reason;

  const PermissionDialog({
    super.key,
    required this.reason,
  });

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final isAr = app.isArabic;

    final title = isAr ? 'إذن مطلوب' : 'Permission Required';
    final message = isAr
        ? (reason == PermissionReason.tracking
            ? 'نحتاج إلى صلاحية الميكروفون لتتبع التلاوة. يرجى تفعيلها من الإعدادات.'
            : 'نحتاج إلى صلاحية الميكروفون للبحث الصوتي. يرجى تفعيلها من الإعدادات.')
        : (reason == PermissionReason.tracking
            ? 'Microphone access is needed for recitation tracking. Please enable it in Settings.'
            : 'Microphone access is needed for Voice Search. Please enable it in Settings.');

    return AppDialog(
      heroIcon: const AppDialogHeroIcon(
        icon: Icons.mic_off_rounded,
      ),
      title: title,
      subtitle: message,
      primaryAction: AppDialogActionItem(
        label: isAr ? 'الإعدادات' : 'Settings',
        onPressed: () {
          Navigator.pop(context);
          openAppSettings();
        },
      ),
      secondaryAction: AppDialogActionItem(
        label: isAr ? 'إلغاء' : 'Cancel',
        onPressed: () => Navigator.pop(context),
      ),
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════════
// 2. AI MODEL DOWNLOAD CONSENT DIALOG
// ══════════════════════════════════════════════════════════════════════════════

/// Bilingual dialog asking for user consent before downloading the ~72MB AI speech model on Web.
class ModelDownloadDialog extends StatelessWidget {
  const ModelDownloadDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final isAr = app.isArabic;

    final title = isAr ? 'تنزيل محرك الذكاء الاصطناعي' : 'Download AI Voice Model';
    final message = isAr
        ? 'يتطلب التتبع الصوتي والبحث تنزيل نموذج بحجم نحو 72 ميجابايت. يحاول المتصفح حفظه، لكن قد تحتاج لتنزيله مجدداً إذا حُذفت بيانات الموقع.'
        : 'Voice tracking and search need a ~72 MB model. The browser tries to save it, but may require another download if site data is removed.';

    final bannerText = isAr ? 'حجم البيانات: ~71 ميجابايت' : 'Download size: ~71 MB';

    return AppDialog(
      heroIcon: const AppDialogHeroIcon(
        icon: Icons.cloud_download_rounded,
        iconSize: 36,
      ),
      title: title,
      subtitle: message,
      banner: AppDialogInfoBanner(
        icon: Icons.data_usage_rounded,
        text: bannerText,
      ),
      primaryAction: AppDialogActionItem(
        label: isAr ? 'موافق • تنزيل' : 'Download',
        onPressed: () => Navigator.pop(context, true),
      ),
      secondaryAction: AppDialogActionItem(
        label: isAr ? 'إلغاء' : 'Cancel',
        onPressed: () => Navigator.pop(context, false),
      ),
    );
  }
}

