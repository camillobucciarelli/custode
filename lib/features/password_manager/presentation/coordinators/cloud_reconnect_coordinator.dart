import '../../domain/models/database_sync_mapping.dart';
import '../../domain/repositories/database_sync_repository.dart';
import '../bloc/vault/vault_bloc.dart';
import '../bloc/vault/vault_event.dart';

enum CloudReconnectContinuation { resumeSync, reloadRemoteFiles }

/// Runs every sign-in started from an open vault: the first one ([connect])
/// and the one that renews a lost access ([reconnect]).
///
/// A sign-in in the browser may stay pending for minutes, so it runs here and
/// not in a [VaultBloc] handler, which would keep the session's secrets past a
/// lock. A lock does not cancel it either: on a phone, leaving for the browser
/// is what may lock the vault. The tokens are stored without the vault, and
/// the events for a session that has ended are dropped by the bloc.
class CloudReconnectCoordinator {
  CloudReconnectCoordinator({required this.databaseSyncRepository});

  final DatabaseSyncRepository databaseSyncRepository;
  final Map<(Object, String), Future<void>> _ownerInFlight = {};
  final Map<String, Future<void>> _authInFlight = {};

  /// First sign-in to [providerId], which becomes [bloc]'s provider unless the
  /// vault is linked through another one. A second call while it waits for the
  /// browser opens the page again, where the provider can.
  Future<void> connect({required VaultBloc bloc, required String providerId}) =>
      _once(bloc, providerId, () => _connect(bloc, providerId));

  /// Gives up a pending sign-in of [providerId]. Does nothing for Google.
  Future<void> cancel(String providerId) =>
      databaseSyncRepository.cancelConnect(providerId: providerId);

  Future<void> reconnect({
    required Object owner,
    required VaultBloc bloc,
    required String providerId,
    required CloudReconnectContinuation continuation,
    required bool Function() isOwnerActive,
    String remoteFilesQuery = '',
  }) => _once(
    owner,
    providerId,
    () => _reconnect(
      bloc: bloc,
      providerId: providerId,
      continuation: continuation,
      isOwnerActive: isOwnerActive,
      remoteFilesQuery: remoteFilesQuery,
    ),
  );

  Future<void> _once(
    Object owner,
    String providerId,
    Future<void> Function() run,
  ) {
    final key = (owner, providerId);
    final inFlight = _ownerInFlight[key];
    if (inFlight != null) {
      if (_authInFlight.containsKey(providerId)) {
        _authenticate(providerId).ignore();
      }
      return inFlight;
    }

    late final Future<void> operation;
    operation = run().whenComplete(() {
      if (identical(_ownerInFlight[key], operation)) {
        _ownerInFlight.remove(key);
      }
    });
    _ownerInFlight[key] = operation;
    return operation;
  }

  Future<void> _authenticate(String providerId) {
    final inFlight = _authInFlight[providerId];
    if (inFlight != null) {
      // Dropbox joins the pending sign-in and opens its page again. Google
      // has no such page to offer.
      if (providerId != googleDriveProviderId) {
        databaseSyncRepository.connect(providerId: providerId).ignore();
      }
      return inFlight;
    }

    late final Future<void> operation;
    operation =
        Future.sync(
          () => databaseSyncRepository.connect(providerId: providerId),
        ).whenComplete(() {
          if (identical(_authInFlight[providerId], operation)) {
            _authInFlight.remove(providerId);
          }
        });
    _authInFlight[providerId] = operation;
    return operation;
  }

  Future<void> _connect(VaultBloc bloc, String providerId) async {
    if (bloc.isClosed) return;
    try {
      if (!await _isLinkedToAnother(bloc, providerId) && !bloc.isClosed) {
        bloc.add(CloudConnectStarted(providerId: providerId));
      }
      await _authenticate(providerId);
    } catch (error, stackTrace) {
      if (bloc.isClosed) return;
      bloc.add(
        CloudConnectFailed(
          providerId: providerId,
          error: error,
          stackTrace: stackTrace,
        ),
      );
      return;
    }
    if (bloc.isClosed) return;
    bloc.add(CloudConnectSucceeded(providerId: providerId));
  }

  Future<bool> _isLinkedToAnother(VaultBloc bloc, String providerId) async {
    if (bloc.state.activeProviderId == providerId) return false;
    final mapping = await databaseSyncRepository.getMapping(
      bloc.state.databasePath,
    );
    return mapping != null && mapping.providerId != providerId;
  }

  Future<void> _reconnect({
    required VaultBloc bloc,
    required String providerId,
    required CloudReconnectContinuation continuation,
    required bool Function() isOwnerActive,
    required String remoteFilesQuery,
  }) async {
    if (!isOwnerActive() || bloc.isClosed) {
      return;
    }

    try {
      await _authenticate(providerId);
    } catch (error, stackTrace) {
      if (!isOwnerActive() || bloc.isClosed) {
        return;
      }
      bloc.add(
        CloudReconnectFailed(
          providerId: providerId,
          error: error,
          stackTrace: stackTrace,
          remoteFiles:
              continuation == CloudReconnectContinuation.reloadRemoteFiles,
        ),
      );
      return;
    }

    if (!isOwnerActive() || bloc.isClosed) {
      return;
    }

    if (continuation == CloudReconnectContinuation.reloadRemoteFiles) {
      try {
        final files = await databaseSyncRepository.listRemoteFiles(
          providerId: providerId,
          query: remoteFilesQuery,
        );
        if (!isOwnerActive() || bloc.isClosed) {
          return;
        }
        bloc.add(
          CloudReconnectSucceeded(providerId: providerId, remoteFiles: files),
        );
      } catch (error, stackTrace) {
        if (!isOwnerActive() || bloc.isClosed) {
          return;
        }
        bloc.add(
          CloudReconnectFailed(
            providerId: providerId,
            error: error,
            stackTrace: stackTrace,
            remoteFiles: true,
            duringRemoteLoad: true,
          ),
        );
        return;
      }
      return;
    }

    bloc.add(CloudReconnectSucceeded(providerId: providerId));
    if (bloc.state.activeProviderId == providerId) {
      bloc.add(const BackgroundDriveSync());
    }
  }
}
