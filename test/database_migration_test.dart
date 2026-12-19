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
    directory = await Directory.systemTemp.createTemp('medicine_v5_migration_');
  });

  tearDown(() async {
    await SQLiteService().close();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('v5 to v6 adds indexes without dropping user data', () async {
    final path = '${directory.path}/medicine_reminder.db';
    final legacy = await openDatabase(
      path,
      version: 5,
      onCreate: (db, _) async {
        await db.execute('''CREATE TABLE medicines (
          id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT NOT NULL, name TEXT NOT NULL,
          dosage TEXT NOT NULL, frequency TEXT NOT NULL, frequencyUnit TEXT NOT NULL,
          startDate TEXT NOT NULL, endDate TEXT NOT NULL, reminderTimes TEXT NOT NULL,
          reminderWeekdays TEXT NOT NULL DEFAULT '', notes TEXT, iconColor INTEGER NOT NULL,
          stockCount INTEGER DEFAULT 0, createdAt TEXT NOT NULL, updatedAt TEXT NOT NULL)''');
        await db.execute('''CREATE TABLE schedules (
          id INTEGER PRIMARY KEY AUTOINCREMENT, medicineId INTEGER NOT NULL,
          scheduledDate TEXT NOT NULL, scheduledTime TEXT NOT NULL, status TEXT DEFAULT 'pending',
          takenAt TEXT, createdAt TEXT NOT NULL)''');
        await db.execute('''CREATE TABLE history (
          id INTEGER PRIMARY KEY AUTOINCREMENT, medicineId INTEGER NOT NULL,
          scheduleId INTEGER NOT NULL UNIQUE, scheduledDate TEXT NOT NULL,
          scheduledTime TEXT NOT NULL, status TEXT NOT NULL, takenAt TEXT, createdAt TEXT NOT NULL)''');
        await db.execute('''CREATE TABLE users (
          id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT UNIQUE, email TEXT,
          fullName TEXT, createdAt TEXT, updatedAt TEXT)''');
        const now = '2025-01-01T00:00:00.000';
        await db.insert('medicines', {
          'uid': 'existing-user', 'name': 'Existing medicine', 'dosage': '1 tablet',
          'frequency': 'Daily', 'frequencyUnit': '1', 'startDate': now,
          'endDate': now, 'reminderTimes': '09:00', 'reminderWeekdays': '',
          'iconColor': 0, 'stockCount': 3, 'createdAt': now, 'updatedAt': now,
        });
        await db.insert('users', {'uid': 'existing-user', 'email': 'safe@example.test'});
      },
    );
    await legacy.close();

    final db = await SQLiteService().database;
    expect(await db.getVersion(), 6);
    expect(await db.query('medicines', where: 'uid = ?', whereArgs: ['existing-user']), hasLength(1));
    expect(await db.query('users', where: 'uid = ?', whereArgs: ['existing-user']), hasLength(1));
    final indexes = await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'");
    expect(indexes.map((row) => row['name']), contains('medicines_uid_index'));
  });
}
