import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medicine_reminder_app/services/db/sqlite_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => directory.path);
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('medicine_migration_');
  });

  tearDown(() async {
    await SQLiteService().close();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('upgrades every supported schema without deleting user records', () async {
    for (var oldVersion = 1; oldVersion <= 5; oldVersion++) {
      final path = '${directory.path}/medicine_reminder.db';
      await _createLegacyDatabase(path, oldVersion);
      final db = await SQLiteService().database;

      expect(await db.getVersion(), 6, reason: 'upgrade from v$oldVersion');
      expect(await db.query('medicines'), hasLength(1), reason: 'medicine v$oldVersion');
      expect(await db.query('schedules'), hasLength(1), reason: 'schedule v$oldVersion');
      expect(
        await db.query('history'),
        hasLength(oldVersion < 4 ? 2 : 1),
        reason: 'preserve historical rows from v$oldVersion',
      );
      expect(
        await db.query('users'),
        hasLength(oldVersion < 3 ? 2 : 1),
        reason: 'preserve user rows from v$oldVersion',
      );
      final medicineColumns = await db.rawQuery('PRAGMA table_info(medicines)');
      expect(medicineColumns.any((column) => column['name'] == 'reminderWeekdays'), isTrue);
      await SQLiteService().close();
      await File(path).delete();
    }
  });
}

Future<void> _createLegacyDatabase(String path, int version) async {
  final db = await openDatabase(
    path,
    version: version,
    onCreate: (db, _) async {
      final uidColumn = version >= 2 ? 'uid TEXT NOT NULL DEFAULT "",' : '';
      final weekdaysColumn = version >= 5
          ? 'reminderWeekdays TEXT NOT NULL DEFAULT "",'
          : '';
      await db.execute('''
        CREATE TABLE medicines (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          $uidColumn
          name TEXT NOT NULL,
          dosage TEXT NOT NULL,
          frequency TEXT NOT NULL,
          frequencyUnit TEXT NOT NULL,
          startDate TEXT NOT NULL,
          endDate TEXT NOT NULL,
          reminderTimes TEXT NOT NULL,
          $weekdaysColumn
          notes TEXT,
          iconColor INTEGER NOT NULL,
          stockCount INTEGER DEFAULT 0,
          createdAt TEXT NOT NULL,
          updatedAt TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE schedules (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          medicineId INTEGER NOT NULL,
          scheduledDate TEXT NOT NULL,
          scheduledTime TEXT NOT NULL,
          status TEXT DEFAULT 'pending',
          takenAt TEXT,
          createdAt TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE history (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          medicineId INTEGER NOT NULL,
          scheduleId INTEGER NOT NULL ${version >= 4 ? 'UNIQUE' : ''},
          scheduledDate TEXT NOT NULL,
          scheduledTime TEXT NOT NULL,
          status TEXT NOT NULL,
          takenAt TEXT,
          createdAt TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE users (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          uid TEXT ${version >= 3 ? 'UNIQUE' : ''},
          email TEXT,
          fullName TEXT,
          createdAt TEXT,
          updatedAt TEXT
        )
      ''');

      final now = DateTime.utc(2025).toIso8601String();
      final medicineColumns = <String>[
        if (version >= 2) 'uid',
        'name', 'dosage', 'frequency', 'frequencyUnit', 'startDate',
        'endDate', 'reminderTimes', if (version >= 5) 'reminderWeekdays',
        'notes', 'iconColor', 'stockCount', 'createdAt', 'updatedAt',
      ];
      final medicineValues = <Object?>[
        if (version >= 2) 'legacy-user',
        'Legacy medicine', '1 tablet', 'Daily', '1', now, now, '09:00',
        if (version >= 5) '', null, 0xFF00FF00, 5, now, now,
      ];
      await db.insert('medicines', Map.fromIterables(medicineColumns, medicineValues));
      await db.insert('schedules', {
        'medicineId': 1,
        'scheduledDate': now,
        'scheduledTime': '09:00',
        'status': 'missed',
        'createdAt': now,
      });
      for (var index = 0; index < (version < 4 ? 2 : 1); index++) {
        await db.insert('history', {
          'medicineId': 1,
          'scheduleId': 1,
          'scheduledDate': now,
          'scheduledTime': '09:00',
          'status': 'missed',
          'createdAt': now,
        });
      }
      for (var index = 0; index < (version < 3 ? 2 : 1); index++) {
        await db.insert('users', {
          'uid': 'legacy-user',
          'email': 'legacy@example.test',
          'fullName': 'Legacy User $index',
          'createdAt': now,
          'updatedAt': now,
        });
      }
    },
  );
  await db.close();
}
