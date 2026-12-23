import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'services/alarm_bridge.dart';
import 'services/scheduler.dart';
import 'ui/backup_page.dart';
import 'ui/history_page.dart';
import 'ui/info_page.dart';
import 'ui/medications_page.dart';
import 'ui/today_page.dart';

void main() => runApp(const DoseKeeperApp());

/// Entry point for the headless engine BackgroundSync.kt starts when Android gives us
/// a trigger (an alarm fired, the clock or time zone changed, the daily safety net, a
/// reboot) while the app isn't open. It runs the exact same [DoseScheduler.sync] the
/// foreground app runs -- the scheduling rules live only in Dart. It must not touch
/// UI: there is no screen, and no widgets are ever built.
///
/// The database is deliberately not closed: sqflite shares one native handle per path
/// across engines, so closing it here would break the foreground app's own handle.
@pragma('vm:entry-point')
Future<void> backgroundSync() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  try {
    await DoseScheduler().sync();
  } catch (e, st) {
    debugPrint('backgroundSync failed: $e\n$st');
  } finally {
    // Always answer, even on failure: the native side tears the engine down on this
    // call (and has a hard timeout for the case where even this never arrives).
    await AlarmBridge.backgroundSyncDone();
  }
}

class DoseKeeperApp extends StatelessWidget {
  const DoseKeeperApp({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = ColorScheme.fromSeed(
      seedColor: const Color(0xFF6EE7A8),
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'DoseKeeper',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: colors,
        useMaterial3: true,
        // The default is the inverse surface: a bright white bar on this dark app.
        snackBarTheme: SnackBarThemeData(
          backgroundColor: colors.surfaceContainerHighest,
          contentTextStyle: TextStyle(color: colors.onSurface),
        ),
      ),
      home: const HomeShell(),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});
  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with WidgetsBindingObserver {
  final _scheduler = DoseScheduler();
  final _todayKey = GlobalKey<TodayPageState>();
  final _medsKey = GlobalKey<MedicationsPageState>();
  final _historyKey = GlobalKey<HistoryPageState>();
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Only the tab: a page open on top stays. It can hold unsaved edits or a running restore.
    AlarmBridge.onOpenToday(() {
      if (mounted) setState(() => _tab = 0);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Alarms fire while the app is closed, so what Today and the history show can be
  /// stale whenever the user comes back. Re-sync on every resume.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _historyKey.currentState?.refresh();
      // And once more after Today's sync: only that stores when an alarm rang, and until then
      // the history says "alarm may not have rung".
      _todayKey.currentState?.refresh().then((_) => _historyKey.currentState?.refresh());
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      TodayPage(
        key: _todayKey,
        scheduler: _scheduler,
        onUndo: () => _historyKey.currentState?.refresh(),
      ),
      MedicationsPage(
        key: _medsKey,
        scheduler: _scheduler,
        onChanged: () => _todayKey.currentState?.refresh(),
      ),
      HistoryPage(
        key: _historyKey,
        scheduler: _scheduler,
        onChanged: () => _todayKey.currentState?.refresh(),
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('DoseKeeper'),
        actions: [
          IconButton(
            tooltip: 'Backup & restore',
            icon: const Icon(Icons.backup_outlined),
            onPressed: () async {
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => BackupPage(scheduler: _scheduler),
                ),
              );
              // A restore may have replaced everything the tabs show.
              _todayKey.currentState?.refresh();
              _medsKey.currentState?.refresh();
              _historyKey.currentState?.refresh();
            },
          ),
          IconButton(
            tooltip: 'Info',
            icon: const Icon(Icons.info_outline),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const InfoPage()),
            ),
          ),
          // Fires a real alarm through the real pipeline, to verify it rings on
          // this device. Debug builds only -- not something a user should need.
          // Confirms first: this sits on the app bar on every screen, and an
          // accidental tap would otherwise fire a real ringing alarm unprompted.
          if (kDebugMode)
            IconButton(
              tooltip: 'Test alarm (10s)',
              icon: const Icon(Icons.alarm_add),
              onPressed: () async {
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Fire test alarm?'),
                    content: const Text('Rings for real in 10 seconds.'),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('Cancel'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('Fire'),
                      ),
                    ],
                  ),
                );
                if (confirmed == true) await AlarmBridge.testAlarm(10);
              },
            ),
        ],
      ),
      body: IndexedStack(index: _tab, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) {
          setState(() => _tab = i);
          if (i == 0) _todayKey.currentState?.refresh();
          if (i == 1) _medsKey.currentState?.refresh();
          if (i == 2) _historyKey.currentState?.refresh();
        },
        destinations: const [
          NavigationDestination(icon: Icon(Icons.today), label: 'Today'),
          NavigationDestination(
            icon: Icon(Icons.medication_outlined),
            label: 'Medications',
          ),
          NavigationDestination(icon: Icon(Icons.history), label: 'History'),
        ],
      ),
    );
  }
}
