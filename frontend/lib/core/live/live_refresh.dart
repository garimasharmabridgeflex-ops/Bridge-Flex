import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Foreground/background state of the app, kept up to date by
/// [AppLifecycleObserver] at the root of the widget tree — Riverpod has no
/// provider-native way to read it.
final appLifecycleStateProvider = StateProvider<AppLifecycleState>(
  (ref) => AppLifecycleState.resumed,
);

/// The one remaining "refresh because time passed" signal.
///
/// This used to be a 15-second poll that every server-backed provider rode,
/// which meant the profile, subscriptions, courses and shift screens reloaded
/// themselves every few seconds whether anything had changed or not — the
/// spinner was on screen more often than the data. It no longer polls.
///
/// Refetches now come from the data itself: [firestoreDocumentChangesProvider]
/// and [firestoreCollectionChangesProvider] in app/providers.dart turn a
/// Firestore write into a targeted refetch of the one provider that renders
/// it, so a change made elsewhere still appears without the user reloading
/// anything and without everything else being rebuilt.
///
/// What is left here is the single moment a plain refetch is genuinely wanted:
/// coming back to the app after time away, where the screen may have been
/// sitting in memory for hours. It deliberately emits nothing on start-up —
/// every provider has just loaded, so firing then would double every first
/// load for no benefit.
final liveTickProvider = StreamProvider<int>((ref) {
  final controller = StreamController<int>();
  var tick = 0;

  ref.listen(appLifecycleStateProvider, (previous, next) {
    if (next == AppLifecycleState.resumed && previous != AppLifecycleState.resumed) {
      controller.add(++tick);
    }
  });

  ref.onDispose(controller.close);

  return controller.stream;
});

/// Mirrors the OS lifecycle into [appLifecycleStateProvider].
///
/// Mounted once, above the router, so it also covers screens pushed on top of
/// the shell.
class AppLifecycleObserver extends ConsumerStatefulWidget {
  const AppLifecycleObserver({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AppLifecycleObserver> createState() =>
      _AppLifecycleObserverState();
}

class _AppLifecycleObserverState extends ConsumerState<AppLifecycleObserver>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ref.read(appLifecycleStateProvider.notifier).state = state;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
