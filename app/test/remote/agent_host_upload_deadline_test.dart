import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/remote/ssh/agent_host_link.dart';
import 'package:dsh_app/remote/ssh/agent_host_package.dart';
import 'package:dsh_app/remote/ssh/remote_shell.dart';
import 'package:dsh_app/remote/ssh/ssh_transport.dart';
import 'package:flutter_test/flutter_test.dart';

class _BlockedChannel implements SshExecChannel {
  final _write = Completer<void>();
  final _done = Completer<void>();
  final _stdout = StreamController<Uint8List>();
  final _stderr = StreamController<Uint8List>();
  int writes = 0;
  int closes = 0;
  bool inputEnded = false;

  @override
  Future<void> write(Uint8List data) {
    writes++;
    return _write.future;
  }

  @override
  Future<void> endStdin() async => inputEnded = true;
  @override
  Future<void> get done => _done.future;
  @override
  Stream<Uint8List> get stdout => _stdout.stream;
  @override
  Stream<Uint8List> get stderr => _stderr.stream;
  @override
  int? get exitCode => null;
  @override
  String? get exitSignal => null;

  void failWrite() => _write.completeError(const SshExecClosed());

  @override
  Future<void> close() async {
    if (closes++ != 0) return;
    if (!_write.isCompleted) failWrite();
    _done.complete();
    await Future.wait([_stdout.close(), _stderr.close()]);
  }
}

/// A completed local upload channel with one routine diagnostic on stderr.
class _DiagnosticChannel implements SshExecChannel {
  final _done = Completer<void>();
  int closes = 0;

  @override
  Stream<Uint8List> get stdout => const Stream<Uint8List>.empty();
  @override
  Stream<Uint8List> get stderr =>
      Stream.value(Uint8List.fromList(utf8.encode('fixture profile initialized\n$managedHomeConflict\n')));
  @override
  Future<void> get done => _done.future;
  @override
  int? get exitCode => 65;
  @override
  String? get exitSignal => null;
  @override
  Future<void> write(Uint8List data) async {}
  @override
  Future<void> endStdin() async => _done.complete();
  @override
  Future<void> close() async => closes++;
}

class _Transport<T extends SshExecChannel> implements SshTransport, SshExecTransport {
  _Transport(this.channel);
  final T channel;
  int scripts = 0;

  @override
  Future<RemoteExecResult> run(String script, {Duration timeout = const Duration(seconds: 30)}) async {
    scripts++;
    return const RemoteExecResult(0, 'DSHAPP ready\n', '');
  }

  @override
  Future<SshExecChannel> execute(String command, {Duration timeout = const Duration(seconds: 30)}) async => channel;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('POSIX upload retains the full fixed diagnostic, not unrelated profile text', () async {
    final transport = _Transport(_DiagnosticChannel());
    final link = AgentHostLink(() async => transport);
    final package = AgentHostPackage(id: '1.0.0', files: {'fixture': utf8.encode('test payload')});
    try {
      await expectLater(
        link.install(package),
        throwsA(
          isA<AgentHostException>()
              .having((error) => error.kind, 'kind', AgentHostFailure.failed)
              .having((error) => error.detail, 'detail', managedHomeConflict),
        ),
      );
      expect(transport.scripts, 1, reason: 'diagnostic must stop before extraction');
      expect(transport.channel.closes, 1);
    } finally {
      await link.close();
    }
  });

  for (final failWrite in [false, true]) {
    testWidgets('POSIX upload settles and closes a blocked writer (fail early: $failWrite)', (tester) async {
      final transport = _Transport(_BlockedChannel());
      final link = AgentHostLink(() async => transport);
      final package = AgentHostPackage(id: '1.0.0', files: {'fixture': utf8.encode('test payload')});
      Object? error;
      var settled = false;
      final install = link
          .install(package)
          .then<void>(
            (_) {
              settled = true;
            },
            onError: (Object cause) {
              error = cause;
              settled = true;
            },
          );
      try {
        await tester.pump();
        expect(transport.channel.writes, 1);
        if (failWrite) {
          transport.channel.failWrite();
          await tester.pump();
        } else {
          await tester.pump(const Duration(minutes: 1, seconds: 59));
          expect(settled, isFalse);
          await tester.pump(const Duration(seconds: 2));
        }
        expect(settled, isTrue);
        expect(error, failWrite ? isA<SshExecClosed>() : isA<TimeoutException>());
        expect(transport.channel.closes, 1);
        expect(transport.channel.inputEnded, isFalse);
        expect(transport.scripts, 1, reason: 'upload failure must stop before extraction');
      } finally {
        if (transport.channel.closes == 0) await transport.channel.close();
        await tester.pump();
        await install;
        await link.close();
      }
    });
  }
}
