import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/remote/ssh/agent_host_link.dart';
import 'package:dsh_app/remote/ssh/agent_host_package.dart';
import 'package:dsh_app/remote/ssh/ssh_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/local_computer.dart';

/// Run the real upload. Change only how its genuine stdout is delivered.
class _PacketizedComputer extends LocalComputer {
  _PacketizedComputer(super.home);

  @override
  Future<SshExecChannel> execute(String command, {Duration timeout = const Duration(seconds: 30)}) async =>
      _PacketizedChannel(await super.execute(command, timeout: timeout));
}

class _PacketizedChannel implements SshExecChannel {
  _PacketizedChannel(this.inner);
  final SshExecChannel inner;

  @override
  Stream<Uint8List> get stdout async* {
    await for (final chunk in inner.stdout) {
      for (final byte in chunk) {
        yield Uint8List.fromList([byte == 10 ? 13 : byte]);
      }
    }
  }

  @override
  Stream<Uint8List> get stderr => inner.stderr;
  @override
  Future<void> get done => inner.done;
  @override
  int? get exitCode => inner.exitCode;
  @override
  String? get exitSignal => inner.exitSignal;
  @override
  Future<void> write(Uint8List data) => inner.write(data);
  @override
  Future<void> endStdin() => inner.endStdin();
  @override
  Future<void> close() => inner.close();
}

void main() {
  test('a genuine CR-terminated upload receipt survives a packet boundary at every byte', () async {
    final home = Directory.systemTemp.createTempSync('dsh-receipt-framing-');
    final transport = _PacketizedComputer(home);
    final link = AgentHostLink(() async => transport);
    final content = utf8.encode('fixture bytes');
    final package = AgentHostPackage(
      id: '1.0.0',
      files: {'bin/dsh-go-agents.js': utf8.encode('process.exit(0);'), 'payload.bin': content},
    );
    try {
      await link.install(package);
      expect(transport.scripts, 2);
      final extracted = Directory('${home.path}/.dsh-go').listSync().whereType<Directory>().single;
      expect(File('${extracted.path}/payload.bin').readAsBytesSync(), content);
    } finally {
      await link.close();
      await transport.discard();
    }
  }, skip: Platform.isWindows ? 'POSIX receipt protocol' : missingForAgentHost());
}
