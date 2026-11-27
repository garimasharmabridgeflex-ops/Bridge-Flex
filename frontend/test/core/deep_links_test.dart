import 'package:flutter_test/flutter_test.dart';
import 'package:bridgeflex_app/core/deep_links/app_links.dart';

void main() {
  group('routeForAppLink', () {
    test('maps the invoice button in an invoice email to the invoices screen', () {
      expect(
        routeForAppLink(Uri.parse('https://kvision-503115.web.app/billing/invoices')),
        '/billing/invoices',
      );
      // The friendlier spelling is accepted too, so a hand-written template
      // link cannot silently become a dead link.
      expect(
        routeForAppLink(Uri.parse('https://kvision-503115.web.app/invoices')),
        '/billing/invoices',
      );
    });

    test('opens shift links on the shift they name', () {
      expect(
        routeForAppLink(Uri.parse('https://kvision-503115.web.app/shifts/abc123')),
        '/shifts/abc123',
      );
    });

    test('returns null for the bare origin so the router decides where to land', () {
      expect(routeForAppLink(Uri.parse('https://kvision-503115.web.app')), isNull);
      expect(routeForAppLink(Uri.parse('https://kvision-503115.web.app/')), isNull);
    });

    test('ignores links that are not ours', () {
      expect(routeForAppLink(Uri.parse('https://stripe.com/invoices')), isNull);
      expect(routeForAppLink(Uri.parse('kflex://invoices')), isNull);
    });

    test('tolerates a trailing slash', () {
      expect(
        routeForAppLink(Uri.parse('https://kvision-503115.web.app/earnings/')),
        '/earnings',
      );
    });
  });

  group('PendingAppLink', () {
    test('holds a link until it can be used, then forgets it', () {
      final pending = PendingAppLink();
      expect(pending.hasLink, isFalse);
      pending.remember(Uri.parse('https://kvision-503115.web.app/earnings'));
      expect(pending.hasLink, isTrue);
      expect(pending.take(), '/earnings');
      expect(pending.hasLink, isFalse);
      expect(pending.take(), isNull);
    });
  });
}
