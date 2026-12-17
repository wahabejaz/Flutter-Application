import 'package:intl/intl.dart';
import 'package:sqflite/sqflite.dart';

import '../models/medicine_model.dart';
import 'db/medicine_dao.dart';
import 'db/sqlite_service.dart';
import 'reminder_scheduler.dart';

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
      medicines.where((m) => m.stockCount <= 5).toList();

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
      final now = DateTime.now().toIso8601String();
      await db.transaction((txn) async {
        await txn.update(
          'schedules',
          {'status': 'taken', 'takenAt': now},
          where: 'id = ?',
          whereArgs: [selectedTarget.scheduleId],
        );
        await txn.rawUpdate(
          'UPDATE medicines SET stockCount = MAX(0, stockCount - 1), updatedAt = ? WHERE id = ?',
          [now, selectedTarget.medicineId],
        );
      });
    }

    return AgentActionResult(
      success: true,
      message: 'Marked ${target.medicineName} (${target.dosage}) at ${target.scheduledTime} as taken and updated your stock.',
    );
  }

  /// Inserts a list of scanned medicines into SQLite and schedules their reminders.
  Future<int> saveScannedMedicines({
    required String uid,
    required List<dynamic> items,
    MedicineDAO? medicineDao,
    ReminderScheduler? scheduler,
  }) async {
    final dao = medicineDao ?? MedicineDAO();
    final remScheduler = scheduler ?? _scheduler ?? ReminderScheduler();
    final now = DateTime.now();
    var savedCount = 0;

    for (final item in items) {
      if (item.selected != true) continue;
      final medicine = Medicine(
        uid: uid,
        name: item.name,
        dosage: item.dosage,
        frequency: item.frequency,
        frequencyUnit: item.reminderTimes.length.clamp(1, 10).toString(),
        startDate: now,
        endDate: now.add(Duration(days: item.durationDays)),
        reminderTimes: item.reminderTimes,
        notes: item.notes.isEmpty ? null : item.notes,
        iconColor: 0xFF4ECDC4,
        stockCount: item.quantity,
        createdAt: now,
        updatedAt: now,
      );
      final id = await dao.insertMedicine(medicine);
      await remScheduler.scheduleMedicineReminders(medicine.copyWith(id: id));
      savedCount++;
    }
    return savedCount;
  }
}
