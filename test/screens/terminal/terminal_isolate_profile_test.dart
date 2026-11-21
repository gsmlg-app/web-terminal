import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:math';

import 'package:app_locale/app_locale.dart';
import 'package:app_ssh/app_ssh.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:terminal_core/terminal_core.dart';
import 'package:terminal_hosts/terminal_hosts.dart';
import 'package:terminal_plugin/terminal_plugin.dart';
import 'package:xterm/session_isolate_view.dart';

class _ProfileHost implements HostSpec {
  @override
  String get name => 'WebTerminal private profile fixture';

  @override
  HostConnector createConnector() =>
      throw UnsupportedError('Local fixture only');
}

class _FixtureFiles implements ZmodemFileAccess {
  _FixtureFiles(this.client, this.upload);
  final io.Directory client;
  final ZmodemLocalFile upload;

  @override
  Future<String?> resolveDownloadDirectory() async => client.path;

  @override
  Future<List<ZmodemLocalFile>?> pickUploadFiles() async => [upload];

  @override
  Future<ZmodemDownloadTarget> createDownload(
    String directory,
    String remoteName,
  ) async {
    final file = io.File('$directory/${sanitizeRemoteFileName(remoteName)}');
    await file.create(exclusive: true);
    return ZmodemDownloadTarget(file.path, file.openWrite());
  }

  @override
  Future<void> reveal(String path) async {}
}

/// Adds identical due times in each direction, not a delay per SSH packet.
class _DelayedPipe {
  _DelayedPipe(this.source, this.sink, this.delay, this.onError)
    : clock = Stopwatch()..start() {
    subscription = source.listen(
      (bytes) {
        packets.addLast((
          clock.elapsedMicroseconds + delay.inMicroseconds,
          bytes,
        ));
        queued += bytes.length;
        if (queued >= highWater && !paused) {
          paused = true;
          subscription.pause();
        }
        _schedule();
      },
      onError: onError,
      onDone: () {
        sourceEnded = true;
        _schedule();
      },
    );
  }

  static const highWater = 512 * 1024;
  final io.Socket source;
  final io.Socket sink;
  final Duration delay;
  final void Function(Object) onError;
  final Stopwatch clock;
  final packets = Queue<(int, Uint8List)>();
  late final StreamSubscription<Uint8List> subscription;
  Timer? timer;
  int queued = 0;
  bool paused = false;
  bool sending = false;
  bool sourceEnded = false;
  bool closed = false;

  void _schedule() {
    if (closed || timer != null || sending) return;
    if (packets.isEmpty) {
      if (sourceEnded) {
        // Transport has already closed this end; all bytes have been flushed.
        unawaited(sink.close().then<void>((_) {}, onError: onError));
      }
      return;
    }
    timer = Timer(
      Duration(
        microseconds: max(0, packets.first.$1 - clock.elapsedMicroseconds),
      ),
      () {
        timer = null;
        unawaited(_flush().catchError(onError));
      },
    );
  }

  Future<void> _flush() async {
    sending = true;
    try {
      var sent = false;
      final now = clock.elapsedMicroseconds;
      while (packets.isNotEmpty && packets.first.$1 <= now) {
        final (_, data) = packets.removeFirst();
        sink.add(data);
        queued -= data.length;
        sent = true;
      }
      if (sent) await sink.flush();
      if (paused && queued < highWater ~/ 2 && !closed) {
        paused = false;
        subscription.resume();
      }
    } finally {
      sending = false;
      _schedule();
    }
  }

  Future<void> close() async {
    closed = true;
    timer?.cancel();
    packets.clear();
    await subscription.cancel();
  }
}

class _DelayLink {
  _DelayLink(this.listener);

  final io.ServerSocket listener;
  StreamSubscription<io.Socket>? connections;
  io.Socket? inbound;
  io.Socket? outbound;
  final pipes = <_DelayedPipe>[];
  bool closed = false;

  static Future<_DelayLink> open(int sshPort, Duration oneWay) async {
    final link = _DelayLink(
      await io.ServerSocket.bind(io.InternetAddress.loopbackIPv4, 0),
    );
    link.connections = link.listener.listen((local) async {
      if (link.closed || link.inbound != null) {
        local.destroy();
        return;
      }
      link.inbound = local;
      try {
        final remote = await io.Socket.connect(
          io.InternetAddress.loopbackIPv4,
          sshPort,
          timeout: const Duration(seconds: 3),
        );
        if (link.closed) {
          remote.destroy();
          return;
        }
        link.outbound = remote;
        local.setOption(io.SocketOption.tcpNoDelay, true);
        remote.setOption(io.SocketOption.tcpNoDelay, true);
        void failed(Object _) {
          unawaited(link.close());
        }

        link.pipes.addAll([
          _DelayedPipe(local, remote, oneWay, failed),
          _DelayedPipe(remote, local, oneWay, failed),
        ]);
      } on io.SocketException {
        await link.close();
      }
    });
    return link;
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    inbound?.destroy();
    outbound?.destroy();
    await Future.wait([
      for (final pipe in pipes) pipe.close(),
      if (connections case final listener?) listener.cancel(),
    ]);
    await listener.close();
  }
}

double _elapsedMs(Stopwatch watch) => watch.elapsedMicroseconds / 1000;

Map<String, Object> _latencies(List<double> values) {
  if (values.isEmpty) return {'n': 0};
  final sorted = [...values]..sort();
  double percentile(double value) => sorted[(sorted.length * value).ceil() - 1];
  return {
    'n': sorted.length,
    'p50_ms': percentile(0.5),
    'p95_ms': percentile(0.95),
    'max_ms': sorted.last,
  };
}

String _q(String text) => "'${text.replaceAll("'", "'\\''")}'";

void main() {
  final env = io.Platform.environment;
  final port = int.tryParse(env['WEB_TERMINAL_LOOPBACK_SSH_PORT'] ?? '');
  final key = env['WEB_TERMINAL_LOOPBACK_SSH_KEY'];
  final user = env['WEB_TERMINAL_LOOPBACK_SSH_USER'];
  final fingerprint = env['WEB_TERMINAL_LOOPBACK_SSH_FINGERPRINT'];
  final sftpPath = env['WEB_TERMINAL_LOOPBACK_SSH_DIR'];
  final sz = env['WEB_TERMINAL_LOOPBACK_SZ'];
  final rz = env['WEB_TERMINAL_LOOPBACK_RZ'];
  final enabled = env['WEB_TERMINAL_PROFILE'] == '1';
  final selected = env['WEB_TERMINAL_PROFILE_CASE'];
  const sizes = 8 * 1024 * 1024;
  for (final workerRoute in [false, true]) {
    for (final delayMs in [0, 40]) {
      final name = '${workerRoute ? 'worker' : 'legacy'}-${2 * delayMs}ms';
      testWidgets(
        'terminal qualification $name',
        (tester) async {
          final tmp = io.Directory.systemTemp.createTempSync('wt-profile-');
          addTearDown(() => tmp.deleteSync(recursive: true));
          final serverFiles = io.Directory('${tmp.path}/server')..createSync();
          final clientFiles = io.Directory('${tmp.path}/client')..createSync();
          final rng = Random(54);
          final payload = Uint8List(sizes);
          for (var i = 0; i < payload.length; i++) {
            payload[i] = rng.nextInt(256);
          }
          final source = io.File('${serverFiles.path}/server.bin')
            ..writeAsBytesSync(payload);
          final local = io.File('${clientFiles.path}/client.bin')
            ..writeAsBytesSync(payload);

          late SSHClient ssh;
          late _SshPeerProbe probe;
          final manager = PluginManager(_ProfileHost());
          final files = _FixtureFiles(
            clientFiles,
            ZmodemLocalFile(
              path: local.path,
              name: 'client.bin',
              length: sizes,
            ),
          );
          TerminalPlugin plugin() => TerminalPlugin(
            useIsolatedTerminal: workerRoute,
            fileAccess: files,
            scrollbackLines: 4000,
            remoteClipboardWritesAllowed: () => false,
          );
          final visible = plugin();
          final hidden = plugin();
          final results = <ZmodemTransferResult>[];
          final resultSub = visible.transferResults.listen(results.add);
          addTearDown(resultSub.cancel);
          await tester.runAsync(() async {
            final link = delayMs == 0
                ? null
                : await _DelayLink.open(port!, Duration(milliseconds: delayMs));
            if (link != null) addTearDown(link.close);
            ssh = SSHClient(
              await SSHSocket.connect(
                '127.0.0.1',
                link?.listener.port ?? port!,
                timeout: const Duration(seconds: 5),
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
            await ssh.authenticated.timeout(const Duration(seconds: 8));
            final sftp = await ssh.sftp();
            addTearDown(sftp.close);
            probe = _SshPeerProbe(
              () => sftp.stat(sftpPath!).then<void>((_) {}),
            );
            manager.add(visible);
            manager.add(hidden);
            manager.didConnected(SSHHost(ssh));
            final ready = Stopwatch()..start();
            while (visible.session == null || hidden.session == null) {
              if (ready.elapsed > const Duration(seconds: 8)) {
                fail('SSH sessions did not start');
              }
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
          });
          // Hold an old experimental view reference after hiding its tab,
          // solely to count any projections still being copied across.
          final displayBoth = ValueNotifier(true);
          addTearDown(displayBoth.dispose);
          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocale.localizationsDelegates,
              supportedLocales: AppLocale.supportedLocales,
              home: Scaffold(
                body: ValueListenableBuilder(
                  valueListenable: displayBoth,
                  builder: (context, both, _) => Column(
                    children: [
                      Expanded(
                        key: const ValueKey('front'),
                        child: visible.build(context),
                      ),
                      if (both)
                        Expanded(
                          key: const ValueKey('back'),
                          child: hidden.build(context),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 17));
          TerminalIsolateView workerView(String tab) =>
              tester.widget<TerminalIsolateView>(
                find.descendant(
                  of: find.byKey(ValueKey(tab)),
                  matching: find.byType(TerminalIsolateView),
                ),
              );
          final oldHidden = workerRoute ? workerView('back') : null;
          final front = workerRoute ? workerView('front') : null;
          var backPublications = 0;
          void counted() => backPublications++;
          oldHidden?.snapshot.addListener(counted);
          addTearDown(() => oldHidden?.snapshot.removeListener(counted));
          displayBoth.value = false;
          await tester.pump(const Duration(milliseconds: 17));

          bool seen(String marker, {bool back = false}) {
            if (workerRoute) {
              return (back ? oldHidden : front)?.snapshot.value?.lines.any(
                    (line) => line.text.contains(marker),
                  ) ??
                  false;
            }
            final ring = (back ? hidden : visible).terminal.buffer.lines;
            for (var i = max(0, ring.length - 40); i < ring.length; i++) {
              if (ring[i].getText().contains(marker)) return true;
            }
            return false;
          }

          final startRss = io.ProcessInfo.currentRss;
          var maxRss = startRss;
          Future<void> tick() async {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 4)),
            );
            await tester.pump(const Duration(milliseconds: 16));
            maxRss = max(maxRss, io.ProcessInfo.currentRss);
          }

          Future<void> until(String reason, bool Function() test) async {
            final watch = Stopwatch()..start();
            while (!test()) {
              if (watch.elapsed > const Duration(seconds: 40)) fail(reason);
              await tick();
            }
          }

          Future<void> frontSend(String code) async {
            await tester.runAsync(() async {
              if (front == null) {
                visible.terminal.textInput('$code\r');
              } else {
                front.onText('$code\r');
              }
            });
          }

          Future<void> backSend(String code) async {
            await tester.runAsync(() async {
              await hidden.session!.write(utf8.encode('$code\r'));
            });
          }

          await frontSend(
            r"stty -echo; printf '\127\124\120\137\122\105\101\104\131\n'",
          );
          await until('visible terminal not ready', () => seen('WTP_READY'));
          await backSend('stty -echo');
          // 4,189,696 printable bytes in 128 bursts with 12 ms remote pauses.
          const burstDescription =
              r'$|=1; $s=("0123456789abcdef"x3)."\n"; for(1..128){ print $s x 668; select undef,undef,undef,.012; }';
          final startPublications = backPublications;
          final probes = <double>[];
          final began = io.File('${serverFiles.path}/burst_began');
          final ended = io.File('${serverFiles.path}/burst_ended');
          final inBurst = Stopwatch()..start();
          await backSend(
            ': > ${_q(began.path)}; /usr/bin/perl -e '
            '${_q(burstDescription)}; : > ${_q(ended.path)}',
          );
          await until('background PTY burst did not start', began.existsSync);
          for (var i = 0; i < 12; i++) {
            final marker = 'WTP_P${i.toString().padLeft(2, '0')}:END';
            final watch = Stopwatch()..start();
            await frontSend("printf '%s\\n' ${_q(marker)}");
            await until('foreground marker $i missing', () => seen(marker));
            probes.add(_elapsedMs(watch));
            await tick();
          }
          final burstMs = _elapsedMs(inBurst);
          final stillBursting = !ended.existsSync();
          final backDuringProbes = backPublications - startPublications;
          await until(
            'background PTY burst did not complete',
            ended.existsSync,
          );
          final burstTotalMs = _elapsedMs(inBurst);
          debugPrint('WT_PROFILE_STAGE $name background done');
          // Issue one independent same-SSH SFTP request during each transfer.
          Future<Map<String, Object>> transfer(
            String command,
            int count,
            io.File output,
          ) async {
            final watch = Stopwatch()..start();
            await frontSend(command);
            await until(
              'transfer $count did not reach its payload',
              () =>
                  (visible.transferProgress.value?.bytesDone ?? 0) > 0 ||
                  results.length >= count,
            );
            late Future<void> stat;
            await tester.runAsync(() async {
              stat = Future.wait([
                for (var sample = 0; sample < 3; sample++)
                  Future<void>.delayed(
                    Duration(milliseconds: sample * 100),
                    probe.sample,
                  ),
              ]);
            });
            await until(
              'transfer $count did not finish',
              () => results.length >= count,
            );
            final ms = _elapsedMs(watch);
            debugPrint('WT_PROFILE_STAGE $name transfer $count done');
            await tester.runAsync(() async => await stat);
            expect(output.existsSync(), isTrue);
            expect(
              listEquals(output.readAsBytesSync(), payload),
              isTrue,
              reason: 'The synthetic file must match byte for byte',
            );
            return {
              'bytes': sizes,
              'elapsed_ms': ms,
              'mib_s': sizes / (1024 * 1024) / (ms / 1000),
            };
          }

          final down = await transfer(
            '${_q(sz!)} ${_q(source.path)}',
            1,
            io.File('${clientFiles.path}/server.bin'),
          );
          expect(results[0], isA<ZmodemDownloadCompleted>());
          final up = await transfer(
            'cd ${_q(serverFiles.path)}; ${_q(rz!)}',
            2,
            io.File('${serverFiles.path}/client.bin'),
          );
          expect(results[1], isA<ZmodemUploadCompleted>());
          final result = {
            'case': name,
            'foreground_renderable': _latencies(probes),
            'foreground_probe_window_ms': burstMs,
            'background_still_streaming_after_probes': stillBursting,
            'background_source_bytes': 4189696,
            'background_elapsed_ms': burstTotalMs,
            'detached_snapshots_during_foreground_probes': workerRoute
                ? backDuringProbes
                : null,
            'download': down,
            'upload': up,
            'same_ssh_sftp_during_transfers': _latencies(probe.samples),
            'process_rss_start_mib': startRss / (1024 * 1024),
            'process_rss_sampled_peak_mib': maxRss / (1024 * 1024),
          };
          // Machine-readable comparison without brittle timing assertions.
          debugPrint('WT_PROFILE ${jsonEncode(result)}');
          await tester.runAsync(() async {
            await visible.closeForAppExit();
            await hidden.closeForAppExit();
            manager.remove(visible);
            manager.remove(hidden);
          });
          await tester.pump();
        },
        skip:
            !enabled ||
            (selected != null && selected != name) ||
            [port, key, user, fingerprint, sftpPath, sz, rz].contains(null),
        variant: const TargetPlatformVariant({TargetPlatform.macOS}),
        timeout: const Timeout(Duration(minutes: 3)),
      );
    }
  }
}

class _SshPeerProbe {
  _SshPeerProbe(this.stat);
  final Future<void> Function() stat;
  final samples = <double>[];

  Future<void> sample() async {
    final watch = Stopwatch()..start();
    await stat().timeout(const Duration(seconds: 5));
    samples.add(_elapsedMs(watch));
  }
}
