import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'device_capabilities.dart';
import 'device_status.dart';
import 'platform_interface.dart';

/// Default [VideoPoolPlatform] implementation backed by platform channels.
///
/// Uses a [MethodChannel] for request/response calls (capabilities, start/stop,
/// audio focus) and an [EventChannel] for streaming device status updates from
/// the native layer.
///
/// The channels are process-wide, so every [DeviceMonitor] shares them:
/// native monitoring starts when the first instance calls [startMonitoring]
/// and stops only after the last one calls [stopMonitoring]. Several
/// `VideoPoolScope`s can therefore live side by side without one of them
/// switching monitoring off for the others.
class DeviceMonitor implements VideoPoolPlatform {
  /// Creates a [DeviceMonitor] that uses the shared platform channels.
  DeviceMonitor();

  /// Method channel for one-shot calls to the native layer.
  static const MethodChannel _methodChannel = MethodChannel(
    'dev.video_pool/device_monitor',
  );

  /// Event channel for streaming device status updates.
  static const EventChannel _eventChannel = EventChannel(
    'dev.video_pool/device_status',
  );

  /// Instances that are currently monitoring. Native monitoring runs while
  /// this is non-empty.
  static final Set<DeviceMonitor> _monitoring = <DeviceMonitor>{};

  /// Shared status stream. An [EventChannel] supports one native listener,
  /// so all instances must listen through the same stream.
  static Stream<DeviceStatus>? _statusStream;

  /// Whether the static method-call handler has been installed.
  static bool _handlerInstalled = false;

  /// Number of instances currently monitoring (for tests and diagnostics).
  @visibleForTesting
  static int get activeMonitorCount => _monitoring.length;

  /// Resets the shared state. Only for tests.
  @visibleForTesting
  static void resetForTesting() {
    _monitoring.clear();
    _statusStream = null;
    _handlerInstalled = false;
  }

  /// Audio focus changes for this instance; created lazily and closed by
  /// [stopMonitoring].
  StreamController<bool>? _audioFocusController;

  /// Category passed to the next [requestAudioFocus] call (iOS only).
  IosAudioCategory _iosAudioCategory = IosAudioCategory.playback;

  @override
  Future<DeviceCapabilities> getCapabilities() async {
    final result = await _methodChannel.invokeMethod<Map<dynamic, dynamic>>(
      'getCapabilities',
    );
    if (result == null) {
      return const DeviceCapabilities(
        maxHardwareDecoders: 0,
        supportedCodecs: [],
        totalMemoryBytes: 0,
      );
    }
    return DeviceCapabilities.fromMap(Map<String, dynamic>.from(result));
  }

  @override
  Future<void> startMonitoring() async {
    _installHandler();
    if (!_monitoring.add(this)) return;
    if (_monitoring.length == 1) {
      await _methodChannel.invokeMethod<void>('startMonitoring');
    }
  }

  @override
  Future<void> stopMonitoring() async {
    if (!_monitoring.remove(this)) return;
    final controller = _audioFocusController;
    _audioFocusController = null;
    await controller?.close();
    if (_monitoring.isEmpty) {
      await _methodChannel.invokeMethod<void>('stopMonitoring');
    }
  }

  @override
  Stream<DeviceStatus> get statusStream {
    return _statusStream ??= _eventChannel
        .receiveBroadcastStream()
        .map<DeviceStatus>((dynamic event) {
          return DeviceStatus.fromMap(
            Map<String, dynamic>.from(event as Map<dynamic, dynamic>),
          );
        });
  }

  @override
  void setIosAudioCategory(IosAudioCategory category) {
    _iosAudioCategory = category;
  }

  @override
  Future<bool> requestAudioFocus() async {
    final result = await _methodChannel.invokeMethod<bool>(
      'requestAudioFocus',
      <String, Object?>{'category': _iosAudioCategory.name},
    );
    return result ?? false;
  }

  @override
  Future<void> releaseAudioFocus() async {
    await _methodChannel.invokeMethod<void>('releaseAudioFocus');
  }

  @override
  Stream<bool> get audioFocusStream =>
      (_audioFocusController ??= StreamController<bool>.broadcast()).stream;

  static void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _methodChannel.setMethodCallHandler(_handleMethodCall);
  }

  /// Handles method calls from the native side (e.g. audio focus changes)
  /// and forwards them to every monitoring instance.
  static Future<dynamic> _handleMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onAudioFocusChange':
        final args = Map<String, dynamic>.from(call.arguments as Map);
        final gained = args['status'] == 'gained';
        for (final monitor in _monitoring.toList()) {
          monitor._audioFocusController?.add(gained);
        }
      default:
        break;
    }
  }
}
