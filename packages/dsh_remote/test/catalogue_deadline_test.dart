import 'package:dsh_remote/src/carrier/catalogue_deadline.dart';
import 'package:dsh_remote/src/channel/rpc_client.dart';
import 'package:test/test.dart';

void main() {
  const initial = Duration(seconds: 65);
  final expired = throwsA(
    isA<RemoteRpcException>()
        .having((e) => e.code, 'code', 'RPC_TIMEOUT')
        .having((e) => e.isLocal, 'local', isTrue)
        .having((e) => e.retryable, 'retryable', isTrue),
  );

  test('complete pages sustain slow session and plugin catalogues beyond the initial timeout', () {
    // A full 64 KiB page becomes 87,384 Base64 bytes before Relay wrapping.
    for (final (pages, kibPerSecond) in [(13, 16), (48, 64)]) {
      final deadline = CatalogueDeadline(initial, null);
      final step = Duration(milliseconds: (87384 * 1000 / (kibPerSecond * 1024)).ceil() + 120);
      var now = Duration.zero;
      for (var i = 0; i < pages; i++) {
        expect(deadline.remaining(now), greaterThan(step));
        now += step;
        deadline.acceptPage(now);
      }
      expect(now, greaterThan(initial));
      expect(deadline.remaining(now), const Duration(seconds: 25));
    }
  });

  test('late pages never revive a stalled transfer and progress cannot reset the hard limit', () {
    final first = CatalogueDeadline(initial, null);
    expect(first.remaining(Duration.zero), initial);
    expect(() => first.acceptPage(initial), expired);
    final stalled = CatalogueDeadline(initial, null)..acceptPage(const Duration(seconds: 5));
    expect(() => stalled.acceptPage(const Duration(seconds: 30)), expired);
    final deadline = CatalogueDeadline(initial, null);
    for (var i = 1; i <= 29; i++) {
      deadline.acceptPage(Duration(seconds: i * 10));
    }
    expect(deadline.remaining(const Duration(seconds: 293)), const Duration(seconds: 7));
    expect(() => deadline.acceptPage(const Duration(minutes: 5)), expired);
  });

  test('a shorter deadline still bounds the whole read including decoding', () {
    const cap = Duration(seconds: 8);
    for (final deadline in [CatalogueDeadline(initial, cap), CatalogueDeadline(cap, null)]) {
      expect(deadline.remaining(Duration.zero), cap);
      deadline.acceptPage(const Duration(seconds: 6));
      expect(deadline.remaining(const Duration(seconds: 7)), const Duration(seconds: 1));
      expect(() => deadline.remaining(cap), expired);
    }
  });
}
