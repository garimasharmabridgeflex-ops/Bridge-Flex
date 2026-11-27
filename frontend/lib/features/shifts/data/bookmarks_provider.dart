import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../domain/shift.dart';

class BookmarkedShiftsNotifier extends StateNotifier<Set<String>> {
  BookmarkedShiftsNotifier() : super(const <String>{});

  void toggle(String shiftId) {
    if (state.contains(shiftId)) {
      state = Set<String>.from(state)..remove(shiftId);
    } else {
      state = Set<String>.from(state)..add(shiftId);
    }
  }

  bool isBookmarked(String shiftId) => state.contains(shiftId);
}

final bookmarkedShiftIdsProvider =
    StateNotifierProvider<BookmarkedShiftsNotifier, Set<String>>((ref) {
  return BookmarkedShiftsNotifier();
});

/// Returns full Shift models for all bookmarked shift IDs
final savedShiftsListProvider = FutureProvider.autoDispose<List<Shift>>((ref) async {
  // Refetched on pull-to-refresh and whenever the tab is reopened; the open
  // shifts feed is already a live Firestore stream, so a saved shift that has
  // since been filled stops appearing without a polling loop.
  final ids = ref.watch(bookmarkedShiftIdsProvider);
  if (ids.isEmpty) return const [];

  final shiftRepo = ref.watch(shiftRepositoryProvider);
  final allOpen = await shiftRepo.fetchOpenShifts().catchError((_) => <Shift>[]);
  final myShifts = await shiftRepo.fetchMyShifts().catchError((_) => <Shift>[]);

  final combined = <String, Shift>{};
  for (final s in [...allOpen, ...myShifts]) {
    combined[s.id] = s;
  }

  final result = <Shift>[];
  for (final id in ids) {
    if (combined.containsKey(id)) {
      result.add(combined[id]!);
    }
  }
  return result;
});
