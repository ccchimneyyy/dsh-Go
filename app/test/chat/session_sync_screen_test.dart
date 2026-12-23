import 'dart:async';
import 'dart:io';

import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/features_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/chat/widgets/live_clock.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';
import 'support/session_sync_host.dart';

class _RuntimeSpy extends StaticRuntime {
  var stops = 0;
  @override
  Future<void> stop() async {
    stops++;
  }
}

List<String> _writes(SyncHarness h) => h.methods
    .where((method) => const ['session/cancel', 'session/updateQueue', 'session/prompt'].contains(method))
    .toList();

Future<void> _pumpUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 250; i++) {
    if (ready()) return;
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 5));
  }
  fail('UI/IO did not settle');
}

Future<SyncHarness> _start(
  WidgetTester tester, {
  required _RuntimeSpy runtime,
  String? phase,
  ReplyHold? hold,
  bool newSession = false,
}) async {
  usePhoneView(tester);
  mockClipboard(tester);
  final ui = ChatHarness(session: newSession ? null : 'S', created: 'S', runtime: () => runtime);
  late SyncHarness h;
  await tester.runAsync(
    () => HttpOverrides.runWithHttpOverrides(() async {
      h = await SyncHarness.start(
        initialSnapshot: !newSession,
        hold: hold,
        overrides: [
          skillsProvider.overrideWith((ref, session) async => const []),
          for (final override in ui.overrides)
            if (override.origin != activeConnectionProvider && override.origin != chatProvider) override,
        ],
      );
      if (phase != null) await h.enter(phase);
    }, RealSyncHttp()),
  );
  await tester.pumpWidget(UncontrolledProviderScope(container: h.container, child: testApp(const ChatScreen())));
  await pumpFrames(tester);
  return h;
}

Future<void> _close(WidgetTester tester, SyncHarness h) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 600));
  // Let peripheral reads finish on the real loopback socket before closing it.
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 1));
  }
  var closed = false;
  await tester.runAsync(() async {
    unawaited(h.close().whenComplete(() => closed = true));
  });
  await _pumpUntil(tester, () => closed);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final scenario in [
    (phase: 'terminal-follow-error', input: 'button'),
    (phase: 'new-mux-ready-snapshot-held', input: 'button'),
    (phase: 'terminal-follow-error', input: 'double-escape'),
  ]) {
    testWidgets('ordinary ${scenario.input} is disabled while ${scenario.phase}', (tester) async {
      final runtime = _RuntimeSpy();
      final h = await _start(tester, runtime: runtime, phase: scenario.phase);
      try {
        final composer = tester.widget<Composer>(find.byType(Composer));
        expect(composer.connected, isTrue);
        expect(composer.running, isTrue);
        expect(composer.sessionReady, isFalse);
        expect(find.text('重新同步'), findsOneWidget);
        if (scenario.phase == 'terminal-follow-error') expect(find.text('正在同步消息…'), findsNothing);
        final size = tester.getSize(find.widgetWithText(TextButton, '重新同步'));
        expect(size.width, greaterThanOrEqualTo(48));
        expect(size.height, greaterThanOrEqualTo(48));
        if (scenario.input == 'button') {
          await tester.tap(find.byIcon(AppIcons.stopGenerating), warnIfMissed: false);
        } else {
          await tester.tap(find.byType(TextField));
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pump(const Duration(milliseconds: 100));
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        }
        await pumpFrames(tester);
        expect(_writes(h), isEmpty);
        expect(runtime.stops, 0);
        expect(tester.takeException(), isNull);
      } finally {
        await _close(tester, h);
      }
    });
  }

  testWidgets('reconnect before interrupt delivery restores text and attachment without sending', (tester) async {
    // Keep the unrelated activity strip's rotating copy stable during IO.
    runClock = () => DateTime.fromMillisecondsSinceEpoch(1792700005000);
    addTearDown(() => runClock = DateTime.now);
    final hold = ReplyHold()..arm('session/cancel');
    final h = await _start(tester, runtime: _RuntimeSpy(), hold: hold);
    try {
      tester
          .state<EditableTextState>(find.byType(EditableText))
          .insertContent(KeyboardInsertedContent(mimeType: 'image/png', uri: 'content://test/first', data: tinyPng));
      await tester.enterText(find.byType(TextField), '先停一下');
      await pumpFrames(tester, 2);
      final image = tester.widget<ComposerTray>(find.byType(ComposerTray)).items.single;
      await tester.longPress(find.byIcon(AppIcons.send));
      await pumpFrames(tester);
      await tester.tap(find.text('中断并发送'));
      await _pumpUntil(tester, () => hold.received!.isCompleted);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '先停一下');
      expect(tester.widget<ComposerTray>(find.byType(ComposerTray)).items.single, same(image));
      await tester.runAsync(() async {
        h.client.mux.reconnect();
      });
      await _pumpUntil(tester, () => h.client.mux.generation?.number == 2 && h.state.controlReady);
      hold.finish();
      await _pumpUntil(tester, () => h.state.pending.length == 1);
      await pumpFrames(tester);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, '先停一下');
      expect(tester.widget<ComposerTray>(find.byType(ComposerTray)).items.single, same(image));
      expect(_writes(h), ['session/cancel']);
    } finally {
      hold.finish();
      await _close(tester, h);
    }
  });

  for (final outcome in ['aborted', 'retry', 'completed', 'idle']) {
    testWidgets('interrupt releases draft before old reply: $outcome', (tester) async {
      final retry = outcome == 'retry';
      runClock = () => DateTime.fromMillisecondsSinceEpoch(1792700005000);
      addTearDown(() => runClock = DateTime.now);
      final hold = ReplyHold()..arm('session/cancel');
      final h = await _start(tester, runtime: _RuntimeSpy(), hold: hold);
      try {
        if (!retry) {
          h.host.handlers['session/cancel'] = (_) => {
            'ok': false,
            'error': {'code': 'RPC_TIMEOUT', 'message': 'timeout'},
          };
        }
        await tester.enterText(find.byType(TextField), 'new prompt');
        await pumpFrames(tester, 2);
        await tester.longPress(find.byIcon(AppIcons.send));
        await pumpFrames(tester);
        await tester.tap(find.text('中断并发送'));
        await _pumpUntil(tester, () => hold.received!.isCompleted);
        if (retry) {
          hold.endpoint = null;
          await tester.pump(const Duration(seconds: 10));
          await pumpFrames(tester, 2);
          await tester.tap(find.text('重试'));
          await _pumpUntil(tester, () => _writes(h).where((method) => method == 'session/cancel').length == 2);
        }
        final end = syncEvent('turn/end', 1, 1);
        final current = h.follows.last;
        final aborted = retry || outcome == 'aborted';
        if (aborted) {
          ((end['event'] as Map)['data'] as Map)['reason'] = {
            'kind': 'aborted',
            'reason': {'kind': 'user'},
          };
        }
        await tester.runAsync(() async {
          if (outcome == 'idle') {
            current.socket.event({
              'type': 'emit',
              'event': 'api-session/status',
              'args': ['S', false],
            });
          } else {
            current.socket.item(current.id, end);
          }
        });
        await _pumpUntil(tester, () => !h.state.running);
        expect(h.state.feedback == ChatFeedback.stopped, aborted);
        await pumpFrames(tester);
        expect(tester.widget<Composer>(find.byType(Composer)).busy, isFalse);
        if (retry) {
          expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'new prompt');
          expect(h.state.pending.any((prompt) => prompt.text == 'new prompt'), isFalse);
          hold.finish();
          await pumpFrames(tester);
          expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'new prompt');
        } else {
          await _pumpUntil(tester, () => _writes(h).contains('session/prompt'));
          expect((h.boundary.single['request'] as Map)['mode'], 'queue');
          hold.finish();
          await pumpFrames(tester);
          expect(_writes(h), ['session/cancel', 'session/prompt']);
          expect(h.state.error, isNull);
        }
      } finally {
        hold.finish();
        await _close(tester, h);
      }
    });
  }
  testWidgets('silent follow is replaced after two minutes without trusting its late snapshot', (tester) async {
    // Advance just the follow clock, without timing out unrelated screen reads.
    late SyncHarness h;
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        h = await SyncHarness.start();
        await h.enter('terminal-follow-error');
      }, RealSyncHttp()),
    );
    try {
      h.followMode = 'hold';
      final wait = h.chat.resync();
      await _pumpUntil(tester, () => h.follows.length == 2);
      final silent = h.follows.last;
      await tester.pump(const Duration(seconds: 121));
      expect(await wait, isFalse);
      await _pumpUntil(tester, () => h.follows.length == 3);
      await tester.runAsync(() async => silent.socket.item(silent.id, syncSnapshot(1)));
      await tester.pump();
      expect(h.state.controlReady, isFalse);
      await tester.runAsync(() async => h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2)));
      await _pumpUntil(tester, () => h.state.controlReady);
      expect(h.state.pending.single.inboxId, 'queue-run-2');
      expect(_writes(h), isEmpty);
    } finally {
      await _close(tester, h);
    }
  });

  testWidgets('sync button reopens follow; only applied new snapshot enables ordinary stop', (tester) async {
    final runtime = _RuntimeSpy();
    final h = await _start(tester, runtime: runtime, phase: 'terminal-follow-error');
    try {
      h.followMode = 'hold';
      await tester.tap(find.text('重新同步'));
      await _pumpUntil(tester, () => h.follows.length == 2);
      expect(find.text('重新同步'), findsNothing);
      expect(find.text('正在同步消息…'), findsWidgets);
      await tester.pump(const Duration(seconds: 6));
      expect(find.text('同步时间较长，仍在等待消息…'), findsOneWidget);
      expect(tester.widget<Composer>(find.byType(Composer)).sessionReady, isFalse);
      expect(_writes(h), isEmpty);
      await tester.runAsync(() async {
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
      });
      await _pumpUntil(tester, () => h.state.controlReady);
      await tester.pump();
      expect(tester.widget<Composer>(find.byType(Composer)).sessionReady, isTrue);
      expect(h.state.pending.single.inboxId, 'queue-run-2');
      expect(find.text('消息已同步'), findsOneWidget);
      await tester.tap(find.byIcon(AppIcons.stopGenerating));
      await _pumpUntil(tester, () => _writes(h).length == 3);
      expect(_writes(h), ['session/cancel', 'session/updateQueue', 'session/prompt']);
      expect((h.boundary[1]['request'] as Map)['itemId'], 'queue-run-2');
      expect(find.text('正在停止生成…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(find.text('尚未确认停止，可能仍在生成'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      final current = h.follows.last;
      await tester.runAsync(
        () async => current.socket.event({
          'type': 'emit',
          'event': 'api-session/status',
          'args': ['S', false],
        }),
      );
      await _pumpUntil(tester, () => !h.state.running);
      final end = syncEvent('turn/end', 3, 2);
      ((end['event'] as Map)['data'] as Map)['reason'] = {
        'kind': 'aborted',
        'reason': {'kind': 'user'},
      };
      await tester.runAsync(() async => current.socket.item(current.id, end));
      await _pumpUntil(tester, () => h.state.feedback == ChatFeedback.stopped);
      await tester.pump();
      expect(find.text('已停止生成'), findsOneWidget);
      expect(runtime.stops, 0);
      expect(tester.takeException(), isNull);
    } finally {
      await _close(tester, h);
    }
  });

  for (final timeout in [false, true]) {
    testWidgets('new-session first message stays in composer while waiting; timeout=$timeout', (tester) async {
      final h = await _start(tester, runtime: _RuntimeSpy(), newSession: true);
      try {
        await tester.enterText(find.byType(TextField), 'first message');
        await tester.pump();
        await tester.tap(find.byIcon(AppIcons.send));
        await tester.pump();
        expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'first message');
        expect(_writes(h), isEmpty);
        if (timeout) {
          await tester.pump(const Duration(seconds: 11));
          expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'first message');
          expect(_writes(h), isEmpty);
        } else {
          await tester.runAsync(() async {
            h.follows.last.socket.item(h.follows.last.id, {
              ...syncSnapshot(1),
              'cursor': -1,
              'records': <Object?>[],
              'projections': {
                'asOfSeq': -1,
                'values': {
                  'inbox': {'next-turn': <Object?>[], 'next-step': <Object?>[]},
                },
              },
            });
          });
          await _pumpUntil(tester, () => _writes(h).length == 1);
          expect(_writes(h), ['session/prompt']);
          expect((h.boundary.single['request'] as Map)['mode'], 'queue');
          expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
        }
        expect(tester.takeException(), isNull);
      } finally {
        await _close(tester, h);
      }
    });
  }
  testWidgets('Escape presses cannot combine across a synchronization boundary', (tester) async {
    final input = TextEditingController();
    final focus = FocusNode();
    var ready = true;
    var stopped = 0;
    late StateSetter update;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Composer(
                controller: input,
                focusNode: focus,
                connected: true,
                running: true,
                sessionReady: ready,
                onSend: () {},
                onStop: () => stopped++,
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    update(() => ready = false);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    update(() => ready = true);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(stopped, 0);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(stopped, 1);
    await tester.pumpWidget(const SizedBox());
    input.dispose();
    focus.dispose();
  });
}
