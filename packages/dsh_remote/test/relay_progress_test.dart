import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/rpc_event_host.dart';

void main() {
  late EventHost host;
  setUp(() async {
    host = EventHost();
    await host.start();
  });
  tearDown(() => host.close());

  const timeout = Duration(milliseconds: 600);
  const interval = Duration(milliseconds: 220);
  const probe = 'harness.transport.describe';
  final timeoutError = throwsA(isA<RemoteRpcException>().having((e) => e.code, 'code', 'RPC_TIMEOUT'));
  for (final method in [probe, 'harness.remote.stream.open']) {
    test('$method survives an in-order directory ahead of its reply', () async {
      final directory = SecureMessageCodec().encode(
        RemoteMessage('rpc.response', {'requestId': 'previous', 'result': 'd' * 180000}).encode(),
      );
      final result = expectLater(host.rpc.call(method, const {}, timeout: timeout), completion('ready'));
      final request = await host.request.future;
      for (final fragment in directory) {
        await Future<void>.delayed(interval);
        host.sendBytes(fragment);
      }
      host.sendBytes(RemoteMessage('rpc.response', {'requestId': request.id, 'result': 'ready'}).encode());
      await result;
      expect(host.channel.inboundFragments, directory.length);
      expect(host.channel.isClosed, isFalse);
    });
  }

  test('an incomplete response cannot hide a stalled tunnel indefinitely', () async {
    final frames = SecureMessageCodec().encode(
      RemoteMessage('event', {'event': 'large', 'data': 'a' * 1000000}).encode(),
    );
    final timeoutCheck = expectLater(host.rpc.call(probe, const {}, timeout: timeout), timeoutError);
    await host.request.future;
    final timer = Timer.periodic(interval, (tick) => host.sendBytes(frames[tick.tick - 1]));
    try {
      await timeoutCheck.timeout(const Duration(milliseconds: 2600));
      expect(host.channel.inboundFragments, greaterThan(3));
    } finally {
      timer.cancel();
    }
  });

  test('progress does not extend a mutation or replay it', () async {
    final fragments = SecureMessageCodec().encode(
      RemoteMessage('event', {'event': 'large', 'data': 'd' * 180000}).encode(),
    );
    final result = expectLater(host.rpc.call('harness.remote.call', const {}, timeout: timeout), timeoutError);
    await host.request.future;
    await Future<void>.delayed(interval * 2);
    host.sendBytes(fragments.first);
    await result.timeout(const Duration(milliseconds: 400));
    expect(host.peer.receivingCounter, 1);
  });
}
