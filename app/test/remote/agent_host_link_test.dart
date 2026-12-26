// The agent host on a computer, for real: the app's scripts run in this
// machine's own shell with a home of their own, its Node runs the host, and
// the "SSH" tunnel is a plain socket.

@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_app/remote/ssh/agent_host_link.dart';
import 'package:dsh_app/remote/ssh/agent_host_package.dart';
import 'package:dsh_app/remote/ssh/windows_shell.dart';
import 'package:dsh_app/remote/ssh/ssh_transport.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/agent_host_sources.dart';
import 'support/local_computer.dart';

// Ensure the regression fixture never uploads even if the root guard fails.
class _NoUploadComputer extends LocalComputer {
  _NoUploadComputer(super.home, {super.path, super.extraEnvironment});

  @override
  Future<SshExecChannel> execute(String command, {Duration timeout = const Duration(seconds: 30)}) async {
    fail('invalid root must stop before opening the upload channel');
  }
}

class _CachedArchivePackage extends AgentHostPackage {
  _CachedArchivePackage({required super.id, required super.files});

  Uint8List? _archive;
  @override
  Uint8List archive() => _archive ??= super.archive();
}

void main() {
  final skip = missingForAgentHost();

  group('on a computer', () {
    late Directory home;
    late LocalComputer computer;
    late AgentHostLink link;
    final package = AgentHostPackage(id: '2.0.0+5', files: agentHostSources());

    setUp(() {
      home = Directory.systemTemp.createTempSync("agent host's ");
      computer = LocalComputer(home);
      link = AgentHostLink(() async => computer);
    });
    tearDown(() async {
      if ((await link.find()).service != null) await link.stop();
      await link.close();
      await computer.discard();
    });

    test('installed, started, found again by another phone, stopped and removed', () async {
      var seen = await link.find();
      expect([seen.installed, seen.service], [null, null]);

      await link.install(package);
      seen = await link.find();
      expect([seen.installed?.id, seen.installed?.hash, seen.service], ['2.0.0+5', package.hash, null]);
      expect(home.listSync(recursive: true).where((f) => f.path.contains('incoming')), isEmpty);

      expect((await link.start(package.hash)).build, package.hash);
      final channel = AgentChannel(() => link.connection!.connectWebSocket(agentBackendsChannelPath));
      expect((await channel.settings()).maxLive, greaterThan(0));
      await channel.dispose();

      final other = AgentHostLink(() async => computer);
      final scripts = computer.scripts;
      expect((await other.find()).service?.build, package.hash);
      expect(computer.scripts, scripts + 1);
      await other.close();

      await link.stop();
      expect((await link.find()).service, isNull);
      await link.uninstall(package.hash);
      expect((await link.find()).installed, isNull);
      expect(Directory('${home.path}/.dsh-go/agents').existsSync(), isTrue);
    });

    test('a newer app replaces the running version, which keeps its address', () async {
      await link.install(package);
      await link.start(package.hash);
      final before = link.connection!;
      final next = AgentHostPackage(
        id: '2.0.1+6',
        files: {...package.files, 'lib/note.js': ascii.encode('// newer\n')},
      );
      await link.install(next);
      for (var i = 0; ; i++) {
        try {
          if ((await before.agentHostService()).build == next.hash) break;
        } on DshException {
          // Changing over.
        }
        if (i == 100) fail('the new version did not take over');
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      await link.find();
    });

    test('a host that cannot start says why', () async {
      final broken = {...package.files, 'lib/server.js': utf8.encode('${utf8.decode(package.files['lib/server.js']!)}\nthrow new Error("broken here");\n')};
      await expectLater(
        link.install(AgentHostPackage(id: '2.0.0+5', files: broken)),
        throwsA(isA<AgentHostException>().having((e) => e.detail, 'detail', contains('broken here'))),
      );
      expect((await link.find()).installed, isNull);
    });

    test('no Node on the computer', () async {
      // The shell's own tools, and nothing that has Node.
      final without = AgentHostLink(() async => LocalComputer(home, path: Platform.isWindows ? r'D:\Tools\Git\usr\bin' : '/nowhere'));
      await expectLater(
        without.install(package),
        throwsA(isA<AgentHostException>().having((e) => e.kind, 'kind', AgentHostFailure.noNode)),
      );
      expect(Directory('${home.path}/.dsh-go').existsSync(), isFalse);
      await without.close();
    }, skip: Platform.isWindows ? null : 'Node may be in /usr/bin, which is looked at by name');
  }, skip: skip);

  group('POSIX archive upload receipts', () {
    final random = Random(13);
    final package = _CachedArchivePackage(
      id: '2.0.0+5',
      files: {
        'bin/dsh-go-agents.js': utf8.encode('process.exit(0);'),
        'payload.bin': Uint8List.fromList(List.generate(100000, (_) => random.nextInt(256))),
      },
    );

    for (final maskStatus in [false, true]) {
      test('a login profile consuming stdin stops before extraction (mask status: $maskStatus)', () async {
        final home = Directory.systemTemp.createTempSync('agent-upload-truncated-');
        final computer = LocalComputer(home, accountShell: '/bin/bash');
        final link = AgentHostLink(() async => computer);
        try {
          File('${home.path}/.bash_profile').writeAsStringSync(
            "${maskStatus ? "trap 'exit 0' EXIT\n" : ''}"
            "printf 'fixture-only-private-output' >&2\n"
            'dd bs=1 count=1 of=/dev/null 2>/dev/null\n',
          );
          await expectLater(
            link.install(package),
            throwsA(
              isA<AgentHostException>()
                  .having((error) => error.kind, 'kind', AgentHostFailure.failed)
                  .having((error) => error.detail, 'detail', 'upload: archive byte count mismatch'),
            ),
          );
          expect(computer.scripts, 1, reason: 'the extraction command must not run');
          final archive = Directory('${home.path}/.dsh-go').listSync().single as File;
          expect(archive.lengthSync(), package.archive().length - 1);
        } finally {
          await link.close();
          await computer.discard();
        }
      });
    }

    test('complete bytes survive login and permit the separate extraction step', () async {
      final home = Directory.systemTemp.createTempSync('agent-upload-complete-');
      final computer = LocalComputer(home, accountShell: '/bin/bash');
      final link = AgentHostLink(() async => computer);
      try {
        File('${home.path}/.bash_profile').writeAsStringSync(
          "head -c 131072 /dev/zero; printf 'fixture-only-output'; printf 'fixture-only-error' >&2; trap 'exit 0' EXIT\n",
        );
        await link.install(package);
        expect(computer.scripts, 2);
        final root = Directory('${home.path}/.dsh-go');
        final archive = root.listSync().whereType<File>().single;
        expect(archive.lengthSync(), package.archive().length);
        final extracted = root.listSync().whereType<Directory>().single;
        expect(File('${extracted.path}/payload.bin').readAsBytesSync(), package.files['payload.bin']);
      } finally {
        await link.close();
        await computer.discard();
      }
    });

    test('a drive-like raw POSIX HOME is refused before opening an upload', () async {
      final home = Directory.systemTemp.createTempSync('agent-upload-posix-home-');
      final computer = _NoUploadComputer(home, extraEnvironment: {'HOME': 'C:/fixture-home', 'USERPROFILE': ''});
      final link = AgentHostLink(() async => computer);
      try {
        await expectLater(
          link.install(package),
          throwsA(
            isA<AgentHostException>()
                .having((e) => e.kind, 'kind', AgentHostFailure.failed)
                .having((e) => e.detail, 'detail', 'DSHAPP managed-root-invalid: cannot determine Agent Host directory.'),
          ),
        );
        expect(computer.scripts, 1);
      } finally {
        await link.close();
        await computer.discard();
      }
    });

    for (final converter in ['exit 1', 'exit 0', "printf 'relative'"]) {
      test('invalid cygpath result is refused before upload ($converter)', () async {
        final home = Directory.systemTemp.createTempSync('invalid-agent-upload-root-');
        final bin = Directory('${home.path}/bin')..createSync();
        final cygpath = File('${bin.path}/cygpath')
          ..writeAsStringSync('#!/bin/sh\nprintf "fixture-only-private-path" >&2\n$converter\n');
        await Process.run('chmod', ['+x', cygpath.path]);
        final computer = _NoUploadComputer(
          home,
          path: '${bin.path}:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}',
          extraEnvironment: {'USERPROFILE': '${home.path}/fixture-only-private-path'},
        );
        final link = AgentHostLink(() async => computer);
        try {
          await expectLater(
            link.install(package),
            throwsA(
              isA<AgentHostException>()
                  .having((e) => e.kind, 'kind', AgentHostFailure.failed)
                  .having(
                    (e) => e.detail,
                    'detail',
                    'DSHAPP managed-root-invalid: cannot determine Agent Host directory.',
                  ),
            ),
          );
          expect(computer.scripts, 1);
          expect(Directory('${home.path}/.dsh-go').existsSync(), isFalse);
        } finally {
          await link.close();
          await computer.discard();
        }
      });
    }

    test('POSIX MSYS/Cygwin upload uses the same root as extraction', () async {
      final home = Directory.systemTemp.createTempSync('agent-upload-root-');
      final profile = Directory('${home.path}/profile target')..createSync();
      final bin = Directory('${home.path}/bin')..createSync();
      final cygpath = File('${bin.path}/cygpath')..writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$2"\n');
      await Process.run('chmod', ['+x', cygpath.path]);
      final path = '${bin.path}:${Platform.environment['PATH'] ?? '/usr/bin:/bin'}';
      final computer = LocalComputer(
        home,
        accountShell: '/bin/bash',
        path: path,
        extraEnvironment: {'USERPROFILE': profile.path},
      );
      final link = AgentHostLink(() async => computer);
      try {
        // Some system login profiles reset PATH.
        File('${home.path}/.bash_profile').writeAsStringSync('export PATH="$path"\n');
        await link.install(package);
        expect(computer.scripts, 2);
        expect(Directory('${home.path}/.dsh-go').existsSync(), isFalse);
        final root = Directory('${profile.path}/.dsh-go');
        final archive = root.listSync().whereType<File>().single;
        expect(archive.lengthSync(), package.archive().length);
        final extracted = root.listSync().whereType<Directory>().single;
        expect(File('${extracted.path}/payload.bin').readAsBytesSync(), package.files['payload.bin']);
      } finally {
        await link.close();
        await computer.discard();
      }
    });

    test('a profile exit without receiving the archive is not an upload receipt', () async {
      final home = Directory.systemTemp.createTempSync('agent-upload-skipped-');
      final computer = LocalComputer(home, accountShell: '/bin/bash');
      final link = AgentHostLink(() async => computer);
      try {
        File('${home.path}/.bash_profile').writeAsStringSync('cat >/dev/null; exit 0\n');
        await expectLater(
          link.install(package),
          throwsA(isA<AgentHostException>().having((error) => error.detail, 'detail', 'upload: no completion receipt')),
        );
        expect(computer.scripts, 1);
        expect(Directory('${home.path}/.dsh-go').existsSync(), isFalse);
      } finally {
        await link.close();
        await computer.discard();
      }
    });
  }, skip: Platform.isWindows || !File('/bin/bash').existsSync() ? 'needs /bin/bash' : skip);

  test('a file reaches a Windows computer whole', () async {
    final home = Directory.systemTemp.createTempSync('receive ');
    final bytes = Uint8List.fromList([for (var i = 0; i < 300000; i++) (i * 7 + i ~/ 256) & 0xff]);
    final process = await Process.start('cmd', [
      '/c',
      ...windowsReceiveCommand('.dsh-go', 'incoming-1.tgz').split(' '),
    ], environment: {'USERPROFILE': home.path});
    process.stdin.add(windowsReceiveInput(bytes));
    await process.stdin.close();
    final error = await process.stderr.transform(utf8.decoder).join();
    expect(await process.exitCode, 0, reason: error);
    expect(File('${home.path}/.dsh-go/incoming-1.tgz').readAsBytesSync(), bytes);
    home.deleteSync(recursive: true);
  }, skip: Platform.isWindows ? null : 'PowerShell');
}
