import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/analytics/analytics_service.dart';
import '../core/deep_links/app_links.dart';
import '../core/live/live_refresh.dart';
import '../core/notifications/fcm_service.dart';
import 'providers.dart';
import 'router.dart';
import 'theme.dart';

class KFlexApp extends ConsumerStatefulWidget {
  const KFlexApp({super.key});

  @override
  ConsumerState<KFlexApp> createState() => _KFlexAppState();
}

class _KFlexAppState extends ConsumerState<KFlexApp> {
  bool _fcmInitialized = false;

  /// A link tapped in an email that opened (or woke) the app.
  final _pendingLink = PendingAppLink();
  late final AppLinkListener _appLinks;

  @override
  void initState() {
    super.initState();
    _appLinks = AppLinkListener(
      onLink: (uri) {
        _pendingLink.remember(uri);
        _openPendingLink();
      },
    );
    _appLinks.start();
  }

  @override
  void dispose() {
    _appLinks.dispose();
    super.dispose();
  }

  /// Navigates to the screen an email link pointed at, but only once there is
  /// a signed-in user: before that the router is busy with the auth/onboarding
  /// redirect and a `go()` would be overruled (or lose the destination).
  void _openPendingLink() {
    if (!_pendingLink.hasLink) return;
    if (ref.read(authStateProvider).valueOrNull == null) return;
    final route = _pendingLink.take();
    if (route == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(routerProvider).go(route);
    });
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);

    // Initialize FCM once the user is signed in and not yet initialized.
    ref.listen(authStateProvider, (_, next) {
      final user = next.valueOrNull;
      if (user != null && !_fcmInitialized) {
        _fcmInitialized = true;
        ref.read(fcmServiceProvider).init();
      } else if (user == null && _fcmInitialized) {
        _fcmInitialized = false;
        ref.read(fcmServiceProvider).unregister();
      }
      // A link that arrived before sign-in was resolved is opened now.
      if (user != null) _openPendingLink();
      // Ties Analytics events (including automatic screen_view logging via
      // analyticsObserverProvider) to a user ID so "active users" reflects
      // real signed-in accounts, not just anonymous sessions.
      ref.read(analyticsProvider).setUserId(id: user?.uid);
    });

    // Keeps the app's live-refresh heartbeat (live_refresh.dart) paused while
    // the app is backgrounded, and ticking otherwise.
    return AppLifecycleObserver(
      child: MaterialApp.router(
        title: 'KFlex',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light(),
        darkTheme: AppTheme.dark(),
        themeMode: ThemeMode.light,
        routerConfig: router,
        builder: (context, child) => InAppNotificationOverlay(
          child: child ?? const SizedBox.shrink(),
        ),
      ),
    );
  }
}

