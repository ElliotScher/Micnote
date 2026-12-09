// Dates and times for the calendar and tasks connectors (stage 4 PR 6).
// Drafts hold RFC 3339 with an offset (docs/action-schema.md); the editors
// show and set times in this device's own zone, and save them with its
// offset. A time drafted in another zone is shown converted to this one.
import 'package:flutter/material.dart';

String _two(int n) => n.toString().padLeft(2, '0');

/// `t` in this device's zone, as RFC 3339 with its offset, to the minute
/// ("2026-12-10T15:00:00-05:00").
String rfc3339Local(DateTime t) {
  final l = t.toLocal();
  return rfc3339At(l.toUtc().add(l.timeZoneOffset), l.timeZoneOffset);
}

/// `wall` (its fields read as they are) with the offset `off`.
String rfc3339At(DateTime wall, Duration off) {
  final l = wall;
  final sign = off.isNegative ? '-' : '+';
  final mins = off.inMinutes.abs();
  return '${l.year.toString().padLeft(4, '0')}-${_two(l.month)}-${_two(l.day)}'
      'T${_two(l.hour)}:${_two(l.minute)}:00'
      '$sign${_two(mins ~/ 60)}:${_two(mins % 60)}';
}

/// A draft's date and time, or null if it's absent or isn't one.
DateTime? parseWhen(Object? s) =>
    s is String && s.isNotEmpty ? DateTime.tryParse(s) : null;

const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// "Thu 10 Dec 2026, 15:00", in this device's zone.
String whenLabel(DateTime t) {
  final l = t.toLocal();
  return '${_days[l.weekday - 1]} ${l.day} ${_months[l.month - 1]} ${l.year}, '
      '${_two(l.hour)}:${_two(l.minute)}';
}

/// A date and time, picked with the platform's date then time pickers.
class WhenField extends StatelessWidget {
  const WhenField({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.error,
    this.clearable = false,
  });

  final String label;
  final DateTime? value;

  /// Null when cleared.
  final ValueChanged<DateTime?> onChanged;
  final String? error;

  /// Whether it can be left empty (a reminder's due time).
  final bool clearable;

  Future<void> _pick(BuildContext context) async {
    final now = DateTime.now();
    final start = (value ?? now).toLocal();
    final day = await showDatePicker(
      context: context,
      initialDate: start,
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 10),
    );
    if (day == null || !context.mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(start),
    );
    if (time == null) return;
    onChanged(DateTime(day.year, day.month, day.day, time.hour, time.minute));
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: InputDecorator(
      decoration: InputDecoration(
        labelText: label,
        errorText: error,
        suffixIcon: clearable && value != null
            ? IconButton(
                tooltip: 'Clear $label',
                icon: const Icon(Icons.clear),
                onPressed: () => onChanged(null),
              )
            : null,
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () => _pick(context),
          icon: const Icon(Icons.event),
          label: Text(value == null ? 'Choose…' : whenLabel(value!)),
        ),
      ),
    ),
  );
}
