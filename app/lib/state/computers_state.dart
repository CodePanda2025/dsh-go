// The computers this device is paired with (docs/design/desktop.md): who they are and where they
// were last seen, kept on this device; its own key, kept in the secret store. A computer is
// known by its public key and nothing else.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/relay/webrtc_peer.dart';
import 'android_features.dart';
import 'hosts_state.dart';

@immutable
class PairedComputer {
  const PairedComputer({
    required this.id,
    required this.name,
    required this.key,
    this.addresses = const [],
    this.relay,
    this.relayBindingPending = false,
  });

  static PairedComputer? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'], key = json['key'], addresses = json['addresses'], rawRelay = json['relay'];
    if (name is! String || key is! String) return null;
    String? relay;
    if (rawRelay is String && rawRelay.trim().isNotEmpty) {
      try {
        relay = normalizeGatewayRelayUrl(rawRelay);
      } on ArgumentError {
        relay = null;
      }
    }
    try {
      return PairedComputer(
        id: gatewayKeyHash(key),
        name: name,
        key: key,
        addresses: [if (addresses is List) ...addresses.whereType<String>()],
        relay: relay,
        relayBindingPending: json.containsKey('relayBindingPending') && json['relayBindingPending'] != false,
      );
    } on FormatException {
      return null;
    }
  }

  /// [gatewayKeyHash] of [key]: what the app calls it, and what the network search asks for.
  final String id;
  final String name;

  /// Its X25519 public key, base64url.
  final String key;

  /// `ip:port`, the one that worked last first.
  final List<String> addresses;

  /// Optional canonical `http(s)://...` gateway relay URL for out-of-LAN fallback.
  final String? relay;

  /// A durable credential update is incomplete; do not open a retained link.
  /// Older records without this non-secret marker keep their original behavior.
  final bool relayBindingPending;

  PairedComputer copyWith({
    String? name,
    List<String>? addresses,
    String? relay,
    bool clearRelay = false,
    bool? relayBindingPending,
  }) =>
      PairedComputer(
        id: id,
        name: name ?? this.name,
        key: key,
        addresses: addresses ?? this.addresses,
        relay: clearRelay ? null : relay ?? this.relay,
        relayBindingPending: relayBindingPending ?? this.relayBindingPending,
      );

  GatewayTarget get target => GatewayTarget(key: key, addresses: addresses, relay: relay);

  Map<String, Object?> toJson() => {
    'name': name,
    'key': key,
    'addresses': addresses,
    if (relay != null && relay!.isNotEmpty) 'relay': relay,
    if (relayBindingPending) 'relayBindingPending': true,
  };
}

@immutable
class ComputersState {
  const ComputersState({this.computers = const [], this.loaded = false, this.relayRevisions = const {}});

  final List<PairedComputer> computers;
  final bool loaded;

  /// Monotonic per-computer revision bumped whenever its relay URL or token changes,
  /// so active links rebuild and dial with updated credentials.
  final Map<String, int> relayRevisions;

  int relayRevision(String id) => relayRevisions[id] ?? 0;

  PairedComputer? byId(String id) {
    for (final each in computers) {
      if (each.id == id) return each;
    }
    return null;
  }
}

/// This device as a computer knows it: tests give fixed values.
final gatewayDeviceProvider = Provider<({String name, String platform})>((ref) {
  String name;
  try {
    // A Mac's name for itself ends in `.local`.
    name = Platform.localHostname.replaceFirst(RegExp(r'\.local$', caseSensitive: false), '');
  } on Object {
    name = '';
  }
  return (name: name.isEmpty ? 'DSH Go' : name, platform: Platform.operatingSystem);
});

typedef GatewayDialerFactory = GatewayDialer Function(
  GatewayIdentity identity,
  ({String name, String platform}) device,
);

/// Builds the dialer; tests swap in one that reaches an in-process computer.
final gatewayDialerFactoryProvider = Provider<GatewayDialerFactory>((ref) {
  // flutter_webrtc has no HarmonyOS implementation: stay relay-only there.
  final peerConnector = ref.watch(webRtcAvailableProvider) ? flutterPeerConnector : null;
  return (identity, device) => GatewayDialer(
    identity: identity,
    name: device.name,
    platform: device.platform,
    peerConnector: peerConnector,
  );
});

class ComputersController extends Notifier<ComputersState> {
  static const prefsKey = 'paired_computers';
  static const _privateKey = 'gateway.private';
  static const _publicKey = 'gateway.public';
  static String relayTokenKey(String id) => 'gateway.relayToken.$id';

  Future<void>? _loadAttempt;
  Future<void> _writeQueue = Future.value();
  GatewayIdentity? _identity;
  final _bindingEpochs = <String, int>{};

  int _bindingEpoch(String id) => _bindingEpochs[id] ?? 0;
  int _beginBindingIntent(String id) => _bindingEpochs[id] = _bindingEpoch(id) + 1;

  bool _sameBinding(PairedComputer a, PairedComputer b) =>
      a.id == b.id && a.key == b.key && a.relay == b.relay && a.relayBindingPending == b.relayBindingPending;

  @override
  ComputersState build() {
    _loadAttempt = _load();
    return const ComputersState();
  }

  Future<void> get ready => _loadAttempt ??= _load();

  Future<void> _load() async {
    final owner = ref;
    var computers = const <PairedComputer>[];
    try {
      final raw = (await SharedPreferences.getInstance()).getString(prefsKey);
      final list = raw == null ? null : jsonDecode(raw);
      if (list is List) computers = list.map(PairedComputer.fromJson).whereType<PairedComputer>().toList();
    } catch (_) {
      // Nothing readable: as if none was paired.
    }
    if (owner.mounted) {
      state = ComputersState(computers: computers, loaded: true, relayRevisions: state.relayRevisions);
    }
  }

  Future<void> _persist(List<PairedComputer> computers, {Map<String, int>? relayRevisions}) async {
    final saved = await (await SharedPreferences.getInstance()).setString(
      prefsKey,
      jsonEncode([for (final each in computers) each.toJson()]),
    );
    if (!saved) throw StateError('could not save paired computers');
    if (ref.mounted) {
      state = ComputersState(
        computers: List.unmodifiable(computers),
        loaded: true,
        relayRevisions: Map.unmodifiable(relayRevisions ?? state.relayRevisions),
      );
    }
  }

  // The same storage lane owns the endpoint record and its credential edits.
  // Pairing handshakes and ordinary dials do not wait under this queue.
  Future<T> _enqueueWrite<T>(Future<T> Function() action) {
    final op = _writeQueue.then((_) => action());
    _writeQueue = op.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return op;
  }

  void _checkOwner() {
    if (!ref.mounted) throw const GatewayException('closed');
  }

  Future<void> _saveComputer(PairedComputer computer, {bool append = false, bool bump = false}) async {
    final next = [
      for (final each in state.computers)
        if (each.id != computer.id) each else if (!append) computer,
      if (append) computer,
    ];
    await _persist(
      next,
      relayRevisions: bump ? {
        ...state.relayRevisions,
        computer.id: state.relayRevision(computer.id) + 1,
      } : null,
    );
  }

  /// The pending marker reaches ordinary preferences before a credential is
  /// written or removed. A failed/uncertain save stays pending instead of
  /// reusing the retained credential for an unverified endpoint.
  Future<void> _commitRelay(
    PairedComputer next, {
    String? token,
    required bool clearToken,
    bool append = false,
    bool bump = true,
  }) async {
    await _saveComputer(next.copyWith(relayBindingPending: true), append: append);
    _checkOwner();
    final secrets = ref.read(secretStoreProvider);
    if (token != null) {
      await secrets.write(relayTokenKey(next.id), token);
    } else if (clearToken) {
      await secrets.delete(relayTokenKey(next.id));
    }
    _checkOwner();
    await _saveComputer(next.copyWith(relayBindingPending: false), bump: bump);
  }

  Future<void> _mutate(
    List<PairedComputer>? Function(List<PairedComputer> current) transform, {
    String? bumpRelayRevisionId,
    String? removeRelayRevisionId,
  }) {
    return _enqueueWrite(() async {
      await ready;
      if (!ref.mounted) return;
      final next = transform(state.computers);
      if (next == null) return;
      Map<String, int>? nextRevisions;
      if (bumpRelayRevisionId != null) {
        nextRevisions = {
          ...state.relayRevisions,
          bumpRelayRevisionId: (state.relayRevisions[bumpRelayRevisionId] ?? 0) + 1,
        };
      } else if (removeRelayRevisionId != null && state.relayRevisions.containsKey(removeRelayRevisionId)) {
        nextRevisions = Map<String, int>.of(state.relayRevisions)..remove(removeRelayRevisionId);
      }
      await _persist(next, relayRevisions: nextRevisions);
    });
  }

  /// This device's key; made the first time it is asked for.
  Future<GatewayIdentity> identity() async {
    if (_identity case final known?) return known;
    final secrets = ref.read(secretStoreProvider);
    final private = await secrets.read(_privateKey), public = await secrets.read(_publicKey);
    final GatewayIdentity identity;
    if (private != null && public != null) {
      identity = GatewayIdentity(privateKey: private, publicKey: public);
    } else {
      identity = GatewayIdentity.generate();
      await secrets.write(_privateKey, identity.privateKey);
      await secrets.write(_publicKey, identity.publicKey);
    }
    return _identity = identity;
  }

  Future<GatewayDialer> _dialer() async =>
      ref.read(gatewayDialerFactoryProvider)(await identity(), ref.read(gatewayDeviceProvider));

  /// Pairs with the computer [link] came from and keeps it. Throws [GatewayException].
  Future<PairedComputer> pair(GatewayPairLink link, {String? relayToken}) async {
    final id = gatewayKeyHash(link.key);
    final intent = _beginBindingIntent(id);
    void checkIntent() {
      _checkOwner();
      if (_bindingEpoch(id) != intent) throw const GatewayException('unreachable', 'paired settings changed');
    }
    await ready;
    checkIntent();
    final trimmedToken = relayToken?.trim();
    final effectiveToken = trimmedToken != null && trimmedToken.isNotEmpty ? trimmedToken : null;
    if (state.byId(id)?.relayBindingPending == true && link.relay != null && effectiveToken == null) {
      throw const GatewayException('relay-settings-pending');
    }
    final dialer = await _dialer();
    checkIntent();
    String? used;
    final session = await dialer.dial(
      GatewayTarget(key: link.key, addresses: link.addresses, relay: link.relay, relayToken: effectiveToken),
      pair: link.secret,
      onAddress: (address) => used = address,
    );
    final name = session.host.name.isNotEmpty ? session.host.name : link.name;
    await session.close();
    return _enqueueWrite(() async {
      await ready;
      checkIntent();
      final previous = state.byId(id);
      final computer = PairedComputer(
        id: id,
        name: name.isEmpty ? (used ?? link.relay ?? id) : name,
        key: link.key,
        addresses: [
          ?used,
          for (final each in link.addresses)
            if (each != used) each,
        ],
        relay: link.relay,
      );
      final replace = link.relay != null && effectiveToken != null;
      final clear = link.relay == null || (previous?.relay != null && previous!.relay != link.relay);
      if (previous?.relayBindingPending == true && link.relay != null && !replace) {
        throw const GatewayException('relay-settings-pending');
      }
      // Re-pairing the same known relay with its already saved token only
      // updates host metadata. Unknown/unreadable values still use the marker.
      if (replace && previous != null && !previous.relayBindingPending && previous.relay == computer.relay) {
        var same = false;
        try {
          same = await ref.read(secretStoreProvider).read(relayTokenKey(id)) == effectiveToken;
        } on Object {
          // An explicit replacement can repair a refused read.
        }
        _checkOwner();
        if (same) {
          await _saveComputer(computer, append: true);
          return state.byId(id) ?? computer;
        }
      }
      if (replace || clear) {
        await _commitRelay(
          computer,
          token: replace ? effectiveToken : null,
          clearToken: clear,
          append: true,
          bump: previous != null,
        );
      } else {
        if (previous?.relayBindingPending == true) throw const GatewayException('relay-settings-pending');
        // A new record (or a record which previously had no relay) cannot
        // establish ownership of a leftover token. Never guess or clear it.
        if (previous?.relay == null) {
          var knownEmpty = false;
          try {
            final old = await ref.read(secretStoreProvider).read(relayTokenKey(id));
            knownEmpty = old == null || old.isEmpty;
          } on Object {
            // An unreadable slot is not proof of absence.
          }
          _checkOwner();
          if (!knownEmpty) {
            await _saveComputer(computer.copyWith(relayBindingPending: true), append: true);
            throw const GatewayException('relay-settings-pending');
          }
        }
        await _saveComputer(computer, append: true, bump: previous != null && previous.relay != computer.relay);
      }
      return state.byId(id) ?? computer;
    });
  }

  /// A session with [computer]; the address that worked goes first the next time.
  Future<GatewaySession> dial(PairedComputer computer) async {
    final epoch = _bindingEpoch(computer.id);
    await ready;
    _checkOwner();
    final current = state.byId(computer.id);
    if (current == null) throw const GatewayException('unknown');
    if (current.relayBindingPending) throw const GatewayException('relay-settings-pending');
    if (!_sameBinding(current, computer)) throw const GatewayException('unreachable', 'paired settings changed');
    final revision = state.relayRevision(computer.id);
    void checkBinding() {
      _checkOwner();
      final latest = state.byId(computer.id);
      if (latest?.relayBindingPending == true) throw const GatewayException('relay-settings-pending');
      if (latest == null || !_sameBinding(latest, current) || state.relayRevision(computer.id) != revision || _bindingEpoch(computer.id) != epoch) {
        throw const GatewayException('unreachable', 'paired settings changed');
      }
    }

    checkBinding();
    final savedToken = current.relay == null
        ? null
        : await ref.read(secretStoreProvider).read(relayTokenKey(current.id));
    checkBinding();
    final relayToken = savedToken != null && savedToken.isNotEmpty ? savedToken : null;
    final dialer = await _dialer();
    // No asynchronous gap between this check and submitting the matched
    // endpoint and credential to the dialer.
    checkBinding();
    String? used;
    final session = await dialer.dial(
      GatewayTarget(key: current.key, addresses: current.addresses, relay: current.relay, relayToken: relayToken),
      onAddress: (address) => used = address,
    );
    try {
      checkBinding();
    } catch (_) {
      try {
        await session.close();
      } on Object {
        // The stale binding is the reason this result cannot be adopted.
      }
      rethrow;
    }
    if (used != null && ref.mounted) _seenAt(current.id, used!).ignore();
    return session;
  }

  /// Attempts an encrypted in-band WebRTC P2P upgrade for an active relay [session] with [computer].
  /// Returns `null` when WebRTC is unavailable or negotiation fails, leaving [session] untouched.
  Future<GatewaySession?> upgradeToP2p(PairedComputer computer, GatewaySession session) async =>
      (await _dialer()).tryUpgradeToP2p(session, hostKey: computer.key);

  Future<void> _seenAt(String id, String address) => _mutate((computers) {
    final computer = computers.where((each) => each.id == id).firstOrNull;
    if (computer == null || computer.addresses.firstOrNull == address) return null;
    return [
      for (final each in computers)
        if (each.id == id) each.copyWith(addresses: [address, ...each.addresses.where((a) => a != address)]) else each,
    ];
  });

  Future<bool> hasRelayToken(String id) async {
    await ready;
    if (!ref.mounted) return false;
    final computer = state.byId(id);
    if (computer == null || computer.relay == null || computer.relayBindingPending) return false;
    final epoch = _bindingEpoch(id);
    final token = await ref.read(secretStoreProvider).read(relayTokenKey(id));
    if (!ref.mounted) return false;
    final latest = state.byId(id);
    return latest != null && _sameBinding(computer, latest) && _bindingEpoch(id) == epoch && token != null && token.isNotEmpty;
  }

  /// Updates a paired computer's self-hosted relay URL and/or auth token.
  ///
  /// Throws [ArgumentError] when a non-empty [relay] URL is invalid. Clearing
  /// the relay or changing to another URL without a new [relayToken] deletes
  /// any previously saved token so credentials are never sent to a different server.
  Future<void> updateRelay(
    String id, {
    String? relay,
    bool clearRelay = false,
    String? relayToken,
    bool clearToken = false,
  }) async {
    String? normalized;
    if (!clearRelay && relay != null) {
      final trimmed = relay.trim();
      if (trimmed.isNotEmpty) normalized = normalizeGatewayRelayUrl(trimmed);
    }
    final observed = state.byId(id);
    final requestedRelay = clearRelay ? null : (normalized ?? observed?.relay);
    final suppliedToken = relayToken?.trim().isNotEmpty == true;
    final reserved = suppliedToken ||
        clearToken ||
        requestedRelay != observed?.relay ||
        (observed?.relayBindingPending == true && requestedRelay == null);
    if (reserved) _beginBindingIntent(id);
    return _enqueueWrite(() async {
      await ready;
      if (!ref.mounted) return;
      final existing = state.byId(id);
      if (existing == null) return;

      final nextRelay = clearRelay ? null : (normalized ?? existing.relay);
      final relayChanged = nextRelay != existing.relay;
      final trimmedToken = relayToken?.trim();
      final newToken = trimmedToken != null && trimmedToken.isNotEmpty && nextRelay != null ? trimmedToken : null;
      final clear = clearRelay || nextRelay == null || clearToken || relayChanged;
      if (existing.relayBindingPending && newToken == null && !clearToken && !clearRelay) {
        throw const GatewayException('relay-settings-pending');
      }
      if (newToken == null && !clear) {
        if (existing.relayBindingPending) throw const GatewayException('relay-settings-pending');
        return;
      }

      // Saving an unchanged empty relay (for example, renaming a LAN host)
      // is not a new credential mutation. Only explicit recovery/changes
      // need to invalidate the current connection.
      if (newToken == null && !relayChanged && !clearToken && !existing.relayBindingPending && nextRelay == null) return;

      if (newToken == null && !relayChanged && !existing.relayBindingPending && clearToken) {
        var alreadyEmpty = false;
        try {
          final previous = await ref.read(secretStoreProvider).read(relayTokenKey(id));
          alreadyEmpty = previous == null || previous.isEmpty;
        } on Object {
          // An explicit clear can repair a refused read.
        }
        _checkOwner();
        if (alreadyEmpty) return;
      }

      if (!reserved) _beginBindingIntent(id);
      await _commitRelay(
        existing.copyWith(relay: nextRelay, clearRelay: nextRelay == null),
        token: newToken,
        clearToken: clear,
      );
    });
  }

  Future<void> rename(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    await _mutate(
      (computers) => [
        for (final each in computers)
          if (each.id == id) each.copyWith(name: trimmed) else each,
      ],
    );
  }

  Future<void> remove(String id) {
    _beginBindingIntent(id);
    return _enqueueWrite(() async {
      await ready;
    if (!ref.mounted) return;
    final revisions = Map<String, int>.of(state.relayRevisions)..remove(id);
    await _persist(
      [...state.computers.where((each) => each.id != id)],
      relayRevisions: revisions,
    );
    _checkOwner();
    await ref.read(secretStoreProvider).delete(relayTokenKey(id));
    if (ref.mounted) {
      unawaited(ref.read(activeHostProvider.notifier).forget((host) => host == HostRef.computer(id)));
    }
    });
  }

}

final computersProvider = NotifierProvider<ComputersController, ComputersState>(ComputersController.new);
