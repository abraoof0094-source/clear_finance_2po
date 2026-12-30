import 'package:clearfinance/utils/financial_math.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('loan payments', () {
    // Gold OD: ₹1,83,686 at 9.5% → about ₹1,454 interest a month
    const outstanding = 183686.0;
    const rate = 9.5;
    const interest = outstanding * rate / 1200;

    double portion(double payment, {double prior = 0}) =>
        FinancialMath.principalPortion(
          outstanding: outstanding,
          annualRatePercent: rate,
          payment: payment,
          priorPayments: prior,
        );

    test('an interest-sized payment leaves the balance alone', () {
      expect(portion(1454), 0);
    });

    test('a larger payment covers interest first', () {
      expect(portion(56792), closeTo(56792 - interest, 0.01));
    });

    test('later payments in the month are all principal', () {
      expect(portion(10000, prior: 1454), 10000);
    });

    test('an old payment can be undone exactly', () {
      for (final payment in [1454.0, 5000.0, 56792.0]) {
        final applied = portion(payment);
        expect(
          FinancialMath.estimateAppliedPrincipal(
            outstandingAfter: outstanding - applied,
            annualRatePercent: rate,
            payment: payment,
            priorPayments: 0,
          ),
          closeTo(applied, 0.01),
        );
      }
    });
  });

  group('payoff time', () {
    test('works for an interest-free loan', () {
      expect(FinancialMath.calculateMonthsToPayOff(68208, 0, 20000), 4);
    });

    test('says never when the payment is below the interest', () {
      expect(FinancialMath.calculateMonthsToPayOff(183686, 9.5, 1000), 999);
    });
  });

  group('monthly dates', () {
    DateTime next(DateTime d, {int? day}) =>
        FinancialMath.addMonthsSafe(d, 1, preferredDay: day);

    test('a bill due on the 31st returns to the 31st', () {
      final feb = next(DateTime(2027, 1, 31), day: 31);
      expect(feb, DateTime(2027, 2, 28));
      expect(next(feb, day: 31), DateTime(2027, 3, 31));
    });

    test('a due date the user moved is kept', () {
      expect(next(DateTime(2027, 3, 5), day: 31), DateTime(2027, 4, 5));
    });

    test('December rolls into January', () {
      expect(next(DateTime(2026, 12, 31), day: 31), DateTime(2027, 1, 31));
    });
  });
}
