import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/widgets.dart';

/// Moments worth re-checking remote links: the network changed (Wi-Fi ↔
/// cellular, VPN up/down) or the app came back to the foreground, where
/// Android may have frozen sockets for a while.
///
/// Emits nothing for the initial connectivity state.
Stream<void> networkKicks({Stream<List<ConnectivityResult>>? changes}) {
  late final StreamController<void> controller;
  StreamSubscription<List<ConnectivityResult>>? connectivity;
  AppLifecycleListener? lifecycle;
  Set<ConnectivityResult>? last;
  Timer? settling;

  controller = StreamController<void>.broadcast(
    onListen: () {
      try {
        connectivity = (changes ?? Connectivity().onConnectivityChanged).listen((results) {
          final previous = last;
          final next = last = results.toSet();
          if (previous == null || setEquals(previous, next)) return;
          settling?.cancel();
          if (next.isEmpty || next.contains(ConnectivityResult.none)) return;
          // A switch can announce multiple overlapping interfaces before
          // Android settles on the new default route.
          settling = Timer(const Duration(milliseconds: 300), () => controller.add(null));
        }, onError: (_) {});
      } catch (_) {
        // No plugin (tests, desktop without NetworkManager): resume-only.
      }
      lifecycle = AppLifecycleListener(onResume: () {
        settling?.cancel();
        controller.add(null);
      });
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
