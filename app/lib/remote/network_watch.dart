import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/widgets.dart';

/// On Linux the NetworkManager plugin starts a D-Bus signal listener before
/// it queries the interfaces. A missing bus can fail that listener out of band
/// and leave the query pending. Return that failure to the caller as usual.
Future<List<ConnectivityResult>> currentConnectivity({Connectivity? monitor}) {
  final source = monitor ?? Connectivity();
  if (!Platform.isLinux) return source.checkConnectivity();

  final result = Completer<List<ConnectivityResult>>();
  runZonedGuarded(
    () async {
      final interfaces = await source.checkConnectivity();
      if (!result.isCompleted) result.complete(interfaces);
    },
    (error, stack) {
      if (!result.isCompleted) result.completeError(error, stack);
    },
  );
  return result.future;
}

/// Moments worth re-checking remote links: the network changed (Wi-Fi ↔
/// cellular, VPN up/down) or the app came back to the foreground, where
/// Android may have frozen sockets for a while.
///
/// Emits nothing for the initial connectivity state.
Stream<void> networkKicks({Connectivity? monitor, Stream<List<ConnectivityResult>>? changes}) {
  late final StreamController<void> controller;
  StreamSubscription<List<ConnectivityResult>>? connectivity;
  AppLifecycleListener? lifecycle;
  Set<ConnectivityResult>? last;
  Timer? settling;

  controller = StreamController<void>.broadcast(
    onListen: () {
      // The Linux plugin can also throw from its async onListen instead of
      // sending a stream error. Keep foreground retries available either way.
      runZonedGuarded(
        () {
          connectivity = (changes ?? (monitor ?? Connectivity()).onConnectivityChanged).listen((results) {
            final previous = last;
            final next = last = results.toSet();
            if (previous == null || setEquals(previous, next)) return;
            settling?.cancel();
            if (next.isEmpty || next.contains(ConnectivityResult.none)) return;
            // A switch can announce multiple overlapping interfaces before
            // Android settles on the new default route.
            settling = Timer(const Duration(milliseconds: 300), () => controller.add(null));
          }, onError: (_) {});
        },
        (error, stack) {
          if (error is! Exception) Error.throwWithStackTrace(error, stack);
        },
      );
      lifecycle = AppLifecycleListener(
        onResume: () {
          settling?.cancel();
          controller.add(null);
        },
      );
    },
    onCancel: () {
      unawaited(connectivity?.cancel());
      settling?.cancel();
      lifecycle?.dispose();
      connectivity = null;
      lifecycle = null;
      last = null;
    },
  );
  return controller.stream;
}
