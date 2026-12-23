import 'package:material_ui/material_ui.dart';

import '../../../../../core/theme/app_text_styles.dart';
import '../../../../../core/theme/custode_colors.dart';
import '../../../../../core/widgets/kv_bottom_sheet.dart';
import '../../../../../injection_container.dart' as di;
import '../../../domain/models/storage_account_summary.dart';
import '../../coordinators/database_session_coordinator.dart';
import '../../utils/sync_provider_presentation.dart';
import 'source_chip.dart';
import 'source_option_card.dart';

/// Where a database is: on this device when [providerId] is null, else with that
/// sync provider.
typedef DatabaseSource = ({String? providerId});

/// Spec 025 FR-O2: "Where is your database?" for the Open path only (Create
/// picks its source inside the wizard). Null when dismissed.
Future<DatabaseSource?> showDatabaseSourceSheet(BuildContext context) {
  final coordinator = di.sl<DatabaseSessionCoordinator>();
  return KvBottomSheet.show<DatabaseSource>(
    context: context,
    builder: (_) => _DatabaseSourceSheet(
      providers: offeredSyncProviders(
        coordinator.databaseSyncRepository.availableProviderIds,
      ),
      // Never opens a sign-in: only reads an account that is already connected.
      loadAccount: (id) => coordinator.connectedAccountOrNull(providerId: id),
    ),
  );
}

class _DatabaseSourceSheet extends StatefulWidget {
  const _DatabaseSourceSheet({
    required this.providers,
    required this.loadAccount,
  });

  final List<SyncProviderPresentation> providers;
  final Future<StorageAccountSummary?> Function(String providerId) loadAccount;

  @override
  State<_DatabaseSourceSheet> createState() => _DatabaseSourceSheetState();
}

class _DatabaseSourceSheetState extends State<_DatabaseSourceSheet> {
  final Map<String, StorageAccountSummary> _accounts = {};

  @override
  void initState() {
    super.initState();
    for (final provider in widget.providers) {
      widget.loadAccount(provider.id).then((account) {
        if (!mounted || account == null) return;
        setState(() => _accounts[provider.id] = account);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<CustodeColors>()!;

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 30),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Semantics(
              header: true,
              child: Text(
                'Where is your database?',
                style: AppTextStyles.sheetTitle.copyWith(
                  color: colors.textPrimary,
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          SourceOptionCard(
            glyph: databaseSourceGlyph(remote: false),
            title: 'This device',
            subtitle: 'Pick a .kdbx file',
            onTap: () => Navigator.of(context).pop((providerId: null)),
          ),
          for (final provider in widget.providers) ...[
            const SizedBox(height: 8),
            SourceOptionCard(
              glyph: provider.glyph,
              title: provider.name,
              subtitle: syncAccountSubtitle(_accounts[provider.id]),
              note: widget.providers.length > 1 ? provider.safetyLine : null,
              actionLabel: _accounts[provider.id] == null ? 'Connect' : null,
              onTap: () => Navigator.of(context).pop((providerId: provider.id)),
            ),
          ],
          const SizedBox(height: 14),
          const SourcePrivacyLine(),
        ],
      ),
    );
  }
}

/// The account line of a provider's card.
String syncAccountSubtitle(StorageAccountSummary? account) =>
    account == null ? 'Not connected' : account.email ?? account.displayLabel;
