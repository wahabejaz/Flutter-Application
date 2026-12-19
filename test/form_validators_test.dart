import 'package:flutter_test/flutter_test.dart';
import 'package:medicine_reminder_app/config/app_policy.dart';
import 'package:medicine_reminder_app/utils/form_validators.dart';

void main() {
  group('AppValidators', () {
    test('validates required fields, email and nonnegative stock', () {
      expect(AppValidators.requiredText('  ', label: 'Name'), isNotNull);
      expect(AppValidators.requiredText(' Medicine '), isNull);
      expect(AppValidators.email('person@example.test'), isNull);
      expect(AppValidators.email('not-an-email'), isNotNull);
      expect(AppValidators.stockCount('0'), isNull);
      expect(AppValidators.stockCount('-1'), isNotNull);
      expect(AppValidators.stockCount('1.5'), isNotNull);
    });

    test('accepts valid 24-hour times and rejects malformed/duplicate values', () {
      expect(AppValidators.isValidReminderTime('00:00'), isTrue);
      expect(AppValidators.isValidReminderTime('23:59'), isTrue);
      expect(AppValidators.isValidReminderTime('24:00'), isFalse);
      expect(AppValidators.isValidReminderTime('12:60'), isFalse);
      expect(AppValidators.parseReminderTimes('8:00,20:15'), ['08:00', '20:15']);
      expect(AppValidators.parseReminderTimes('08:00,8:00'), isNull);
    });

    test('caps reminder times to the notification ID policy', () {
      final times = List.generate(AppPolicy.maxReminderTimes + 1, (index) {
        final hour = index.toString().padLeft(2, '0');
        return '$hour:00';
      }).join(',');
      expect(AppValidators.parseReminderTimes(times), isNull);
    });
  });
}
