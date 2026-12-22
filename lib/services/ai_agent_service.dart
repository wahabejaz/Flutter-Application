import 'package:intl/intl.dart';
import 'package:sqflite/sqflite.dart';

import '../models/medicine_model.dart';
import '../models/scanned_prescription_model.dart';
import '../models/schedule_model.dart';
import '../config/app_policy.dart';
import 'db/medicine_dao.dart';
import 'db/sqlite_service.dart';
import 'reminder_scheduler.dart';
import '../utils/form_validators.dart';

/// Snapshot of a single scheduled dose for today.
class TodayDoseInfo {
  final int scheduleId;
  final int medicineId;
  final String medicineName;
  final String dosage;
  final String scheduledTime; // 'HH:mm'
  final String status; // 'pending', 'taken', 'missed'

  const TodayDoseInfo({
    required this.scheduleId,
    required this.medicineId,
    required this.medicineName,
    required this.dosage,
    required this.scheduledTime,
    required this.status,
  });
}

/// Complete snapshot of the user's medication data in SQLite.
///
/// This is passed to the AI Assistant so it can answer questions about
/// the user's real schedule, adherence, and stock levels.
class AiAppContext {
  final List<Medicine> medicines;
  final List<TodayDoseInfo> todayDoses;
  final int taken7Days;
  final int total7Days;
  final int streakDays;

  const AiAppContext({
    required this.medicines,
    required this.todayDoses,
    required this.taken7Days,
    required this.total7Days,
    required this.streakDays,
  });

  int get todayTakenCount => todayDoses.where((d) => d.status == 'taken').length;
  int get todayPendingCount => todayDoses.where((d) => d.status == 'pending').length;
  int get todayMissedCount => todayDoses.where((d) => d.status == 'missed').length;

  List<TodayDoseInfo> get pendingDoses =>
      todayDoses.where((d) => d.status == 'pending').toList();

  List<TodayDoseInfo> get missedDoses =>
      todayDoses.where((d) => d.status == 'missed').toList();

  List<Medicine> get lowStockMedicines =>
      medicines.where((m) => m.stockCount <= AppPolicy.lowStockThreshold).toList();

  int get adherence7DayPercent =>
      total7Days == 0 ? 100 : ((taken7Days / total7Days) * 100).round();

  /// Short status line for the UI header pill.
  String get quickSummary {
    if (todayDoses.isEmpty) {
      return '${medicines.length} medicines • No doses scheduled today';
    }
    return '$todayTakenCount/${todayDoses.length} taken today'
        '${todayPendingCount > 0 ? ' • $todayPendingCount pending' : ''}'
        '${todayMissedCount > 0 ? ' • $todayMissedCount missed' : ''}';
  }

  /// Formats the user's app data into a clean text block for the AI prompt.
  String toPromptContext() {
    final buffer = StringBuffer();
    buffer.writeln('USER APP DATA SNAPSHOT (${DateFormat('yyyy-MM-dd HH:mm').format(DateTime.now())}):');
    buffer.writeln('- Active medicines (${medicines.length}):');
    if (medicines.isEmpty) {
      buffer.writeln('  None added yet.');
    } else {
      for (final m in medicines) {
        final times = m.reminderTimes.isEmpty ? 'As needed' : m.reminderTimes.join(', ');
        buffer.writeln('  * ${m.name} (${m.dosage}), ${m.frequency} at [$times], stock: ${m.stockCount}');
      }
    }

    buffer.writeln('- Today schedule ($todayTakenCount taken, $todayPendingCount pending, $todayMissedCount missed):');
    if (todayDoses.isEmpty) {
      buffer.writeln('  No doses scheduled for today.');
    } else {
      for (final d in todayDoses) {
        buffer.writeln('  * [scheduleId=${d.scheduleId}] ${d.scheduledTime} - ${d.medicineName} (${d.dosage}): ${d.status}');
      }
    }

    buffer.writeln('- 7-day adherence: $adherence7DayPercent% ($taken7Days/$total7Days doses), current streak: $streakDays day(s).');

    if (lowStockMedicines.isNotEmpty) {
      final lowNames = lowStockMedicines.map((m) => '${m.name} (${m.stockCount} left)').join(', ');
      buffer.writeln('- Low stock alert: $lowNames');
    }

    return buffer.toString();
  }
}

/// Structured action emitted by the AI Medication Assistant.
class AiAgentAction {
  final String type; // 'mark_dose_taken', 'add_medicine', 'update_stock', 'delete_medicine'
  final int? scheduleId;
  final String? medicineName;
  final String? dosage;
  final String? frequency;
  final List<String> reminderTimes;
  final List<int> reminderWeekdays;
  final int? durationDays;
  final int? stockCount;
  final String? notes;

  const AiAgentAction({
    required this.type,
    this.scheduleId,
    this.medicineName,
    this.dosage,
    this.frequency,
    this.reminderTimes = const [],
    this.reminderWeekdays = const [],
    this.durationDays,
    this.stockCount,
    this.notes,
  });
}

/// Result of an agent action executed against the local database.
class AgentActionResult {
  final bool success;
  final String message;

  const AgentActionResult({
    required this.success,
    required this.message,
  });
}

/// Reads user medication data from SQLite and executes agent actions
/// (such as marking a pending dose as taken).
class AiAgentService {
  final Future<Database> Function() _getDatabase;
  final ReminderScheduler? _scheduler;

  AiAgentService({
    Future<Database> Function()? getDatabase,
    ReminderScheduler? scheduler,
  })  : _getDatabase = getDatabase ?? (() => SQLiteService().database),
        _scheduler = scheduler;

  /// Loads medicines, today's schedules, and 7-day adherence for [uid].
  Future<AiAppContext> loadContext(String uid, {DateTime? nowOverride}) async {
    final db = await _getDatabase();
    final now = nowOverride ?? DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final todayKey = DateFormat('yyyy-MM-dd').format(today);
    final weekStartKey = DateFormat('yyyy-MM-dd').format(today.subtract(const Duration(days: 6)));

    // 1. Load user's medicines
    final medicineRows = await db.query(
      'medicines',
      where: 'uid = ?',
      whereArgs: [uid],
      orderBy: 'name ASC',
    );
    final medicines = medicineRows.map(Medicine.fromMap).toList();

    // 2. Load today's schedules joined with medicine names
    final todayRows = await db.rawQuery('''
      SELECT s.id AS scheduleId, s.medicineId, s.scheduledTime, s.status,
             m.name AS medicineName, m.dosage
      FROM schedules s
      INNER JOIN medicines m ON m.id = s.medicineId
      WHERE m.uid = ? AND substr(s.scheduledDate, 1, 10) = ?
      ORDER BY s.scheduledTime ASC
    ''', [uid, todayKey]);

    final todayDoses = todayRows
        .map((r) => TodayDoseInfo(
              scheduleId: r['scheduleId'] as int,
              medicineId: r['medicineId'] as int,
              medicineName: r['medicineName'] as String,
              dosage: r['dosage'] as String,
              scheduledTime: r['scheduledTime'] as String,
              status: (r['status'] as String?) ?? 'pending',
            ))
        .toList();

    // 3. Compute 7-day adherence and consecutive-day streak
    final recentRows = await db.rawQuery('''
      SELECT substr(s.scheduledDate, 1, 10) AS day, s.status
      FROM schedules s
      INNER JOIN medicines m ON m.id = s.medicineId
      WHERE m.uid = ? AND substr(s.scheduledDate, 1, 10) <= ?
      ORDER BY day DESC
    ''', [uid, todayKey]);

    var taken7 = 0;
    var total7 = 0;
    final byDay = <String, List<String>>{};
    for (final row in recentRows) {
      final day = row['day'] as String;
      final status = (row['status'] as String?) ?? 'pending';
      (byDay[day] ??= []).add(status);
      if (day.compareTo(weekStartKey) >= 0) {
        total7++;
        if (status == 'taken') taken7++;
      }
    }

    var streak = 0;
    var cursor = today;
    final todayStatuses = byDay[todayKey];
    if (todayStatuses == null ||
        todayStatuses.isEmpty ||
        todayStatuses.any((s) => s != 'taken')) {
      cursor = today.subtract(const Duration(days: 1));
    }
    while (true) {
      final key = DateFormat('yyyy-MM-dd').format(cursor);
      final statuses = byDay[key];
      if (statuses == null || statuses.isEmpty || statuses.any((s) => s != 'taken')) {
        break;
      }
      streak++;
      cursor = cursor.subtract(const Duration(days: 1));
    }

    return AiAppContext(
      medicines: medicines,
      todayDoses: todayDoses,
      taken7Days: taken7,
      total7Days: total7,
      streakDays: streak,
    );
  }

  /// Marks a pending dose for today as taken.
  ///
  /// Matches either by [scheduleId] or by [medicineName] (earliest pending dose).
  Future<AgentActionResult> markPendingDoseAsTaken({
    required String uid,
    int? scheduleId,
    String? medicineName,
    DateTime? nowOverride,
  }) async {
    final context = await loadContext(uid, nowOverride: nowOverride);
    final pending = context.pendingDoses;

    if (pending.isEmpty) {
      return const AgentActionResult(
        success: false,
        message: 'You have no pending doses left to mark as taken today.',
      );
    }

    TodayDoseInfo? target;
    if (scheduleId != null) {
      for (final d in pending) {
        if (d.scheduleId == scheduleId) {
          target = d;
          break;
        }
      }
    }

    if (target == null && medicineName != null && medicineName.trim().isNotEmpty) {
      final query = medicineName.trim().toLowerCase();
      for (final d in pending) {
        if (d.medicineName.toLowerCase().contains(query)) {
          target = d;
          break;
        }
      }
    }

    // If user didn't specify a name and only one dose is pending, pick it.
    if (target == null && (medicineName == null || medicineName.trim().isEmpty) && pending.length == 1) {
      target = pending.first;
    }

    if (target == null) {
      final available = pending.map((d) => '${d.medicineName} (${d.scheduledTime})').join(', ');
      return AgentActionResult(
        success: false,
        message: 'Could not find a matching pending dose. Pending today: $available.',
      );
    }

    if (_scheduler != null) {
      final transitioned = await _scheduler.markAsTaken(
        target.scheduleId,
        target.medicineId,
        uid: uid,
      );
      if (!transitioned) {
        return AgentActionResult(
          success: false,
          message: '${target.medicineName} (${target.scheduledTime}) was already updated.',
        );
      }
    } else {
      // Direct DB update fallback (used in unit tests without NotificationService)
      final selectedTarget = target;
      final db = await _getDatabase();
      final now = DateTime.now();
      var transitioned = false;
      await db.transaction((txn) async {
        final schedules = await txn.rawQuery('''
          SELECT s.* FROM schedules s
          INNER JOIN medicines m ON m.id = s.medicineId
          WHERE s.id = ? AND s.medicineId = ? AND s.status = 'pending' AND m.uid = ?
          LIMIT 1
        ''', [selectedTarget.scheduleId, selectedTarget.medicineId, uid]);
        if (schedules.isEmpty) return;
        final schedule = schedules.first;
        final changed = await txn.update(
          'schedules',
          {'status': 'taken', 'takenAt': now.toIso8601String()},
          where: 'id = ? AND medicineId = ? AND status = ?',
          whereArgs: [selectedTarget.scheduleId, selectedTarget.medicineId, 'pending'],
        );
        if (changed != 1) return;
        await txn.insert('history', {
          'medicineId': selectedTarget.medicineId,
          'scheduleId': selectedTarget.scheduleId,
          'scheduledDate': schedule['scheduledDate'],
          'scheduledTime': schedule['scheduledTime'],
          'status': 'taken',
          'takenAt': now.toIso8601String(),
          'createdAt': now.toIso8601String(),
        });
        await txn.rawUpdate(
          'UPDATE medicines SET stockCount = MAX(0, stockCount - 1), updatedAt = ? WHERE id = ? AND uid = ?',
          [now.toIso8601String(), selectedTarget.medicineId, uid],
        );
        transitioned = true;
      });
      if (!transitioned) {
        return AgentActionResult(
          success: false,
          message: '${target.medicineName} (${target.scheduledTime}) was already updated or is unavailable.',
        );
      }
    }

    return AgentActionResult(
      success: true,
      message: 'Marked ${target.medicineName} (${target.dosage}) at ${target.scheduledTime} as taken and updated your stock.',
    );
  }

  /// Normalizes flexible user/AI time strings such as `'8am'`, `'8:30 PM'`,
  /// `'8:00'`, `'20:00'`, or `'9'` into 24-hour `'HH:mm'`, or returns null if
  /// invalid.
  static String? normalizeFlexibleTime(String raw) {
    final cleaned = raw.trim().toLowerCase().replaceAll('.', '');
    if (cleaned.isEmpty) return null;
    final match = RegExp(
      r'^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$',
    ).firstMatch(cleaned);
    if (match == null) return null;

    var hour = int.tryParse(match.group(1)!);
    final minute = match.group(2) != null ? int.tryParse(match.group(2)!) : 0;
    final meridiem = match.group(3);
    if (hour == null || minute == null || minute < 0 || minute > 59) {
      return null;
    }

    if (meridiem != null) {
      if (hour < 1 || hour > 12) return null;
      if (meridiem == 'am') {
        if (hour == 12) hour = 0;
      } else if (meridiem == 'pm') {
        if (hour != 12) hour += 12;
      }
    } else {
      if (hour < 0 || hour > 23) return null;
    }

    return '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
  }

  /// Parses a list or comma/and-separated string of flexible reminder times
  /// into sorted unique 24-hour `'HH:mm'` values. Returns null if any non-empty
  /// entry is invalid or exceeds [AppPolicy.maxReminderTimes].
  static List<String>? parseFlexibleTimes(Object? raw) {
    final pieces = <String>[];
    if (raw is List) {
      for (final item in raw) {
        final s = item?.toString().trim() ?? '';
        if (s.isNotEmpty) pieces.add(s);
      }
    } else if (raw is String) {
      if (raw.trim().isEmpty) return <String>[];
      for (final part in raw.split(RegExp(r'[,;]|\band\b', caseSensitive: false))) {
        final s = part.trim();
        if (s.isNotEmpty) pieces.add(s);
      }
    } else if (raw == null) {
      return <String>[];
    }

    final normalizedList = <String>[];
    for (final piece in pieces) {
      final normalized = normalizeFlexibleTime(piece);
      if (normalized == null) return null;
      if (!normalizedList.contains(normalized)) {
        normalizedList.add(normalized);
      }
      if (normalizedList.length > AppPolicy.maxReminderTimes) return null;
    }
    normalizedList.sort();
    return normalizedList;
  }

  /// Parses ISO weekday integers (1=Mon..7=Sun) or weekday names into a sorted
  /// unique list.
  static List<int> parseFlexibleWeekdays(Object? raw) {
    const nameMap = <String, int>{
      'mon': 1,
      'monday': 1,
      'tue': 2,
      'tues': 2,
      'tuesday': 2,
      'wed': 3,
      'wednesday': 3,
      'thu': 4,
      'thur': 4,
      'thurs': 4,
      'thursday': 4,
      'fri': 5,
      'friday': 5,
      'sat': 6,
      'saturday': 6,
      'sun': 7,
      'sunday': 7,
    };

    final items = <Object?>[];
    if (raw is List) {
      items.addAll(raw);
    } else if (raw is String && raw.trim().isNotEmpty) {
      items.addAll(raw.split(RegExp(r'[,;\s]+')));
    }

    final days = <int>{};
    for (final item in items) {
      if (item is num) {
        final d = item.toInt();
        if (d >= 1 && d <= 7) days.add(d);
      } else if (item != null) {
        final s = item.toString().trim().toLowerCase();
        final asInt = int.tryParse(s);
        if (asInt != null && asInt >= 1 && asInt <= 7) {
          days.add(asInt);
        } else if (nameMap.containsKey(s)) {
          days.add(nameMap[s]!);
        }
      }
    }
    return days.toList()..sort();
  }

  /// Dispatches a list of [AiAgentAction] items sequentially and combines their
  /// user-facing confirmation messages.
  Future<AgentActionResult> executeActions({
    required String uid,
    required List<AiAgentAction> actions,
    DateTime? nowOverride,
  }) async {
    if (actions.isEmpty) {
      return const AgentActionResult(
        success: false,
        message: 'No action to execute.',
      );
    }
    if (actions.length == 1) {
      return executeAction(
        uid: uid,
        action: actions.single,
        nowOverride: nowOverride,
      );
    }

    var anySuccess = false;
    final notes = <String>[];
    for (final action in actions) {
      final res = await executeAction(
        uid: uid,
        action: action,
        nowOverride: nowOverride,
      );
      if (res.success) anySuccess = true;
      notes.add(res.message);
    }
    return AgentActionResult(
      success: anySuccess,
      message: notes.join('\n'),
    );
  }

  /// Dispatches an [AiAgentAction] emitted by the assistant.
  Future<AgentActionResult> executeAction({
    required String uid,
    required AiAgentAction action,
    DateTime? nowOverride,
  }) {
    return switch (action.type) {
      'mark_dose_taken' => markPendingDoseAsTaken(
        uid: uid,
        scheduleId: action.scheduleId,
        medicineName: action.medicineName,
        nowOverride: nowOverride,
      ),
      'add_medicine' => addMedicineFromChat(
        uid: uid,
        name: action.medicineName ?? '',
        dosage: action.dosage,
        frequency: action.frequency,
        reminderTimes: action.reminderTimes,
        reminderWeekdays: action.reminderWeekdays,
        durationDays: action.durationDays,
        stockCount: action.stockCount,
        notes: action.notes,
        nowOverride: nowOverride,
      ),
      'update_stock' => updateMedicineStock(
        uid: uid,
        medicineName: action.medicineName ?? '',
        stockCount: action.stockCount,
        nowOverride: nowOverride,
      ),
      'delete_medicine' => deleteMedicineByName(
        uid: uid,
        medicineName: action.medicineName ?? '',
      ),
      _ => Future.value(
        AgentActionResult(
          success: false,
          message: 'Unsupported assistant action: ${action.type}.',
        ),
      ),
    };
  }

  /// Adds a medicine requested via conversational chat into SQLite and
  /// schedules its notifications / upcoming doses.
  Future<AgentActionResult> addMedicineFromChat({
    required String uid,
    required String name,
    String? dosage,
    String? frequency,
    List<String> reminderTimes = const [],
    List<int> reminderWeekdays = const [],
    int? durationDays,
    int? stockCount,
    String? notes,
    DateTime? nowOverride,
  }) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) {
      return const AgentActionResult(
        success: false,
        message: 'Sign in before adding medicines.',
      );
    }

    final cleanName = name.trim();
    if (cleanName.isEmpty) {
      return const AgentActionResult(
        success: false,
        message: 'Please provide the medicine name you want to add.',
      );
    }

    final cleanDosage = (dosage == null || dosage.trim().isEmpty)
        ? '1 dose'
        : dosage.trim();

    final rawFreq = (frequency ?? 'Daily').trim().toLowerCase();
    var defaultTimes = <String>['09:00'];
    final normalizedFreq = switch (rawFreq) {
      'weekly' || 'every week' || 'once a week' => 'Weekly',
      'monthly' || 'every month' || 'once a month' => 'Monthly',
      'as needed' || 'prn' || 'sos' || 'when needed' => 'As Needed',
      'twice daily' || 'twice a day' || '2x daily' || 'bd' || 'bid' => () {
        defaultTimes = <String>['09:00', '21:00'];
        return 'Daily';
      }(),
      'three times daily' ||
      'three times a day' ||
      '3x daily' ||
      'tds' ||
      'tid' => () {
        defaultTimes = <String>['08:00', '14:00', '20:00'];
        return 'Daily';
      }(),
      _ => 'Daily',
    };

    final parsedTimes = <String>[];
    for (final t in reminderTimes) {
      final norm = normalizeFlexibleTime(t);
      if (norm != null && !parsedTimes.contains(norm)) {
        parsedTimes.add(norm);
      }
    }
    parsedTimes.sort();

    final effectiveTimes = normalizedFreq == 'As Needed'
        ? <String>[]
        : (parsedTimes.isNotEmpty
              ? parsedTimes.take(AppPolicy.maxReminderTimes).toList()
              : defaultTimes);

    final now = nowOverride ?? DateTime.now();
    final validWeekdays = reminderWeekdays
        .where((d) => d >= 1 && d <= 7)
        .toSet()
        .toList()
      ..sort();
    final effectiveWeekdays = normalizedFreq == 'Weekly'
        ? (validWeekdays.isNotEmpty ? validWeekdays : <int>[now.weekday])
        : const <int>[];

    final effectiveDuration = (durationDays ?? 30).clamp(1, 365);
    final defaultStock = normalizedFreq == 'As Needed'
        ? 10
        : (effectiveDuration *
                  (effectiveTimes.isEmpty ? 1 : effectiveTimes.length))
              .clamp(1, 500);
    final effectiveStock = (stockCount ?? defaultStock).clamp(0, 500);
    final cleanNotes = notes?.trim() ?? '';

    final medicine = Medicine(
      uid: cleanUid,
      name: cleanName,
      dosage: cleanDosage,
      frequency: normalizedFreq,
      frequencyUnit: switch (normalizedFreq) {
        'Daily' => effectiveTimes.length.toString(),
        'Weekly' => '7',
        'Monthly' => '30',
        'As Needed' => '0',
        _ => '1',
      },
      startDate: now,
      endDate: now.add(Duration(days: effectiveDuration)),
      reminderTimes: effectiveTimes,
      reminderWeekdays: effectiveWeekdays,
      notes: cleanNotes.isEmpty ? null : cleanNotes,
      iconColor: 0xFF4ECDC4,
      stockCount: effectiveStock,
      createdAt: now,
      updatedAt: now,
    );

    final db = await _getDatabase();
    final id = await db.insert('medicines', medicine.toMap());
    final savedMedicine = medicine.copyWith(id: id);

    if (_scheduler != null) {
      try {
        await _scheduler.scheduleMedicineReminders(
          savedMedicine,
          uid: cleanUid,
        );
      } catch (_) {
        await db.delete(
          'medicines',
          where: 'id = ? AND uid = ?',
          whereArgs: [id, cleanUid],
        );
        rethrow;
      }
    } else if (normalizedFreq != 'As Needed' && effectiveTimes.isNotEmpty) {
      // Direct DB schedule generation for unit tests without NotificationService
      final today = DateTime(now.year, now.month, now.day);
      final endDate = savedMedicine.endDate;
      for (var dayOffset = 0; dayOffset <= 7; dayOffset++) {
        final day = today.add(Duration(days: dayOffset));
        if (day.isAfter(endDate)) break;
        final matchesDay = switch (normalizedFreq) {
          'Weekly' => effectiveWeekdays.contains(day.weekday),
          'Monthly' => day.day == now.day,
          _ => true,
        };
        if (!matchesDay) continue;
        for (final timeStr in effectiveTimes) {
          final parts = timeStr.split(':');
          final occurrence = DateTime(
            day.year,
            day.month,
            day.day,
            int.parse(parts[0]),
            int.parse(parts[1]),
          );
          if (occurrence.isAfter(now) && !occurrence.isAfter(endDate)) {
            await db.insert(
              'schedules',
              Schedule(
                medicineId: id,
                scheduledDate: occurrence,
                scheduledTime: timeStr,
                status: 'pending',
                createdAt: now,
              ).toMap(),
            );
          }
        }
      }
    }

    final timeDesc = normalizedFreq == 'As Needed'
        ? 'As Needed'
        : '$normalizedFreq at ${effectiveTimes.join(', ')}';
    return AgentActionResult(
      success: true,
      message:
          'Added $cleanName ($cleanDosage) — $timeDesc for $effectiveDuration days (stock: $effectiveStock).',
    );
  }

  /// Updates the stock count of an existing medicine by name.
  Future<AgentActionResult> updateMedicineStock({
    required String uid,
    required String medicineName,
    int? stockCount,
    DateTime? nowOverride,
  }) async {
    final query = medicineName.trim().toLowerCase();
    if (query.isEmpty || stockCount == null) {
      return const AgentActionResult(
        success: false,
        message: 'Specify both the medicine name and the new stock count.',
      );
    }

    final db = await _getDatabase();
    final rows = await db.query(
      'medicines',
      where: 'uid = ?',
      whereArgs: [uid],
      orderBy: 'name ASC',
    );
    final medicines = rows.map(Medicine.fromMap).toList();
    Medicine? target;
    for (final m in medicines) {
      if (m.name.toLowerCase() == query) {
        target = m;
        break;
      }
    }
    target ??= medicines.cast<Medicine?>().firstWhere(
      (m) => m != null && m.name.toLowerCase().contains(query),
      orElse: () => null,
    );

    if (target == null || target.id == null) {
      return AgentActionResult(
        success: false,
        message: 'Could not find "$medicineName" in your medicines.',
      );
    }

    final clamped = stockCount.clamp(0, 500);
    final now = nowOverride ?? DateTime.now();
    await db.update(
      'medicines',
      {'stockCount': clamped, 'updatedAt': now.toIso8601String()},
      where: 'id = ? AND uid = ?',
      whereArgs: [target.id, uid],
    );
    return AgentActionResult(
      success: true,
      message: 'Updated ${target.name} stock to $clamped.',
    );
  }

  /// Deletes an existing medicine and cancels its reminders by name.
  Future<AgentActionResult> deleteMedicineByName({
    required String uid,
    required String medicineName,
  }) async {
    final query = medicineName.trim().toLowerCase();
    if (query.isEmpty) {
      return const AgentActionResult(
        success: false,
        message: 'Specify the medicine name you want to remove.',
      );
    }

    final db = await _getDatabase();
    final rows = await db.query(
      'medicines',
      where: 'uid = ?',
      whereArgs: [uid],
      orderBy: 'name ASC',
    );
    final medicines = rows.map(Medicine.fromMap).toList();
    Medicine? target;
    for (final m in medicines) {
      if (m.name.toLowerCase() == query) {
        target = m;
        break;
      }
    }
    target ??= medicines.cast<Medicine?>().firstWhere(
      (m) => m != null && m.name.toLowerCase().contains(query),
      orElse: () => null,
    );

    if (target == null || target.id == null) {
      return AgentActionResult(
        success: false,
        message: 'Could not find "$medicineName" in your medicines.',
      );
    }

    final id = target.id!;
    if (_scheduler != null) {
      await _scheduler.cancelMedicineReminders(id, uid: uid);
    }
    await db.transaction((txn) async {
      await txn.delete('history', where: 'medicineId = ?', whereArgs: [id]);
      await txn.delete('schedules', where: 'medicineId = ?', whereArgs: [id]);
      await txn.delete(
        'medicines',
        where: 'id = ? AND uid = ?',
        whereArgs: [id, uid],
      );
    });

    return AgentActionResult(
      success: true,
      message: 'Removed ${target.name} from your schedule.',
    );
  }

  /// Inserts a list of scanned medicines into SQLite and schedules their reminders.
  Future<int> saveScannedMedicines({
    required String uid,
    required List<ScannedMedicineItem> items,
    MedicineDAO? medicineDao,
    ReminderScheduler? scheduler,
  }) async {
    final dao = medicineDao ?? MedicineDAO();
    final remScheduler = scheduler ?? _scheduler ?? ReminderScheduler();
    final selectedItems = items.where((item) => item.selected).toList();
    final validatedItems = <({
      String name,
      String dosage,
      String frequency,
      List<String> reminderTimes,
      List<int> reminderWeekdays,
      String notes,
      int durationDays,
      int quantity,
    })>[];
    for (final item in selectedItems) {
      final name = item.name.trim();
      final dosage = item.dosage.trim();
      final frequency = item.frequency;
      final times = item.reminderTimes;
      if (name.isEmpty || dosage.isEmpty) {
        throw const FormatException('Every selected medicine needs a name and dosage.');
      }
      if (!const {'Daily', 'Weekly', 'Monthly', 'As Needed'}.contains(frequency)) {
        throw const FormatException('A selected medicine has an unsupported frequency.');
      }
      if (frequency != 'As Needed' && times.isEmpty) {
        throw const FormatException('Add at least one reminder time before saving this medicine.');
      }
      if (times.length > AppPolicy.maxReminderTimes) {
        throw const FormatException('A medicine can have at most 12 reminder times.');
      }
      if (times.any((time) => !AppValidators.isValidReminderTime(time)) ||
          times.toSet().length != times.length) {
        throw const FormatException('Reminder times must be valid, unique 24-hour times.');
      }
      final weekdays = item.reminderWeekdays;
      if (frequency == 'Weekly' &&
          (weekdays.isEmpty ||
              weekdays.any((day) => day < 1 || day > 7) ||
              weekdays.toSet().length != weekdays.length)) {
        throw const FormatException('Choose valid weekdays for this weekly medicine.');
      }
      final durationDays = item.durationDays;
      if (durationDays == null || durationDays < 1 || durationDays > 365) {
        throw const FormatException('Treatment duration must be between 1 and 365 days.');
      }
      final quantity = item.quantity;
      if (quantity == null || quantity < 0 || quantity > 500) {
        throw const FormatException('Enter an initial medicine quantity from 0 to 500.');
      }
      final rawNotes = item.notes.trim();
      final formulaTag = item.formula.trim();
      final enrichedNotes = formulaTag.isNotEmpty &&
              !rawNotes.toLowerCase().contains(formulaTag.toLowerCase())
          ? (rawNotes.isEmpty
                ? 'Formula: $formulaTag'
                : 'Formula: $formulaTag • $rawNotes')
          : rawNotes;
      validatedItems.add((
        name: name,
        dosage: dosage,
        frequency: frequency,
        reminderTimes: List<String>.from(times),
        reminderWeekdays: List<int>.from(weekdays),
        notes: enrichedNotes,
        durationDays: durationDays,
        quantity: quantity,
      ));
    }

    final now = DateTime.now();
    final insertedMedicineIds = <int>[];

    try {
      for (final prepared in validatedItems) {
        final medicine = Medicine(
          uid: uid,
          name: prepared.name,
          dosage: prepared.dosage,
          frequency: prepared.frequency,
          frequencyUnit: switch (prepared.frequency) {
            'Daily' => '1',
            'Weekly' => '7',
            'Monthly' => '30',
            'As Needed' => '0',
            _ => throw const FormatException('A selected medicine has an unsupported frequency.'),
          },
          startDate: now,
          endDate: now.add(Duration(days: prepared.durationDays)),
          reminderTimes: prepared.reminderTimes,
          reminderWeekdays: prepared.frequency == 'Weekly'
              ? prepared.reminderWeekdays
              : const [],
          notes: prepared.notes.isEmpty ? null : prepared.notes,
          iconColor: 0xFF4ECDC4,
          stockCount: prepared.quantity,
          createdAt: now,
          updatedAt: now,
        );
        final id = await dao.insertMedicine(medicine);
        insertedMedicineIds.add(id);
        await remScheduler.scheduleMedicineReminders(
          medicine.copyWith(id: id),
          uid: uid,
        );
      }
    } catch (_) {
      for (final id in insertedMedicineIds.reversed) {
        try {
          await remScheduler.cancelMedicineReminders(id, uid: uid);
          await dao.deleteMedicine(id, uid: uid);
        } catch (_) {
          // Leave data intact if cleanup fails; the original save error is more useful.
        }
      }
      rethrow;
    }
    return insertedMedicineIds.length;
  }
}
