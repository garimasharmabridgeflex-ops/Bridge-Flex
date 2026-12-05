import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../features/admin/presentation/admin_review_screen.dart';
import '../features/admin/presentation/admin_user_detail_screen.dart';
import '../features/auth/presentation/change_password_screen.dart';
import '../features/auth/presentation/forgot_password_screen.dart';
import '../features/auth/presentation/role_select_screen.dart';
import '../features/auth/presentation/sign_in_screen.dart';
import '../features/auth/presentation/sign_up_screen.dart';
import '../features/settings/presentation/settings_screen.dart';
import '../features/onboarding/presentation/onboarding_router_screen.dart';
import '../features/chat/presentation/chat_list_screen.dart';
import '../features/chat/presentation/chat_screen.dart';
import '../features/documents/presentation/dbs_upload_screen.dart';
import '../features/legal/presentation/legal_screen.dart';
import '../features/home/presentation/home_shell.dart';
import '../features/home/presentation/splash_screen.dart';
import '../features/notifications/presentation/notifications_screen.dart';
import '../features/training/presentation/training_module_screen.dart';
import '../features/training/presentation/training_quiz_screen.dart';
import '../features/profile/domain/profile.dart';
import '../features/profile/presentation/branches_screen.dart';
import '../features/profile/presentation/edit_profile_screen.dart';
import '../features/profile/presentation/public_profile_screen.dart';
import '../features/payroll/presentation/practitioner_earnings_screen.dart';
import '../features/billing/presentation/invoices_screen.dart';
import '../features/billing/presentation/subscriptions_screen.dart';
import '../features/shifts/presentation/post_shift_screen.dart';
import '../features/shifts/presentation/shift_detail_screen.dart';
import '../core/analytics/analytics_service.dart';
import '../shared/widgets/photo_source_sheet.dart';
import 'providers.dart';

/// Bridges Riverpod's authStateProvider/ownProfileProvider into go_router's
/// Listenable-based refresh model, so a sign-in/sign-out/role-set anywhere
/// in the app immediately re-runs [redirect] instead of waiting for the
/// next manual navigation.
class _RouterRefreshNotifier extends ChangeNotifier {
  _RouterRefreshNotifier(Ref ref) {
    ref.listen(authStateProvider, (_, _) => notifyListeners());
    ref.listen(ownProfileProvider, (_, _) => notifyListeners());
    ref.listen(isAdminProvider, (_, _) => notifyListeners());
  }
}

final routerProvider = Provider<GoRouter>((ref) {
  final refresh = _RouterRefreshNotifier(ref);

  // Android destroys the app to free memory for the camera, so taking a photo
  // cold-starts the app. If that photo was recovered (captureLostPick ran
  // before runApp), start back on the screen that was mid-upload instead of
  // dropping the nursery on the shifts tab with nothing to show for it.
  final hasRecoveredPhoto = ref.read(recoveredPickProvider) != null;

  return GoRouter(
    initialLocation: hasRecoveredPhoto ? '/profile/edit' : '/',
    refreshListenable: refresh,
    observers: [ref.watch(analyticsObserverProvider)],
    redirect: (context, state) {
      final onSplash = state.matchedLocation == '/splash';
      final authState = ref.read(authStateProvider);
      if (!authState.hasValue) return onSplash ? null : '/splash';

      final user = authState.value;
      final loggingIn = state.matchedLocation == '/sign-in';
      final signingUp = state.matchedLocation == '/sign-up';
      final resettingPassword = state.matchedLocation == '/forgot-password';
      // The legal pages are readable before sign-in, during onboarding and
      // from every role — App Review expects the privacy policy to be
      // reachable from the sign-up screen without an account.
      final onLegal = state.matchedLocation.startsWith('/legal');

      if (user == null) {
        return (loggingIn || signingUp || resettingPassword || onLegal) ? null : '/sign-in';
      }

      if (onLegal) return null;

      // Admin accounts (Firebase "admin" custom claim, set out-of-band —
      // see backend/services/core/function/documents.go isAdmin) skip the
      // normal nursery/staff role-select and onboarding gate entirely —
      // they have no marketplace role at all, just the review queue.
      final isAdminState = ref.read(isAdminProvider);
      final adminPreview = ref.read(adminMarketplacePreviewProvider);
      final onRootOrAuth = loggingIn || signingUp || resettingPassword || onSplash || state.matchedLocation == '/' || state.matchedLocation == '/role-select';
      if (isAdminState.valueOrNull == true && !adminPreview) {
        if (onRootOrAuth) return '/admin';
        return null;
      }
      if (!isAdminState.hasValue && onSplash) return '/splash';

      final profileState = ref.read(ownProfileProvider);
      final profile = profileState.valueOrNull;
      final onRoleSelect = state.matchedLocation == '/role-select';
      final onOnboarding = state.matchedLocation == '/onboarding';

      // CRITICAL FIX: Only redirect to /splash if we are currently on splash during startup.
      // NEVER redirect an active content screen to /splash during a background refresh/reload
      // (such as during camera capture, document upload, or admin operations).
      if (profile == null) {
        // Still resolving, or the fetch failed: never move the user.
        if (profileState.isLoading || profileState.hasError) return null;
        // No profile and nothing in flight. Only a user who has not started
        // yet is sent to role-select: this redirect also runs on every
        // background profile refresh (the app re-fetches the profile on a
        // heartbeat), and bouncing someone who is mid-task — filling in a DBS
        // certificate, uploading a photo — away from their screen discards
        // what they had done.
        final onStartupRoute = onSplash ||
            onRoleSelect ||
            loggingIn ||
            signingUp ||
            resettingPassword ||
            state.matchedLocation == '/';
        if (!onStartupRoute) return null;
        return onRoleSelect ? null : '/role-select';
      }

      if (profile.role == UserRole.none) {
        return onRoleSelect ? null : '/role-select';
      }
      // The one hard gate before entering the app — full app spec §1.4:
      // "Basics" (name/phone/[address for nursery]) must be complete.
      // Everything else in the wizard is finish-it-later via a banner.
      if (!profile.hasCompletedBasics) {
        return onOnboarding ? null : '/onboarding';
      }
      // Basics done — let the wizard keep running so the user completes
      // experience / DBS steps before landing in the app. Only redirect
      // away from /onboarding if the user explicitly navigates elsewhere
      // (i.e. they called context.go('/home') from the wizard itself).
      if (onOnboarding) return null;
      if (loggingIn || signingUp || onRoleSelect || onSplash) {
        if (isAdminState.valueOrNull == true && !adminPreview) return '/admin';
        return '/home';
      }
      return null;
    },
    routes: [
      GoRoute(path: '/', redirect: (_, _) => '/home'),
      GoRoute(path: '/splash', builder: (_, _) => const SplashScreen()),
      GoRoute(path: '/sign-in', builder: (_, _) => const SignInScreen()),
      GoRoute(path: '/sign-up', builder: (_, _) => const SignUpScreen()),
      GoRoute(path: '/forgot-password', builder: (_, _) => const ForgotPasswordScreen()),
      GoRoute(path: '/role-select', builder: (_, _) => const RoleSelectScreen()),
      GoRoute(path: '/admin', builder: (_, _) => const AdminReviewScreen()),
      GoRoute(
        path: '/admin/users/:uid',
        builder: (_, state) => AdminUserDetailScreen(uid: state.pathParameters['uid']!),
      ),
      GoRoute(path: '/onboarding', builder: (_, _) => const OnboardingRouterScreen()),
      GoRoute(path: '/home', builder: (_, _) => const HomeShell()),
      GoRoute(path: '/notifications', builder: (_, _) => const NotificationsScreen()),
      // Quiz sits under the module so a back gesture from the quiz returns to
      // the module rather than the tab root.
      GoRoute(
        path: '/training/:moduleId',
        builder: (_, state) => TrainingModuleScreen(moduleId: state.pathParameters['moduleId']!),
        routes: [
          GoRoute(
            path: 'quiz',
            builder: (_, state) => TrainingQuizScreen(moduleId: state.pathParameters['moduleId']!),
          ),
        ],
      ),
      GoRoute(path: '/profile/edit', builder: (_, _) => const EditProfileScreen()),
      GoRoute(path: '/profile/branches', builder: (_, _) => const BranchesScreen()),
      GoRoute(path: '/earnings', builder: (_, _) => const PractitionerEarningsScreen()),
      GoRoute(path: '/billing/invoices', builder: (_, _) => const InvoicesScreen()),
      GoRoute(
        path: '/billing/subscriptions',
        builder: (_, state) => SubscriptionsScreen(
          startCardUpdate: state.uri.queryParameters['updateCard'] == '1',
        ),
      ),
      GoRoute(path: '/subscriptions', builder: (_, _) => const SubscriptionsScreen()),
      GoRoute(path: '/settings', builder: (_, _) => const SettingsScreen()),
      GoRoute(
        path: '/legal/:doc',
        builder: (_, state) => LegalScreen(
          initial: LegalDocument.fromName(state.pathParameters['doc']),
        ),
      ),
      GoRoute(
        path: '/settings/change-password',
        builder: (_, _) => const ChangePasswordScreen(),
      ),
      GoRoute(path: '/profile/dbs', builder: (_, _) => const DbsUploadScreen()),
      GoRoute(
        path: '/profile/:uid',
        builder: (_, state) => PublicProfileScreen(uid: state.pathParameters['uid']!),
      ),
      GoRoute(path: '/shifts/new', builder: (_, _) => const PostShiftScreen()),
      GoRoute(
        path: '/shifts/:id',
        builder: (_, state) => ShiftDetailScreen(shiftId: state.pathParameters['id']!),
      ),
      GoRoute(path: '/chats', builder: (_, _) => const ChatListScreen()),
      GoRoute(
        path: '/chats/:sessionId',
        builder: (_, state) => ChatScreen(sessionId: state.pathParameters['sessionId']!),
      ),
    ],
  );
});
