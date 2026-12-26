import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/l10n/gen/app_localizations.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:dsh_app/ui/companion/companion_voice_page.dart';
import 'package:dsh_app/ui/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import '../support/test_fonts.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
const _marker = 'pendingVoiceBindings';
const _old = 'https://old-voice.invalid/v1';
const _new = 'https://new-voice.invalid/v1';
const _last = 'https://last-voice.invalid/v1';

class _Prefs extends InMemorySharedPreferencesStore {
  _Prefs(super.data) : super.withData();
  Future<bool> Function(String, Object, Future<bool> Function())? write;

  @override
  Future<bool> setValue(String type, String key, Object value) {
    Future<bool> commit() => super.setValue(type, key, value);
    return write?.call(key, value, commit) ?? commit();
  }
}

class _Fixture {
  _Fixture(this.shared, this.source) {
    keys = shared ? speechVoiceKeys : companionVoiceKeys;
    final initial = CompanionVoiceSettings(
      source: source,
      openaiBase: _old,
      openaiKey: 'fixture-old-key',
      customUrl: _old,
      customHeaders: 'X-Fixture: old',
    );
    prefs = _Prefs({'flutter.${keys.plain}': jsonEncode(initial.plain())});
    values = {keys.openaiKey: initial.openaiKey, keys.headers: initial.customHeaders, keys.presetKeys: '{}'};
    final prior = SharedPreferencesStorePlatform.instance;
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = prefs;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      final args = call.arguments as Map;
      final key = args['key'] as String?;
      if (call.method == 'read') {
        await readGate?.future;
        if (refuseReads) throw PlatformException(code: 'fixture_read_refusal');
        return values[key];
      }
      if (call.method == 'write') {
        writes++;
        writtenSlots.add(key!);
        final value = args['value'] as String;
        void commit() => values[key] = value;
        if (secureWrite != null) {
          await secureWrite!(key, value, commit);
        } else {
          commit();
        }
        return null;
      }
      throw StateError('unexpected synthetic storage method');
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_channel, null);
      SharedPreferencesStorePlatform.instance = prior;
      SharedPreferences.resetStatic();
    });
  }

  final bool shared;
  final CompanionVoiceSource source;
  late final VoiceSettingsKeys keys;
  late final _Prefs prefs;
  late final Map<String, String> values;
  int writes = 0;
  final writtenSlots = <String>[];
  bool refuseReads = false;
  Completer<void>? readGate;
  Future<void> Function(String, String, void Function())? secureWrite;
  String get plainKey => 'flutter.${keys.plain}';
  String get secretKey => source == CompanionVoiceSource.openai ? keys.openaiKey : keys.headers;
  String address(CompanionVoiceSettings s) => source == CompanionVoiceSource.openai ? s.openaiBase : s.customUrl;
  String credential(CompanionVoiceSettings s) => source == CompanionVoiceSource.openai ? s.openaiKey : s.customHeaders;
  String fixtureCredential(String label) =>
      source == CompanionVoiceSource.openai ? 'fixture-$label-key' : 'X-Fixture: $label';
  CompanionVoiceSettings pair(CompanionVoiceSettings s, String url, String label) =>
      source == CompanionVoiceSource.openai
      ? s.copyWith(openaiBase: url, openaiKey: fixtureCredential(label))
      : s.copyWith(customUrl: url, customHeaders: fixtureCredential(label));

  Future<Map<String, dynamic>> disk() async =>
      (jsonDecode((await prefs.getAll())[plainKey] as String) as Map<String, dynamic>);

  ProviderContainer container() {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    return c;
  }

  VoiceOutputSettingsController controller(ProviderContainer c) =>
      shared ? c.read(speechVoiceSettingsProvider.notifier) : c.read(companionVoiceSettingsProvider.notifier);

  Future<VoiceOutputSettingsController> reload() async {
    SharedPreferences.resetStatic();
    final c = container();
    final voice = controller(c);
    await voice.ready();
    return voice;
  }

  Future<void> pendingRecord() async {
    final record = await disk();
    expect(record[_marker], contains(source.name));
    // The marker contains source names, never fixture credentials.
    expect(record.toString(), isNot(contains(fixtureCredential('old'))));
    expect(record.toString(), isNot(contains(fixtureCredential('new'))));
  }

  Future<void> blocked(VoiceOutputSettingsController voice) async {
    final loaded = await voice.ready();
    expect(credential(loaded), isEmpty);
    expect(loaded.configured, isFalse);
    expect(voice.saveFailed.value, isTrue);
    var requests = 0;
    final client = MockClient((_) async {
      requests++;
      throw StateError('unexpected synthetic request');
    });
    addTearDown(client.close);
    await expectLater(fetchCompanionVoice(loaded, 'fixture text', client), throwsA(isA<CompanionVoiceError>()));
    expect(requests, 0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTestFonts);

  final variants = [
    (shared: false, source: CompanionVoiceSource.openai),
    (shared: true, source: CompanionVoiceSource.custom),
  ];
  for (final variant in variants) {
    final label = '${variant.source.name}, shared=${variant.shared}';
    test('failed destination write never starts a replacement secret write ($label)', () async {
      final f = _Fixture(variant.shared, variant.source);
      final voice = f.controller(f.container());
      final original = await voice.ready();
      f.prefs.write = (key, _, commit) async => key == f.plainKey ? false : commit();
      expect(await voice.update(f.pair(original, _new, 'new')), isFalse);
      expect(f.writes, 0);
      expect(f.values[f.secretKey], f.fixtureCredential('old'));
      final reloaded = await f.reload();
      final saved = await reloaded.ready();
      expect(f.address(saved), _old);
      expect(f.credential(saved), f.fixtureCredential('old'));
    });

    test('destination commit-then-error remains blocked with retained old synthetic credential ($label)', () async {
      final f = _Fixture(variant.shared, variant.source);
      final voice = f.controller(f.container());
      final original = await voice.ready();
      f.prefs.write = (key, _, commit) async {
        final ok = await commit();
        if (key == f.plainKey) throw StateError('fixture acknowledgment failure');
        return ok;
      };
      expect(await voice.update(f.pair(original, _new, 'new')), isFalse);
      expect(f.writes, 0);
      await f.pendingRecord();
      expect(f.values[f.secretKey], f.fixtureCredential('old'));
      await f.blocked(await f.reload());
    });

    test('secure refusal leaves recovery marker; blank retry never overwrites retained credential ($label)', () async {
      final f = _Fixture(variant.shared, variant.source);
      final voice = f.controller(f.container());
      final original = await voice.ready();
      f.secureWrite = (_, _, _) async => throw PlatformException(code: 'fixture_refusal');
      expect(await voice.update(f.pair(original, _new, 'new')), isFalse);
      await f.pendingRecord();
      final reloaded = await f.reload();
      await f.blocked(reloaded);
      final attempts = f.writes;
      f.secureWrite = null;
      expect(await reloaded.update(await reloaded.ready()), isFalse);
      expect(f.writes, attempts);
      expect(f.values[f.secretKey], f.fixtureCredential('old'));
      await f.pendingRecord();
      final otherValues = Map.of(f.values)..remove(f.secretKey);
      expect(await reloaded.update(f.pair(await reloaded.ready(), _new, 'reentered')), isTrue);
      expect(Map.of(f.values)..remove(f.secretKey), otherValues);
      expect((await f.disk()).containsKey(_marker), isFalse);
      final repaired = await (await f.reload()).ready();
      expect(f.address(repaired), _new);
      expect(f.credential(repaired), f.fixtureCredential('reentered'));
      expect(repaired.configured, isTrue);
    });

    test('secure commit-then-error cannot clear the pending binding ($label)', () async {
      final f = _Fixture(variant.shared, variant.source);
      final voice = f.controller(f.container());
      final original = await voice.ready();
      f.secureWrite = (_, _, commit) async {
        commit();
        throw PlatformException(code: 'fixture_ack_failure');
      };
      expect(await voice.update(f.pair(original, _new, 'new')), isFalse);
      expect(f.values[f.secretKey], f.fixtureCredential('new'));
      await f.pendingRecord();
      await f.blocked(await f.reload());
    });
  }

  test('failure to clear the marker after both writes leaves restart fail closed', () async {
    final f = _Fixture(true, CompanionVoiceSource.openai);
    final voice = f.controller(f.container());
    final original = await voice.ready();
    f.prefs.write = (key, value, commit) async {
      if (key == f.plainKey && !(jsonDecode(value as String) as Map).containsKey(_marker)) return false;
      return commit();
    };
    expect(await voice.update(f.pair(original, _new, 'new')), isFalse);
    expect(f.values[f.secretKey], f.fixtureCredential('new'));
    await f.pendingRecord();
    await f.blocked(await f.reload());
  });

  test('overlapping destinations keep the pending marker until the newest coherent save', () async {
    final f = _Fixture(true, CompanionVoiceSource.openai);
    final voice = f.controller(f.container());
    final original = await voice.ready();
    final entered = Completer<void>();
    final release = Completer<void>();
    final newestPlain = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    f.secureWrite = (key, value, commit) async {
      if (value == f.fixtureCredential('new')) {
        entered.complete();
        await release.future;
      }
      commit();
    };
    f.prefs.write = (key, value, commit) async {
      final result = await commit();
      if (key == f.plainKey && (jsonDecode(value as String) as Map)['openaiBase'] == _last && !newestPlain.isCompleted) {
        newestPlain.complete();
      }
      return result;
    };
    final first = voice.update(f.pair(original, _new, 'new'));
    await entered.future.timeout(const Duration(seconds: 4));
    final second = voice.update(f.pair(await voice.ready(), _last, 'last'));
    await newestPlain.future.timeout(const Duration(seconds: 4));
    await f.pendingRecord();
    await f.blocked(await f.reload());
    release.complete();
    await first;
    expect(await second, isTrue);
    expect((await f.disk()).containsKey(_marker), isFalse);
    final loaded = await (await f.reload()).ready();
    expect(f.address(loaded), _last);
    expect(f.credential(loaded), f.fixtureCredential('last'));
  });

  test('normal paired update returns to the legacy plain and secret format', () async {
    final f = _Fixture(false, CompanionVoiceSource.custom);
    final voice = f.controller(f.container());
    final original = await voice.ready();
    final next = f.pair(original, _new, 'new');
    expect(await voice.update(next), isTrue);
    expect(await f.disk(), next.plain());
    expect(f.values[f.secretKey], f.fixtureCredential('new'));
    final loaded = await (await f.reload()).ready();
    expect(f.address(loaded), _new);
    expect(f.credential(loaded), f.fixtureCredential('new'));
    expect(loaded.configured, isTrue);
  });

  test('an earlier secure read refusal is not evidence of an empty credential on destination edit', () async {
    final f = _Fixture(true, CompanionVoiceSource.custom);
    f.refuseReads = true;
    final voice = f.controller(f.container());
    final read = await voice.ready();
    expect(read.customHeaders, isEmpty);
    expect(await voice.update(read.copyWith(customUrl: _new)), isFalse);
    expect(f.writes, 0);
    await f.pendingRecord();
    f.refuseReads = false;
    expect(f.values[f.secretKey], f.fixtureCredential('old'));
    await f.blocked(await f.reload());
  });

  test('auth-free endpoint can recover marker by verifying stored absence without writing credentials', () async {
    final f = _Fixture(true, CompanionVoiceSource.custom);
    f.values.remove(f.secretKey); // only synthetic fixture data
    final record = await f.disk();
    record[_marker] = ['custom'];
    await f.prefs.setValue('String', f.plainKey, jsonEncode(record));
    final voice = f.controller(f.container());
    await voice.ready();
    await f.blocked(voice);
    expect(await voice.update(await voice.ready()), isTrue);
    expect(f.writes, 0);
    expect((await f.disk()).containsKey(_marker), isFalse);
    final loaded = await (await f.reload()).ready();
    expect(loaded.configured, isTrue);
    expect(loaded.customHeaders, isEmpty);
  });

  test('update before loaded state does not overwrite a retained credential from a stale snapshot', () async {
    final f = _Fixture(false, CompanionVoiceSource.openai);
    final gate = f.readGate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final voice = f.controller(f.container());
    final saving = voice.update(const CompanionVoiceSettings(source: CompanionVoiceSource.openai, openaiBase: _new));
    gate.complete();
    expect(await saving, isFalse);
    expect(f.writes, 0);
    final loaded = await (await f.reload()).ready();
    expect(loaded.openaiBase, _old);
    expect(loaded.openaiKey, f.fixtureCredential('old'));
  });

  test('unrelated fixed preset credential still writes when pending dynamic plain save fails', () async {
    final f = _Fixture(true, CompanionVoiceSource.openai);
    final record = await f.disk();
    record[_marker] = ['openai'];
    await f.prefs.setValue('String', f.plainKey, jsonEncode(record));
    final voice = f.controller(f.container());
    final read = await voice.ready();
    f.prefs.write = (key, _, commit) async => key == f.plainKey ? false : commit();
    expect(await voice.update(read.copyWith(presetKeys: {'mimo': 'fixture-preset'})), isFalse);
    expect(jsonDecode(f.values[f.keys.presetKeys]!), {'mimo': 'fixture-preset'});
    expect(f.values[f.secretKey], f.fixtureCredential('old'));
    expect(f.writes, 1);
    await f.pendingRecord();
  });

  test('malformed pending marker conservatively blocks both direct bindings', () async {
    final f = _Fixture(false, CompanionVoiceSource.openai);
    final record = await f.disk();
    record[_marker] = <String>[]; // valid records omit the marker when empty
    await f.prefs.setValue('String', f.plainKey, jsonEncode(record));
    final voice = f.controller(f.container());
    final loaded = await voice.ready();
    expect(loaded.openaiKey, isEmpty);
    expect(loaded.customHeaders, isEmpty);
    expect(loaded.configured, isFalse);
    expect(voice.saveFailed.value, isTrue);
    expect(f.writes, 0);
  });

  test('missing preferences cannot attach retained credentials to default destinations', () async {
    final f = _Fixture(false, CompanionVoiceSource.openai);
    await f.prefs.remove(f.plainKey); // synthetic disk only
    final voice = f.controller(f.container());
    final loaded = await voice.ready();
    expect(loaded.openaiKey, isEmpty);
    expect(loaded.customHeaders, isEmpty);
    expect(voice.saveFailed.value, isTrue);
    expect(f.writes, 0);
    expect(f.values[f.secretKey], f.fixtureCredential('old'));
  });

  testWidgets('reopened voice page warns on interrupted binding and blank retry preserves stored value', (
    tester,
  ) async {
    final f = _Fixture(true, CompanionVoiceSource.openai);
    await tester.runAsync(() async {
      final record = await f.disk();
      record[_marker] = ['openai'];
      await f.prefs.setValue('String', f.plainKey, jsonEncode(record));
    });
    final container = f.container();
    final voice = f.controller(container);
    await tester.runAsync(voice.ready);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildDarkTheme(),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh'),
          home: const CompanionVoicePage(shared: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('没能保存'), findsOneWidget);
    final attempts = f.writtenSlots.where((slot) => slot == f.secretKey).length;
    await tester.tap(find.text('没能保存'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
    expect(find.text('没能保存'), findsOneWidget);
    expect(f.writtenSlots.where((slot) => slot == f.secretKey), hasLength(attempts));
    expect(f.values[f.secretKey], f.fixtureCredential('old'));
    await tester.runAsync(f.pendingRecord);

    final unaffected = Map.of(f.values)..remove(f.secretKey);
    final writesBeforeEntry = f.writtenSlots.length;
    final field = find.byWidgetPredicate((widget) => widget is TextField && widget.obscureText);
    expect(field, findsOneWidget);
    await tester.ensureVisible(field);
    await tester.enterText(field, f.fixtureCredential('ui-reentered'));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
    expect(find.text('没能保存'), findsNothing);
    expect(f.values[f.secretKey], f.fixtureCredential('ui-reentered'));
    expect(Map.of(f.values)..remove(f.secretKey), unaffected);
    expect(f.writtenSlots.skip(writesBeforeEntry), [f.secretKey]);
    final persisted = await tester.runAsync(f.disk);
    expect(persisted!.containsKey(_marker), isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
