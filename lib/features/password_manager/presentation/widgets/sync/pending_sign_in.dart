import 'package:material_ui/material_ui.dart';

import '../../../../../core/theme/app_text_styles.dart';
import '../../../../../core/theme/custode_colors.dart';
import '../../../../../core/widgets/kv_pill_button.dart';
import '../../../../../core/widgets/kv_spinner.dart';
import '../../utils/sync_provider_presentation.dart';

/// Shown while [provider]'s sign-in waits for the browser. Only for a provider
/// whose sign-in can be cancelled.
class PendingSignIn extends StatelessWidget {
  const PendingSignIn({
    super.key,
    required this.provider,
    required this.onOpenAgain,
    required this.onCancel,
  });

  final SyncProviderPresentation provider;
  final VoidCallback? onOpenAgain;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            const ExcludeSemantics(child: KvSpinner()),
            const SizedBox(width: 14),
            Expanded(
              child: Semantics(
                container: true,
                liveRegion: true,
                child: Text(
                  'Waiting for ${provider.name}. Complete the sign-in in your '
                  'browser, then come back to Custode.',
                  style: AppTextStyles.body.copyWith(color: colors.textPrimary),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        KvSecondaryPillButton(
          label: 'Open browser again',
          onPressed: onOpenAgain,
        ),
        const SizedBox(height: 8),
        KvSecondaryPillButton(label: 'Cancel', onPressed: onCancel),
      ],
    );
  }
}

/// Keeps the keyboard focus inside [child] when a new [view] replaces the
/// control that had it.
class KeepFocus extends StatefulWidget {
  const KeepFocus({super.key, required this.view, required this.child});

  /// Names what [child] shows.
  final Object view;
  final Widget child;

  @override
  State<KeepFocus> createState() => _KeepFocusState();
}

class _KeepFocusState extends State<KeepFocus> {
  final _node = FocusNode(skipTraversal: true, debugLabel: 'KeepFocus');

  @override
  void didUpdateWidget(KeepFocus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.view == oldWidget.view || !_node.hasFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // The region itself holds the focus while the view has no control.
      (_node.traversalDescendants.firstOrNull ?? _node).requestFocus();
    });
  }

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Focus(focusNode: _node, includeSemantics: false, child: widget.child);
}
