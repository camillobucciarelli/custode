import 'dart:convert';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'update_check_cubit.dart' show kReleaseChannel;
import 'update_check_gateway.dart';

const _site = 'https://custode.camillobucciarelli.dev';

/// Every version of the app up to 1.1.0 reads this file: it must stay online.
const kLatestUrl = '$_site/latest.json';

/// The version file of this build's platform and [channel], written by
/// officina's release pipeline. Without a channel the build came from
/// somewhere else, and on iOS there is no file (the App Store updates the
/// app): both read [kLatestUrl].
String updateFeedUrl(TargetPlatform platform, String channel) {
  if (channel.isEmpty || platform == TargetPlatform.iOS) return kLatestUrl;
  final alias = channel == 'beta' ? 'beta-latest' : 'latest';
  return '$_site/${platform.name.toLowerCase()}/$alias/version.json';
}

final _versionPattern = RegExp(r'^\d+\.\d+\.\d+$');

class HttpUpdateCheckGateway implements UpdateCheckGateway {
  HttpUpdateCheckGateway(
    this._prefs,
    this._client, {
    this.channel = kReleaseChannel,
    TargetPlatform? platform,
  }) : _feed = updateFeedUrl(platform ?? defaultTargetPlatform, channel);

  static const enabledKey = 'update_check_enabled';
  static const lastCheckKey = 'update_check_last_ms';
  static const latestKey = 'update_check_latest_version';
  static const notifiedKey = 'update_check_notified_version';

  final SharedPreferences _prefs;
  final http.Client _client;
  final String channel;
  final String _feed;

  /// Per channel: a release installed over a beta must not offer the newer
  /// beta that the beta build had found.
  String get _latestKey => channel == 'beta' ? '${latestKey}_beta' : latestKey;

  @override
  bool get enabled => _prefs.getBool(enabledKey) ?? false;
  @override
  Future<void> setEnabled(bool value) => _prefs.setBool(enabledKey, value);

  @override
  int? get lastCheckMs => _prefs.getInt(lastCheckKey);
  @override
  Future<void> setLastCheckMs(int value) => _prefs.setInt(lastCheckKey, value);

  @override
  String? get latestVersion => _prefs.getString(_latestKey);
  @override
  Future<void> setLatestVersion(String value) =>
      _prefs.setString(_latestKey, value);

  @override
  String? get notifiedVersion => _prefs.getString(notifiedKey);
  @override
  Future<void> setNotifiedVersion(String value) =>
      _prefs.setString(notifiedKey, value);

  @override
  Future<String?> fetchLatestVersion() async {
    try {
      final response = await _client
          .get(Uri.parse(_feed))
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      final raw = body is Map ? body['version'] : null;
      // The payload is untrusted: only a strict X.Y.Z is ever used.
      if (raw is! String || !_versionPattern.hasMatch(raw)) return null;
      if (_feed == kLatestUrl) return raw;
      final build = body['build'];
      return build is int && build > 0 ? '$raw+$build' : null;
    } catch (_) {
      return null;
    }
  }
}
