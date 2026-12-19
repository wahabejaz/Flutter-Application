import '../../models/medicine_model.dart';
import 'sqlite_service.dart';

/// Medicine Data Access Object (DAO)
/// Handles all database operations for medicines
class MedicineDAO {
  final SQLiteService _dbService = SQLiteService();

  /// Get all medicines for a user
  Future<List<Medicine>> getAllMedicines(String uid) async {
    final db = await _dbService.database;
    final List<Map<String, dynamic>> maps = await db.query(
      'medicines',
      where: 'uid = ?',
      whereArgs: [uid],
    );
    return List.generate(maps.length, (i) => Medicine.fromMap(maps[i]));
  }

  /// Get medicine by ID
  Future<Medicine?> getMedicineById(int id, {required String uid}) async {
    final db = await _dbService.database;
    final List<Map<String, dynamic>> maps = await db.query(
      'medicines',
      where: 'id = ? AND uid = ?',
      whereArgs: [id, uid],
    );
    if (maps.isEmpty) return null;
    return Medicine.fromMap(maps.first);
  }

  /// Insert a new medicine
  Future<int> insertMedicine(Medicine medicine) async {
    if (medicine.uid.trim().isEmpty) {
      throw ArgumentError.value(medicine.uid, 'medicine.uid', 'must not be empty');
    }
    final db = await _dbService.database;
    return await db.insert('medicines', medicine.toMap());
  }

  /// Update an existing medicine
  Future<int> updateMedicine(Medicine medicine, {required String uid}) async {
    if (medicine.uid != uid) return 0;
    final db = await _dbService.database;
    return await db.update(
      'medicines',
      medicine.toMap(),
      where: 'id = ? AND uid = ?',
      whereArgs: [medicine.id, uid],
    );
  }

  /// Delete a medicine
  Future<int> deleteMedicine(int id, {required String uid}) async {
    final db = await _dbService.database;
    return db.transaction((transaction) async {
      final owned = await transaction.query(
        'medicines',
        columns: ['id'],
        where: 'id = ? AND uid = ?',
        whereArgs: [id, uid],
        limit: 1,
      );
      if (owned.isEmpty) return 0;

      await transaction.delete(
        'history',
        where: 'medicineId = ?',
        whereArgs: [id],
      );
      await transaction.delete(
        'schedules',
        where: 'medicineId = ?',
        whereArgs: [id],
      );
      return transaction.delete(
        'medicines',
        where: 'id = ? AND uid = ?',
        whereArgs: [id, uid],
      );
    });
  }

  /// Update medicine stock count
  Future<int> updateStockCount(
    int id,
    int stockCount, {
    required String uid,
  }) async {
    if (stockCount < 0) {
      throw ArgumentError.value(stockCount, 'stockCount', 'must not be negative');
    }
    final db = await _dbService.database;
    return await db.update(
      'medicines',
      {'stockCount': stockCount, 'updatedAt': DateTime.now().toIso8601String()},
      where: 'id = ? AND uid = ?',
      whereArgs: [id, uid],
    );
  }
}

