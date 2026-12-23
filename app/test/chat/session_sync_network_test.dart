import 'dart:io';

import 'package:dsh_app/pets/pet_overlay_actions.dart';
import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/session_sync_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Future<void> scenario(Future<void> Function(SyncHarness h) run, {ReplyHold? hold, bool initialSnapshot = true}) =>
      HttpOverrides.runWithHttpOverrides(() async {
        final h = await SyncHarness.start(hold: hold, initialSnapshot: initialSnapshot);
        try {
          await run(h);
        } finally {
          await h.close();
        }
      }, RealSyncHttp());

  test(
    'fresh snapshot permits stop and preserves inbox wake order',
    () => scenario((h) async {
      await h.chat.cancel();
      expect(h.methods, ['session/cancel', 'session/updateQueue', 'session/prompt']);
    }),
  );

  for (final phase in [
    'terminal-follow-error',
    'same-generation-follow-retry',
    'new-mux-ready-snapshot-held',
    'websocket-refused-http-live',
  ]) {
    for (final action in ['cancel', 'sendNow', 'interrupt', 'steer', 'withdraw']) {
      test(
        '$phase blocks new $action before any write RPC',
        () => scenario((h) async {
          await h.enter(phase);
          expect(h.state.controlReady, isFalse);
          final prompt = h.state.pending.single;
          switch (action) {
            case 'cancel':
              expect(await h.chat.cancel(), isEmpty);
            case 'sendNow':
              expect(await h.chat.sendNow(prompt), isEmpty);
            case 'interrupt':
              expect(await h.chat.send('interrupt', mode: SendMode.interrupt), isFalse);
            case 'steer':
              expect(await h.chat.steerQueued(prompt), isFalse);
            case 'withdraw':
              expect(await h.chat.withdrawQueued(prompt), isFalse);
          }
          expect(h.methods, isEmpty);
          syncTrace('$phase/$action', h.fact());
        }),
      );
    }
  }

  test(
    'manual recovery actually reopens a failed follow without resetting the mux',
    () => scenario((h) async {
      await h.enter('terminal-follow-error');
      h.followMode = 'hold';
      final generation = h.client.mux.generation;
      final recovery = h.chat.resync();
      expect(identical(recovery, h.chat.resync()), isTrue, reason: 'one bounded recovery in flight');
      await waitSync(() => h.follows.length == 2, 'fresh follow');
      expect(h.state.controlReady, isFalse);
      expect(h.observedTurns, [1]);
      h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
      expect(await recovery, isTrue);
      expect(h.state.controlReady, isTrue);
      expect(h.observedTurns, [1, 2]);
      expect(h.state.pending.single.inboxId, 'queue-run-2');
      expect(identical(generation, h.client.mux.generation), isTrue);
      await h.chat.cancel();
      expect((h.boundary[1]['request'] as Map)['itemId'], 'queue-run-2');
    }),
  );

  for (final defect in ['normal-end', 'revision-gap', 'durable-gap']) {
    test(
      '$defect revokes controls until a new complete snapshot',
      () => scenario((h) async {
        h.followMode = 'hold';
        final old = h.follows.last;
        switch (defect) {
          case 'normal-end':
            old.socket.send({'type': 'end', 'streamId': old.id});
          case 'revision-gap':
            old.socket.item(old.id, {
              'type': 'assistant-stream',
              'frame': {'type': 'start', 'attemptId': 'a', 'revision': 2, 'turn': 1, 'step': 1},
            });
          case 'durable-gap':
            old.socket.item(old.id, syncEvent('turn/start', 2, 2));
        }
        await waitSync(() => !h.state.controlReady, 'immediate revocation');
        await h.chat.cancel();
        expect(h.methods, isEmpty);
        await waitSync(() => h.follows.length == 2, 'reopened follow');
        expect(h.state.controlReady, isFalse);
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
        await waitSync(() => h.state.controlReady, 'fresh applied snapshot');
        expect(h.observedTurns, [1, 2]);
      }),
    );
  }

  for (final action in ['cancel', 'sendNow', 'interrupt']) {
    test('same-mux follow retirement stops old $action continuation', () async {
      final hold = ReplyHold()..arm(action == 'sendNow' ? 'session/updateQueue' : 'session/cancel');
      await scenario((h) async {
        final Future<Object?> operation = switch (action) {
          'cancel' => h.chat.cancel(),
          'sendNow' => h.chat.sendNow(h.state.pending.single),
          _ => h.chat.send('interrupt', mode: SendMode.interrupt),
        };
        await hold.received!.future;
        await h.enter('same-generation-follow-retry', unchangedInbox: false);
        hold.finish();
        await operation;
        expect(h.methods, [action == 'sendNow' ? 'session/updateQueue' : 'session/cancel']);
        expect(h.state.controlReady, isFalse);
        expect(h.state.stopping, isFalse);
      }, hold: hold);
    });
  }

  test(
    'connected history refusal allows explicit sync after authorization returns',
    () => scenario((h) async {
      h.follows.last.socket.event({
        'type': 'waterfall',
        'event': 'user-questions/request',
        'eventId': 'answered-elsewhere',
        'agentId': 'S',
        'request': {
          'questions': [
            {'id': 'choice', 'question': 'Choose', 'options': <Object?>[]},
          ],
        },
      });
      await waitSync(() => h.state.singleQuestion != null, 'question');
      await h.enter('same-generation-follow-retry');
      final authority = h.host.acceptedAuthority;
      h.host.acceptedAuthority = 'refused';
      final pending = h.follows.last;
      pending.socket.item(pending.id, {
        ...syncSnapshot(2),
        'cursor': 3,
        'records': [syncEvent('step/start', 3, 2)],
      });
      await waitSync(() => h.state.streamLost, 'history refusal');
      expect(h.client.mux.state, DshConnectionState.connected);
      expect(h.state.controlReady, isFalse);
      pending.socket.event({'type': 'cancel', 'eventId': 'answered-elsewhere'});
      await waitSync(() => h.client.mux.pendingRequests.isEmpty, 'answered during refusal');
      h.host.acceptedAuthority = authority;
      h.followMode = 'snapshot';
      expect(await h.chat.resync(), isTrue);
      expect(h.state.questions, isEmpty);
      expect(h.follows, hasLength(3));
      expect(h.methods, isEmpty);
    }),
  );

  test('history repair must finish before snapshot unlock; retired late repair cannot overwrite recovery', () async {
    final hold = ReplyHold()..arm('session/page');
    await scenario((h) async {
      await h.enter('new-mux-ready-snapshot-held');
      h.host.handlers['session/page'] = (args) => {
        'ok': true,
        'value': {
          'records': [syncEvent('turn/end', 1, 1), syncEvent('turn/start', 2, 2)],
          'hasMore': false,
        },
      };
      final pending = h.follows.last;
      pending.socket.item(pending.id, {
        ...syncSnapshot(2),
        'cursor': 3,
        'records': [syncEvent('step/start', 3, 2)],
      });
      await hold.received!.future;
      expect(h.state.controlReady, isFalse);
      await h.chat.cancel();
      expect(h.methods, ['session/page']);
      // Switching away supersedes the outstanding repaired snapshot.
      h.container.read(currentSessionProvider.notifier)
        ..select('S')
        ..select('other')
        ..select('S');
      final recovery = h.chat.resync();
      await waitSync(() => h.follows.length == 3, 'replacement follow');
      h.follows.last.socket.item(h.follows.last.id, {
        ...syncSnapshot(2),
        'projections': {
          'asOfSeq': 2,
          'values': {
            'inbox': {
              'next-turn': [syncItem('replacement')],
              'next-step': <Object?>[],
            },
          },
        },
      });
      expect(await recovery, isTrue);
      hold.finish();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(h.state.controlReady, isTrue);
      expect(h.state.pending.single.inboxId, 'replacement');
    }, hold: hold);
  });

  test(
    'first ordinary message waits for initial snapshot and uses its real running state',
    () => scenario((h) async {
      final sent = h.chat.send('first message');
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(h.methods, isEmpty);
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
      expect(await sent, isTrue);
      expect(h.methods, ['session/prompt']);
      expect((h.boundary.single['request'] as Map)['mode'], 'queue');
    }, initialSnapshot: false),
  );

  test(
    'manual deadline leaves the follow alive for a 12 second snapshot',
    () => scenario((h) async {
      h.followMode = 'hold';
      final recovery = h.chat.resync();
      await waitSync(() => h.follows.length == 2, 'recovery follow');
      final pending = h.follows.last;
      final delayed = Future<void>.delayed(const Duration(seconds: 12), () {
        pending.socket.item(pending.id, syncSnapshot(2));
      });
      expect(await recovery, isFalse);
      expect(h.state.controlReady, isFalse);
      expect(h.state.resyncing, isFalse);
      final again = h.chat.resync();
      await delayed;
      await waitSync(() => h.state.controlReady, 'late snapshot');
      expect(await again, isTrue);
      expect(h.follows, hasLength(2));
      expect(pending.socket.received.where((f) => f['type'] == 'cancel' && f['streamId'] == pending.id), isEmpty);
      expect(h.observedTurns, [1, 2]);
      expect(h.methods, isEmpty);
    }),
  );

  test(
    'transient failures beyond six reopen on the same connection without writes',
    () => scenario((h) async {
      final generation = h.client.mux.generation;
      h.followMode = 'error';
      h.failFollow(h.follows.last.socket, h.follows.last.id);
      await waitSync(() => h.follows.length >= 8, 'persistent retry');
      expect(h.state.controlReady, isFalse);
      h.followMode = 'snapshot';
      await waitSync(() => h.state.controlReady, 'recovery');
      expect(h.client.mux.generation, same(generation));
      expect(h.methods, isEmpty);
    }),
  );

  test(
    'leaving a session retires the pending recovery',
    () => scenario((h) async {
      final selection = h.container.read(currentSessionProvider.notifier)..select('S');
      h.followMode = 'hold';
      final recovery = h.chat.resync();
      await waitSync(() => h.follows.length == 2, 'recovery');
      final pending = h.follows.last;
      selection.select('other');
      await waitSync(
        () => pending.socket.received.any((f) => f['type'] == 'cancel' && f['streamId'] == pending.id),
        'cancel',
      );
      expect(await recovery, isFalse);
      pending.socket.item(pending.id, syncSnapshot(2));
      expect(h.state.controlReady, isFalse);
      selection.select('S');
      await waitSync(() => h.follows.length == 3, 'resume');
      expect(h.observedTurns, [1]);
    }),
  );

  test('explicit overlay stop resumes a paused follow only for a valid target', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final h = await SyncHarness.start(
        overrides: [petStateProvider.overrideWithValue(const PetState(target: PetTarget(HostRef.local, 'S')))],
      );
      try {
        h.container.read(currentSessionProvider.notifier)
          ..select('S')
          ..select('other');
        h.followMode = 'hold';
        h.failFollow(h.follows.last.socket, h.follows.last.id);
        await waitSync(() => !h.state.controlReady, 'pause');
        final actions = h.container.read(petOverlayActionsProvider);
        final result = actions.handle(MethodCall('stop', {'host': HostRef.local.encode(), 'sessionId': 'S'}));
        await waitSync(() => h.follows.length == 2, 'explicit background follow');
        expect(h.methods, isEmpty);
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(1));
        expect(await result, isTrue);
        expect(h.methods.where((method) => method == 'session/cancel'), hasLength(1));
        expect(h.container.read(currentSessionProvider), 'other');
        h.failFollow(h.follows.last.socket, h.follows.last.id);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(h.follows, hasLength(2));
      } finally {
        await h.close();
      }
    }, RealSyncHttp());
  });

  test(
    'a healthy background follow pauses when it later needs recovery',
    () => scenario((h) async {
      final selection = h.container.read(currentSessionProvider.notifier)
        ..select('S')
        ..select('other');
      expect(h.state.controlReady, isTrue);
      h.followMode = 'error';
      h.failFollow(h.follows.last.socket, h.follows.last.id);
      await waitSync(() => !h.state.controlReady, 'retire background follow');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(h.follows, hasLength(1));
      h.followMode = 'snapshot';
      selection.select('S');
      await waitSync(() => h.state.controlReady, 'resume');
      expect(h.follows, hasLength(2));
    }),
  );

  test(
    'leaving a disconnected session suppresses the old follow on reconnect',
    () => scenario((h) async {
      final selection = h.container.read(currentSessionProvider.notifier)..select('S');
      final connection = h.container.read(activeConnectionProvider);
      h.container.updateOverrides([activeConnectionProvider.overrideWithValue(const AsyncData(null))]);
      await h.container.pump();
      selection.select('other');
      h.container.updateOverrides([activeConnectionProvider.overrideWithValue(connection)]);
      await h.container.pump();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(h.follows, hasLength(1));
      selection.select('S');
      await waitSync(() => h.state.controlReady, 'resume after reconnect');
      expect(h.follows, hasLength(2));
    }),
  );

  test(
    'resumed snapshot drops withdrawn messages but preserves unseen optimistic sends',
    () => scenario((h) async {
      final selection = h.container.read(currentSessionProvider.notifier)..select('S');
      expect(await h.chat.send('to withdraw', mode: SendMode.queue), isTrue);
      final queued = h.state.pending.firstWhere((p) => p.text == 'to withdraw');
      final follow = h.follows.last;
      follow.socket.item(follow.id, {
        'type': 'event',
        'event': {
          'type': 'agent/inbox/spliced',
          'seq': 1,
          'time': 1792700000001,
          'data': {
            'target': 'next-turn',
            'start': 1,
            'removedCount': 0,
            'inserted': [
              {
                ...syncItem('local'),
                'source': {'kind': 'user', 'rpcId': queued.requestId},
              },
            ],
          },
        },
      });
      await waitSync(() => h.state.pending.any((p) => p.inboxId == 'local'), 'placed local message');
      expect(await h.chat.send('awaiting echo', mode: SendMode.queue), isTrue);
      selection.select('other');
      h.failFollow(follow.socket, follow.id);
      await waitSync(() => !h.state.controlReady, 'paused');
      h.backendRun = 2;
      selection.select('S');
      await waitSync(() => h.state.controlReady, 'resumed');
      expect(h.state.pending.map((p) => p.text), unorderedEquals(['queue-run-2', 'awaiting echo']));
      expect(h.methods, ['session/prompt', 'session/prompt']);
    }),
  );

  for (final reconnect in [false, true]) {
    test('retry now wakes backoff once (reconnect: $reconnect)', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final h = await SyncHarness.start(
          muxOptions: const MuxOptions(autoReconnect: false, retryCaps: [Duration(seconds: 30)]),
        );
        try {
          h.followMode = 'hold';
          h.failFollow(h.follows.last.socket, h.follows.last.id);
          await waitSync(() => h.state.retrySeconds > 0, 'backoff');
          if (reconnect) {
            h.client.mux.reconnect();
            await waitSync(() => h.client.mux.generation?.number == 2, 'reconnect');
          }
          final ready = h.chat.resync();
          expect(h.chat.resync(), same(ready));
          await waitSync(() => h.follows.length == 2, 'immediate retry');
          expect(h.state.retrySeconds, 0);
          expect(h.state.controlReady, isFalse);
          h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
          expect(await ready, isTrue);
          expect(h.state.feedback, ChatFeedback.synced);
          expect(h.methods, isEmpty);
        } finally {
          await h.close();
        }
      }, RealSyncHttp());
    });
  }
  for (final reason in ['completed', 'aborted']) {
    test(
      'stop confirmation follows the actual turn end: $reason',
      () => scenario((h) async {
        await h.chat.cancel();
        expect(h.state.stopping, isTrue);
        final end = syncEvent('turn/end', 1, 1);
        ((end['event'] as Map)['data'] as Map)['reason'] = {
          'kind': reason,
          'reason': {'kind': 'user'},
        };
        h.follows.last.socket.item(h.follows.last.id, end);
        await waitSync(() => !h.state.stopping, 'turn end');
        expect(h.state.feedback, reason == 'aborted' ? ChatFeedback.stopped : ChatFeedback.none);
      }),
    );
  }

  test(
    'stop rejection releases the button and retry clears failure',
    () => scenario((h) async {
      final cancel = h.host.handlers['session/cancel']!;
      h.host.handlers['session/cancel'] = (_) => {
        'ok': false,
        'error': {'code': 'denied', 'message': 'failed'},
      };
      await h.chat.cancel();
      expect(h.state.feedback, ChatFeedback.stopFailed);
      expect(h.state.stopping, isFalse);
      h.host.handlers['session/cancel'] = cancel;
      await h.chat.cancel();
      expect(h.state.feedback, ChatFeedback.none);
      expect(h.state.stopping, isTrue);
      expect(h.methods.where((m) => m == 'session/cancel'), hasLength(2));
    }),
  );

  test('immediate epoch revocation blocks controls even before a UI sync event', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      SessionFollowEpoch? epoch;
      final h = await SyncHarness.start(
        observe: (event) {
          if (event is SessionSnapshotEvent) epoch = event.followEpoch;
        },
      );
      try {
        expect(h.state.controlReady, isTrue);
        epoch!.retire();
        expect(h.state.controlReady, isTrue, reason: 'The queued UI notification has not run');
        await h.chat.cancel();
        expect(h.methods, isEmpty);
      } finally {
        await h.close();
      }
    }, RealSyncHttp());
  });

  test(
    'first-message wait retires when its connection is removed',
    () => scenario((h) async {
      final sent = h.chat.send('keep the original draft');
      h.container.updateOverrides([activeConnectionProvider.overrideWithValue(const AsyncData(null))]);
      await h.container.pump();
      expect(await sent, isFalse);
      expect(h.methods, isEmpty);
    }, initialSnapshot: false),
  );
  test('snapshot queued before a reconnect cannot adopt its replacement mux', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      late SyncHarness h;
      var disconnectedAtDelivery = false;
      h = await SyncHarness.start(
        initialSnapshot: false,
        observe: (event) {
          if (event is SessionSnapshotEvent && !disconnectedAtDelivery) {
            disconnectedAtDelivery = true;
            // Deterministically lose the mux between watch emission and the
            // controller's delivery, while the old token's event is queued.
            h.client.mux.reconnect();
          }
        },
      );
      final readyStates = <bool>[];
      final subscription = h.container.listen(chatProvider('S'), (_, next) {
        readyStates.add(next.controlReady);
      });
      try {
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(1));
        await waitSync(
          () => h.client.mux.generation?.number == 2 && h.follows.length == 2,
          'new mux with held snapshot',
        );
        expect(readyStates, isNot(contains(true)));
        expect(h.observedTurns, isEmpty);
        expect(h.state.controlReady, isFalse);
        await h.chat.cancel();
        expect(h.methods, isEmpty);
        h.follows.last.socket.item(h.follows.last.id, syncSnapshot(2));
        await waitSync(() => h.state.controlReady, 'replacement baseline');
        expect(h.observedTurns, [1, 2]);
      } finally {
        subscription.close();
        await h.close();
      }
    }, RealSyncHttp());
  });
}
