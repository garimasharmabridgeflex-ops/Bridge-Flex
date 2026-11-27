import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

import '../config/env.dart';
import 'api_exception.dart';

/// Thin wrapper over the plain-HTTP Cloud Function endpoints
/// (ARCHITECTURE.md v2 §1a: no callable envelope, just JSON POST + Bearer
/// token). One process per function locally, so each call resolves its own
/// base URL from [Env.functionUri].
class ApiClient {
  ApiClient(this._auth);

  final FirebaseAuth _auth;
  final http.Client _http = http.Client();

  // Firebase's own token-refresh call and the HTTP request itself both used
  // to be able to hang indefinitely on a bad connection — with nothing
  // above this layer imposing a limit either, that could strand a caller
  // forever (ownProfileProvider sits on the splash → app redirect path in
  // router.dart, so this wasn't just a slow-spinner problem).
  static const _tokenTimeout = Duration(seconds: 10);
  static const _requestTimeout = Duration(seconds: 15);

  Future<Map<String, dynamic>> post(
    ApiFunction fn, {
    Map<String, dynamic> body = const {},
  }) async {
    return _withRetry(() => _doPost(fn, body: body));
  }

  /// Runs [request] once, then — only for a 401 — forces Firebase to mint a
  /// fresh ID token and runs it exactly once more, returning *that* response.
  /// The old version refreshed the token inside a helper that also performed
  /// its own POST and threw the result away, so the caller's retry was really
  /// a third request made with the same stale token. forceRefresh is what
  /// actually refreshes: the non-forced call hands back the cached token.
  Future<Map<String, dynamic>> _withRetry(
    Future<Map<String, dynamic>> Function() request,
  ) async {
    try {
      return await request();
    } on ApiException catch (e) {
      if (e.statusCode != 401) rethrow;
      final user = _auth.currentUser;
      if (user == null) rethrow;
      try {
        await user.getIdToken(true).timeout(_tokenTimeout);
      } catch (_) {
        // Refresh failed (offline, revoked session). Surface the original
        // 401 rather than a misleading token error — the caller's next
        // action will sign the user out if the session really is gone.
        throw e;
      }
      return request();
    }
  }

  Future<Map<String, dynamic>> _doPost(
    ApiFunction fn, {
    Map<String, dynamic> body = const {},
  }) async {
    final token = await _auth.currentUser?.getIdToken().timeout(_tokenTimeout);
    final response = await _http
        .post(
          Env.functionUri(fn),
          headers: {
            'Content-Type': 'application/json',
            if (token != null) 'Authorization': 'Bearer $token',
          },
          body: jsonEncode(body),
        )
        .timeout(_requestTimeout);
    return _decode(response);
  }

  /// A handful of endpoints (GetShift, GetPublicProfile, ListChatMessages)
  /// read params from the query string, not a JSON body — there's no
  /// method check server-side (any verb works), so POST-with-query-string
  /// keeps this client's header/auth handling uniform.
  Future<Map<String, dynamic>> postWithQuery(
    ApiFunction fn, {
    Map<String, String> query = const {},
  }) async {
    return _withRetry(() => _doPostQuery(fn, query: query));
  }

  Future<Map<String, dynamic>> _doPostQuery(
    ApiFunction fn, {
    Map<String, String> query = const {},
  }) async {
    final token = await _auth.currentUser?.getIdToken().timeout(_tokenTimeout);
    final uri = Env.functionUri(fn).replace(queryParameters: query);
    final response = await _http
        .post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            if (token != null) 'Authorization': 'Bearer $token',
          },
        )
        .timeout(_requestTimeout);
    return _decode(response);
  }

  Map<String, dynamic> _decode(http.Response response) {
    final Map<String, dynamic> json = response.body.isEmpty
        ? const {}
        : jsonDecode(response.body) as Map<String, dynamic>;

    if (response.statusCode >= 200 && response.statusCode < 300) {
      return json;
    }

    final error = json['error'] as Map<String, dynamic>?;
    throw ApiException(
      statusCode: response.statusCode,
      code: error?['code'] as String? ?? 'UNKNOWN',
      message: error?['message'] as String? ?? 'Something went wrong',
    );
  }
}
