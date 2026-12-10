import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:terminal_core/terminal_core.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WindowService', () {
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(WindowService.channel, null);
    });

    group('construction', () {
      test('can be instantiated', () {
        final service = WindowService();
        expect(service, isA<WindowService>());
      });

      test('multiple instances are independent', () {
        final service1 = WindowService();
        final service2 = WindowService();
        expect(identical(service1, service2), isFalse);
      });
    });

    group('activate', () {
      test('invokes activate on the native window channel', () async {
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(WindowService.channel, (call) async {
              calls.add(call);
              return null;
            });

        await WindowService().activate();

        expect(calls, hasLength(1));
        expect(calls.single.method, 'activate');
      });

      test('ignores MissingPluginException when channel is absent', () async {
        await expectLater(WindowService().activate(), completes);
      });
    });

    group('createWindow', () {
      test('method exists and returns Future<void>', () async {
        final service = WindowService();
        expect(service.createWindow, isA<Function>());
      });

      test('completes without error', () async {
        final service = WindowService();
        await expectLater(service.createWindow(), completes);
      });
    });

    group('setTitle', () {
      test('invokes setTitle with the title argument', () async {
        final calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(WindowService.channel, (call) async {
              calls.add(call);
              return null;
            });

        await WindowService().setTitle('WebTerminal');

        expect(calls, hasLength(1));
        expect(calls.single.method, 'setTitle');
        expect(calls.single.arguments, 'WebTerminal');
      });

      test('ignores MissingPluginException when channel is absent', () async {
        await expectLater(WindowService().setTitle('WebTerminal'), completes);
      });
    });
  });
}
