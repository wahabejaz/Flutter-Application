import '../config/app_policy.dart';

abstract final class AppValidators {
  static String? requiredText(String? value, {String label = 'This field'}) {
    if (value == null || value.trim().isEmpty) return '$label is required.';
    return null;
  }

  static String? email(String? value) {
    final normalized = value?.trim() ?? '';
    if (normalized.isEmpty) return 'Please enter your email.';
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(normalized)) {
      return 'Please enter a valid email address.';
    }
    return null;
  }

  static String? password(String? value) {
    final normalized = value ?? '';
    if (normalized.isEmpty) return 'Please enter your password.';
    if (normalized.length < 6) return 'Password must be at least 6 characters.';
    return null;
  }

  static String? stockCount(String? value) {
    final count = int.tryParse(value?.trim() ?? '');
    if (count == null || count < 0) return 'Enter a whole number of 0 or more.';
    return null;
  }

  static bool isValidReminderTime(String value) {
    final match = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(value.trim());
    if (match == null) return false;
    final hour = int.tryParse(match.group(1)!);
    final minute = int.tryParse(match.group(2)!);
    return hour != null && minute != null && hour >= 0 && hour <= 23 && minute >= 0 && minute <= 59;
  }

  static List<String>? parseReminderTimes(String value) {
    if (value.trim().isEmpty) return const [];
    final times = <String>[];
    for (final raw in value.split(',')) {
      final time = raw.trim();
      if (!isValidReminderTime(time)) return null;
      final parts = time.split(':');
      final normalized = '${parts[0].padLeft(2, '0')}:${parts[1]}';
      if (times.contains(normalized)) return null;
      times.add(normalized);
      if (times.length > AppPolicy.maxReminderTimes) return null;
    }
    times.sort();
    return times;
  }
}
