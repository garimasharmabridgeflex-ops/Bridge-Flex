/// Statutory rolled-up holiday pay under the UK Working Time Regulations.
///
/// 5.6 weeks of statutory leave spread across the 46.4 weeks actually worked
/// gives 12.07% of gross pay. The backend does the real calculation
/// (`backend/services/core/payroll.go`, gross / 1.1207); this constant exists
/// only so the copy that quotes the rate can't drift from it.
abstract final class StatutoryHolidayPay {
  const StatutoryHolidayPay._();

  static const double rate = 0.1207;
  static const String label = '12.07%';
}
