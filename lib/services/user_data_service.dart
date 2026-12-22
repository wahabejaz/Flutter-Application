import 'package:medicine_reminder_app/models/histroy_model.dart';
import 'package:medicine_reminder_app/models/medicine_model.dart';
import 'package:medicine_reminder_app/models/schedule_model.dart';
import 'package:medicine_reminder_app/services/ai_chat_history_service.dart';
import 'package:medicine_reminder_app/services/db/sqlite_service.dart';
import 'package:medicine_reminder_app/services/notification_service.dart';

class DemoSeedSummary {
  final int medicinesCount;
  final int schedulesCount;

  const DemoSeedSummary({
    required this.medicinesCount,
    required this.schedulesCount,
  });
}

class UserDataService {
  final SQLiteService _dbService;
  final Future<void> Function(int medicineId) _cancelMedicineNotifications;

  UserDataService({
    SQLiteService? dbService,
    Future<void> Function(int medicineId)? cancelMedicineNotifications,
  })  : _dbService = dbService ?? SQLiteService(),
        _cancelMedicineNotifications = cancelMedicineNotifications ??
            NotificationService().cancelMedicineNotifications;

  Future<void> clearCurrentUserData(String uid) async {
    final db = await _dbService.database;
    final medicines = await db.query(
      'medicines',
      columns: ['id'],
      where: 'uid = ?',
      whereArgs: [uid],
    );
    final medicineIds = medicines.map((row) => row['id'] as int).toList();
    for (final medicineId in medicineIds) {
      await _cancelMedicineNotifications(medicineId);
    }

    await db.transaction((transaction) async {
      for (final medicineId in medicineIds) {
        await transaction.delete(
          'history',
          where: 'medicineId = ?',
          whereArgs: [medicineId],
        );
        await transaction.delete(
          'schedules',
          where: 'medicineId = ?',
          whereArgs: [medicineId],
        );
      }

      await transaction.delete(
        'medicines',
        where: 'uid = ?',
        whereArgs: [uid],
      );
      await transaction.delete(
        'users',
        where: 'uid = ?',
        whereArgs: [uid],
      );
    });

    try {
      await AiChatHistoryService().clearHistory(uid);
    } catch (_) {
      // Ignore if SharedPreferences platform channel is uninitialized in pure DB tests.
    }
  }

  /// Populates 1 month (30 days) of realistic medicines, schedules, and history
  /// for [uid] so all tabs (Today, Calendar, Medicines, Insights, AI Assistant)
  /// can be demonstrated immediately without manual entry.
  Future<DemoSeedSummary> seedOneMonthDemoData(
    String uid, {
    DateTime? nowOverride,
  }) async {
    await clearCurrentUserData(uid);

    final now = nowOverride ?? DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final startDate = today.subtract(const Duration(days: 29));
    final endDate = today.add(const Duration(days: 30));

    final demoMeds = [
      Medicine(
        uid: uid,
        name: 'Panadol',
        dosage: '500mg',
        frequency: 'Daily',
        frequencyUnit: '2',
        startDate: startDate,
        endDate: endDate,
        reminderTimes: const ['08:00', '20:00'],
        notes: 'Take after meal for fever or headache',
        iconColor: 0xFF66BB6A,
        stockCount: 18,
        createdAt: startDate,
        updatedAt: now,
      ),
      Medicine(
        uid: uid,
        name: 'Augmentin',
        dosage: '625mg',
        frequency: 'Daily',
        frequencyUnit: '2',
        startDate: startDate,
        endDate: endDate,
        reminderTimes: const ['09:00', '21:00'],
        notes: 'Take with food; low stock demo item',
        iconColor: 0xFF42A5F5,
        stockCount: 4,
        createdAt: startDate,
        updatedAt: now,
      ),
      Medicine(
        uid: uid,
        name: 'Glucophage',
        dosage: '500mg',
        frequency: 'Daily',
        frequencyUnit: '2',
        startDate: startDate,
        endDate: endDate,
        reminderTimes: const ['08:30', '19:30'],
        notes: 'Take with breakfast and dinner',
        iconColor: 0xFF4ECDC4,
        stockCount: 24,
        createdAt: startDate,
        updatedAt: now,
      ),
      Medicine(
        uid: uid,
        name: 'Risek',
        dosage: '20mg',
        frequency: 'Daily',
        frequencyUnit: '1',
        startDate: startDate,
        endDate: endDate,
        reminderTimes: const ['07:30'],
        notes: '30 mins before breakfast; out-of-stock demo item',
        iconColor: 0xFFFF8A65,
        stockCount: 0,
        createdAt: startDate,
        updatedAt: now,
      ),
    ];

    final db = await _dbService.database;
    var schedulesCount = 0;

    await db.transaction((txn) async {
      for (var medIndex = 0; medIndex < demoMeds.length; medIndex++) {
        final med = demoMeds[medIndex];
        final medId = await txn.insert('medicines', med.toMap());

        // Seed 29 past days + today + 7 upcoming days
        for (var offset = -29; offset <= 7; offset++) {
          final day = today.add(Duration(days: offset));

          for (var timeIdx = 0; timeIdx < med.reminderTimes.length; timeIdx++) {
            final timeStr = med.reminderTimes[timeIdx];
            final parts = timeStr.split(':');
            final scheduledDateTime = DateTime(
              day.year,
              day.month,
              day.day,
              int.parse(parts[0]),
              int.parse(parts[1]),
            );

            String status;
            DateTime? takenAt;

            if (offset < 0) {
              // Keep the last 4 days 100% taken for a clean streak,
              // with occasional missed doses earlier in the month.
              final shouldMiss =
                  offset < -4 && ((offset.abs() + medIndex + timeIdx) % 7 == 0);
              status = shouldMiss ? 'missed' : 'taken';
              takenAt = status == 'taken'
                  ? scheduledDateTime.add(const Duration(minutes: 10))
                  : null;
            } else if (offset == 0) {
              // Today: morning/early doses taken, evening doses pending for testing
              if (int.parse(parts[0]) < 12) {
                status = 'taken';
                takenAt = scheduledDateTime.add(const Duration(minutes: 5));
              } else {
                status = 'pending';
              }
            } else {
              status = 'pending';
            }

            final scheduleId = await txn.insert(
              'schedules',
              Schedule(
                medicineId: medId,
                scheduledDate: scheduledDateTime,
                scheduledTime: timeStr,
                status: status,
                takenAt: takenAt,
                createdAt: startDate,
              ).toMap(),
            );
            schedulesCount++;

            if (status == 'taken' || status == 'missed') {
              await txn.insert(
                'history',
                History(
                  medicineId: medId,
                  scheduleId: scheduleId,
                  scheduledDate: scheduledDateTime,
                  scheduledTime: timeStr,
                  status: status,
                  takenAt: takenAt,
                  createdAt: takenAt ?? scheduledDateTime,
                ).toMap(),
              );
            }
          }
        }
      }
    });

    return DemoSeedSummary(
      medicinesCount: demoMeds.length,
      schedulesCount: schedulesCount,
    );
  }
}
