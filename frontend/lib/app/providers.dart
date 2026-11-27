import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/api/api_client.dart';
import '../core/live/live_refresh.dart';
import '../features/admin/data/admin_repository.dart';
import '../features/admin/data/admin_training_repository.dart';
import '../features/admin/domain/admin_training_module.dart';
import '../features/training/data/training_repository.dart';
import '../features/training/domain/training_module.dart';
import '../features/auth/data/auth_repository.dart';
import '../features/chat/data/chat_repository.dart';
import '../features/documents/data/documents_repository.dart';
import '../features/notifications/data/notifications_repository.dart';
import '../features/profile/data/profile_repository.dart';
import '../features/profile/domain/profile.dart';
import '../features/ratings/data/ratings_repository.dart';
import '../features/shifts/data/shift_repository.dart';
import '../features/timesheets/data/timesheet_repository.dart';
import '../features/payroll/data/payroll_repository.dart';
import '../features/billing/data/billing_repository.dart';
import 'firestore_provider.dart';

final firebaseAuthProvider = Provider<FirebaseAuth>((ref) => FirebaseAuth.instance);
final firebaseStorageProvider = Provider<FirebaseStorage>((ref) => FirebaseStorage.instance);

/// Emits whenever a Firestore document is written, so an HTTP-backed provider
/// can refetch exactly when its data changes instead of on a timer.
///
/// The first snapshot is dropped on purpose: the provider listening to this has
/// already fetched the same document on mount, and firing on the initial
/// snapshot would make every first load happen twice.
final firestoreDocumentChangesProvider =
    StreamProvider.autoDispose.family<void, String>((ref, path) {
  return ref
      .watch(firestoreProvider)
      .doc(path)
      .snapshots()
      .skip(1)
      .map((_) {});
});

/// Same, for a whole collection (used for the small, rarely-written ones such
/// as `plans`). Rules allow these reads; a listener here is one cheap query.
final firestoreCollectionChangesProvider =
    StreamProvider.autoDispose.family<void, String>((ref, collectionPath) {
  return ref
      .watch(firestoreProvider)
      .collection(collectionPath)
      .snapshots()
      .skip(1)
      .map((_) {});
});

/// Refetches the calling provider whenever `path` (a document) is written.
/// The refetch keeps the previous value visible — Riverpod reports it as
/// refreshing, not loading, so screens do not flash a spinner.
void refetchOnDocumentChange(Ref ref, String path) {
  ref.listen(firestoreDocumentChangesProvider(path), (_, _) => ref.invalidateSelf());
}

/// Refetches the calling provider whenever anything in `collectionPath` is
/// written.
void refetchOnCollectionChange(Ref ref, String collectionPath) {
  ref.listen(firestoreCollectionChangesProvider(collectionPath), (_, _) => ref.invalidateSelf());
}

final apiClientProvider = Provider<ApiClient>((ref) => ApiClient(ref.watch(firebaseAuthProvider)));

final authRepositoryProvider = Provider<AuthRepository>(
  (ref) => AuthRepository(ref.watch(firebaseAuthProvider), ref.watch(firestoreProvider)),
);

final profileRepositoryProvider = Provider<ProfileRepository>(
  (ref) => ProfileRepository(ref.watch(apiClientProvider), ref.watch(firebaseStorageProvider)),
);

final shiftRepositoryProvider = Provider<ShiftRepository>(
  (ref) => ShiftRepository(ref.watch(apiClientProvider), ref.watch(firestoreProvider)),
);

final timesheetRepositoryProvider = Provider<TimesheetRepository>(
  (ref) => TimesheetRepository(ref.watch(apiClientProvider), ref.watch(firestoreProvider)),
);

final payrollRepositoryProvider = Provider<PayrollRepository>(
  (ref) => PayrollRepository(ref.watch(apiClientProvider)),
);

final billingRepositoryProvider = Provider<BillingRepository>(
  (ref) => BillingRepository(ref.watch(apiClientProvider)),
);

final notificationsRepositoryProvider = Provider<NotificationsRepository>(
  (ref) => NotificationsRepository(ref.watch(apiClientProvider), ref.watch(firestoreProvider)),
);

final ratingsRepositoryProvider = Provider<RatingsRepository>(
  (ref) => RatingsRepository(ref.watch(apiClientProvider), ref.watch(firestoreProvider)),
);

final documentsRepositoryProvider = Provider<DocumentsRepository>(
  (ref) => DocumentsRepository(
    ref.watch(apiClientProvider),
    ref.watch(firebaseStorageProvider),
    ref.watch(firestoreProvider),
  ),
);

final chatRepositoryProvider = Provider<ChatRepository>(
  (ref) => ChatRepository(ref.watch(apiClientProvider), ref.watch(firestoreProvider)),
);

final adminRepositoryProvider = Provider<AdminRepository>(
  (ref) => AdminRepository(ref.watch(apiClientProvider)),
);

final adminTrainingRepositoryProvider = Provider<AdminTrainingRepository>(
  (ref) => AdminTrainingRepository(ref.watch(apiClientProvider)),
);

/// Admin view of the modules, answer key included. Separate from
/// [trainingOverviewProvider] because that one is the practitioner's view with
/// the answers stripped — an edit has to invalidate both.
final adminTrainingModulesProvider =
    FutureProvider.autoDispose<List<AdminTrainingModule>>(
  (ref) {
    ref.watch(liveTickProvider);
    return ref.watch(adminTrainingRepositoryProvider).list();
  },
);

final trainingRepositoryProvider = Provider<TrainingRepository>(
  (ref) => TrainingRepository(ref.watch(apiClientProvider), ref.watch(firebaseStorageProvider)),
);

/// The practitioner's training modules plus their own progress. Watched by the
/// training tab and by the profile badge, so completing a quiz refreshes both.
///
/// Server-backed, so it refetches when the caller's `trainingProgress` changes:
/// a module completed on another device, or a quiz result written by the
/// server, shows up in the training tab without restarting the app.
final trainingOverviewProvider = FutureProvider.autoDispose<TrainingOverview>(
  (ref) {
    // The module content comes over HTTP (trainingModules is server-only —
    // the documents contain the answer key), but the caller's own progress is
    // their `trainingProgress` subcollection, so a completed module updates
    // live without the course list reloading itself.
    final uid = ref.watch(authStateProvider).valueOrNull?.uid;
    if (uid != null) {
      refetchOnCollectionChange(ref, 'profiles/$uid/trainingProgress');
    }
    return ref.watch(trainingRepositoryProvider).list();
  },
);

/// The single source of truth for "who is signed in" throughout the app.
///
/// router.dart's redirect logic waits for this to have a value before it
/// will leave the splash route — if `authStateChanges()` never emits (a
/// stuck/corrupted native persisted-session restore, seen in practice after
/// installing over an existing app several times with new Firebase SDKs
/// added), the app was stuck on splash *before ever reaching* the
/// isAdminProvider/ownProfileProvider timeouts below, since the redirect
/// returns early on `!authState.hasValue`. Falling back to "signed out"
/// after a timeout, rather than leaving this pending forever, closes that
/// gap: worst case a real session takes an extra beat to restore and the
/// user has to sign in again, instead of never getting past splash at all.
///
/// This only guards the *first* event: `Stream.timeout()` restarts its
/// clock after every event it sees, including ones this callback itself
/// declines to emit — a naive version of this fired repeatedly during any
/// long quiet stretch (normal once someone's actually signed in, since
/// nothing further changes auth state) and injected a spurious "signed
/// out" partway through a real session, bouncing the user back to the
/// sign-in screen. `_sawFirstEvent` makes the fallback a one-shot: once a
/// real event has come through, later timeout ticks are no-ops.
final authStateProvider = StreamProvider<User?>((ref) {
  var sawFirstEvent = false;
  return ref
      .watch(authRepositoryProvider)
      .authStateChanges
      .timeout(
        const Duration(seconds: 10),
        onTimeout: (sink) {
          if (!sawFirstEvent) sink.add(null);
        },
      )
      .map((user) {
        sawFirstEvent = true;
        return user;
      });
});

/// The signed-in user's own profile (role, dbsStatus, rating). Fetched over
/// plain HTTP rather than a live Firestore stream — see
/// shift_repository.dart's fetchOpenShifts doc comment for why. Callers
/// that mutate the profile (setRole, updateProfile) still
/// `ref.invalidate(ownProfileProvider)` afterwards for an immediate update;
/// the write itself also triggers one refetch.
///
/// A write to `profiles/{uid}` — an admin verifying a DBS check, a nursery
/// registration being approved, a vetting decision, the user editing their
/// own details — now triggers one refetch of this provider. That keeps every
/// gate, banner and badge derived from it current without a polling loop, and
/// without the rest of the app being rebuilt on a timer.
final ownProfileProvider = FutureProvider<Profile?>((ref) async {
  final user = ref.watch(authStateProvider).valueOrNull;
  if (user == null) return null;
  refetchOnDocumentChange(ref, 'profiles/${user.uid}');
  return ref.watch(profileRepositoryProvider).fetchOwnProfile(
        fallbackUid: user.uid,
        fallbackName: user.displayName,
      );
});

final publicProfileProvider = FutureProvider.autoDispose.family<PublicProfile?, String>((ref, String uid) {
  // profilesPublic is derived by a trigger and rewritten when a verification
  // badge or photo changes, so listening to it updates the profile being
  // viewed without re-reading it every few seconds.
  refetchOnDocumentChange(ref, 'profilesPublic/$uid');
  return ref.watch(profileRepositoryProvider).fetchPublicProfile(uid);
});

/// True when the signed-in user carries the Firebase "admin" custom claim
/// (set out-of-band — see backend/services/core/function/documents.go
/// isAdmin — never through any endpoint in this codebase). Distinct from
/// [Profile.role]: an admin account has no nursery/staff role at all, so the
/// router checks this before falling into the normal role-select/onboarding
/// gate (router.dart).
final isAdminProvider = FutureProvider<bool>((ref) async {
  final user = ref.watch(authStateProvider).valueOrNull;
  if (user == null) return false;
  // Bounded and defaulted to false on failure/timeout — this sits on the
  // splash → app redirect path (router.dart), so a stalled network call
  // here used to strand the user on splash forever with no way out.
  try {
    final result = await user.getIdTokenResult().timeout(const Duration(seconds: 10));
    return result.claims?['admin'] == true;
  } catch (_) {
    return false;
  }
});

/// Allows an administrator to preview the client marketplace (shifts, nursery, staff)
/// without being force-redirected back to /admin.
final adminMarketplacePreviewProvider = StateProvider<bool>((ref) => false);

