import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';

import 'update_check_gateway.dart';

/// Marketing version `X.Y.Z`. officina's release pipeline passes it as a
/// dart-define, like [_build] and [kBetaChannel]; every other build uses the
/// default, mirrored by hand from `pubspec.yaml` `version:` (a test compares
/// them). No runtime dependency (e.g. `package_info_plus`) is needed.
const kApplicationVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: '1.1.0',
);

/// Build number `N`; 0 when the build was not given one.
const _build = int.fromEnvironment('APP_BUILD');

/// Which channel this build was released on: `beta`, `release`, or empty for
/// a build that did not come from officina's release pipeline.
const kReleaseChannel = String.fromEnvironment('APP_CHANNEL');
const kBetaChannel = kReleaseChannel == 'beta';

/// The running app as `X.Y.Z+N`, or `X.Y.Z` when the build has no number.
const kRunningVersion = _build == 0
    ? kApplicationVersion
    : '$kApplicationVersion+$_build';

const kDownloadPageUrl = kBetaChannel
    ? 'https://custode.camillobucciarelli.dev/beta/download.html'
    : 'https://custode.camillobucciarelli.dev/';

final _versionPattern = RegExp(r'^(\d+)\.(\d+)\.(\d+)(?:\+(\d+))?$');

/// True when [remote] is newer than [local], both `X.Y.Z` or `X.Y.Z+N`,
/// compared per numeric component. `N` decides only between two builds of the
/// same `X.Y.Z` (two betas, or a beta and its release) and only when both
/// sides have it. Anything malformed is "not newer".
bool isNewerVersion(String remote, String local) {
  final r = _versionPattern.firstMatch(remote);
  final l = _versionPattern.firstMatch(local);
  if (r == null || l == null) return false;
  for (var i = 1; i <= 4; i++) {
    final a = r.group(i), b = l.group(i);
    if (a == null || b == null) return false;
    if (int.parse(a) != int.parse(b)) return int.parse(a) > int.parse(b);
  }
  return false;
}

enum UpdateCheckOutcome { upToDate, available, failed }

class UpdateCheckState {
  const UpdateCheckState({
    required this.enabled,
    this.availableVersion,
    this.announce = false,
    this.checking = false,
    this.outcome,
  });

  /// A manual check ([UpdateCheckCubit.checkNow]) is in flight.
  final bool checking;

  /// Result of the last manual check; null until one finishes.
  final UpdateCheckOutcome? outcome;

  final bool enabled;

  /// A validated `X.Y.Z` or `X.Y.Z+N` newer than the running app, or null.
  final String? availableVersion;

  /// True only on the emission that should raise the one-time notice.
  final bool announce;
}

/// Opt-in "new version available" check against a static version file.
/// No network request is ever made while the setting is off.
class UpdateCheckCubit extends Cubit<UpdateCheckState> {
  UpdateCheckCubit(
    this._gateway, {
    DateTime Function()? now,
    this.supported = true,
  }) : _now = now ?? DateTime.now,
       super(_initial(_gateway, supported));

  static const interval = Duration(hours: 24);

  final UpdateCheckGateway _gateway;
  final DateTime Function() _now;
  final bool supported;

  static UpdateCheckState _initial(UpdateCheckGateway gateway, bool supported) {
    final enabled = supported && gateway.enabled;
    final latest = gateway.latestVersion;
    return UpdateCheckState(
      enabled: enabled,
      availableVersion:
          enabled && latest != null && isNewerVersion(latest, kRunningVersion)
          ? latest
          : null,
    );
  }

  /// Call once at app start; throttled to once per [interval].
  Future<void> checkOnStart() => _check(force: false);

  Future<void> setEnabled(bool value) async {
    if (!supported) return;
    await _gateway.setEnabled(value);
    emit(UpdateCheckState(enabled: value));
    if (value) await _check(force: true);
  }

  /// Explicit user-initiated check. Works while the opt-in is off (the tap is
  /// the consent) and never touches the persisted `enabled` flag.
  Future<UpdateCheckOutcome> checkNow() async {
    if (!supported) return UpdateCheckOutcome.failed;
    emit(UpdateCheckState(enabled: _gateway.enabled, checking: true));
    final version = await _gateway.fetchLatestVersion();
    final newer = version != null && isNewerVersion(version, kRunningVersion);
    final outcome = version == null
        ? UpdateCheckOutcome.failed
        : newer
        ? UpdateCheckOutcome.available
        : UpdateCheckOutcome.upToDate;
    if (isClosed) return outcome;
    // Re-read: the user may have toggled the opt-in while the request ran.
    final enabled = _gateway.enabled;
    if (version != null && enabled) {
      await _gateway.setLastCheckMs(_now().millisecondsSinceEpoch);
      await _gateway.setLatestVersion(version);
    }
    emit(
      UpdateCheckState(
        enabled: enabled,
        availableVersion: newer ? version : null,
        outcome: outcome,
      ),
    );
    return outcome;
  }

  Future<void> _check({required bool force}) async {
    if (!supported || !_gateway.enabled) return;
    final nowMs = _now().millisecondsSinceEpoch;
    final last = _gateway.lastCheckMs;
    if (!force && last != null && nowMs - last < interval.inMilliseconds) {
      return;
    }
    final version = await _gateway.fetchLatestVersion();
    if (version == null) return;
    if (isClosed) return;
    await _gateway.setLastCheckMs(nowMs);
    await _gateway.setLatestVersion(version);
    if (!_gateway.enabled) return;
    if (!isNewerVersion(version, kRunningVersion)) {
      emit(UpdateCheckState(enabled: true));
      return;
    }
    final announce = _gateway.notifiedVersion != version;
    if (announce) await _gateway.setNotifiedVersion(version);
    emit(
      UpdateCheckState(
        enabled: true,
        availableVersion: version,
        announce: announce,
      ),
    );
  }
}
