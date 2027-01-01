import 'package:dsh_app/pets/pet_signals.dart';
import 'package:dsh_app/pets/pet_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/live_activity_state.dart';
import 'package:dsh_app/state/notify_state.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

const _remote = PetTarget(HostRef.computer('desktop'), 'root');
const _other = PetTarget(HostRef.relay('other'), 'root');
const _idle = LivePush(enabled: true, canStop: false, hasActiveRuns: false);

class _Source extends Notifier<LivePush> {
  @override
  LivePush build() => _idle;
  void push(LivePush value) => state = value;
}

final _source = NotifierProvider<_Source, LivePush>(_Source.new);

class _Channel extends NotifyChannel {
  final sent = <LivePush>[];

  @override
  Future<void> live(LivePush push) async => sent.add(push);
}

LivePush _push(DateTime? start, {PetTarget target = _remote, LiveKind kind = LiveKind.running, String title = 'Run'}) =>
    LivePush(
      enabled: true,
      activity: LiveActivity(
        kind: kind,
        target: target,
        since: start,
        title: title,
        text: 'Working',
        chip: 'Work',
        publicText: 'Working',
        mood: PetStateName.working,
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final start = DateTime.utc(2026, 12, 30);

  void check(String name, void Function(FakeAsync, void Function(LivePush), List<LivePush>, ProviderContainer) run) {
    test(name, () {
      fakeAsync((clock) {
        final channel = _Channel();
        final container = ProviderContainer(
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            notifyChannelProvider.overrideWithValue(channel),
            petClockProvider.overrideWithValue(() => start.add(clock.elapsed)),
            livePushProvider.overrideWith((ref) => ref.watch(_source)),
          ],
        );
        try {
          container.listen<void>(liveActivityBridgeProvider, (_, _) {});
          expect(channel.sent, [_idle]);
          channel.sent.clear();
          void emit(LivePush next) {
            container.read(_source.notifier).push(next);
            clock.elapse(Duration.zero);
          }

          run(clock, emit, channel.sent, container);
        } finally {
          container.dispose();
        }
      });
    });
  }

  check('short remote runs never start or repeatedly clear the Android clock', (clock, emit, sent, _) {
    for (final seconds in [1, 2, 1, 4]) {
      emit(_push(start.add(clock.elapsed)));
      clock.elapse(Duration(seconds: seconds));
      emit(_idle);
      clock.elapse(const Duration(seconds: 2));
    }
    expect(sent, isEmpty);
  });

  check('long remote run uses original time and latest content, then clears', (clock, emit, sent, _) {
    emit(_push(start));
    clock.elapse(const Duration(seconds: 4));
    final updated = _push(start, title: 'Latest');
    emit(updated);
    clock.elapse(const Duration(milliseconds: 999));
    expect(sent, isEmpty);
    clock.elapse(const Duration(milliseconds: 1));
    expect(sent, [updated]);
    expect(sent.single.activity?.since, start);
    emit(_idle);
    expect(sent.last, _idle);
  });

  check('a different host cannot inherit the previous clock', (clock, emit, sent, _) {
    emit(_push(start));
    clock.elapse(const Duration(seconds: 4));
    final next = _push(start.add(clock.elapsed), target: _other);
    emit(next);
    clock.elapse(const Duration(seconds: 1));
    expect(sent, isEmpty);
    clock.elapse(const Duration(seconds: 4));
    expect(sent, [next]);
  });

  for (final kind in [LiveKind.waiting, LiveKind.done, LiveKind.failed]) {
    check('$kind bypasses and cancels a pending clock', (clock, emit, sent, _) {
      emit(_push(start));
      clock.elapse(const Duration(seconds: 1));
      final next = _push(start, kind: kind);
      emit(next);
      expect(sent, [next]);
      clock.elapse(const Duration(seconds: 8));
      expect(sent, [next]);
    });
  }

  check('local, resumed and untimed work are immediate', (clock, emit, sent, _) {
    final pushes = [
      _push(start, target: const PetTarget(HostRef.local, 'local')),
      _push(start.subtract(const Duration(minutes: 1))),
      _push(null),
    ];
    pushes.forEach(emit);
    expect(sent, pushes);
  });

  check('switching notifications off cancels the queued run', (clock, emit, sent, _) {
    emit(_push(start));
    const off = LivePush(enabled: false);
    emit(off);
    clock.elapse(const Duration(seconds: 6));
    expect(sent, [off]);
  });

  check('disposal cannot publish a stale run', (clock, emit, sent, container) {
    emit(_push(start));
    container.dispose();
    clock.elapse(const Duration(seconds: 6));
    expect(sent, isEmpty);
  });
}
