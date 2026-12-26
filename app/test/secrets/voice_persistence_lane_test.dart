import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/companion/companion_voice_source.dart';
import 'package:dsh_app/speech/speech_settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// All state in these fixtures is synthetic; no native storage or voice
/// connection is created. The real settings controller performs the writes.
class _Prefs extends InMemorySharedPreferencesStore {
  _Prefs() : super.empty();
  int onWrites = 0;
  Completer<void>? plainGate;
  Completer<void>? plainEntered;
  bool holdOnePlain = false;

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.speech_voice_enabled') onWrites++;
    if (key == 'flutter.speech_voice_v1' && holdOnePlain) {
      holdOnePlain = false;
      plainEntered?.complete();
      await plainGate?.future;
    }
    return super.setValue(type, key, value);
  }
}

class _Rig {
  _Rig() {
    SharedPreferences.setMockInitialValues({});
    final previous = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = prefs;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final key = args['key'] as String?;
      if (call.method == 'read') return values[key];
      if (call.method == 'write') {
        attempts++;
        if (holdOneSecure) {
          holdOneSecure = false;
          secureEntered?.complete();
          await secureGate?.future;
        }
        values[key!] = args['value'] as String;
        return null;
      }
      throw StateError('unexpected local fixture operation');
    });
    addTearDown(() {
      releaseAll();
      container.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = previous;
    });
  }

  static const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final prefs = _Prefs();
  final container = ProviderContainer();
  final values = <String, String>{};
  int attempts = 0;
  bool holdOneSecure = false;
  Completer<void>? secureGate;
  Completer<void>? secureEntered;

  VoiceOutputSettingsController get controller => container.read(speechVoiceSettingsProvider.notifier);

  void releaseAll() {
    if (secureGate case final g? when !g.isCompleted) g.complete();
    if (prefs.plainGate case final g? when !g.isCompleted) g.complete();
  }

  Future<Object?> voiceLabel() async {
    final data = (await prefs.getAll())['flutter.speech_voice_v1'];
    if (data is! String) return null;
    return (jsonDecode(data) as Map)['openaiVoice'];
  }
}

Future<void> settleFixture() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ordinary acknowledged edit has correct live and saved label and no false error', () async {
    final rig = _Rig();
    final initial = await rig.controller.ready();
    expect(rig.controller.saveFailed.value, isFalse);
    const label = 'fixture-label-one';
    final changed = initial.copyWith(openaiVoice: label);
    expect(await rig.controller.update(changed), isTrue);
    expect((await rig.controller.ready()).openaiVoice, label);
    expect(await rig.voiceLabel(), label);
    expect(rig.controller.saveFailed.value, isFalse);
    expect(rig.attempts, 0, reason: 'ordinary label edit is not a synthetic credential write');
  });

  test('affirmed ordinary boolean is not rewritten when an unrelated label is edited', () async {
    final rig = _Rig();
    final initial = await rig.controller.ready();
    final changed = initial.copyWith(on: !initial.on);
    expect(await rig.controller.update(changed), isTrue);
    expect(rig.prefs.onWrites, 1);
    expect(await rig.controller.update(changed.copyWith(openaiVoice: 'fixture-label')), isTrue);
    expect(rig.prefs.onWrites, 1);
    expect((await rig.prefs.getAll())['flutter.speech_voice_enabled'], changed.on);
    expect(rig.controller.saveFailed.value, isFalse);
  });

  test('ordinary preference lane advances while previous synthetic storage acknowledgement waits', () async {
    final rig = _Rig();
    final initial = await rig.controller.ready();
    rig.holdOneSecure = true;
    rig.secureGate = Completer<void>();
    rig.secureEntered = Completer<void>();
    Future<bool>? first;
    Future<bool>? second;
    try {
      final changed = initial.copyWith(openaiKey: 'fixture-only-marker', openaiVoice: 'fixture-first');
      first = rig.controller.update(changed);
      await settleFixture();
      expect(rig.secureEntered!.isCompleted, isTrue, reason: 'first mock storage write entered');
      second = rig.controller.update(changed.copyWith(openaiVoice: 'fixture-latest'));
      await settleFixture();
      expect(await rig.voiceLabel(), 'fixture-latest', reason: 'ordinary save is independent');
    } finally {
      rig.releaseAll();
      if (first != null) await first;
      if (second != null) await second;
    }
  });

  test('synthetic storage lane advances while ordinary preferences wait for acknowledgement', () async {
    final rig = _Rig();
    final initial = await rig.controller.ready();
    rig.prefs.holdOnePlain = true;
    rig.prefs.plainGate = Completer<void>();
    rig.prefs.plainEntered = Completer<void>();
    Future<bool>? saved;
    try {
      saved = rig.controller.update(initial.copyWith(openaiKey: 'fixture-only-marker', openaiVoice: 'fixture-wait'));
      await settleFixture();
      expect(rig.prefs.plainEntered!.isCompleted, isTrue);
      expect(rig.attempts, 1, reason: 'separate mock storage lane acknowledged independently');
    } finally {
      rig.releaseAll();
      if (saved != null) await saved;
    }
  });
}
