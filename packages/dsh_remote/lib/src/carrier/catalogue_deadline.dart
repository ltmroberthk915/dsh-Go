import '../channel/rpc_client.dart';

/// Only complete, verified pages buy time. Unrelated traffic and partial
/// frames cannot keep an abandoned snapshot alive.
final class CatalogueDeadline {
  CatalogueDeadline(Duration callTimeout, Duration? timeout)
    : _total = _shorter(timeout ?? _maximum, callTimeout < defaultCallTimeout ? callTimeout : _maximum);

  static const defaultCallTimeout = Duration(seconds: 65);
  // The Host retires its snapshot after 30 s of inactivity.
  static const _continuation = Duration(seconds: 25);
  static const _maximum = Duration(minutes: 5);
  static const expired = RemoteRpcException('RPC_TIMEOUT', 'Remote catalogue timed out.', isLocal: true, retryable: true);

  static Duration _shorter(Duration a, Duration b) => a < b ? a : b;

  final Duration _total;
  final clock = Stopwatch()..start();
  Duration get initialTimeout => _shorter(_total, defaultCallTimeout);
  late Duration _expires = initialTimeout;

  Duration remaining(Duration elapsed) {
    if (elapsed >= _expires) throw expired;
    return _expires - elapsed;
  }

  void acceptPage(Duration elapsed) {
    remaining(elapsed);
    _expires = _shorter(_total, elapsed + _continuation);
  }
}
