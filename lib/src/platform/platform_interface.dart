import 'device_capabilities.dart';
import 'device_status.dart';

/// The `AVAudioSession` category used on iOS while videos play.
///
/// Ignored on other platforms.
enum IosAudioCategory {
  /// Plays even with the silent switch on and interrupts other audio.
  /// The usual choice for a video feed with sound.
  playback,

  /// Respects the silent switch and mixes with other audio. Suits muted
  /// autoplay feeds that should not stop the user's music.
  ambient,

  /// Respects the silent switch and interrupts other audio.
  soloAmbient,
}

/// Abstract interface for native device monitoring.
///
/// Provides access to hardware capabilities, thermal/memory status streams,
/// and system audio focus management. Implementations use platform channels
/// to communicate with iOS (Swift) and Android (Kotlin) native code.
abstract class VideoPoolPlatform {
  /// Const constructor so implementations can be `const`.
  const VideoPoolPlatform();

  /// Queries device hardware capabilities (one-time call).
  ///
  /// Returns information about hardware decoder count, supported codecs,
  /// and total memory which the pool manager uses to set initial limits.
  Future<DeviceCapabilities> getCapabilities();

  /// Starts periodic monitoring of device status (thermal, memory, battery).
  ///
  /// After calling this, events will be delivered via [statusStream].
  Future<void> startMonitoring();

  /// Stops monitoring. No further events will be emitted on [statusStream].
  Future<void> stopMonitoring();

  /// Stream of device status updates emitted while monitoring is active.
  ///
  /// Each event contains the latest thermal level, available memory,
  /// memory pressure classification, battery level, and low-power mode flag.
  Stream<DeviceStatus> get statusStream;

  /// Requests system audio focus for video playback.
  ///
  /// On iOS this configures `AVAudioSession` for playback.
  /// On Android this calls `AudioManager.requestAudioFocus`.
  /// Returns `true` if focus was granted.
  Future<bool> requestAudioFocus();

  /// Sets the iOS audio session category applied by the next
  /// [requestAudioFocus] call.
  ///
  /// The default implementation ignores it, so platforms without an audio
  /// session do not need to override this.
  void setIosAudioCategory(IosAudioCategory category) {}

  /// Releases system audio focus previously acquired via [requestAudioFocus].
  Future<void> releaseAudioFocus();

  /// Stream of audio focus changes from the system.
  ///
  /// Emits `true` when audio focus is gained, `false` when lost.
  /// Default implementation returns an empty stream.
  Stream<bool> get audioFocusStream => const Stream.empty();
}
