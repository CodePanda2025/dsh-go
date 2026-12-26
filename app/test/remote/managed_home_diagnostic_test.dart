import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/ssh/remote_shell.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('managed-home control diagnostic is an exact line, independent of the login exit status', () {
    for (final status in <int?>[65, 0, 42, null]) {
      expect(
        isManagedHomeConflict(RemoteExecResult(status, '', 'profile\r\n$managedHomeConflict\r\n')),
        isTrue,
        reason: 'status: $status',
      );
    }
    for (final stderr in [
      'unrelated stderr',
      'prefix $managedHomeConflict',
      '$managedHomeConflict suffix',
      'x$managedHomeConflict',
    ]) {
      expect(isManagedHomeConflict(RemoteExecResult(65, '', stderr)), isFalse);
    }
  });

  for (final scenario in [
    (name: 'no trailing newline', noise: 'synthetic-profile-noise', exitOverride: null),
    (name: 'EXIT handler returns success', noise: 'synthetic-profile-noise\n', exitOverride: 0),
    (name: 'EXIT handler changes nonzero status', noise: 'synthetic-profile-noise\n', exitOverride: 42),
    (name: 'no newline and EXIT handler', noise: 'synthetic-profile-noise', exitOverride: 0),
  ]) {
    test(
      'login conflict stays classifiable and blocks the body: ${scenario.name}',
      skip: !File('/bin/bash').existsSync() ? 'needs /bin/bash' : false,
      () async {
        final root = Directory.systemTemp.createTempSync('dsh-home-guard-');
        try {
          final home = Directory('${root.path}/old home')..createSync();
          final next = Directory('${root.path}/new home')..createSync();
          final prior = Directory('${home.path}/.dsh-go/host')..createSync(recursive: true);
          final retained = File('${prior.path}/marker')..writeAsStringSync('retained');
          final bodyMarker = File('${root.path}/body-ran');
          File('${home.path}/.bash_profile').writeAsStringSync(
            [
              'printf %s ${shQuote(scenario.noise)} >&2',
              'export HOME=${shQuote(next.path)}',
              if (scenario.exitOverride != null)
                'trap ${shQuote('printf %s TRAP-FIRED >&2; exit ${scenario.exitOverride}')} EXIT',
            ].join('\n'),
          );
          final result = await Process.run(
            '/bin/bash',
            ['-c', loginShell("printf %s BODY-RAN > ${shQuote(bodyMarker.path)}")],
            environment: {
              'HOME': home.path,
              'SHELL': '/bin/bash',
              'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
              'LC_ALL': 'C',
              'XDG_CONFIG_HOME': '${home.path}/.config',
            },
            includeParentEnvironment: false,
          );
          final stderr = result.stderr as String;
          expect(result.exitCode, scenario.exitOverride ?? 65);
          expect(const LineSplitter().convert(stderr), contains(managedHomeConflict));
          expect(isManagedHomeConflict(RemoteExecResult(result.exitCode, result.stdout as String, stderr)), isTrue);
          expect(stderr, contains('synthetic-profile-noise'));
          if (scenario.exitOverride != null) expect(stderr, contains('TRAP-FIRED'));
          expect(bodyMarker.existsSync(), isFalse);
          expect(retained.readAsStringSync(), 'retained');
          expect(next.listSync(), isEmpty);
        } finally {
          root.deleteSync(recursive: true);
        }
      },
    );
  }
}
