import 'dart:convert';
import 'dart:io' as io;

import 'package:app_ssh/app_ssh.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:terminal_hosts/terminal_hosts.dart';

Future<void> _until(String reason, bool Function() valid) async {
  final timer = Stopwatch()..start();
  while (!valid()) {
    if (timer.elapsed > const Duration(seconds: 6)) fail(reason);
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  final env = io.Platform.environment;
  final port = int.tryParse(env['WEB_TERMINAL_LOOPBACK_SSH_PORT'] ?? '');
  final key = env['WEB_TERMINAL_LOOPBACK_SSH_KEY'];
  final user = env['WEB_TERMINAL_LOOPBACK_SSH_USER'];
  final fingerprint = env['WEB_TERMINAL_LOOPBACK_SSH_FINGERPRINT'];
  final fixtureDirectory = env['WEB_TERMINAL_LOOPBACK_SSH_DIR'];

  test(
    'stalled SSH output saturates one window without blocking siblings',
    () async {
      const window = sshTerminalReceiveWindowSize;
      const payloadLength = 1024 * 1024;
      const begin = 'BEGIN_PAYLOAD:';
      const end = ':END_PAYLOAD';
      const run =
          r"stty -echo -onlcr; printf '\102\105\107\111\116\137\120\101\131\114\117\101\104\072'; "
          r'/usr/bin/yes 012345 | /usr/bin/head -c 1048576; '
          r"printf '\072\105\116\104\137\120\101\131\114\117\101\104\n'"
          '\n';
      const announce =
          r"printf '\123\111\102\114\111\116\107\137\117\113\n'"
          '\n';

      final ssh = SSHClient(
        await SSHSocket.connect(
          '127.0.0.1',
          port!,
          timeout: const Duration(seconds: 4),
        ),
        username: user!,
        identities: SSHKeyPair.fromPem(io.File(key!).readAsStringSync()),
        onVerifyHostKeySha256: (type, bytes) =>
            type == 'ssh-ed25519' &&
            base64Encode(bytes).replaceAll('=', '') == fingerprint,
      );
      addTearDown(() async {
        ssh.close();
        await ssh.done;
      });
      await ssh.authenticated.timeout(const Duration(seconds: 4));
      final host = SSHHost(ssh);
      final main = await host.shell();
      final sibling = await host.shell();
      final fileTransfer = await ssh.sftp();
      addTearDown(fileTransfer.close);
      addTearDown(sibling.close);
      addTearDown(main.close);

      final output = <int>[];
      final siblingOutput = StringBuffer();
      var outstandingFrames = 0;
      var acknowledging = false;

      final firstStream = main.output.listen((bytes) {
        output.addAll(bytes);
        if (acknowledging) {
          main.ackRead();
        } else {
          outstandingFrames++;
        }
      });
      final secondStream = sibling.output.listen((bytes) {
        siblingOutput.write(latin1.decode(bytes));
        sibling.ackRead();
      });
      addTearDown(secondStream.cancel);
      addTearDown(firstStream.cancel);

      await main.write(ascii.encode(run));
      await _until(
        'producer did not fill the SSH terminal window',
        () => output.length >= window,
      );
      expect(output.length, window);
      expect(latin1.decode(output), isNot(contains(end)));

      await main.resize(47, 13).timeout(const Duration(seconds: 2));
      await sibling.write(ascii.encode(announce));
      await _until(
        'sibling terminal could not produce output while main was stalled',
        () => siblingOutput.toString().contains('SIBLING_OK'),
      );
      await fileTransfer
          .stat(fixtureDirectory!)
          .timeout(const Duration(seconds: 3));
      expect(output.length, window);

      acknowledging = true;
      for (var index = 0; index < outstandingFrames; index++) {
        main.ackRead();
      }
      outstandingFrames = 0;
      await _until(
        'main output did not resume after credit',
        () => output.length > payloadLength,
      );
      await _until(
        'main output did not reach its suffix',
        () => latin1.decode(output).contains(end),
      );
      final received = latin1.decode(output);
      final start = received.indexOf(begin);
      expect(start, greaterThanOrEqualTo(0));
      final payload = received.substring(
        start + begin.length,
        received.indexOf(end),
      );
      expect(payload.length, payloadLength);
      const pattern = '012345\n';
      final expected = List.filled(
        (payloadLength + pattern.length - 1) ~/ pattern.length,
        pattern,
      ).join().substring(0, payloadLength);
      expect(
        payload == expected,
        isTrue,
        reason: 'Resumed bytes must match exactly',
      );

      // Stall a second burst and close without giving credits back.
      final beforeSecondBurst = output.length;
      acknowledging = false;
      await main.write(ascii.encode(run));
      await _until(
        'second burst did not fill receive window',
        () => output.length >= beforeSecondBurst + window,
      );
      expect(output.length - beforeSecondBurst, window);
      await main.close().timeout(const Duration(seconds: 2));
      await main.exitCode.timeout(const Duration(seconds: 2));
      expect(
        await ssh
            .run('printf still_connected')
            .timeout(const Duration(seconds: 3)),
        ascii.encode('still_connected'),
      );
      await fileTransfer
          .stat(fixtureDirectory)
          .timeout(const Duration(seconds: 3));
    },
    skip:
        port == null ||
        key == null ||
        user == null ||
        fingerprint == null ||
        fixtureDirectory == null,
  );
}
