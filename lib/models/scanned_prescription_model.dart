/// Data models for AI Prescription Scanner results.
///
/// Represents each medicine extracted from a prescription image along with
/// its suggested schedule and estimated Pakistani market price in PKR.
class ScannedMedicineItem {
  String name;
  String dosage;
  String frequency; // 'Daily', 'Weekly', or 'As Needed'
  List<String> reminderTimes; // 24-hour 'HH:mm' strings, e.g. ['08:00', '20:00']
  int durationDays;
  int quantity;
  String notes;
  double estimatedPricePkr;
  String priceUnitLabel; // e.g. 'per pack (10 tablets)'
  bool selected;

  ScannedMedicineItem({
    required this.name,
    required this.dosage,
    this.frequency = 'Daily',
    this.reminderTimes = const ['09:00'],
    this.durationDays = 7,
    this.quantity = 10,
    this.notes = '',
    this.estimatedPricePkr = 0,
    this.priceUnitLabel = 'estimated pack',
    this.selected = true,
  });

  /// Creates a [ScannedMedicineItem] from JSON returned by the AI model.
  factory ScannedMedicineItem.fromJson(Map<String, dynamic> json) {
    final rawTimes = json['reminderTimes'];
    final parsedTimes = <String>[];
    if (rawTimes is List) {
      for (final t in rawTimes) {
        final s = t.toString().trim();
        if (RegExp(r'^\d{1,2}:\d{2}$').hasMatch(s)) {
          final parts = s.split(':');
          final h = parts[0].padLeft(2, '0');
          final m = parts[1].padLeft(2, '0');
          parsedTimes.add('$h:$m');
        }
      }
    }

    final rawFreq = (json['frequency'] ?? 'Daily').toString().trim();
    final normalizedFreq = switch (rawFreq.toLowerCase()) {
      'weekly' => 'Weekly',
      'as needed' || 'prn' || 'sos' => 'As Needed',
      _ => 'Daily',
    };

    if (parsedTimes.isEmpty && normalizedFreq != 'As Needed') {
      parsedTimes.add('09:00');
    }

    final duration = (json['durationDays'] is num)
        ? (json['durationDays'] as num).toInt().clamp(1, 365)
        : 7;

    final qty = (json['quantity'] is num)
        ? (json['quantity'] as num).toInt().clamp(1, 500)
        : (duration * (parsedTimes.isEmpty ? 1 : parsedTimes.length));

    final price = (json['estimatedPricePkr'] is num)
        ? (json['estimatedPricePkr'] as num).toDouble().clamp(0, 1000000).toDouble()
        : double.tryParse(json['estimatedPricePkr']?.toString() ?? '') ?? 0.0;

    return ScannedMedicineItem(
      name: (json['name'] ?? 'Unknown Medicine').toString().trim(),
      dosage: (json['dosage'] ?? '1 tablet').toString().trim(),
      frequency: normalizedFreq,
      reminderTimes: parsedTimes,
      durationDays: duration,
      quantity: qty,
      notes: (json['notes'] ?? '').toString().trim(),
      estimatedPricePkr: price,
      priceUnitLabel: (json['priceUnitLabel'] ?? 'estimated Pakistani retail').toString().trim(),
    );
  }
}

/// Complete parsed output of a scanned prescription image.
class PrescriptionScanResult {
  final List<ScannedMedicineItem> medicines;
  final String summary;
  final String notes;
  final bool usedFallback;

  PrescriptionScanResult({
    required this.medicines,
    this.summary = '',
    this.notes = '',
    this.usedFallback = false,
  });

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
          items.add(ScannedMedicineItem.fromJson(Map<String, dynamic>.from(entry)));
        }
      }
    }
    return PrescriptionScanResult(
      medicines: items,
      summary: (json['summary'] ?? '').toString().trim(),
      notes: (json['notes'] ?? '').toString().trim(),
      usedFallback: usedFallback,
    );
  }
}
