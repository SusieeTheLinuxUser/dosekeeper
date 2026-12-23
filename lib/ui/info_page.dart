import 'dart:math';

import 'package:flutter/material.dart';

import '../services/alarm_bridge.dart';

/// What's installed. The version comes from Android, so it always matches App info,
/// including the -debug suffix debug builds get (see android/app/build.gradle.kts).
class InfoPage extends StatefulWidget {
  const InfoPage({super.key});

  static const sourceUrl = 'https://github.com/SusieeTheLinuxUser/dosekeeper';

  /// [roll] is a random number from 0 up to 1. One roll in 10,000 gets the rare line.
  static String easterEgg(double roll) => roll < 1e-4
      ? 'You expected an Easter Egg but it was me... Dio!'
      : 'But nobody came...';

  @override
  State<InfoPage> createState() => _InfoPageState();
}

class _InfoPageState extends State<InfoPage> {
  final _version = AlarmBridge.appVersion();
  var _snoozeMinutes = AlarmBridge.getSnoozeMinutes();
  var _volumeRamp = AlarmBridge.getVolumeRamp();
  var _versionTaps = 0;

  /// Android makes you a developer after tapping the build number. Here, nobody came.
  void _tapVersion() {
    if (++_versionTaps % 10 != 0) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(InfoPage.easterEgg(Random().nextDouble()))));
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openSource() async {
    try {
      final opened = await AlarmBridge.openUrl(InfoPage.sourceUrl);
      if (opened || !mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No browser found to open the link.')),
      );
    } catch (e, st) {
      // The hand-off itself failed (a native error): the link did not open,
      // and the tap must not read as lost.
      debugPrint('Opening the source link failed: $e\n$st');
      _toast("Couldn't open the link. Try again.");
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Info')),
        body: ListView(
          children: [
            ListTile(
              title: const Text('Version'),
              onTap: _tapVersion,
              subtitle: FutureBuilder<String>(
                future: _version,
                builder: (_, snapshot) => Text(
                  snapshot.data ?? (snapshot.hasError ? 'Unknown' : '…'),
                ),
              ),
            ),
            ListTile(
              title: const Text('Source code'),
              subtitle: const Text('github.com/SusieeTheLinuxUser/dosekeeper'),
              trailing: const Icon(Icons.open_in_new),
              onTap: _openSource,
            ),
            // How long the alarm screen's Snooze waits before ringing again.
            // Native-backed (see AlarmBridge.getSnoozeMinutes): the alarm screen
            // snoozes without Dart running.
            ListTile(
              title: const Text('Snooze length'),
              subtitle: const Text('How long the alarm waits before ringing again'),
              trailing: FutureBuilder<int>(
                future: _snoozeMinutes,
                builder: (_, snapshot) => PopupMenuButton<int>(
                  initialValue: snapshot.data,
                  tooltip: 'Snooze length',
                  onSelected: (minutes) async {
                    try {
                      await AlarmBridge.setSnoozeMinutes(minutes);
                    } catch (e, st) {
                      // The menu closes either way; the stored value stays
                      // what it was, so the tap must not read as saved.
                      debugPrint('Saving the snooze length failed: $e\n$st');
                      _toast("Couldn't save the snooze length. Try again.");
                      return;
                    }
                    if (!mounted) return;
                    setState(() => _snoozeMinutes = AlarmBridge.getSnoozeMinutes());
                  },
                  itemBuilder: (_) => [
                    for (final m in AlarmBridge.snoozeChoices)
                      PopupMenuItem(value: m, child: Text('$m min')),
                  ],
                  child: Text(
                    snapshot.data == null ? '…' : '${snapshot.data} min',
                  ),
                ),
              ),
            ),
            // Opt-in, default off: an alarm must stay full volume unless the user
            // explicitly chooses otherwise (the app exists because alarms must fire).
            FutureBuilder<bool>(
              future: _volumeRamp,
              builder: (_, snapshot) => SwitchListTile(
                title: const Text('Gradually louder alarm'),
                subtitle: const Text(
                  'Starts quiet and reaches full volume over 30 seconds',
                ),
                value: snapshot.data ?? false,
                onChanged: (enabled) async {
                  try {
                    await AlarmBridge.setVolumeRamp(enabled);
                  } catch (e, st) {
                    // The switch keeps its stored value: a save that failed
                    // must not read as saved.
                    debugPrint('Saving the volume-ramp switch failed: $e\n$st');
                    _toast("Couldn't save the setting. Try again.");
                    return;
                  }
                  if (!mounted) return;
                  setState(() => _volumeRamp = AlarmBridge.getVolumeRamp());
                },
              ),
            ),
            const ListTile(title: Text('License'), subtitle: Text('MIT')),
            const ListTile(
              title: Text('Your data'),
              subtitle: Text(
                'Stored on this phone, plus the backup folder and Google backup '
                'if you turn them on, and any history file you export. DoseKeeper has no '
                'account or server.',
              ),
            ),
            const ListTile(
              title: Text('Not a medical device'),
              subtitle: Text(
                'DoseKeeper is a reminder. It gives no dosing advice.',
              ),
            ),
          ],
        ),
      );
}
