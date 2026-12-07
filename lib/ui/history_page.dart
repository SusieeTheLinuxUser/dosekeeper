import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../models/history.dart';
import '../models/medication.dart';
import '../services/scheduler.dart';

/// Everything ever taken, newest first, grouped by day: scheduled doses with
/// their status (and the actual time they were acted on) and as-needed logs.
/// Read-only, apart from deleting an as-needed log entry. Filterable by
/// medication. Deleted medications keep their history, so they stay in the
/// filter and get names here.
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, required this.scheduler});
  final DoseScheduler scheduler;

  @override
  State<HistoryPage> createState() => HistoryPageState();
}

class HistoryPageState extends State<HistoryPage> {
  final _db = DoseDatabase.instance;
  List<HistoryDay> _days = [];
  // All medications including deleted ones, for names and the filter.
  List<Medication> _meds = [];
  int? _filterMedId;
  bool _loading = true;
  // Why the last load failed, or null if it worked (or hasn't run). A failed
  // load must not show an empty history -- that reads as the history being gone.
  String? _loadError;

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    try {
      await _load();
    } catch (e, st) {
      debugPrint('History refresh failed: $e\n$st');
      if (!mounted) return;
      setState(() {
        _loadError = "Couldn't load the history. Tap Retry to try again.";
        _loading = false;
      });
    }
  }

  Future<void> _load() async {
    final meds = await _db.medications(includeDeleted: true);
    final byId = {for (final m in meds) m.id: m};
    final days = groupHistory(
      await _db.allDoses(),
      await _db.allPrnLogs(),
      byId,
      filterMedicationId: _filterMedId,
    );
    if (!mounted) return;
    setState(() {
      _meds = meds;
      _days = days;
      _loadError = null;
      _loading = false;
    });
  }

  /// Deletes one as-needed log entry after confirming. Scheduled doses are
  /// never editable here: they are the honest record of what happened.
  Future<void> _deletePrnLog(HistoryEntry entry) async {
    final log = entry.log!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this entry?'),
        content: Text(
          '${entry.med.name} · ${DateFormat('d MMM, HH:mm').format(log.takenAt)} '
          'was logged as taken. This cannot be undone.',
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
    if (confirmed != true || log.id == null) return;
    try {
      await widget.scheduler.undoPrnLog(log.id!);
    } catch (e, st) {
      // A tap that silently does nothing reads as a deleted entry, and this
      // is the user's medication log -- say plainly that it didn't happen.
      debugPrint('Deleting the as-needed log failed: $e\n$st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Couldn't delete the entry. Try again.")),
        );
      }
      return;
    }
    await refresh();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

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
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Row(
                    children: [
                      Text('Filter', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(width: 12),
                      Expanded(
                        child: DropdownButton<int?>(
                          isExpanded: true,
                          value: _filterMedId,
                          items: [
                            const DropdownMenuItem<int?>(
                              value: null,
                              child: Text('All medications'),
                            ),
                            for (final m in _meds)
                              DropdownMenuItem<int?>(
                                value: m.id,
                                child: Text(m.deleted ? '${m.name} (deleted)' : m.name),
                              ),
                          ],
                          onChanged: (v) => setState(() {
                            _filterMedId = v;
                            _load();
                          }),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: _days.isEmpty
                      ? const Center(child: Text('Nothing logged yet'))
                      : RefreshIndicator(
                          onRefresh: refresh,
                          child: ListView.builder(
                            padding: const EdgeInsets.all(12),
                            itemCount: _days.length,
                            itemBuilder: (_, i) {
                              final day = _days[i];
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.only(
                                        left: 4, top: 12, bottom: 6),
                                    child: Text(
                                      DateFormat('EEEE, d MMMM yyyy').format(day.day),
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium,
                                    ),
                                  ),
                                  for (final entry in day.entries)
                                    _HistoryTile(
                                      entry: entry,
                                      onDeletePrn: entry.isPrn
                                          ? () => _deletePrnLog(entry)
                                          : null,
                                    ),
                                ],
                              );
                            },
                          ),
                        ),
                ),
              ],
            ),
    );
  }
}

class _HistoryTile extends StatelessWidget {
  const _HistoryTile({required this.entry, this.onDeletePrn});

  final HistoryEntry entry;
  final VoidCallback? onDeletePrn;

  @override
  Widget build(BuildContext context) {
    final med = entry.med;
    final title =
        med.dosage.isEmpty ? med.name : '${med.name}  ·  ${med.dosage}';
    final time = DateFormat('HH:mm').format(entry.at);

    if (entry.isPrn) {
      return Card(
        margin: const EdgeInsets.only(bottom: 8),
        child: ListTile(
          leading: const Icon(Icons.medication_liquid,
              size: 28, semanticLabel: 'As needed'),
          title: Text(title),
          subtitle: Text('$time · as needed'),
          trailing: onDeletePrn == null
              ? null
              : IconButton(
                  tooltip: 'Delete this entry',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: onDeletePrn,
                ),
        ),
      );
    }

    final dose = entry.dose!;
    // "missed" is derived at runtime from a still-pending dose past its grace
    // period, so history shows the effective status, like Today does.
    final status = dose.effectiveStatus(DateTime.now());
    final (Color color, IconData icon, String label) = switch (status) {
      DoseStatus.taken => (const Color(0xFF6EE7A8), Icons.check_circle, 'Taken'),
      DoseStatus.skipped => (Colors.grey, Icons.remove_circle_outline, 'Skipped'),
      DoseStatus.missed => (Colors.redAccent, Icons.error, 'Missed'),
      DoseStatus.pending => (Colors.blueGrey, Icons.schedule, 'Pending'),
    };
    var subtitle = '$time scheduled · $label';
    if (dose.actionedAt != null) {
      subtitle += ' at ${DateFormat('HH:mm').format(dose.actionedAt!)}';
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(icon, color: color, size: 28, semanticLabel: label),
        title: Text(title),
        subtitle: Text(subtitle),
      ),
    );
  }
}
