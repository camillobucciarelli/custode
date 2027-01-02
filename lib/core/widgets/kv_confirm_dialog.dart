import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../theme/app_spacing.dart';
import '../theme/app_text_styles.dart';
import '../theme/custode_colors.dart';

/// Title/body confirmation with one positive and (optionally) one negative
/// action. A modal `AlertDialog` on every width (2026-09-05, user-directed):
/// only choosers with lists adapt to a bottom sheet on phones
/// (`KvBottomSheet`). Resolves `true` on confirm, `false` on cancel, `null`
/// when dismissed. `cancelLabel: null` makes it a single-action message.
/// The positive action is disabled while [confirmEnabled] is false.
/// [verifiedSite] is shown in its own box, apart from [body], which may quote
/// text a web page chose.
Future<bool?> showKvConfirmDialog(
  BuildContext context, {
  required String title,
  required String body,
  required String confirmLabel,
  String? cancelLabel = 'Cancel',
  bool dismissible = true,
  ValueListenable<bool>? closeWhen,
  ValueListenable<bool>? confirmEnabled,
  String? verifiedSite,
}) {
  return showDialog<bool>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: dismissible,
    builder: (dialogContext) => KvClosableDialog(
      closeWhen: closeWhen,
      child: AlertDialog(
        title: Text(title),
        content: verifiedSite == null
            ? Text(body)
            : SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    KvVerifiedSite(verifiedSite),
                    const SizedBox(height: AppSpacing.s2),
                    Text(body),
                  ],
                ),
              ),
        actions: [
          if (cancelLabel != null)
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(cancelLabel),
            ),
          ValueListenableBuilder<bool>(
            valueListenable:
                confirmEnabled ?? const AlwaysStoppedAnimation(true),
            builder: (_, enabled, child) => FilledButton(
              onPressed: enabled
                  ? () => Navigator.of(dialogContext).pop(true)
                  : null,
              child: child,
            ),
            child: Text(confirmLabel),
          ),
        ],
      ),
    ),
  );
}

/// The site a question is from, as the browser reported it.
class KvVerifiedSite extends StatelessWidget {
  const KvVerifiedSite(this.site, {super.key});

  final String site;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceNested,
        borderRadius: BorderRadius.circular(AppSpacing.s1),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.s2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Asked by',
              style: AppTextStyles.meta.copyWith(color: colors.textSecondary),
            ),
            Text(
              site,
              style: AppTextStyles.rowTitle.copyWith(color: colors.textPrimary),
            ),
          ],
        ),
      ),
    );
  }
}

/// Closes its dialog, resolving `null`, when [closeWhen] turns true.
///
/// For a confirmation about something that has stopped being true while the
/// user was reading it — spec 023's passkey prompts, where the request behind
/// the dialog has its own deadline. A dead dialog is worse than no dialog: the
/// user presses the positive action and nothing happens.
///
/// Closes its own route only, never something pushed over it.
class KvClosableDialog extends StatefulWidget {
  const KvClosableDialog({super.key, required this.child, this.closeWhen});

  final Widget child;
  final ValueListenable<bool>? closeWhen;

  @override
  State<KvClosableDialog> createState() => _KvClosableDialogState();
}

class _KvClosableDialogState extends State<KvClosableDialog> {
  @override
  void initState() {
    super.initState();
    widget.closeWhen?.addListener(_onCloseWhen);
  }

  @override
  void dispose() {
    widget.closeWhen?.removeListener(_onCloseWhen);
    super.dispose();
  }

  void _onCloseWhen() {
    if (widget.closeWhen?.value != true || !mounted) return;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(context);
    // Never a bare pop: something else may have been pushed over this one.
    if (route.isCurrent) {
      if (navigator.canPop()) navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
