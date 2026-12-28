// System connectivity for the download UI (v1.11 batch 2).
//
// Build 49 device report: in airplane mode a download stayed enqueued
// (`watchdog -> keepWaiting`) and the card kept spinning with no explanation;
// switching the network back on resumed it by itself. The resume is right, the
// silence is not.
//
// This is a **display-only** reading of the system connection state
// (ConnectivityManager: INTERNET + VALIDATED). Nothing in the download path
// consults it for control flow: queuing, retrying and resuming stay exactly as
// they were, so an offline batch still waits and still continues on its own.
// It exists so the progress area, the card overlay and the notification can
// say "等待网络…联网后自动继续" instead of an unexplained spinner.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' show ClientException;

/// Whether [error] means that a server could not be reached. A timeout is not
/// included: a slow server causes it as well.
bool isNetworkError(Object error) =>
    error is SocketException ||
    error is HttpException ||
    error is TlsException ||
    error is ClientException;

/// One reading of the active network, for transfers that may cost money.
class ActiveNetwork {
  const ActiveNetwork({this.online = true, this.metered});
  final bool online;

  /// Opaque id of the network when it is metered, null when it is not. Consent
  /// to use one metered network never covers another.
  final String? metered;
}

class NetworkStatus extends ChangeNotifier {
  NetworkStatus._();

  static final NetworkStatus instance = NetworkStatus._();

  static const MethodChannel _channel = MethodChannel('easysave/connectivity');

  bool _online = true;
  String _networkType = 'unknown';
  bool _listening = false;
  bool _detached = false;

  /// The active metered network, null on an unmetered one. Kept apart from this
  /// notifier: the download queue must not react to it.
  final ValueNotifier<String?> metered = ValueNotifier(null);

  /// Asks the system now. A push may still be on its way when a request starts.
  Future<ActiveNetwork> query() async {
    ActiveNetwork network;
    try {
      final state = await _channel.invokeMapMethod<String, Object?>('active');
      network = ActiveNetwork(
        online: state?['online'] != false,
        metered: state?['metered'] as String?,
      );
    } on MissingPluginException {
      network = ActiveNetwork(online: _online, metered: metered.value);
    } catch (_) {
      // Unknown is not free.
      network = ActiveNetwork(online: _online, metered: 'unknown');
    }
    metered.value = network.metered;
    return network;
  }

  /// Asks the system now whether there is any network to try. [online] may lag
  /// behind right after a switch, such as turning on airplane mode.
  Future<bool> hasNetwork() async {
    try {
      final state = await _channel.invokeMapMethod<String, Object?>('active');
      return state?['connected'] != false;
    } on MissingPluginException {
      return _online;
    } catch (_) {
      return true;
    }
  }

  /// Whether the system currently has a validated connection.
  bool get online => _online;

  /// The active network transport type: 'wifi', 'cellular', 'ethernet', or 'none'.
  String get networkType => _online ? (_networkType == 'none' ? 'unknown' : _networkType) : 'none';

  /// Starts reading the system state. Call once from `main`.
  Future<void> start() async {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'online') _apply(call.arguments == true);
      if (call.method == 'networkType') _applyType(call.arguments as String? ?? 'none');
      if (call.method == 'metered') metered.value = call.arguments as String?;
      return null;
    });
    try {
      final online = await _channel.invokeMethod<bool>('isOnline');
      final type = await _channel.invokeMethod<String>('networkType');
      if (type != null && !_detached) _applyType(type);
      if (online != null && !_detached) _apply(online);
    } catch (_) {
      // No platform implementation (tests, desktop, older engine): stay
      // online, which is the pre-v1.11 display behaviour.
    }
  }

  void _apply(bool online) {
    if (_online == online) return;
    _online = online;
    notifyListeners();
  }

  void _applyType(String type) {
    if (_networkType == type) return;
    _networkType = type;
    notifyListeners();
  }

  /// Test seam: pretend the system reported [online].
  @visibleForTesting
  void setOnlineForTesting(bool online) => _apply(online);

  /// Test seam: pretend the system reported [type].
  @visibleForTesting
  void setNetworkTypeForTesting(String type) => _applyType(type);

  /// Test seam: update online and networkType atomically and notify listeners once.
  @visibleForTesting
  void setStatusForTesting({required bool online, required String type}) {
    final changed = _online != online || _networkType != type;
    _online = online;
    _networkType = type;
    if (changed) notifyListeners();
  }

  @visibleForTesting
  void resetForTesting() {
    _channel.setMethodCallHandler(null);
    _listening = false;
    _detached = false;
    _online = true;
    _networkType = 'unknown';
    metered.value = null;
  }

  /// Stops listening (the app is going away).
  void detach() {
    _detached = true;
    _listening = false;
    _channel.setMethodCallHandler(null);
  }
}
