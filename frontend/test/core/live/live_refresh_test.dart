import 'package:bridgeflex_app/core/live/live_refresh.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the heartbeat only ticks when the app comes back to the foreground',
      (tester) async {
    final container = ProviderContainer();

    final ticks = <int>[];
    container.listen(liveTickProvider, (_, next) => next.whenData(ticks.add));

    // Nothing on start-up: every provider has just loaded, and a tick here
    // would double the first load of each one.
    await tester.pump(const Duration(seconds: 30));
    expect(ticks, isEmpty);

    // Still no polling while the app sits in the foreground. Screens update
    // from their own Firestore change listeners, not from elapsed time.
    await tester.pump(const Duration(minutes: 5));
    expect(ticks, isEmpty);

    // Backgrounding does not tick either.
    container.read(appLifecycleStateProvider.notifier).state =
        AppLifecycleState.paused;
    await tester.pump(const Duration(minutes: 1));
    expect(ticks, isEmpty);

    // Coming back after time away refetches once, so a screen that was left
    // open for hours is not showing stale state.
    container.read(appLifecycleStateProvider.notifier).state =
        AppLifecycleState.resumed;
    await tester.pump();
    expect(ticks, [1]);

    await tester.pump(const Duration(minutes: 1));
    expect(ticks, [1]);

    container.dispose();
  });
}
