import 'package:dsh_app/share_hosted/hosted_link.dart';
import 'package:dsh_app/share_hosted/hosted_links_state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

HostedLink _row(String id) => HostedLink(
  id: id,
  key: 'fixture-not-a-cryptographic-key',
  deleteToken: 'fixture-not-authorization',
  title: 'Synthetic local row',
  createdAt: DateTime.utc(2026, 10, 1),
  ttl: HostedTtl.forever,
  origin: 'https://fixture.invalid',
);

class _Store implements HostedLinkStore {
  _Store() : values = [_row('fixture-a')];
  List<HostedLink> values;
  bool refuseRead = false;
  int reads = 0;
  int writes = 0;
  @override
  Future<List<HostedLink>> load() async {
    reads++;
    if (refuseRead) throw StateError('fixture read unavailable');
    return List.of(values);
  }

  @override
  Future<void> save(List<HostedLink> rows) async {
    writes++;
    values = List.of(rows);
  }
}

ProviderContainer _open(_Store store) {
  final old = debugDefaultTargetPlatformOverride;
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = old);
  final container = ProviderContainer(
    overrides: [
      hostedLinkStoreProvider.overrideWithValue(store),
      // No service access is needed for either local readiness/retry fixture.
      hostedShareClientProvider.overrideWith((_) => throw StateError('fixture must stay local')),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('known loaded synthetic rows have accurate readiness and persistence status', () async {
    final store = _Store();
    final c = _open(store);
    final controller = c.read(hostedLinksProvider.notifier);
    await controller.ready;
    expect(c.read(hostedLinksProvider).loaded, isTrue);
    expect(c.read(hostedLinksProvider).storageError, isNull);
    expect(await controller.ensureLoaded(), isTrue);
    expect(controller.isPersisted('fixture-a'), isTrue);
    expect(store.reads, 1);
    expect(store.writes, 0);
  });

  test('explicit retry repeats refused local reads until healthy and never writes unknown data', () async {
    final store = _Store()..refuseRead = true;
    final c = _open(store);
    final controller = c.read(hostedLinksProvider.notifier);
    await controller.ready;
    expect(c.read(hostedLinksProvider).loaded, isFalse);
    expect(c.read(hostedLinksProvider).storageError, HostedStorageError.read);
    expect(await controller.retry(), isFalse);
    expect(store.reads, 2);
    expect(store.writes, 0);
    store.refuseRead = false;
    expect(await controller.retry(), isTrue);
    expect(store.reads, 3);
    expect(store.writes, 0);
    expect(c.read(hostedLinksProvider).loaded, isTrue);
    expect(c.read(hostedLinksProvider).storageError, isNull);
    expect(controller.isPersisted('fixture-a'), isTrue);
  });
}
