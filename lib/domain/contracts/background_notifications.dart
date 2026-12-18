/// The platform's side of background notifications: the permission, the system
/// settings screen, the battery exemption, and what the OS reports about them.
///
/// Contract in the domain; the platform side lives in `AppNotifications.kt` +
/// the `work.jacobmoura.remotepi/background` channel in `MainActivity.kt`.
///
/// There is no keep-alive here: the app is an ordinary backgrounded process,
/// so notifications arrive for as long as Android keeps it alive and unfrozen
/// (see `BackgroundDelivery` for what that means in practice). Cloud push
/// would be the way to survive a kill properly, but it needs an app the user
/// cannot operate and vendor accounts for the OEM channels — a self-hosted
/// relay cannot stand on either.
///
/// Android-only. Everywhere else [isSupported] is false and every call is a
/// no-op, which keeps the settings UI honest and the iOS build compiling.
abstract class BackgroundNotifications {
  /// Whether the platform has notification plumbing at all (Android today).
  bool get isSupported;

  /// Whether the OS will actually display notifications: the Android 13+
  /// permission granted AND notifications not disabled for this app. False
  /// means nothing posts — the app keeps running, it just never shows.
  Future<bool> notificationsEnabled();

  /// Shows the runtime notification prompt. Resolves with whether notifications
  /// can be posted afterwards. A no-op returning true before Android 13.
  Future<bool> requestNotificationPermission();

  /// Opens the system screen for this app's notification settings — the only
  /// actionable path when the permission is granted but notifications are
  /// disabled app-wide.
  Future<void> openNotificationSettings();

  /// Whether the OS already exempts this app from battery optimization. The
  /// freezer is the main threat to a backgrounded process, and the aggressive
  /// OEM battery managers only listen to this list.
  Future<bool> isIgnoringBatteryOptimizations();

  /// Asks for that exemption (system dialog), falling back to the settings list.
  Future<void> requestIgnoreBatteryOptimizations();

  /// What the OS reports about this app's notifications right now.
  ///
  /// Every way a notification can end up silent lives outside the app — the
  /// channel's importance can be lowered, its sound or vibration pattern can be
  /// missing, the phone can be in silent mode, Do Not Disturb can be swallowing
  /// the alert — and all of them look identical from inside: "it never bangs".
  /// This is the readback that tells them apart.
  Future<NotificationDiagnostics> notificationDiagnostics();
}

/// The OS's own answer about this app's notification setup.
class NotificationDiagnostics {
  const NotificationDiagnostics({
    required this.appNotificationsEnabled,
    required this.channelId,
    required this.channelImportance,
    required this.channelHasSound,
    required this.channelVibration,
    required this.ringerMode,
    required this.interruptionFilter,
  });

  /// Notifications allowed for the app at all.
  final bool appNotificationsEnabled;

  /// Id of the channel message notifications actually use. Also a version check:
  /// a device still on the retired channel is visible here.
  final String channelId;

  /// 0 = blocked, 2 = low, 3 = default, 4 = high. Heads-up needs 4.
  final int channelImportance;

  final bool channelHasSound;

  /// Raw vibration pattern, empty when the channel has none (which is what "no
  /// buzz" looked like from the outside before).
  final String channelVibration;

  /// `normal` | `vibrate` | `silent` | `unknown` — silent mode kills the buzz
  /// unless the device is set to always vibrate.
  final String ringerMode;

  /// `off` | `priority-only` | `all-blocked` | `alarms-only` | `unknown`.
  ///
  /// Spelled out rather than passed through as Android's names, which read
  /// backwards: `INTERRUPTION_FILTER_ALL` is "no filtering" (DND off) and
  /// `INTERRUPTION_FILTER_NONE` is "suppress everything". Only `off` leaves the
  /// banner and the buzz alone.
  final String interruptionFilter;

  static NotificationDiagnostics fromMap(Map<Object?, Object?> raw) {
    T? read<T>(String key) => raw[key] is T ? raw[key] as T : null;
    return NotificationDiagnostics(
      appNotificationsEnabled: read<bool>('appNotificationsEnabled') ?? false,
      channelId: read<String>('channelId') ?? '',
      channelImportance: read<int>('channelImportance') ?? -1,
      channelHasSound: read<bool>('channelHasSound') ?? false,
      channelVibration: read<String>('channelVibration') ?? '',
      ringerMode: read<String>('ringerMode') ?? 'unknown',
      interruptionFilter: read<String>('interruptionFilter') ?? 'unknown',
    );
  }

  /// One-line summary for the settings screen — everything a support question
  /// would otherwise have to ask for.
  String get summary {
    final importance = switch (channelImportance) {
      0 => 'blocked',
      2 => 'low',
      3 => 'default',
      4 => 'high',
      _ => 'unknown',
    };
    return 'channel=$channelId importance=$importance '
        'sound=${channelHasSound ? 'yes' : 'no'} '
        'vibrate=${channelVibration.isEmpty ? 'no' : channelVibration} · '
        'ringer=$ringerMode · dnd=$interruptionFilter';
  }
}
