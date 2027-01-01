import 'package:flutter/services.dart';

/// Thin wrapper over the native alarm layer (see android/.../AlarmScheduler.kt).
class AlarmBridge {
  static const _channel = MethodChannel('dev.susiee.dosekeeper/alarms');

  /// False if Android refused the alarm (e.g. its per-app alarm limit): it won't ring.
  /// [ringStart] is when the dose became due, if earlier than [triggerAt] (a late
  /// re-arm after a time-zone jump): the 2 h missed grace counts from it, not from
  /// when the alarm now fires. Defaults to [triggerAt].
  /// [ringAgain]: it rang before and must ring once more (its answer was taken back).
  /// Otherwise Android answers true without arming a dose whose ring isn't stored yet: it
  /// takes it for one that rang during this sync.
  static Future<bool> scheduleDose({
    required int doseId,
    required DateTime triggerAt,
    required String medName,
    required String dosage,
    DateTime? ringStart,
    bool ringAgain = false,
  }) async =>
      await _channel.invokeMethod<bool>('scheduleDose', {
        'doseId': doseId,
        'triggerAt': triggerAt.millisecondsSinceEpoch,
        'ringStart': (ringStart ?? triggerAt).millisecondsSinceEpoch,
        'ringAgain': ringAgain,
        'medName': medName,
        'dosage': dosage,
      }) ??
      false;

  static Future<List<int>> snoozedDoseIds() async =>
      await _channel.invokeListMethod<int>('snoozedDoseIds') ?? const [];

  /// Update only the text of a snooze that is still armed, never schedule a ring.
  static Future<void> refreshSnooze(int doseId, String medName, String dosage) =>
      _channel.invokeMethod('refreshSnooze', {
        'doseId': doseId,
        'medName': medName,
        'dosage': dosage,
      });

  static Future<void> cancelDose(int doseId) =>
      _channel.invokeMethod('cancelDose', {'doseId': doseId});

  /// Only the one that would ring if the first one got lost (AlarmScheduler.schedule).
  static Future<void> cancelSecondAlarm(int doseId) =>
      _channel.invokeMethod('cancelSecondAlarm', {'doseId': doseId});

  static Future<bool> canScheduleExact() async =>
      await _channel.invokeMethod<bool>('canScheduleExact') ?? false;

  static Future<void> openExactAlarmSettings() =>
      _channel.invokeMethod('openExactAlarmSettings');

  static Future<bool> isIgnoringBatteryOptimizations() async =>
      await _channel.invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? false;

  static Future<void> requestIgnoreBatteryOptimizations() =>
      _channel.invokeMethod('requestIgnoreBatteryOptimizations');

  /// True when the battery is at or below 20% and not plugged in. A phone that
  /// powers off overnight can't ring, which no amount of alarm-pipeline hardening
  /// can fix -- the only defence is telling the user to charge while there's time.
  static Future<bool> isBatteryLow() async =>
      await _channel.invokeMethod<bool>('isBatteryLow') ?? false;

  static Future<void> openBatterySettings() =>
      _channel.invokeMethod('openBatterySettings');

  /// True when a reboot happened whose boot re-arm never ran (on OEM builds the boot
  /// broadcasts arrive only when "auto-launch" is allowed): alarms were off until the
  /// app was opened. The Today screen warns on this and offers [openAppDetails].
  static Future<bool> bootRearmStale() async =>
      await _channel.invokeMethod<bool>('bootRearmStale') ?? false;

  /// The app's own system details page, where auto-launch is switched on.
  static Future<void> openAppDetails() =>
      _channel.invokeMethod('openAppDetails');

  /// App-wide notifications are needed for the lockscreen and for the sound of
  /// the Android 12 fallback alarm.
  static Future<bool> hasNotificationPermission() async =>
      await _channel.invokeMethod<bool>('hasNotificationPermission') ?? false;

  static Future<void> requestNotificationPermission() =>
      _channel.invokeMethod('requestNotificationPermission');

  /// Android 14+: the lockscreen takeover also needs this switch on. Always true below 14.
  static Future<bool> canUseFullScreenIntent() async =>
      await _channel.invokeMethod<bool>('canUseFullScreenIntent') ?? true;

  static Future<void> openFullScreenIntentSettings() =>
      _channel.invokeMethod('openFullScreenIntentSettings');

  /// True when the "Medication alarms" notification channel is off or lowered below
  /// high importance: full-screen intents launch only from a high-importance channel,
  /// so the ringing notification (and with it the lockscreen takeover) is then silently
  /// dropped, while the alarm audio still rings. A channel that doesn't exist yet
  /// can't be blocked. Always false below Android 8.
  static Future<bool> isAlarmChannelBlocked() async =>
      await _channel.invokeMethod<bool>('isAlarmChannelBlocked') ?? false;

  /// Opens that channel's own system settings page.
  static Future<void> openAlarmChannelSettings() =>
      _channel.invokeMethod('openAlarmChannelSettings');

  /// Notification for doses past their grace period, as of [shownAt]. Stays until
  /// [clearOutstandingNotification] is called or the user swipes it away, which
  /// discards those doses for good: see [outstandingDismissedThrough].
  /// [doseId] is set only when it covers exactly one dose, which gives it Taken/Skip
  /// action buttons; with several doses the tap just opens the app.
  static Future<void> updateOutstandingNotification({
    required String title,
    required String text,
    required DateTime shownAt,
    int? doseId,
  }) =>
      _channel.invokeMethod('updateOutstandingNotification', {
        'title': title,
        'text': text,
        'shownAt': shownAt.millisecondsSinceEpoch,
        'doseId': ?doseId,
      });

  /// The [updateOutstandingNotification] `shownAt` of the last notification the user
  /// swiped away. Epoch if they never have.
  static Future<DateTime> outstandingDismissedThrough() async =>
      DateTime.fromMillisecondsSinceEpoch(
        await _channel.invokeMethod<int>('outstandingDismissedThrough') ?? 0,
      );

  static Future<void> clearOutstandingNotification() =>
      _channel.invokeMethod('clearOutstandingNotification');

  /// The doses the home-screen widget shows, as of [asOf]. Null when they couldn't be read.
  static Future<void> updateWidget(DateTime asOf, List<Map<String, Object>>? doses) =>
      _channel.invokeMethod('updateWidget', {
        'asOf': asOf.millisecondsSinceEpoch,
        'doses': doses,
      });

  /// Calls [open] when the widget or the missed-dose notification is tapped while the app is
  /// already open. (An app started by that tap opens on Today anyway.)
  static void onOpenToday(void Function() open) =>
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'openToday') open();
      });

  /// Tells the native side a headless backgroundSync run is over, so it can tear the
  /// engine down. Only the backgroundSync entry point calls this; the foreground app
  /// never does.
  static Future<void> backgroundSyncDone() =>
      _channel.invokeMethod('backgroundSyncDone');

  /// The installed version as Android reports it, e.g. "1.1.0" or "1.1.0-debug".
  static Future<String> appVersion() async =>
      await _channel.invokeMethod<String>('appVersion') ?? 'Unknown';

  /// Snooze length in minutes. Stored natively because the native alarm screen
  /// snoozes while Dart may not be running; unknown values fall back to 10 there.
  static Future<int> getSnoozeMinutes() async =>
      await _channel.invokeMethod<int>('getSnoozeMinutes') ?? 10;

  /// The lengths the user can pick; must match SnoozePrefs.ALLOWED natively.
  static const snoozeChoices = [5, 10, 15, 30];

  /// Sets the snooze length in minutes. Anything outside [snoozeChoices] is
  /// ignored natively and leaves the previous value alone.
  static Future<void> setSnoozeMinutes(int minutes) =>
      _channel.invokeMethod('setSnoozeMinutes', {'minutes': minutes});

  /// Whether the alarm starts quiet and steps up to full volume over 30 seconds.
  /// Stored natively because AlarmService rings while Dart may not be running.
  /// Default off: an alarm stays full volume unless the user chooses otherwise.
  static Future<bool> getVolumeRamp() async =>
      await _channel.invokeMethod<bool>('getVolumeRamp') ?? false;

  static Future<void> setVolumeRamp(bool enabled) =>
      _channel.invokeMethod('setVolumeRamp', {'enabled': enabled});

  /// Opens [url] in the browser. The app itself still makes no network requests.
  /// False if nothing on the phone can open it.
  static Future<bool> openUrl(String url) async =>
      await _channel.invokeMethod<bool>('openUrl', {'url': url}) ?? false;

  /// Fires a real alarm N seconds out, through the exact same pipeline as a real
  /// dose, to prove end-to-end that it rings on this device.
  static Future<void> testAlarm(int seconds) =>
      _channel.invokeMethod('testAlarm', {'seconds': seconds});

  /// Outcomes the native alarm screen (or a missed-notification Taken/Skip button)
  /// recorded while Dart was not running.
  /// They stay stored until [ackPendingAction].
  static Future<List<PendingAlarmAction>> readPendingActions() async {
    final raw = await _channel.invokeMethod<List<dynamic>>('readPendingActions');
    return (raw ?? [])
        .map((e) => PendingAlarmAction.fromMap(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  /// Call once the database has [action], so an interrupted sync can't lose it.
  static Future<void> ackPendingAction(PendingAlarmAction action) =>
      _channel.invokeMethod('ackPendingAction', {
        'doseId': action.doseId,
        'at': action.at.millisecondsSinceEpoch,
      });

  /// When each alarm actually fired (recorded by AlarmReceiver the instant the OS
  /// delivers it), independent of whether/how the user responded. This is what makes
  /// a missed dose attributable: "the alarm never rang" versus "it rang and was
  /// ignored" are very different findings, and without this there's no way to tell
  /// them apart after the fact.
  static Future<List<FiredAlarmEvent>> readFiredEvents() async {
    final raw = await _channel.invokeMethod<List<dynamic>>('readFiredEvents');
    return (raw ?? [])
        .map((e) => FiredAlarmEvent.fromMap(Map<String, dynamic>.from(e as Map)))
        .toList();
  }

  /// Removes a fire record only after SQLite stored the same event timestamp.
  static Future<void> ackFiredEvent(FiredAlarmEvent event) =>
      _channel.invokeMethod('ackFiredEvent', {
        'doseId': event.doseId,
        'firedAt': event.firedAt.millisecondsSinceEpoch,
      });
}

class PendingAlarmAction {
  const PendingAlarmAction({
    required this.doseId,
    required this.action,
    required this.at,
  });

  final int doseId;
  final String action; // TAKEN | SKIPPED | SNOOZE
  final DateTime at;

  bool get isTaken => action == 'TAKEN';
  bool get isSkipped => action == 'SKIPPED';

  static PendingAlarmAction fromMap(Map<String, dynamic> m) => PendingAlarmAction(
        doseId: (m['doseId'] as num).toInt(),
        action: m['action'] as String? ?? 'TAKEN',
        at: DateTime.fromMillisecondsSinceEpoch((m['at'] as num?)?.toInt() ?? 0),
      );
}

class FiredAlarmEvent {
  const FiredAlarmEvent({required this.doseId, required this.firedAt});

  final int doseId;
  final DateTime firedAt;

  static FiredAlarmEvent fromMap(Map<String, dynamic> m) => FiredAlarmEvent(
        doseId: (m['doseId'] as num).toInt(),
        firedAt: DateTime.fromMillisecondsSinceEpoch((m['firedAt'] as num).toInt()),
      );
}
