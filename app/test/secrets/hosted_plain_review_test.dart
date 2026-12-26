// Controller tests with ordinary in-memory fixtures only. No real keychain,
// cryptography, network endpoint, or provider account is accessed.
import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_app/share_hosted/hosted_client.dart';
import 'package:dsh_app/share_hosted/hosted_link.dart';
import 'package:dsh_app/share_hosted/hosted_links_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

HostedLink _fixture(String id) => HostedLink(
  id: id,
  key: 'fixture-only',
  deleteToken: 'fixture-only',
  title: 'fixture $id',
  createdAt: DateTime.utc(2026, 10, 1),
  ttl: HostedTtl.forever,
  origin: 'https://fixture.invalid',
);

final _old = _fixture('M000000099');
final _created = _fixture('M000000001');

class _Store implements HostedLinkStore {
  List<HostedLink> saved = [_old];
  final snapshots = <List<String>>[];
  Future<void> Function(int, List<HostedLink>)? saving;

  @override
  Future<List<HostedLink>> load() async => List.of(saved);

  @override
  Future<void> save(List<HostedLink> links) async {
    final snapshot = List<HostedLink>.of(links);
    snapshots.add(snapshot.map((link) => link.id).toList());
    await saving?.call(snapshots.length, snapshot);
    saved = snapshot;
  }
}

/// Pure fake service: only returns a fixture object and a controlled ordinary
/// operation result; there is no HTTP client.
class _Client implements HostedShareClient {
  int uploads = 0;
  int deletes = 0;
  final uploadEntered = Completer<void>();
  Completer<void>? uploadGate;
  Future<void> Function()? deleting;

  @override
  Future<HostedLink> upload(Uint8List file, HostedTtl ttl, {String? title}) async {
    uploads++;
    uploadEntered.complete();
    await uploadGate?.future;
    return _created;
  }

  @override
  Future<void> delete(HostedLink link) async {
    expect(link.id, _created.id);
    deletes++;
    await deleting?.call();
  }

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ProviderContainer _rig(_Store store, _Client client) => ProviderContainer(
  overrides: [
    operatingSystemProvider.overrideWithValue('android'),
    hostedLinkStoreProvider.overrideWithValue(store),
    hostedShareClientProvider.overrideWithValue(client),
  ],
);

Matcher _saveFailure({required bool createdUnsaved}) => isA<HostedStorageException>()
    .having((error) => error.kind, 'kind', HostedStorageError.save)
    .having((error) => error.createdUnsaved, 'createdUnsaved', createdUnsaved);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('an older successful snapshot cannot hide an unsaved rollback warning', () async {
    final store = _Store();
    final client = _Client();
    final rollbackEntered = Completer<void>(), allowRollbackFailure = Completer<void>();
    final oldSaveEntered = Completer<void>(), allowOldSave = Completer<void>();
    client.deleting = () async {
      rollbackEntered.complete();
      await allowRollbackFailure.future;
      throw const HostedShareException(HostedShareError.unavailable);
    };
    store.saving = (attempt, _) async {
      if (attempt == 2) throw StateError('fixture staged write refusal');
      if (attempt == 3) {
        oldSaveEntered.complete();
        await allowOldSave.future;
      }
    };
    final container = _rig(store, client);
    addTearDown(container.dispose);
    final links = container.read(hostedLinksProvider.notifier);
    await links.ready;
    final failed = expectLater(
      links.publish(Uint8List(1), title: 'fixture'),
      throwsA(_saveFailure(createdUnsaved: true)),
    );
    try {
      await rollbackEntered.future.timeout(const Duration(seconds: 5));
      final olderSave = links.retry();
      await oldSaveEntered.future.timeout(const Duration(seconds: 5));
      expect(store.snapshots.last, [_old.id]);
      allowRollbackFailure.complete();
      await failed;
      expect(container.read(hostedLinksProvider).visible.map((link) => link.id), [_created.id, _old.id]);
      expect(container.read(hostedLinksProvider).storageError, HostedStorageError.save);
      expect(links.isPersisted(_created.id), isFalse);
      allowOldSave.complete();
      expect(await olderSave, isTrue, reason: 'the older snapshot itself did save successfully');
      expect(store.saved.map((link) => link.id), [_old.id]);
      expect(links.isPersisted(_created.id), isFalse);
      expect(container.read(hostedLinksProvider).storageError, HostedStorageError.save);
      expect(await links.retry(), isTrue);
      expect(store.saved.map((link) => link.id), [_created.id, _old.id]);
      expect(links.isPersisted(_created.id), isTrue);
      expect(container.read(hostedLinksProvider).storageError, isNull);
      expect(client.uploads, 1);
      expect(client.deletes, 1);
    } finally {
      if (!allowOldSave.isCompleted) allowOldSave.complete();
      if (!allowRollbackFailure.isCompleted) allowRollbackFailure.complete();
    }
  });

  for (final persistent in [false, true]) {
    test('revoked local cleanup retries once only (persistent failure: $persistent)', () async {
      final store = _Store();
      final client = _Client();
      store.saving = (attempt, snapshot) async {
        if (attempt == 2) {
          // An uncertain local save may have landed before returning failure.
          store.saved = List.of(snapshot);
          throw StateError('fixture write result unavailable');
        }
        if (attempt == 3 || (persistent && attempt == 4)) {
          throw StateError('fixture cleanup write refused');
        }
      };
      final container = _rig(store, client);
      addTearDown(container.dispose);
      final links = container.read(hostedLinksProvider.notifier);
      await links.ready;
      await expectLater(links.publish(Uint8List(1), title: 'fixture'), throwsA(_saveFailure(createdUnsaved: false)));
      expect(store.snapshots, [
        [_old.id],
        [_created.id, _old.id],
        [_old.id],
        [_old.id],
      ]);
      expect(client.uploads, 1);
      expect(client.deletes, 1);
      expect(container.read(hostedLinksProvider).visible.map((link) => link.id), [_old.id]);
      if (persistent) {
        expect(container.read(hostedLinksProvider).storageError, HostedStorageError.save);
        expect(store.saved.map((link) => link.id), [_created.id, _old.id]);
        store.saving = null;
        expect(await links.retry(), isTrue);
        expect(client.uploads, 1);
        expect(client.deletes, 1);
        expect(store.snapshots, hasLength(5));
      }
      expect(store.saved.map((link) => link.id), [_old.id]);
      expect(container.read(hostedLinksProvider).storageError, isNull);
    });
  }

  for (final rollbackFails in [false, true]) {
    test('disposed controller returns honest cleanup outcome (rollback failure: $rollbackFails)', () async {
      final store = _Store();
      final client = _Client()..uploadGate = Completer<void>();
      if (rollbackFails) {
        client.deleting = () async => throw const HostedShareException(HostedShareError.unavailable);
      }
      final container = _rig(store, client);
      final links = container.read(hostedLinksProvider.notifier);
      await links.ready;
      final failed = expectLater(
        links.publish(Uint8List(1), title: 'fixture'),
        throwsA(_saveFailure(createdUnsaved: rollbackFails)),
      );
      await client.uploadEntered.future.timeout(const Duration(seconds: 5));
      container.dispose();
      client.uploadGate!.complete();
      await failed.timeout(const Duration(seconds: 5));
      expect(store.snapshots, [
        [_old.id],
      ]);
      expect(store.saved.map((link) => link.id), [_old.id]);
      expect(client.uploads, 1);
      expect(client.deletes, 1);
    });
  }
}
