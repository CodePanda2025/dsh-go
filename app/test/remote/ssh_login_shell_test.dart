import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/remote/ssh/remote_shell.dart';
import 'package:flutter_test/flutter_test.dart';

Future<ProcessResult> _run(Directory home, String script) => Process.run(
  '/bin/sh',
  ['-c', loginShell(script)],
  environment: {
    'HOME': home.path,
    'SHELL': '/bin/sh',
    'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
    'LC_ALL': 'C',
  },
  includeParentEnvironment: false,
);

void main() {
  for (final managed in ['.dsh-app-remote', '.dsh-go/host', '.dsh-go/agents']) {
    test(
      'fallback login keeps existing $managed in its original HOME',
      skip: !File('/bin/sh').existsSync() ? 'needs /bin/sh' : false,
      () async {
        final home = Directory.systemTemp.createTempSync('dsh-fallback-home-');
        try {
          final next = Directory('${home.path}/next home')..createSync();
          final old = Directory('${home.path}/$managed')..createSync(recursive: true);
          final marker = File('${old.path}/existing')..writeAsStringSync('synthetic-original');
          File('${home.path}/.profile').writeAsStringSync('export HOME=${shQuote(next.path)}\n');
          final ran = await _run(home, r'printf executed > "$HOME/body"');
          expect(ran.exitCode, 65);
          expect(ran.stderr, contains(managedHomeConflict));
          expect(marker.readAsStringSync(), 'synthetic-original');
          expect(next.listSync(), isEmpty);
        } finally {
          home.deleteSync(recursive: true);
        }
      },
    );
  }

  test(
    'fallback login treats dangling managed link as old state',
    skip: !File('/bin/sh').existsSync() || Platform.isWindows ? 'needs a POSIX shell and symlink' : false,
    () async {
      final home = Directory.systemTemp.createTempSync('dsh-fallback-link-');
      try {
        final next = Directory('${home.path}/next home')..createSync();
        final old = Link('${home.path}/.dsh-app-remote')..createSync('${home.path}/absent');
        File('${home.path}/.profile').writeAsStringSync('export HOME=${shQuote(next.path)}\n');
        final ran = await _run(home, r'printf executed > "$HOME/body"');
        expect(ran.exitCode, 65);
        expect(ran.stderr, contains(managedHomeConflict));
        expect(old.existsSync(), isTrue);
        expect(next.listSync(), isEmpty);
      } finally {
        home.deleteSync(recursive: true);
      }
    },
  );

  test(
    'fallback login permits the same physical HOME through an alias',
    skip: !File('/bin/sh').existsSync() || Platform.isWindows ? 'needs a POSIX shell and symlink' : false,
    () async {
      final home = Directory.systemTemp.createTempSync('dsh-fallback-physical-');
      try {
        final real = Directory('${home.path}/real home')..createSync();
        Directory('${real.path}/.dsh-app-remote').createSync();
        final alias = Link('${home.path}/alias home')..createSync(real.path);
        File('${real.path}/.profile').writeAsStringSync('export HOME=${shQuote(alias.path)}\n');
        final ran = await _run(real, r'printf executed > "$HOME/body"');
        expect(ran.exitCode, 0, reason: '${ran.stderr}');
        expect(File('${real.path}/body').readAsStringSync(), 'executed');
        expect(ran.stderr, isNot(contains(managedHomeConflict)));
      } finally {
        home.deleteSync(recursive: true);
      }
    },
  );

  test(
    'recognized login profile PATH does not replace the POSIX interpreter selected before login',
    skip: !File('/bin/bash').existsSync() || !File('/bin/sh').existsSync() ? 'needs /bin/bash and /bin/sh' : false,
    () async {
      final home = Directory.systemTemp.createTempSync('dsh-login-interpreter-');
      try {
        final bin = Directory('${home.path}/profile-bin')..createSync();
        final fake = File('${bin.path}/sh')..writeAsStringSync('#!/bin/sh\nprintf fake-sh\nexit 99\n');
        final chmod = await Process.run('chmod', ['700', fake.path]);
        expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
        File('${home.path}/.bash_profile').writeAsStringSync('export PATH=${shQuote(bin.path)}:"\$PATH"\n');
        final ran = await Process.run(
          '/bin/bash',
          ['-c', loginShell(r'command -v sh; printf body-ran')],
          environment: {
            'HOME': home.path,
            'SHELL': '/bin/bash',
            'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
            'LC_ALL': 'C',
          },
          includeParentEnvironment: false,
        );
        expect(ran.exitCode, 0, reason: '${ran.stderr}');
        expect(ran.stdout, '${fake.path}\nbody-ran');
      } finally {
        home.deleteSync(recursive: true);
      }
    },
  );

  for (final shell in ['/bin/sh', '/bin/bash']) {
    test(
      'wire quotation and raw stdin survive genuine login shell $shell',
      skip: !File(shell).existsSync() ? 'needs $shell' : false,
      () async {
        final home = Directory.systemTemp.createTempSync('dsh-login-stdin-');
        try {
          const quoted = "a'b\\c!\n\t中文";
          final payload = [0, 255, 34, 39, 92, 10, ...utf8.encode('stdin中文')];
          final process = await Process.start(
            shell,
            ['-c', loginShell('printf %s ${shQuote(quoted)}; cat')],
            environment: {
              'HOME': home.path,
              'SHELL': shell,
              'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
              'LC_ALL': 'C',
            },
            includeParentEnvironment: false,
          );
          final output = process.stdout.expand((chunk) => chunk).toList();
          final error = process.stderr.transform(utf8.decoder).join();
          process.stdin.add(payload);
          await process.stdin.close();
          expect(await process.exitCode, 0, reason: await error);
          expect(await output, [...utf8.encode(quoted), ...payload]);
        } finally {
          home.deleteSync(recursive: true);
        }
      },
    );
  }
}
