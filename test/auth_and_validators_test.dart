import 'package:flutter_test/flutter_test.dart';
import 'package:medicine_reminder_app/utils/form_validators.dart';

void main() {
  group('Authentication form validation', () {
    test('requires a valid email address', () {
      expect(AppValidators.email(''), isNotNull);
      expect(AppValidators.email('bad-address'), isNotNull);
      expect(AppValidators.email('person@example.test'), isNull);
    });

    test('requires a non-empty six-character password', () {
      expect(AppValidators.password(''), isNotNull);
      expect(AppValidators.password('12345'), isNotNull);
      expect(AppValidators.password('123456'), isNull);
    });

    test('validates trimmed names and nonnegative stock', () {
      expect(AppValidators.requiredText('  ', label: 'Full name'), isNotNull);
      expect(AppValidators.requiredText(' Sam ', label: 'Full name'), isNull);
      expect(AppValidators.stockCount('-1'), isNotNull);
      expect(AppValidators.stockCount('3'), isNull);
    });
  });
}
