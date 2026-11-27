import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';

/// Turns a link that arrived from outside the app into a go_router location.
///
/// Every email the platform sends points its button at the hosting origin —
/// `https://kvision-503115.web.app/billing/invoices` and friends — because a
/// nursery reading mail on a laptop has no app to deep-link into. The Android
/// build registers that origin as a verified App Link, so on a phone the OS
/// hands those URLs to the app instead of a browser, and this is where they are
/// translated into screens. The browser fallback for anyone without the app is
/// the marketing page the same host serves.
const Set<String> kAppLinkHosts = {
  'kvision-503115.web.app',
  'kvision-503115.firebaseapp.com',
  'www.kvision-503115.web.app',
};

/// Screen paths the backend links to, mapped onto the routes the app actually
/// declares. A link may name a friendlier path (`/invoices`) than the router
/// does (`/billing/invoices`), so both spellings are accepted.
const Map<String, String> _aliases = {
  '/invoices': '/billing/invoices',
  '/billing/invoices': '/billing/invoices',
  '/membership': '/billing/subscriptions',
  '/subscriptions': '/billing/subscriptions',
  '/billing/subscriptions': '/billing/subscriptions',
  '/payslips': '/earnings',
  '/timesheets': '/earnings',
  '/earnings': '/earnings',
  '/documents': '/profile/dbs',
  '/profile/dbs': '/profile/dbs',
  '/profile': '/home',
  '/notifications': '/notifications',
  '/chats': '/chats',
  '/home': '/home',
  '/admin': '/admin',
  '/settings': '/settings',
};

/// Routes that carry a parameter and can be passed through untouched.
const List<String> _passthroughPrefixes = [
  '/shifts/',
  '/chats/',
  '/training/',
  '/profile/',
  '/admin/',
  '/settings/',
];

/// Returns the app location for [uri], or null when the link is not ours or
/// points at nothing worth navigating to.
///
/// Null is deliberate for the bare origin: launching the app already lands the
/// signed-in user on their home screen, and forcing a `go()` there would fight
/// the router's own redirect (which knows about onboarding and admin accounts).
String? routeForAppLink(Uri uri) {
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  if (!kAppLinkHosts.contains(uri.host)) return null;

  var path = uri.path;
  if (path.isEmpty || path == '/') return null;
  // Emails are written by hand in places, so tolerate a trailing slash.
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }

  final alias = _aliases[path];
  if (alias != null) return alias;

  for (final prefix in _passthroughPrefixes) {
    if (path.startsWith(prefix) && path.length > prefix.length) return path;
  }
  return null;
}

/// Holds the link the app was opened with until sign-in has resolved, so a
/// cold start from an email does not lose its destination to the auth gate.
class PendingAppLink {
  Uri? _uri;

  bool get hasLink => _uri != null;

  void remember(Uri uri) => _uri = uri;

  /// The route to open, and forgets it. Returns null when there is nothing
  /// waiting or the link does not map to a screen.
  String? take() {
    final uri = _uri;
    _uri = null;
    return uri == null ? null : routeForAppLink(uri);
  }
}

/// Subscribes to OS-delivered links (cold start and warm start) and hands each
/// one to [onLink]. Failures are swallowed: a broken link must never be able to
/// stop the app from starting.
class AppLinkListener {
  AppLinkListener({required this.onLink});

  final void Function(Uri uri) onLink;
  StreamSubscription<Uri>? _sub;
  bool _started = false;

  Future<void> start() async {
    if (_started || kIsWeb) return;
    _started = true;
    final links = AppLinks();
    try {
      final initial = await links.getInitialLink();
      if (initial != null) onLink(initial);
    } catch (_) {
      // No initial link, or the platform channel is unavailable (desktop).
    }
    try {
      _sub = links.uriLinkStream.listen(onLink, onError: (_) {});
    } catch (_) {
      // Not supported on this platform.
    }
  }

  void dispose() {
    _sub?.cancel();
    _sub = null;
  }
}
