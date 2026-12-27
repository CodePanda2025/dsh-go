import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_remote/dsh_remote.dart' hide MemorySecretStore, SecretStore;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _ControlledSecrets extends MemorySecretStore {
  _ControlledSecrets([super.initial]);
  int relayReads = 0, relayWrites = 0, relayDeletes = 0;
  Future<void> Function(String)? afterRead;
  Future<void> Function(String, String)? beforeWrite;
  bool failAfterWrite = false;

  @override
  Future<String?> read(String key) async {
    final value = await super.read(key);
    if (key.startsWith('gateway.relayToken.')) {
      relayReads++;
      await afterRead?.call(key);
    }
    return value;
  }

  @override
  Future<void> write(String key, String value) async {
    final isRelay = key.startsWith('gateway.relayToken.');
    if (isRelay) {
      relayWrites++;
      await beforeWrite?.call(key, value);
    }
    await super.write(key, value);
    if (isRelay && failAfterWrite) throw StateError('synthetic storage acknowledgment failure');
  }

  @override
  Future<void> delete(String key) async {
    if (key.startsWith('gateway.relayToken.')) relayDeletes++;
    await super.delete(key);
  }
}

// Refuse one actual SharedPreferences platform acknowledgment. Its SDK cache
// is optimistic, so tests reset the cache before inspecting persisted values.
class _FaultPreferences extends InMemorySharedPreferencesStore {
  _FaultPreferences(super.data, this.refuseWrite) : super.withData();
  final int refuseWrite;
  int writes = 0;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.${ComputersController.prefsKey}' && ++writes == refuseWrite) return false;
    return super.setValue(type, key, value);
  }
}

Future<_FaultPreferences> _refusePreferenceWrite(int write) async {
  final previous = SharedPreferencesStorePlatform.instance;
  final store = _FaultPreferences(await previous.getAll(), write);
  SharedPreferences.resetStatic();
  SharedPreferencesStorePlatform.instance = store;
  addTearDown(() {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previous;
  });
  return store;
}

class _LocalSession implements GatewaySession {
  _LocalSession(String id)
    : host = GatewayHostInfo(
        name: 'Fixture',
        id: id,
        platform: 'linux',
        version: '2.1.0',
        token: 'fixture-session-marker',
      );
  @override
  final GatewayHostInfo host;
  final _done = Completer<void>();
  @override
  bool get closed => _done.isCompleted;
  @override
  Future<void> get done => _done.future;
  @override
  Stream<GatewayStream> get incoming => const Stream.empty();
  @override
  GatewayStream open(String service) => throw UnimplementedError('no network in this test');
  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }
}

class _LocalDialer extends GatewayDialer {
  _LocalDialer({required super.identity, required super.name, required super.platform, required this.handle});
  final Future<GatewaySession> Function(GatewayTarget target, String? pair) handle;
  @override
  Future<GatewaySession> dial(
    GatewayTarget target, {
    String? pair,
    void Function(String address)? onAddress,
    void Function(GatewayPath path)? onPath,
  }) => handle(target, pair);
}

const _oldRelay = 'https://old.invalid';
const _newRelay = 'https://new.invalid';
const _otherRelay = 'https://other.invalid';
const _oldLabel = 'fixture-old';
const _newLabel = 'fixture-new';

class _Fixture {
  _Fixture({bool pending = false, bool other = false}) {
    final record = PairedComputer(id: id, name: 'Fixture A', key: key, relay: _oldRelay, relayBindingPending: pending);
    otherId = gatewayKeyHash(otherKey);
    SharedPreferences.setMockInitialValues({
      ComputersController.prefsKey: jsonEncode([
        record.toJson(),
        if (other) PairedComputer(id: otherId, name: 'Fixture B', key: otherKey, relay: _otherRelay).toJson(),
      ]),
    });
    secrets = _ControlledSecrets({
      tokenKey: _oldLabel,
      if (other) ComputersController.relayTokenKey(otherId): 'fixture-other',
    });
    approved.add((key, _oldRelay, _oldLabel));
    if (other) approved.add((otherKey, _otherRelay, 'fixture-other'));
  }
  final key = X25519KeyPair.generate().publicKeyBase64Url;
  final otherKey = X25519KeyPair.generate().publicKeyBase64Url;
  String get id => gatewayKeyHash(key);
  String get tokenKey => ComputersController.relayTokenKey(id);
  late final String otherId;
  late final _ControlledSecrets secrets;
  final approved = <(String, String?, String?)>{};
  int calls = 0;
  Future<void> Function(bool)? holdMock;

  Future<({ProviderContainer container, ComputersController controller})> controller() async {
    final container = ProviderContainer(
      overrides: [
        secretStoreProvider.overrideWithValue(secrets),
        gatewayDeviceProvider.overrideWithValue((name: 'Fixture phone', platform: 'android')),
        gatewayDialerFactoryProvider.overrideWithValue(
          (identity, device) => _LocalDialer(
            identity: identity,
            name: device.name,
            platform: device.platform,
            handle: (target, pair) async {
              // Candidate-only defensive check: no unapproved target is even
              // accepted by this inert mock. Never opens a socket.
              expect(approved.contains((target.key, target.relay, target.relayToken)), isTrue);
              calls++;
              await holdMock?.call(pair != null);
              return _LocalSession(gatewayKeyHash(target.key));
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(computersProvider.notifier);
    await controller.ready;
    return (container: container, controller: controller);
  }

  Future<Map<String, Object?>> persisted() async {
    final raw = (await SharedPreferences.getInstance()).getString(ComputersController.prefsKey)!;
    expect(raw.contains(_oldLabel) || raw.contains(_newLabel), isFalse);
    return (jsonDecode(raw) as List).cast<Map<String, Object?>>().singleWhere((entry) => entry['key'] == key);
  }
}

final _pendingError = isA<GatewayException>().having((e) => e.code, 'reason', 'relay-settings-pending');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('legacy record has no pending marker; malformed pending marker is not silently accepted', () {
    final key = X25519KeyPair.generate().publicKeyBase64Url;
    final legacy = {'key': key, 'name': 'Fixture', 'relay': _oldRelay};
    expect(PairedComputer.fromJson(legacy)!.relayBindingPending, isFalse);
    expect(PairedComputer.fromJson(legacy)!.toJson().containsKey('relayBindingPending'), isFalse);
    for (final marker in [true, 'malformed', 0, null]) {
      expect(PairedComputer.fromJson({...legacy, 'relayBindingPending': marker})!.relayBindingPending, isTrue);
    }
  });

  test('pending is durable before a conditional write; unrelated healthy host is not blocked', () async {
    final f = _Fixture(other: true);
    final (:container, :controller) = await f.controller();
    final entered = Completer<void>();
    final release = Completer<void>();
    f.secrets.beforeWrite = (key, _) async {
      if (key == f.tokenKey) {
        entered.complete();
        await release.future;
      }
    };
    final update = controller.updateRelay(f.id, relay: _newRelay, relayToken: _newLabel);
    await entered.future;
    try {
      expect((await f.persisted())['relayBindingPending'], true);
      final pending = container.read(computersProvider).byId(f.id)!;
      expect(pending.relayBindingPending, isTrue);
      final reads = f.secrets.relayReads;
      await expectLater(controller.dial(pending), throwsA(_pendingError));
      expect(f.secrets.relayReads, reads);
      expect(f.calls, 0);
      final other = container.read(computersProvider).byId(f.otherId)!;
      await (await controller.dial(other)).close();
      expect(f.calls, 1);
    } finally {
      release.complete();
      await update;
    }
    final next = container.read(computersProvider).byId(f.id)!;
    expect(next.relayBindingPending, isFalse);
    expect(container.read(computersProvider).relayRevision(f.id), 1);
    expect((await f.persisted()).containsKey('relayBindingPending'), isFalse);
    expect(f.calls, 1); // no automatic dialing by the storage lane
    f.approved.add((f.key, _newRelay, _newLabel));
    await (await controller.dial(next)).close();
    expect(f.calls, 2);
  });

  test('uncertain credential acknowledgment stays pending after reload; blank edits never clear it', () async {
    final f = _Fixture();
    final (:controller, container: _) = await f.controller();
    f.secrets.failAfterWrite = true;
    await expectLater(controller.updateRelay(f.id, relay: _newRelay, relayToken: _newLabel), throwsStateError);
    f.secrets.failAfterWrite = false;
    expect((await f.persisted())['relayBindingPending'], true);
    SharedPreferences.resetStatic();
    final (container: restarted, controller: recovered) = await f.controller();
    final pending = restarted.read(computersProvider).byId(f.id)!;
    expect(pending.relayBindingPending, isTrue);
    final reads = f.secrets.relayReads;
    expect(await recovered.hasRelayToken(f.id), isFalse);
    await expectLater(recovered.dial(pending), throwsA(_pendingError));
    expect(f.secrets.relayReads, reads);
    final writes = f.secrets.relayWrites, deletes = f.secrets.relayDeletes;
    await expectLater(recovered.updateRelay(f.id, relay: _newRelay), throwsA(_pendingError));
    await expectLater(recovered.updateRelay(f.id, relay: _oldRelay), throwsA(_pendingError));
    await expectLater(
      recovered.pair(GatewayPairLink(key: f.key, secret: 'c2VjcmV0', name: 'Fixture A', relay: _newRelay)),
      throwsA(_pendingError),
    );
    expect(f.secrets.relayWrites, writes);
    expect(f.secrets.relayDeletes, deletes);
    expect(f.calls, 0);
    await recovered.updateRelay(f.id, clearToken: true);
    expect(restarted.read(computersProvider).byId(f.id)!.relayBindingPending, isFalse);
    f.approved.add((f.key, _newRelay, null));
    await (await recovered.dial(restarted.read(computersProvider).byId(f.id)!)).close();
    expect(f.calls, 1);
  });

  test('refused pending preference write never starts a credential mutation', () async {
    final f = _Fixture();
    final store = await _refusePreferenceWrite(1);
    final (:container, :controller) = await f.controller();
    await expectLater(controller.updateRelay(f.id, relay: _newRelay, relayToken: _newLabel), throwsStateError);
    expect(store.writes, 1);
    expect(f.secrets.relayWrites, 0);
    expect(f.secrets.relayDeletes, 0);
    expect(container.read(computersProvider).byId(f.id)!.relayBindingPending, isFalse);
    SharedPreferences.resetStatic();
    final saved = await f.persisted();
    expect(saved['relay'], _oldRelay);
    expect(saved.containsKey('relayBindingPending'), isFalse);
    final (container: restarted, controller: recovered) = await f.controller();
    await (await recovered.dial(restarted.read(computersProvider).byId(f.id)!)).close();
    expect(f.calls, 1);
  });

  test('refused final preference write reloads pending even after secure acknowledgment', () async {
    final f = _Fixture();
    final store = await _refusePreferenceWrite(2);
    final (:container, :controller) = await f.controller();
    await expectLater(controller.updateRelay(f.id, relay: _newRelay, relayToken: _newLabel), throwsStateError);
    expect(store.writes, 2);
    expect(f.secrets.relayWrites, 1);
    expect(f.secrets.relayDeletes, 0);
    expect(container.read(computersProvider).byId(f.id)!.relayBindingPending, isTrue);
    SharedPreferences.resetStatic();
    final saved = await f.persisted();
    expect(saved['relay'], _newRelay);
    expect(saved['relayBindingPending'], isTrue);
    final (container: restarted, controller: recovered) = await f.controller();
    final reads = f.secrets.relayReads;
    await expectLater(recovered.dial(restarted.read(computersProvider).byId(f.id)!), throwsA(_pendingError));
    expect(f.secrets.relayReads, reads);
    expect(f.calls, 0);
  });

  test('new explicit removal wins over a later completion of an older pairing', () async {
    final f = _Fixture();
    final (:container, :controller) = await f.controller();
    final entered = Completer<void>();
    final release = Completer<void>();
    f.approved.add((f.key, _oldRelay, _newLabel));
    f.holdMock = (pair) async {
      if (pair) {
        entered.complete();
        await release.future;
      }
    };
    final older = controller.pair(
      GatewayPairLink(key: f.key, secret: 'c2VjcmV0', name: 'Fixture A', relay: _oldRelay),
      relayToken: _newLabel,
    );
    final stale = expectLater(older, throwsA(isA<GatewayException>()));
    await entered.future;
    try {
      await controller.remove(f.id);
    } finally {
      release.complete();
    }
    await stale;
    expect(container.read(computersProvider).byId(f.id), isNull);
    expect(f.secrets.relayWrites, 0);
  });

  test('ordinary rename does not invalidate a matched local attempt waiting for storage', () async {
    final f = _Fixture();
    final (:container, :controller) = await f.controller();
    final entered = Completer<void>();
    final release = Completer<void>();
    f.secrets.afterRead = (key) async {
      if (key == f.tokenKey && !entered.isCompleted) {
        entered.complete();
        await release.future;
      }
    };
    final attempt = controller.dial(container.read(computersProvider).byId(f.id)!);
    await entered.future;
    try {
      await controller.rename(f.id, 'Renamed fixture');
    } finally {
      release.complete();
    }
    await (await attempt).close();
    expect(f.calls, 1);
    expect(container.read(computersProvider).relayRevision(f.id), 0);
  });
}
