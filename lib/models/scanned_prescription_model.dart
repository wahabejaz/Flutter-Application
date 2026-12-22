import '../config/app_policy.dart';
import '../utils/form_validators.dart';

/// Data models for AI Medicine & Prescription Scanner results.
///
/// Represents each medicine extracted from a single-medicine package or a
/// multi-medicine prescription image along with its active generic formula,
/// common use, suggested schedule, and estimated Pakistani market price in PKR.
class ScannedMedicineItem {
  String name;
  String formula; // Active generic ingredient(s), e.g. 'Paracetamol 500 mg'
  String commonUse; // Concise 1-line general purpose
  String dosage;
  String frequency; // 'Daily', 'Weekly', 'Monthly', 'As Needed' or 'Unknown'
  List<String> reminderTimes; // 24-hour 'HH:mm' strings, e.g. ['08:00', '20:00']
  List<int> reminderWeekdays; // ISO weekdays: Monday=1 through Sunday=7
  int? durationDays;
  int? quantity;
  String notes;
  double estimatedPricePkr;
  String rawPriceUnit; // e.g. 'per strip (10 tablets)'
  String priceUnitLabel;
  bool selected;

  ScannedMedicineItem({
    required this.name,
    required this.dosage,
    this.formula = '',
    this.commonUse = '',
    this.frequency = 'Unknown',
    this.reminderTimes = const [],
    this.reminderWeekdays = const [],
    this.durationDays,
    this.quantity,
    this.notes = '',
    this.estimatedPricePkr = 0,
    this.rawPriceUnit = '',
    this.priceUnitLabel = 'estimated pack',
    this.selected = true,
  });

  static String formatPriceLabel(double price, [String rawUnit = '']) {
    if (price <= 0) return 'No verified price source';
    final cleanUnit = rawUnit.trim();
    if (cleanUnit.isNotEmpty &&
        !cleanUnit.toLowerCase().contains('unverified') &&
        !cleanUnit.toLowerCase().contains('no verified')) {
      return 'Unverified AI estimate ($cleanUnit); confirm with a licensed pharmacy';
    }
    return 'Unverified AI estimate; confirm with a licensed pharmacy';
  }

  /// Creates a [ScannedMedicineItem] from JSON returned by the AI model.
  factory ScannedMedicineItem.fromJson(Map<String, dynamic> json) {
    final rawTimes = json['reminderTimes'];
    final parsedTimes = <String>[];
    if (rawTimes is List) {
      for (final t in rawTimes) {
        final s = t.toString().trim();
        if (AppValidators.isValidReminderTime(s)) {
          final normalized = AppValidators.parseReminderTimes(s)?.single;
          if (normalized != null && !parsedTimes.contains(normalized)) {
            parsedTimes.add(normalized);
          }
        }
      }
    }
    if (parsedTimes.length > AppPolicy.maxReminderTimes) parsedTimes.clear();

    final rawWeekdays = json['reminderWeekdays'];
    final parsedWeekdays = <int>{};
    if (rawWeekdays is List) {
      for (final day in rawWeekdays) {
        if (day is num && day == day.toInt() && day >= 1 && day <= 7) {
          parsedWeekdays.add(day.toInt());
        }
      }
    }

    final rawFreq = (json['frequency'] ?? '').toString().trim();
    final normalizedFreq = switch (rawFreq.toLowerCase()) {
      'daily' || 'od' || 'once daily' || 'bd' || 'bid' || 'twice daily' || 'tds' || 'tid' || 'qid' || 'hs' =>
        'Daily',
      'weekly' => 'Weekly',
      'monthly' => 'Monthly',
      'as needed' || 'prn' || 'sos' => 'As Needed',
      _ => 'Unknown',
    };

    parsedTimes.sort();

    final rawDuration = json['durationDays'];
    final duration = rawDuration is num &&
            rawDuration == rawDuration.toInt() &&
            rawDuration >= 1 &&
            rawDuration <= 365
        ? rawDuration.toInt()
        : null;

    final rawQuantity = json['quantity'];
    final quantity = rawQuantity is num &&
            rawQuantity == rawQuantity.toInt() &&
            rawQuantity >= 0 &&
            rawQuantity <= 500
        ? rawQuantity.toInt()
        : null;

    final price = (json['estimatedPricePkr'] is num)
        ? (json['estimatedPricePkr'] as num)
              .toDouble()
              .clamp(0, 1000000)
              .toDouble()
        : (double.tryParse(json['estimatedPricePkr']?.toString() ?? '') ?? 0.0)
              .clamp(0, 1000000)
              .toDouble();

    final rawUnit = (json['priceUnit'] ?? json['priceUnitLabel'] ?? '')
        .toString()
        .trim();

    return ScannedMedicineItem(
      name: (json['name'] ?? '').toString().trim(),
      formula:
          (json['formula'] ?? json['genericName'] ?? json['composition'] ?? '')
              .toString()
              .trim(),
      commonUse: (json['commonUse'] ?? json['purpose'] ?? '').toString().trim(),
      dosage: (json['dosage'] ?? '').toString().trim(),
      frequency: normalizedFreq,
      reminderTimes: parsedTimes,
      reminderWeekdays: parsedWeekdays.toList()..sort(),
      durationDays: duration,
      quantity: quantity,
      notes: (json['notes'] ?? '').toString().trim(),
      estimatedPricePkr: price,
      rawPriceUnit: rawUnit,
      priceUnitLabel: formatPriceLabel(price, rawUnit),
    );
  }
}

/// Complete parsed output of a scanned medicine package or prescription image.
class PrescriptionScanResult {
  final List<ScannedMedicineItem> medicines;
  final String summary;
  final String notes;
  final String documentType; // 'medicine' or 'prescription'
  final bool usedFallback;

  PrescriptionScanResult({
    required this.medicines,
    this.summary = '',
    this.notes = '',
    String? documentType,
    this.usedFallback = false,
  }) : documentType = _resolveDocumentType(documentType, medicines.length);

  static String _resolveDocumentType(String? raw, int count) {
    if (count > 1) return 'prescription';
    final normalized = (raw ?? '').trim().toLowerCase();
    if (normalized == 'prescription' || normalized == 'rx') {
      return 'prescription';
    }
    return 'medicine';
  }

  bool get isSingleMedicine =>
      documentType == 'medicine' && medicines.length == 1;

  /// Sum of estimated PKR prices for all detected medicines.
  double get totalEstimatedPkr => medicines.fold<double>(
    0,
    (sum, item) => sum + item.estimatedPricePkr,
  );

  /// Sum of estimated PKR prices for currently selected medicines only.
  double get selectedEstimatedPkr => medicines
      .where((item) => item.selected)
      .fold<double>(0, (sum, item) => sum + item.estimatedPricePkr);

  /// Parses JSON returned by the AI vision model into [PrescriptionScanResult].
  factory PrescriptionScanResult.fromJson(
    Map<String, dynamic> json, {
    bool usedFallback = false,
  }) {
    final rawList = json['medicines'];
    final items = <ScannedMedicineItem>[];
    if (rawList is List) {
      for (final entry in rawList) {
        if (entry is Map<String, dynamic>) {
          items.add(ScannedMedicineItem.fromJson(entry));
        } else if (entry is Map) {
          items.add(
            ScannedMedicineItem.fromJson(Map<String, dynamic>.from(entry)),
          );
        }
      }
    }
    return PrescriptionScanResult(
      medicines: items,
      summary: (json['summary'] ?? '').toString().trim(),
      notes: (json['notes'] ?? '').toString().trim(),
      documentType: json['documentType']?.toString(),
      usedFallback: usedFallback,
    );
  }
}
