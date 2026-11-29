import 'package:flutter/material.dart';

import '../data/database.dart';
import '../models/medication.dart';

class MedicationEditPage extends StatefulWidget {
  const MedicationEditPage({super.key, this.existing});
  final Medication? existing;

  @override
  State<MedicationEditPage> createState() => _MedicationEditPageState();
}

class _MedicationEditPageState extends State<MedicationEditPage> {
  final _formKey = GlobalKey<FormState>();
  // While a save is in flight. Save is disabled so a second tap can't write
  // the medication twice; the catch below always clears it again.
  bool _saving = false;
  late final TextEditingController _name =
      TextEditingController(text: widget.existing?.name ?? '');
  late final TextEditingController _dosage =
      TextEditingController(text: widget.existing?.dosage ?? '');
  late final TextEditingController _notes =
      TextEditingController(text: widget.existing?.notes ?? '');
  late List<int> _times = [...?widget.existing?.timesOfDay];
  late Set<int> _days = {...?widget.existing?.daysOfWeek} .isEmpty
      ? {...Medication.everyDay}
      : {...widget.existing!.daysOfWeek};

  @override
  void dispose() {
    _name.dispose();
    _dosage.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _addTime() async {
    if (_saving) return;
    final picked = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
    );
    if (picked == null) return;
    final minutes = picked.hour * 60 + picked.minute;
    if (!_times.contains(minutes)) {
      setState(() => _times = [..._times, minutes]..sort());
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    if (_times.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Add at least one time of day')),
      );
      return;
    }
    if (_days.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Pick at least one day')),
      );
      return;
    }

    final med = (widget.existing ??
            Medication(name: '', timesOfDay: const [], daysOfWeek: const {}))
        .copyWith(
      name: _name.text.trim(),
      dosage: _dosage.text.trim(),
      notes: _notes.text.trim(),
      timesOfDay: _times,
      daysOfWeek: _days,
    );
    setState(() => _saving = true);
    try {
      await DoseDatabase.instance.upsertMedication(med);
    } catch (e, st) {
      // One throw (e.g. sqflite: disk full) used to do -- nothing: the editor
      // stayed open, silently, as if the tap was lost. The write is a single
      // statement, so a throw means nothing was saved. Keep the editor open
      // with everything entered, say so, and leave Save usable for a retry.
      debugPrint('Saving the medication failed: $e\n$st');
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text("Couldn't save. Nothing was changed. Try again.")),
      );
      return;
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    const dayLabels = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];
    // One letter reads ambiguously ("T", "T", "S", "S") to a screen reader; it
    // gets the full names the medication list uses instead.
    const dayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.existing == null ? 'Add medication' : 'Edit medication'),
        actions: [
          IconButton(
            tooltip: 'Save medication',
            onPressed: _saving ? null : _save,
            icon: const Icon(Icons.check),
          ),
        ],
      ),
      // No edits (or an open time picker) while a save is in flight: a successful save pops
      // the top route, which must be this editor.
      body: AbsorbPointer(absorbing: _saving, child: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            TextFormField(
              controller: _name,
              autofocus: widget.existing == null,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Name',
                hintText: 'e.g. Sertraline',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? 'Give it a name' : null,
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _dosage,
              decoration: const InputDecoration(
                labelText: 'Dose (optional)',
                hintText: 'e.g. 50mg, 2 tablets',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _notes,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: 'Notes (optional)',
                hintText: 'e.g. Take with food',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 28),
            Text('Times of day', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final m in _times)
                  InputChip(
                    label: Text(Medication.formatTime(m)),
                    onDeleted: () => setState(() => _times = [..._times]..remove(m)),
                  ),
                ActionChip(
                  avatar: const Icon(Icons.add, size: 18),
                  label: const Text('Add time'),
                  onPressed: _addTime,
                ),
              ],
            ),
            const SizedBox(height: 28),
            Text('Days', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                spacing: 8,
                children: [
                  for (var d = 1; d <= 7; d++)
                    ChoiceChip(
                      label: Text(dayLabels[d - 1],
                          semanticsLabel: dayNames[d - 1]),
                      selected: _days.contains(d),
                      onSelected: (sel) => setState(() {
                        sel ? _days.add(d) : _days.remove(d);
                      }),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            TextButton(
              onPressed: () => setState(() => _days = {...Medication.everyDay}),
              child: const Text('Every day'),
            ),
          ],
        ),
      )),
    );
  }
}
