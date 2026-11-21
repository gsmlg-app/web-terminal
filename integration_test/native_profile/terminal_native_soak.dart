import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io' as io;
import 'dart:math';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:app_locale/app_locale.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:terminal_core/terminal_core.dart';
import 'package:terminal_plugin/terminal_plugin.dart';
import 'package:xterm/session_isolate_view.dart';
import 'package:xterm/session_isolate_probes.dart';

class ProfileSpec implements HostSpec {
  @override
  String get name => 'Synthetic native profile';
  @override
  HostConnector createConnector() => throw UnsupportedError('No connector');
}

class ProfileHost implements Host {
  ProfileHost(this.stats);
  final Metrics stats;
  final _done = Completer<void>();
  final sessions = <NativeSession>[];

  @override
  Future<ExecutionSession> shell({
    int width = 80,
    int height = 25,
    Map<String, String>? environment,
  }) async {
    final session = NativeSession(sessions.length + 1, stats);
    sessions.add(session);
    return session;
  }

  @override
  Future<void> disconnect() async {
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('No filesystem or subprocess');
}

class NativeSession implements ExecutionSession {
  NativeSession(this.id, this.stats);
  final int id;
  final Metrics stats;
  final _output = StreamController<Uint8List>();
  final _exit = Completer<int>();
  int _pending = 0;
  bool _pendingMeasured = false;
  bool _closed = false;
  Uint8List? _marker;

  @override
  Stream<Uint8List> get output => _output.stream;

  @override
  Future<int> get exitCode => _exit.future;

  void offer(Uint8List payload) {
    if (_closed || !_output.hasListener) return;
    if (stats.measuring) stats.offerAttempts++;
    if (_pending != 0) {
      if (stats.measuring) stats.backpressureDeferrals++;
      return;
    }
    final chunk = _marker ?? payload;
    _marker = null;
    _pending = chunk.length;
    _pendingMeasured = stats.measuring;
    if (_pendingMeasured) {
      stats.deliveredFrames++;
      stats.deliveredBytes += _pending;
    }
    _output.add(chunk);
  }

  @override
  void ackRead() {
    if (_pendingMeasured) {
      stats.ackedFrames++;
      stats.ackedBytes += _pending;
    }
    _pending = 0;
    _pendingMeasured = false;
  }

  @override
  Future<void> write(Uint8List bytes) async {
    if (_closed) return;
    final marker = utf8.decode(bytes, allowMalformed: true).trim();
    if (!marker.startsWith('WT_PROBE_')) return;
    final expected = '${marker}_S${id.toString().padLeft(2, '0')}';
    _marker = utf8.encode('\r\n$expected\r\n');
  }

  @override
  Future<void> resize(int width, int height) async {
    if (stats.measuring) stats.resizeRequests++;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (stats.measuring) stats.closes++;
    if (_pendingMeasured) {
      stats.closedPendingFrames++;
      stats.closedPendingBytes += _pending;
    }
    _pending = 0;
    _pendingMeasured = false;
    if (!_exit.isCompleted) _exit.complete(0);
    unawaited(_output.close());
  }
}

Map<String, Object> distribution(List<double> values) {
  if (values.isEmpty) return {'n': 0};
  final sorted = [...values]..sort();
  double p(double f) => sorted[(f * sorted.length).ceil() - 1];
  return {
    'n': sorted.length,
    'p50': p(.5),
    'p95': p(.95),
    'p99': p(.99),
    'max': sorted.last,
  };
}

class Metrics {
  bool measuring = false;
  int offerAttempts = 0;
  int backpressureDeferrals = 0;
  int deliveredFrames = 0;
  int deliveredBytes = 0;
  int ackedFrames = 0;
  int ackedBytes = 0;
  int closedPendingFrames = 0;
  int closedPendingBytes = 0;
  int resizeRequests = 0;
  int closes = 0;
  int switches = 0;
  int reopened = 0;
  int probeCount = 0;
  int probeMisses = 0;
  int forbiddenOtherSessionMarkers = 0;
  final rss = <double>[];
  final build = <double>[];
  final raster = <double>[];
  final span = <double>[];
  final marks = <double>[];
  final switchesAt = <int>[];
  final steadyBuild = <double>[];
  final switchBuild = <double>[];
  final steadySpan = <double>[];
  final switchSpan = <double>[];
  final probes = <String, List<double>>{};
  final glyphs = <GlyphPaintCounters>[];

  void glyphFrame(GlyphPaintCounters frame) {
    if (measuring) glyphs.add(frame);
  }

  void namedProbe(String stage, int micros) {
    if (measuring) (probes[stage] ??= []).add(micros / 1000);
  }

  void frames(List<FrameTiming> frames) {
    if (!measuring) return;
    for (final frame in frames) {
      build.add(frame.buildDuration.inMicroseconds / 1000);
      raster.add(frame.rasterDuration.inMicroseconds / 1000);
      span.add(frame.totalSpan.inMicroseconds / 1000);
      final start = frame.timestampInMicroseconds(FramePhase.buildStart);
      final nearSwitch = switchesAt.any(
        (changed) => start >= changed - 2000 && start - changed <= 100000,
      );
      (nearSwitch ? switchBuild : steadyBuild).add(
        frame.buildDuration.inMicroseconds / 1000,
      );
      (nearSwitch ? switchSpan : steadySpan).add(
        frame.totalSpan.inMicroseconds / 1000,
      );
    }
  }
}

void stamp(String line) {
  io.stdout.writeln(line);
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kProfileMode || !io.Platform.isMacOS) {
    stamp('WTP_ERROR expected native profile');
    io.exit(2);
  }
  final env = io.Platform.environment;
  final seconds = int.tryParse(env['WT_SOAK_SECONDS'] ?? '') ?? 75;
  final tabs = int.tryParse(env['WT_SOAK_TABS'] ?? '') ?? 8;
  if (seconds < 6 || seconds > 100 || tabs < 3 || tabs > 12) io.exit(2);
  final workerRoute = env['WT_SOAK_ROUTE'] == 'worker';
  final key = env['WT_SOAK_KEY'];
  TerminalIsolateProbes.normalizedParagraphKeysForBenchmark = key == null
      ? null
      : key == 'normalized';
  runApp(
    MaterialApp(
      localizationsDelegates: AppLocale.localizationsDelegates,
      supportedLocales: AppLocale.supportedLocales,
      home: NativeSoak(workerRoute: workerRoute, seconds: seconds, count: tabs),
    ),
  );
}

class NativeSoak extends StatefulWidget {
  const NativeSoak({
    super.key,
    required this.workerRoute,
    required this.seconds,
    required this.count,
  });
  final bool workerRoute;
  final int seconds;
  final int count;
  @override
  State<NativeSoak> createState() => NativeSoakState();
}

class NativeSoakState extends State<NativeSoak> {
  final stats = Metrics();
  late final ProfileHost host = ProfileHost(stats);
  final manager = PluginManager(ProfileSpec());
  final plugins = <TerminalPlugin>[];
  final currentTree = GlobalKey();
  final timers = <Timer>[];
  final measure = Stopwatch();
  final cap = Stopwatch()..start();
  final payload = utf8.encode(
    List.filled(
      96,
      '\x1b[32mWT load\x1b[0m 0123456789 abc 界🙂 foreground-scroll stream lorem ipsum!\r\n',
    ).join(),
  );
  late final glyphCase = io.Platform.environment['WT_SOAK_GLYPH_CASE'];
  late final glyphCycle =
      int.tryParse(io.Platform.environment['WT_SOAK_GLYPH_CYCLE'] ?? '')
          ?.clamp(2, 20992) ??
      20992;
  late final glyphBatches = glyphCase == null
      ? null
      : buildGlyphBatches(glyphCase!);

  List<Uint8List> buildGlyphBatches(String variant) {
    final varyGlyph = variant.startsWith('changing-');
    final varyBackground = variant.endsWith('-changing');
    return List.generate(48, (batch) {
      final result = StringBuffer();
      for (var row = 0; row < 96; row++) {
        final index = batch * 96 + row;
        final rgb = varyBackground ? index * 17 % 4096 : 0;
        result.write(
          '\x1b[48;2;${100 + (rgb & 15)};${100 + ((rgb >> 4) & 15)};'
          '${100 + ((rgb >> 8) & 15)}m',
        );
        for (var column = 0; column < 30; column++) {
          final point = varyGlyph
              ? ((index * 30 + column) * 97) % glyphCycle
              : column;
          result.writeCharCode(0x4e00 + point);
        }
        result.write('\x1b[0m\r\n');
      }
      return utf8.encode(result.toString());
    });
  }

  var active = 0;
  TerminalPlugin? builtPlugin;
  int lastSwitchAtMs = -1000;
  int skippedProbeNearSwitch = 0;
  var nextMarker = 0;
  var lastFixtureTick = 0;
  var done = false;
  var rotating = false;

  TerminalPlugin newPlugin() => TerminalPlugin(
    useIsolatedTerminal: widget.workerRoute,
    scrollbackLines: 4000,
    remoteClipboardWritesAllowed: () => false,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addTimingsCallback(stats.frames);
    if (io.Platform.environment['WT_SOAK_PROBES'] == '1') {
      TerminalIsolateProbes.observer = stats.namedProbe;
      TerminalIsolateProbes.glyphObserver = stats.glyphFrame;
    }
    for (var i = 0; i < widget.count; i++) {
      final plugin = newPlugin();
      plugins.add(plugin);
      manager.add(plugin);
    }
    manager.didConnected(host);
    timers.add(
      Timer.periodic(const Duration(milliseconds: 60), (timer) {
        lastFixtureTick = timer.tick;
        final batches = glyphBatches;
        final current = batches == null
            ? payload
            : batches[timer.tick % batches.length];
        for (final session in host.sessions) {
          session.offer(current);
        }
      }),
    );
    unawaited(setup());
  }

  Future<void> setup() async {
    while (plugins.any((p) => p.session == null)) {
      if (cap.elapsed > const Duration(seconds: 10)) {
        stamp('WTP_ERROR connections unavailable');
        io.exit(3);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    stamp(
      'WTP_STARTED route=${widget.workerRoute ? 'worker' : 'legacy'} '
      'tabs=${widget.count} payload_bytes=${glyphBatches?.first.length ?? payload.length}',
    );
    await Future<void>.delayed(const Duration(seconds: 6));
    stats.measuring = true;
    measure.start();
    sampleRss();
    timers.add(Timer.periodic(const Duration(seconds: 1), (_) => sampleRss()));
    if (glyphCase == null) {
      timers.add(
        Timer.periodic(const Duration(milliseconds: 1500), (_) {
          if (!done) {
            setState(() => active = (active + 1) % plugins.length);
            stats.switches++;
            stats.switchesAt.add(developer.Timeline.now);
            lastSwitchAtMs = measure.elapsedMilliseconds;
          }
        }),
      );
    }
    timers.add(
      Timer.periodic(const Duration(milliseconds: 700), (_) {
        if (!done) issueProbe();
      }),
    );
    if (glyphCase == null) {
      timers.add(
        Timer.periodic(const Duration(seconds: 8), (_) {
          if (!done) unawaited(reopenInactive());
        }),
      );
    }
    await Future<void>.delayed(Duration(seconds: widget.seconds));
    await finish();
  }

  void sampleRss() {
    final current = io.ProcessInfo.currentRss / (1024 * 1024);
    stats.rss.add(current);
    if (stats.rss.length % 15 == 0) {
      stamp(
        'WTP_SAMPLE second=${measure.elapsed.inSeconds} rss_mib=$current '
        'frames=${stats.build.length} bytes=${stats.ackedBytes}',
      );
    }
  }

  Future<void> reopenInactive() async {
    if (rotating) return;
    rotating = true;
    try {
      final index = (active + 3) % plugins.length;
      final old = plugins[index];
      final oldId = (old.session as NativeSession?)?.id;
      final replacement = newPlugin();
      await old.closeForAppExit().timeout(const Duration(seconds: 4));
      if (old.mounted) manager.remove(old);
      if (done) return;
      manager.add(replacement);
      plugins[index] = replacement;
      final limit = Stopwatch()..start();
      while (replacement.session == null) {
        if (limit.elapsed > const Duration(seconds: 4)) {
          stamp('WTP_ERROR reopen did not attach');
          io.exit(3);
        }
        await Future<void>.delayed(const Duration(milliseconds: 4));
      }
      final replacementId = (replacement.session! as NativeSession).id;
      if (replacementId == oldId) io.exit(4);
      stats.reopened++;
    } finally {
      rotating = false;
    }
  }

  TerminalIsolateView? findView(BuildContext? context) {
    if (context is! Element) return null;
    TerminalIsolateView? found;
    void visit(Element element) {
      if (element.widget case final TerminalIsolateView view) {
        found = view;
      } else if (found == null) {
        element.visitChildren(visit);
      }
    }

    context.visitChildElements(visit);
    return found;
  }

  void issueProbe() {
    final plugin = plugins[active];
    if (!identical(plugin, builtPlugin) ||
        measure.elapsedMilliseconds - lastSwitchAtMs < 75) {
      skippedProbeNearSwitch++;
      return;
    }
    final session = plugin.session as NativeSession?;
    if (session == null) return;
    final view = widget.workerRoute
        ? findView(currentTree.currentContext)
        : null;
    if (widget.workerRoute && view == null) return;
    final token = 'WT_PROBE_${(++nextMarker).toString().padLeft(4, '0')}';
    final expected = '${token}_S${session.id.toString().padLeft(2, '0')}';
    final watch = Stopwatch()..start();
    stats.probeCount++;
    if (view == null) {
      plugin.terminal.textInput(token);
    } else {
      view.onText(token);
    }
    unawaited(checkProbe(watch, plugin, view, token, expected));
  }

  Iterable<String> legacyTail(TerminalPlugin plugin) sync* {
    final buffer = plugin.terminal.buffer.lines;
    for (
      var index = max(0, buffer.length - 40);
      index < buffer.length;
      index++
    ) {
      yield buffer[index].getText();
    }
  }

  Future<void> checkProbe(
    Stopwatch watch,
    TerminalPlugin plugin,
    TerminalIsolateView? view,
    String token,
    String expected,
  ) async {
    while (!done && watch.elapsed < const Duration(milliseconds: 450)) {
      final lines =
          view?.snapshot.value?.lines.map((line) => line.text) ??
          (view == null ? legacyTail(plugin) : const Iterable<String>.empty());
      for (final line in lines) {
        if (line.contains(expected)) {
          stats.marks.add(watch.elapsedMicroseconds / 1000);
          return;
        }
        if (line.contains('${token}_S')) stats.forbiddenOtherSessionMarkers++;
      }
      if (!identical(plugins[active], plugin)) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (!done) stats.probeMisses++;
  }

  Future<void> finish() async {
    done = true;
    measure.stop();
    for (final timer in timers) {
      timer.cancel();
    }
    await Future<void>.delayed(const Duration(milliseconds: 350));
    stats.measuring = false;
    WidgetsBinding.instance.removeTimingsCallback(stats.frames);
    TerminalIsolateProbes.observer = null;
    TerminalIsolateProbes.glyphObserver = null;
    final cleanupWait = Stopwatch()..start();
    while (rotating && cleanupWait.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final live = host.sessions.where((s) => !s._closed).length;
    for (final p in plugins) {
      if (!p.mounted) continue;
      await p.closeForAppExit().timeout(const Duration(seconds: 4));
      if (p.mounted) manager.remove(p);
    }
    final leak = host.sessions.where((s) => !s._closed).length;
    final output = {
      'native_profile': kProfileMode,
      'route': widget.workerRoute ? 'worker' : 'legacy',
      'seconds': measure.elapsedMilliseconds / 1000,
      'tabs': widget.count,
      'visible': 1,
      'synthetic_chunk_bytes': glyphBatches?.first.length ?? payload.length,
      'glyph_case': glyphCase,
      'glyph_cycle': glyphCase == null ? null : glyphCycle,
      'paragraph_key':
          (TerminalIsolateProbes.normalizedParagraphKeysForBenchmark ??
              widget.workerRoute)
          ? 'normalized'
          : 'old',
      'glyph_frame_totals': {
        'frames': stats.glyphs.length,
        'rows': stats.glyphs.fold(0, (sum, f) => sum + f.rows),
        'hits': stats.glyphs.fold(0, (sum, f) => sum + f.hits),
        'misses': stats.glyphs.fold(0, (sum, f) => sum + f.misses),
        'evictions': stats.glyphs.fold(0, (sum, f) => sum + f.evictions),
        'paragraph_draws': stats.glyphs.fold(
          0,
          (sum, f) => sum + f.paragraphDraws,
        ),
        'background_draws': stats.glyphs.fold(
          0,
          (sum, f) => sum + f.backgroundDraws,
        ),
        'paragraph_builder_ms': distribution(
          stats.glyphs.map((f) => f.paragraphBuildMicros / 1000).toList(),
        ),
        'paragraph_layout_ms': distribution(
          stats.glyphs.map((f) => f.nativeLayoutMicros / 1000).toList(),
        ),
        'layout_ms': distribution(
          stats.glyphs.map((f) => f.layoutMicros / 1000).toList(),
        ),
      },
      'timer_ticks_including_warmup': lastFixtureTick,
      'offers': stats.offerAttempts,
      'deferrals': stats.backpressureDeferrals,
      'delivered_frames': stats.deliveredFrames,
      'delivered_bytes': stats.deliveredBytes,
      'acked_frames': stats.ackedFrames,
      'acked_bytes': stats.ackedBytes,
      'closed_pending_frames': stats.closedPendingFrames,
      'closed_pending_bytes': stats.closedPendingBytes,
      'switches': stats.switches,
      'reopens': stats.reopened,
      'closes_during_soak': stats.closes,
      'sessions_created': host.sessions.length,
      'sessions_live_before_cleanup': live,
      'sessions_live_after_cleanup': leak,
      'resizes': stats.resizeRequests,
      'probes_sent': stats.probeCount,
      'probes_skipped_near_switch': skippedProbeNearSwitch,
      'probe_misses_not_including_last_pending': stats.probeMisses,
      'wrong_session_markers': stats.forbiddenOtherSessionMarkers,
      'renderable_probe_ms': distribution(stats.marks),
      'native_build_ms': distribution(stats.build),
      'steady_build_ms': distribution(stats.steadyBuild),
      'switch_build_ms': distribution(stats.switchBuild),
      'steady_span_ms': distribution(stats.steadySpan),
      'switch_span_ms': distribution(stats.switchSpan),
      'named_probes_ms': stats.probes.map(
        (name, samples) => MapEntry(name, distribution(samples)),
      ),
      'native_raster_ms': distribution(stats.raster),
      'native_frame_total_span_ms': distribution(stats.span),
      'total_span_over_16_7ms': stats.span
          .where((value) => value > 16.7)
          .length,
      'total_span_over_8_3ms': stats.span.where((value) => value > 8.3).length,
      'rss_mib_start': stats.rss.first,
      'rss_mib_end': stats.rss.last,
      'rss_mib_peak': stats.rss.reduce(max),
      'rss_mib_first_15s_p50': distribution(stats.rss.take(15).toList())['p50'],
      'rss_mib_last_15s_p50': distribution(
        stats.rss.reversed.take(15).toList(),
      )['p50'],
      'rss_samples': stats.rss.length,
    };
    final resultPath = io.Platform.environment['WT_SOAK_RESULT_PATH'];
    final result = jsonEncode(output);
    if (resultPath == null) {
      stamp('WT_NATIVE_PROFILE $result');
      await io.stdout.flush();
    } else {
      io.File(resultPath).writeAsStringSync(result, flush: true);
    }
    io.exit(leak != 0 || stats.forbiddenOtherSessionMarkers != 0 ? 4 : 0);
  }

  @override
  Widget build(BuildContext context) {
    builtPlugin = plugins[active];
    return Scaffold(
      backgroundColor: Colors.black,
      body: KeyedSubtree(
        key: currentTree,
        child: KeyedSubtree(
          key: ObjectKey(plugins[active]),
          child: plugins[active].build(context),
        ),
      ),
    );
  }
}
