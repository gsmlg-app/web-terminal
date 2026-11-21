import 'dart:async';
import 'dart:io' as io;

import 'package:hive_ce/hive_ce.dart';
import 'package:app_database/app_database.dart';

import 'package:file_manager_plugin/file_manager_plugin.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:terminal_core/terminal_core.dart';
import 'package:terminal_hosts/terminal_hosts.dart';
import 'package:terminal_plugin/terminal_plugin.dart';
import 'package:terminal_tab_bloc/terminal_tab_bloc.dart';
import 'package:terminal_tabs/terminal_tabs.dart';
import 'package:web_terminal/services/session_store.dart';
import 'package:web_terminal/services/session_controller.dart';

class _Plugin with Plugin {
  @override
  Widget build(BuildContext context) => const SizedBox();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late io.Directory directory;
  late TerminalTabBloc tabs;
  late SessionController sessions;
  late PluginTab first;
  late _FaultingBox storage;
  late List<_ManualTimer> timers;
  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    await sessions.store.flush();
  }

  setUp(() async {
    directory = await io.Directory.systemTemp.createTemp('session-controller-');
    tabs = TerminalTabBloc();
    tabs.add(TerminalTabStart());
    await tabs.stream.firstWhere((s) => s is TerminalTabLoaded);
    first = PluginTab(
      _Plugin(),
      PluginManager(LocalHostSpec(workingDirectory: '/tmp')),
      shellProfileId: 7,
    );
    tabs.add(TerminalTabOpenTab(first));
    await tabs.stream.firstWhere(
      (s) => s is TerminalTabLoaded && s.tabCount == 1,
    );
    storage = _FaultingBox(
      await Hive.openBox<dynamic>('sessions', path: directory.path),
    );
    timers = [];
    sessions = SessionController(
      startPeriodicTimer: (_, callback) {
        final timer = _ManualTimer(callback);
        timers.add(timer);
        return timer;
      },
      store: await SessionStore.open(directory, storage: storage),
      tabs: tabs,
    )..markReady();
  });
  tearDown(() async {
    sessions.dispose();
    for (final tab in (tabs.state as TerminalTabLoaded).allTabs.toList()) {
      tab.dispose();
    }
    await tabs.close();
    await sessions.store.close();
    await directory.delete(recursive: true);
  });
  test('baseline remains unused; rename, grouping and close-all write while route is absent', () async {
    expect(sessions.store.current, isNull);
    tabs.add(TerminalTabRenameSession(first.hashCode.toString(), 'API'));
    tabs.add(TerminalTabCreateGroup(first.hashCode.toString(), 'services'));
    await settle();
    final layout = sessions.store.current!.layout;
    expect((layout['tabs'] as List).single['customTitle'], 'API');
    expect((layout['groups'] as List).single['name'], 'services');
    tabs.add(TerminalTabCloseSession(first.hashCode.toString()));
    await settle();
    expect(sessions.store.current!.layout['tabs'], isEmpty);
    await sessions.prepareExit();
    await sessions.finishExit();
    expect(sessions.store.history.single.layout['tabs'], isEmpty);
  });
  test(
    'group reorder is saved with membership and active tab intact',
    () async {
      final second = PluginTab(
        _Plugin(),
        PluginManager(LocalHostSpec(workingDirectory: '/tmp')),
      );
      tabs.add(TerminalTabOpenTab(second));
      tabs.add(TerminalTabCreateGroup(first.hashCode.toString(), 'one'));
      tabs.add(TerminalTabCreateGroup(second.hashCode.toString(), 'two'));
      await settle();
      final state = tabs.state as TerminalTabLoaded;
      final groups = state.grouping.groups;
      final previous = sessions.store.current!.layout;

      tabs.add(TerminalTabMoveGroupBefore(groups[1].id, groups[0].id));
      await settle();

      final layout = sessions.store.current!.layout;
      expect((layout['groups'] as List).map((group) => group['name']), [
        'two',
        'one',
      ]);
      expect(layout['tabs'], previous['tabs']);
      expect(layout['activeIndex'], previous['activeIndex']);
      await sessions.prepareExit();
      await sessions.finishExit();
      expect(sessions.store.history.single.layout['groups'], layout['groups']);
    },
  );

  test(
    'SFTP records the full path including a change with the same basename',
    () async {
      final plugin = FileManagerPlugin();
      final tab = PluginTab(plugin, PluginManager(SSHHostSpec(SshHost(id: 5))));
      tabs.add(TerminalTabOpenTab(tab));
      await settle();
      plugin.currentPath.value = '/srv/a/app';
      await settle();
      plugin.currentPath.value = '/srv/b/app';
      await settle();
      expect(
        (sessions.store.current!.layout['tabs'] as List)
            .last['workingDirectory'],
        '/srv/b/app',
      );
    },
  );
  test(
    'polls only the foreground active shell and preserves query ownership',
    () async {
      final firstPlugin = TerminalPlugin();
      final firstTab = PluginTab(
        firstPlugin,
        PluginManager(LocalHostSpec(workingDirectory: '/start-a')),
      );
      final secondPlugin = TerminalPlugin();
      final secondTab = PluginTab(
        secondPlugin,
        PluginManager(LocalHostSpec(workingDirectory: '/start-b')),
      );
      final firstShell = _DirectorySession();
      final secondShell = _DirectorySession();
      firstPlugin.session = firstShell;
      secondPlugin.session = secondShell;
      tabs.add(TerminalTabOpenTab(firstTab));
      tabs.add(TerminalTabOpenTab(secondTab, activate: false));
      await settle();

      sessions.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(firstShell.queries, isEmpty);
      sessions.setTerminalRouteVisible(true);
      await settle();
      expect(timers.where((timer) => timer.isActive), hasLength(1));
      expect(firstShell.queries, hasLength(1));
      expect(secondShell.queries, isEmpty);

      firstPlugin.title.value = 'new title without cwd';
      timers.last.advance(4);
      await settle();
      expect(firstShell.queries, hasLength(1));
      expect(secondShell.queries, isEmpty);
      final explicit = firstPlugin.liveWorkingDirectory();
      expect(firstShell.queries, hasLength(1));

      tabs.add(TerminalTabSelectSession(secondTab.hashCode.toString()));
      await settle();
      expect((tabs.state as TerminalTabLoaded).activeTab, same(secondTab));
      expect(secondShell.queries, hasLength(1));

      firstPlugin.terminal.onPrivateOSC?.call('7', ['file:///passive/a']);
      await settle();
      expect(sessions.cachedDirectory(firstTab), '/passive/a');
      expect(firstShell.queries, hasLength(1));

      tabs.add(TerminalTabSelectSession(firstTab.hashCode.toString()));
      await settle();
      expect(firstShell.queries, hasLength(1));
      final replacement = _DirectorySession();
      firstPlugin.session = replacement;
      await settle();
      expect(replacement.queries, hasLength(1));

      final latestShell = _DirectorySession();
      firstPlugin.session = latestShell;
      timers.last.advance(3);
      await settle();
      expect(latestShell.queries, isEmpty);

      firstShell.queries.single.complete('/stale-before-reconnect');
      secondShell.queries.single.complete('/background-second');
      await settle();
      timers.last.advance(1);
      await settle();
      expect(latestShell.queries, hasLength(1));
      replacement.queries.single.complete('/stale-replacement');
      latestShell.queries.single.complete('/latest');
      await settle();
      expect(await explicit, isNull);
      expect(sessions.cachedDirectory(firstTab), '/latest');
      expect(sessions.cachedDirectory(secondTab), '/background-second');

      sessions.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(timers.where((timer) => timer.isActive), isEmpty);
      timers.last.advance(3);
      await settle();
      expect(latestShell.queries, hasLength(1));
      sessions.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await settle();
      expect(latestShell.queries, hasLength(2));
      latestShell.queries.last.complete(null);
      sessions.setTerminalRouteVisible(false);
      expect(timers.where((timer) => timer.isActive), isEmpty);
      timers.last.advance(3);
      await settle();
      expect(latestShell.queries, hasLength(2));
      expect(secondShell.queries, hasLength(1));
    },
  );

  test(
    'manual save uses cached terminal cwd without querying shells',
    () async {
      final plugin = TerminalPlugin();
      final tab = PluginTab(
        plugin,
        PluginManager(LocalHostSpec(workingDirectory: '/start')),
      );
      final shell = _DirectorySession();
      plugin.session = shell;
      tabs.add(TerminalTabOpenTab(tab));
      await settle();
      sessions.rememberDirectory(tab, '/cached');
      final snapshot = await sessions.save('saved');
      expect(
        (snapshot.layout['tabs'] as List).last['workingDirectory'],
        '/cached',
      );
      expect(shell.queries, isEmpty);
    },
  );

  test('write error is visible, prevents exit, and can be retried', () async {
    storage.fail = true;
    await sessions.capture(force: true);
    expect(sessions.persistenceError, isNotNull);
    await expectLater(
      sessions.prepareExit(),
      throwsA(isA<io.FileSystemException>()),
    );
    storage.fail = false;
    sessions.resumeAfterCanceledExit();
    await sessions.capture(force: true);
    expect(sessions.persistenceError, isNull);
    await sessions.prepareExit();
    await sessions.finishExit();
    expect(sessions.store.history, hasLength(1));
  });
}

class _FaultingBox extends Fake implements Box<dynamic> {
  _FaultingBox(this.delegate);
  final Box<dynamic> delegate;
  bool fail = false;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      delegate.get(key, defaultValue: defaultValue);
  @override
  Iterable<dynamic> get keys => delegate.keys;
  @override
  Future<void> putAll(Map<dynamic, dynamic> values) async {
    if (fail) throw const io.FileSystemException('Disk unavailable');
    await delegate.putAll(values);
  }

  @override
  Future<void> put(dynamic key, dynamic value) => delegate.put(key, value);
  @override
  Future<void> deleteAll(Iterable<dynamic> keys) => delegate.deleteAll(keys);
  @override
  Future<void> delete(dynamic key) => delegate.delete(key);
  @override
  Future<void> flush() => delegate.flush();
  @override
  Future<void> close() => delegate.close();
}

class _DirectorySession extends Fake
    implements ExecutionSession, WorkingDirectoryAware {
  final queries = <Completer<String?>>[];

  @override
  Future<String?> currentWorkingDirectory() {
    final query = Completer<String?>();
    queries.add(query);
    return query.future;
  }

  @override
  Future<void> close() async {}
}

class _ManualTimer implements Timer {
  _ManualTimer(this.callback);
  final void Function(Timer) callback;

  @override
  bool isActive = true;

  @override
  int tick = 0;

  void advance(int ticks) {
    for (var index = 0; index < ticks && isActive; index++) {
      tick++;
      callback(this);
    }
  }

  @override
  void cancel() => isActive = false;
}
