import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:app_ssh/app_ssh.dart';
import 'package:app_locale/app_locale.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:terminal_core/terminal_core.dart';
import 'package:terminal_hosts/terminal_hosts.dart';
import 'package:terminal_plugin/terminal_plugin.dart';
import 'package:xterm/session_isolate.dart';
import 'package:xterm/session_isolate_view.dart';

final class _LocalSpec implements HostSpec {
  @override
  String get name => 'Loopback SSH fixture';

  @override
  HostConnector createConnector() => throw UnsupportedError('Fixture only');
}

final class _LoopbackFiles implements ZmodemFileAccess {
  _LoopbackFiles(this.downloads, this.upload);

  final io.Directory downloads;
  final ZmodemLocalFile upload;

  @override
  Future<String?> resolveDownloadDirectory() async => downloads.path;

  @override
  Future<List<ZmodemLocalFile>?> pickUploadFiles() async => [upload];

  @override
  Future<ZmodemDownloadTarget> createDownload(
    String directory,
    String remoteName,
  ) async {
    final safe = sanitizeRemoteFileName(remoteName);
    final file = io.File('$directory/$safe');
    await file.create(exclusive: true);
    return ZmodemDownloadTarget(file.path, file.openWrite());
  }

  @override
  Future<void> reveal(String path) async {}
}

Future<void> _until(bool Function() valid) async {
  final timer = Stopwatch()..start();
  while (!valid()) {
    if (timer.elapsed > const Duration(seconds: 5)) {
      fail('Loopback terminal wait expired');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _pumpWorkerView(WidgetTester tester, bool Function() valid) async {
  final timer = Stopwatch()..start();
  while (!valid()) {
    if (timer.elapsed > const Duration(seconds: 5)) {
      fail('Worker history wait expired');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 17));
  }
}

void main() {
  final environment = io.Platform.environment;
  final port = int.tryParse(
    environment['WEB_TERMINAL_LOOPBACK_SSH_PORT'] ?? '',
  );
  final key = environment['WEB_TERMINAL_LOOPBACK_SSH_KEY'];
  final user = environment['WEB_TERMINAL_LOOPBACK_SSH_USER'];
  final fingerprint = environment['WEB_TERMINAL_LOOPBACK_SSH_FINGERPRINT'];
  final fixtureDirectory = environment['WEB_TERMINAL_LOOPBACK_SSH_DIR'];

  // Opt in only with a disposable, independently configured OpenSSH fixture.
  testWidgets(
    'native worker route preserves size and sibling SSH channels',
    (tester) async {
      late SSHClient ssh;
      late PluginManager manager;
      final clipboard = <String>[];
      final transferRoot = io.Directory.systemTemp.createTempSync(
        'wt-loopback-zmodem-',
      );
      addTearDown(() => transferRoot.deleteSync(recursive: true));
      final clientFiles = io.Directory('${transferRoot.path}/client')
        ..createSync();
      final serverFiles = io.Directory('${transferRoot.path}/server')
        ..createSync();
      final uploaded = Uint8List.fromList(List.generate(48017, (i) => i % 251));
      final downloaded = Uint8List.fromList(
        List.generate(63003, (i) => i % 253),
      );
      final upload = io.File('${clientFiles.path}/offered.bin')
        ..writeAsBytesSync(uploaded);
      final download = io.File('${serverFiles.path}/served.bin')
        ..writeAsBytesSync(downloaded);
      final isolated = TerminalPlugin(
        fileAccess: _LoopbackFiles(
          clientFiles,
          ZmodemLocalFile(
            path: upload.path,
            name: 'offered.bin',
            length: uploaded.length,
          ),
        ),
        useIsolatedTerminal: true,
        isExperimentalClipboardTabActive: () => true,
        writeClipboard: (text) async => clipboard.add(text),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final sibling = TerminalPlugin(useIsolatedTerminal: true);

      await tester.runAsync(() async {
        ssh = SSHClient(
          await SSHSocket.connect(
            '127.0.0.1',
            port!,
            timeout: const Duration(seconds: 4),
          ),
          username: user!,
          identities: SSHKeyPair.fromPem(io.File(key!).readAsStringSync()),
          onVerifyHostKeySha256: (type, value) =>
              type == 'ssh-ed25519' &&
              base64Encode(value).replaceAll('=', '') == fingerprint,
        );
        addTearDown(() async {
          ssh.close();
          await ssh.done;
        });
        await ssh.authenticated.timeout(const Duration(seconds: 4));
        manager = PluginManager(_LocalSpec());
        manager.add(isolated);
        manager.add(sibling);
        manager.didConnected(SSHHost(ssh));
        await _until(() => isolated.session != null && sibling.session != null);
      });
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocale.localizationsDelegates,
          supportedLocales: AppLocale.supportedLocales,
          home: Scaffold(body: Builder(builder: isolated.build)),
        ),
      );
      await tester.pump();
      final view = tester.widget<TerminalIsolateView>(
        find.byType(TerminalIsolateView),
      );
      await tester.runAsync(() async {
        view.onResize(47, 13);
        // Encode the marker in octal so echoed command text cannot pass.
        view.onText(
          r"stty -echo; printf '\123\111\132\105\072'; stty size"
          '\n',
        );
      });

      final timer = Stopwatch()..start();
      while (!(view.snapshot.value?.lines.any(
            (line) => line.text.contains('SIZE:13 47'),
          ) ??
          false)) {
        if (timer.elapsed > const Duration(seconds: 5)) {
          fail('Worker viewport did not receive the matching real PTY size');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 17));
      }

      await tester.runAsync(() async {
        view.onText('/usr/bin/jot -w WT_HIST_%02d 30 0\n');
      });
      await _pumpWorkerView(
        tester,
        () =>
            view.snapshot.value?.lines.any(
              (line) => line.text.contains('WT_HIST_29'),
            ) ??
            false,
      );
      view.onScrollRows!(-100000);
      await _pumpWorkerView(tester, () {
        final frame = view.snapshot.value;
        return frame != null &&
            frame.firstRow < frame.historyRows &&
            frame.lines.any((line) => line.text.contains('WT_HIST_00'));
      });
      final historical = view.snapshot.value!;
      final row = historical.lines.indexWhere(
        (line) => line.text.contains('WT_HIST_00'),
      );
      final line = historical.lines[row];
      final startColumn = line.text.indexOf('WT_HIST_00');
      await tester.runAsync(() async {
        final start = TerminalIsolatePoint(
          historical.viewId,
          row,
          line.id,
          startColumn,
        );
        final end = TerminalIsolatePoint(
          historical.viewId,
          row,
          line.id,
          startColumn + 'WT_HIST_00'.length,
        );
        final selection = await view.onBeginSelection!(start);
        expect(selection, isNotNull);
        await view.onEndSelection!(selection!, end);
        expect(await view.onCopySelection!(selection, end), 'WT_HIST_00');
      });

      await tester.runAsync(() async {
        // Read exactly the two expected mouse sequences from the real PTY.
        // The readiness marker precedes the read; cleanup restores line mode.
        view.onText(
          r"""stty -icanon min 1 time 0; printf '\033[?1049h\033[?1000h\033[?1006hMOUSE_READY'; got=$(/bin/dd bs=1 count=18 2>/dev/null | /usr/bin/od -An -tx1 | /usr/bin/tr -d ' \n'); stty icanon; printf '\033[?1000l\033[?1006l\033[?1049lMOUSE_OK:%s\n' "$got" """
          '\n',
        );
      });
      await _pumpWorkerView(tester, () {
        final frame = view.snapshot.value;
        return frame != null &&
            frame.mouseButtons &&
            frame.lines.any((line) => line.text.contains('MOUSE_READY'));
      });
      final mouseFrame = view.snapshot.value!;
      await tester.runAsync(() async {
        view.onMouse!(
          TerminalMouseButton.left,
          1,
          TerminalIsolatePoint(mouseFrame.viewId, 2, mouseFrame.lines[2].id, 4),
        );
        view.onMouse!(TerminalMouseButton.left, 1, null);
      });
      await _pumpWorkerView(tester, () {
        final frame = view.snapshot.value;
        final text = frame?.lines.map((line) => line.text).join() ?? '';
        return text.contains('MOUSE_OK:1b5b3c303b353b334d1b5b3c303b353b336d');
      });

      await tester.tap(find.byType(TerminalIsolateView));
      await tester.pump();
      await tester.runAsync(() async {
        // Check real shell bytes with a fixture-only clipboard sink.
        view.onText(
          r"printf '\033]52;c;bG9vcGJhY2s=\007'"
          '\n',
        );
      });
      await _pumpWorkerView(tester, () => clipboard.contains('loopback'));
      expect(clipboard, ['loopback']);

      // Test both directions with real sz/rz over the fixture PTY, but only
      // when this optional fixture is explicitly given its local tool paths.
      final sz = environment['WEB_TERMINAL_LOOPBACK_SZ'];
      final rz = environment['WEB_TERMINAL_LOOPBACK_RZ'];
      if (sz != null && rz != null) {
        final results = <ZmodemTransferResult>[];
        final subscriptions = isolated.transferResults.listen(results.add);
        addTearDown(subscriptions.cancel);
        await tester.runAsync(() async {
          view.onText(
            "'$sz' '${download.path}'; printf 'WT_REAL_SZ_DONE\\n'\n",
          );
        });
        await _pumpWorkerView(
          tester,
          () =>
              results.isNotEmpty &&
              view.snapshot.value!.lines.any(
                (line) => line.text.contains('WT_REAL_SZ_DONE'),
              ),
        );
        expect(results.first, isA<ZmodemDownloadCompleted>());
        expect(
          io.File('${clientFiles.path}/served.bin').readAsBytesSync(),
          downloaded,
        );
        await tester.runAsync(() async {
          view.onText(
            "cd '${serverFiles.path}'; '$rz'; printf 'WT_REAL_RZ_DONE\\n'\n",
          );
        });
        await _pumpWorkerView(
          tester,
          () =>
              results.length == 2 &&
              view.snapshot.value!.lines.any(
                (line) => line.text.contains('WT_REAL_RZ_DONE'),
              ),
        );
        expect(results.last, isA<ZmodemUploadCompleted>());
        expect(
          io.File('${serverFiles.path}/offered.bin').readAsBytesSync(),
          uploaded,
        );
      }

      await tester.runAsync(() async {
        final isolatedSession = isolated.session!;
        final siblingSession = sibling.session!;
        final sftp = await ssh.sftp();
        try {
          await sftp
              .stat(fixtureDirectory!)
              .timeout(const Duration(seconds: 4));
          manager.remove(isolated);
          await isolatedSession.exitCode.timeout(const Duration(seconds: 4));
          expect(isolated.session, isNull);
          expect(sibling.session, same(siblingSession));
          expect(manager.isConnected, isTrue);
          await sftp.stat(fixtureDirectory).timeout(const Duration(seconds: 4));
        } finally {
          sftp.close();
        }
        final check = await ssh
            .run('printf loopback_ok')
            .timeout(const Duration(seconds: 4));
        expect(utf8.decode(check), 'loopback_ok');
        await sibling.closeForAppExit();
        manager.remove(sibling);
      });
    },
    skip:
        port == null ||
        key == null ||
        user == null ||
        fingerprint == null ||
        fixtureDirectory == null,
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );
}
