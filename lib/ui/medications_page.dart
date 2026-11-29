import 'package:flutter/material.dart';

import '../data/database.dart';
import '../models/medication.dart';
import '../services/scheduler.dart';
import 'medication_edit_page.dart';

class MedicationsPage extends StatefulWidget {
  const MedicationsPage({super.key, required this.scheduler, this.onChanged});
  final DoseScheduler scheduler;
  final VoidCallback? onChanged;

  @override
  State<MedicationsPage> createState() => MedicationsPageState();
}

class MedicationsPageState extends State<MedicationsPage> {
  List<Medication> _meds = [];
  // Why the last refresh failed, or null if it worked (or hasn't run). A failed
  // load must not show "No medications yet" -- that reads as the data being
  // gone when it is only unread.
  String? _loadError;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    try {
      final meds = await DoseDatabase.instance.medications();
      if (!mounted) return;
      setState(() {
        _meds = meds;
        _loadError = null;
      });
    } catch (e, st) {
      // Say it failed and let the user retry; make no claim about the alarms
      // (a failed load may also mean refused alarms went unreported). debugPrint
      // keeps the cause findable -- the error is otherwise swallowed here.
      debugPrint('Medications refresh failed: $e\n$st');
      if (!mounted) return;
      setState(() {
        _loadError =
            "Couldn't load your medications. Tap Retry to try again.";
      });
    }
  }

  Future<void> _openEditor([Medication? existing]) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => MedicationEditPage(existing: existing)),
    );
    if (saved == true) {
      await _refreshAfterChange();
    }
  }

  Future<void> _delete(Medication med) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${med.name}?'),
        content: const Text(
          'Its upcoming alarms will be cancelled. Past history is kept.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || med.id == null) return;

    // The two awaits fail in two orders, and each leaves a different truth.
    // If only the delete fails, the alarms above were cancelled -- the dose
    // rows are untouched (still pending), so the next sync re-arms them. If
    // the cancel itself throws, nothing was deleted and the alarm state is
    // unknown (some may be off); the same next sync restores every one of
    // them, because no dose row was touched.
    String? message;
    try {
      await widget.scheduler.cancelFutureAlarmsFor(med.id!);
      try {
        await DoseDatabase.instance.deleteMedication(med.id!);
      } catch (e, st) {
        debugPrint('Deleting the medication failed: $e\n$st');
        message = "Couldn't delete, and its alarms were turned off. "
            'Open Today to turn them back on.';
      }
    } catch (e, st) {
      debugPrint("Cancelling the medication's alarms failed: $e\n$st");
      message = "Couldn't delete. Nothing was deleted, but its alarms may be "
          'off. Open Today to turn them back on.';
    }
    // Reconcile right away: the deleted med now looks missing to the orphan pass,
    // which cancels and deletes its still-pending future doses. Past doses keep
    // their row -- the soft delete keeps the history the dialog promises.
    await _refreshAfterChange();
    // Shown after the refresh: if the sync inside it also failed, its
    // "Change saved" snackbar is up -- replace it. After a delete that
    // failed, "Change saved" reads wrong, and this is the message that must
    // stay visible.
    if (!mounted || message == null) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// sync + refresh after every saved change. By the time sync runs the change
  /// itself is already saved, so one throw there (e.g. sqflite: disk full) must
  /// not skip the list refresh -- and it must not be silent either: the user
  /// has to hear that the alarms side didn't happen, with a Retry that runs
  /// this same guarded sequence again.
  Future<void> _refreshAfterChange() async {
    var alarmsUpdated = true;
    try {
      await widget.scheduler.sync();
    } catch (e, st) {
      debugPrint('Sync after a saved change failed: $e\n$st');
      alarmsUpdated = false;
    }
    await refresh();
    widget.onChanged?.call();
    if (!mounted || alarmsUpdated) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text("Change saved, but alarms couldn't be updated."),
      action: SnackBarAction(label: 'Retry', onPressed: _refreshAfterChange),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _loadError != null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_loadError!, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: refresh, child: const Text('Retry')),
                ],
              ),
            )
          : _meds.isEmpty
              ? const Center(child: Text('No medications yet'))
              : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: _meds.length,
              itemBuilder: (_, i) {
                final med = _meds[i];
                return Card(
                  child: ListTile(
                    title: Text(med.dosage.isEmpty
                        ? med.name
                        : '${med.name}  ·  ${med.dosage}'),
                    subtitle: Text(_describe(med)),
                    onTap: () => _openEditor(med),
                    trailing: IconButton(
                      tooltip: 'Delete medication',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => _delete(med),
                    ),
                  ),
                );
              },
            ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openEditor(),
        icon: const Icon(Icons.add),
        label: const Text('Add'),
      ),
    );
  }

  static String _describe(Medication med) {
    final times = med.timesOfDay.map(Medication.formatTime).join(', ');
    final everyDay = med.daysOfWeek.length == 7;
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final days = everyDay
        ? 'every day'
        : (med.daysOfWeek.toList()..sort()).map((d) => names[d - 1]).join(', ');
    return [times, days, if (med.notes.isNotEmpty) med.notes].join('  ·  ');
  }
}
