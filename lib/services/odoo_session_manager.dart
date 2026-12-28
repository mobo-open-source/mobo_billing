import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:odoo_rpc/odoo_rpc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import '../models/odoo_session.dart';
import '../utils/odoo_binary_utils.dart';
import 'device_user_agent.dart';
import 'odoo_server_database.dart';
import 'odoo_user_agent_client.dart';
import 'self_signed.dart';
export '../models/odoo_session.dart';

/// The server no longer accepts the active session: it was logged out in
/// Odoo (Preferences → Devices), the password changed, or `db_name` moved the
/// server to another database.
class SessionEndedException implements Exception {
  /// What the user is told.
  static const String userMessage =
      'Your session has expired. Please sign in again.';

  @override
  String toString() => userMessage;
}

/// A fault Odoo itself reported for a call, as opposed to a server that failed
/// to answer it. Reads like the plain [Exception] of its message.
class OdooFault implements Exception {
  OdooFault(this.message, Map error)
    : name = error['data'] is Map ? '${error['data']['name']}' : '';

  final String message;

  /// Odoo's exception class, such as `odoo.exceptions.AccessError`.
  final String name;

  /// Whether Odoo turned the call itself down: the user may not make it, or
  /// the model is not installed. A fault of its own, such as its database
  /// being down, is not a refusal.
  bool get isRefusal =>
      name.endsWith('AccessError') ||
      name.endsWith('KeyError') ||
      name.endsWith('NotFound');

  @override
  String toString() => 'Exception: $message';
}

/// Manages Odoo user sessions, including authentication, persistence, and RPC client state.
///
/// A session the server has ended is never recovered by signing in again
/// with the saved password: the app signs out instead ([onSessionEnded]).
class OdooSessionManager {
  static OdooClient? _client;

  /// The desktop browser user agent of the hidden two-factor WebView
  /// (`TotpPage`) only. HTTP requests to Odoo send [DeviceUserAgent.value].
  static const String USER_AGENT =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36";

  static OdooSessionModel? _cachedSession;

  static OdooSessionModel? get cachedSession => _cachedSession;
  static DateTime? _lastAuthTime;

  static const int _maxRetries = 3;
  static const Duration _baseDelay = Duration(milliseconds: 500);
  static const Duration _sessionCacheValidDuration = Duration(minutes: 5);

  static Function(OdooSessionModel)? _onSessionUpdated;
  static Function()? _onSessionCleared;
  static Function(OdooSessionModel)? _onSessionRotated;

  /// Sets callback functions for session update and clear events.
  ///
  /// [onSessionRotated] gets the active session under the id Odoo rotated it
  /// to: the same account, so nothing has to reload.
  static void setSessionCallbacks({
    Function(OdooSessionModel)? onSessionUpdated,
    Function()? onSessionCleared,
    Function(OdooSessionModel)? onSessionRotated,
  }) {
    _onSessionUpdated = onSessionUpdated;
    _onSessionCleared = onSessionCleared;
    _onSessionRotated = onSessionRotated;
  }

  /// Called once the server has ended the active session, to sign the user
  /// out and show the login screen. Registered by the app at start-up.
  static Future<void> Function()? onSessionEnded;

  /// Shared in-flight check, so concurrent failures ask the server once.
  static Future<bool>? _check;

  /// Shared in-flight sign-out, so concurrent failures sign out once.
  static Future<void>? _ending;

  /// Sets the internal [OdooClient] manually (primarily for testing).
  @visibleForTesting
  static void setClient(OdooClient client) {
    _client = client;
    _lastAuthTime = DateTime.now();
  }

  /// Clears the in-memory session and client cache.
  @visibleForTesting
  static void clearCache() {
    _cachedSession = null;
    _client = null;
    _lastAuthTime = null;
    _check = null;
    _ending = null;
  }

  static bool _isRetryableError(Object e) {
    if (e is SocketException) return true;
    if (e is TimeoutException) return true;
    if (e is http.ClientException) return true;

    final errorStr = e.toString().toLowerCase();
    return errorStr.contains('connection reset') ||
        errorStr.contains('timed out') ||
        errorStr.contains('connection refused');
  }

  static bool _isAuthError(Object e) {
    final errorStr = e.toString().toLowerCase();
    return errorStr.contains('401') ||
        errorStr.contains('unauthorized') ||
        errorStr.contains('access denied') ||
        errorStr.contains('invalid session') ||
        errorStr.contains('session expired') ||
        errorStr.contains('authentication') ||
        errorStr.contains('forbidden') ||
        errorStr.contains('403');
  }

  /// Retrieves the current active session from memory or persistent storage.
  static Future<OdooSessionModel?> getCurrentSession() async {
    if (_cachedSession != null) return _cachedSession;

    try {
      final saved = await OdooSessionModel.fromPrefs();
      if (saved == null) return null;

      _cachedSession = saved;
      return saved;
    } catch (_) {
      return null;
    }
  }

  /// Checks if a session is currently considered valid based on persistent login state.
  static Future<bool> isSessionValid() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool('isLoggedIn') ?? false;
  }

  /// Performs login and saves the resulting session to persistent storage.
  static Future<bool> loginAndSaveSession({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    bool autoLoadCompanies = true,
  }) async {
    try {
      final sessionModel = await authenticate(
        serverUrl: serverUrl,
        database: database,
        username: userLogin,
        password: password,
        autoLoadCompanies: autoLoadCompanies,
      );

      if (sessionModel == null) return false;

      await sessionModel.saveToPrefs();

      _cachedSession = sessionModel;
      _lastAuthTime = DateTime.now();

      _onSessionUpdated?.call(sessionModel);

      return true;
    } catch (_) {
      rethrow;
    }
  }

  /// Initializes a session using an existing Odoo session ID.
  ///
  /// False when the server does not accept [sessionId]; throws when the
  /// server cannot be reached.
  static Future<bool> loginWithSessionId({
    required String serverUrl,
    required String database,
    required String userLogin,
    required String password,
    required String sessionId,
    Map<String, dynamic>? sessionInfo,
  }) async {
    try {
      String normalizedUrl = serverUrl.trim();
      if (!normalizedUrl.startsWith('http://') &&
          !normalizedUrl.startsWith('https://')) {
        normalizedUrl = 'https://$normalizedUrl';
      }
      if (normalizedUrl.endsWith('/')) {
        normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
      }
      if (normalizedUrl.endsWith('/odoo')) {
        normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 5);
      }

      Map<String, dynamic> info =
          sessionInfo ?? await getSessionInfo(normalizedUrl, sessionId);

      // A caller-built `sessionInfo` may lack the server version; guessing
      // one sends the wrong call shapes to the server, so ask it instead.
      if (info['server_version'] == null) {
        try {
          info = {...info, ...await getSessionInfo(normalizedUrl, sessionId)};
        } catch (_) {}
      }

      if (info['uid'] == null || info['uid'] is bool) {
        throw Exception('Failed to get valid session info');
      }

      final int userId = info['uid'];
      final String serverVersion = info['server_version']?.toString() ?? '17.0';
      final int majorVersion = parseMajorVersion(serverVersion);

      final userData = await callKwWithSession(
        url: normalizedUrl,
        sessionId: sessionId,
        payload: {
          "jsonrpc": "2.0",
          "method": "call",
          "params": {
            "model": "res.users",
            "method": "read",
            "args": [
              [userId],
              ["company_id"],
            ],
            "kwargs": {},
          },
          "id": 1,
        },
      );

      final company = _parseCompany(userData[0]['company_id']);
      int? selectedCompanyId = company?['id'];

      // session_info reports it directly on every supported version; only
      // fall back to has_group (whose call shape changed in 18) without it.
      final bool isSystem = info['is_system'] is bool
          ? info['is_system'] as bool
          : await _hasSystemGroup(
              url: normalizedUrl,
              sessionId: sessionId,
              userId: userId,
              majorVersion: majorVersion,
            );

      if (selectedCompanyId == null) {
        selectedCompanyId = info['company_id'];
      }
      // Default to just the company that's active on the server
      // (res.users.company_id) instead of every company the user happens
      // to be a member of — this matches what Odoo's own web session shows
      // by default. CompanyProvider still lets the user broaden this to
      // more companies from within the app.
      final List<int> allowedCompanyIds = [selectedCompanyId ?? 1];

      final client = OdooClient(
        normalizedUrl,
        sessionId: OdooSession(
          id: sessionId,
          userId: userId,
          partnerId: info['partner_id'] ?? 1,
          userLogin: userLogin,
          userName: info['name'] ?? userLogin,
          userLang: info['user_context']?['lang'] ?? 'en_US',
          userTz: info['user_context']?['tz'] ?? 'UTC',
          isSystem: isSystem,
          dbName: database,
          serverVersion: serverVersion,
          companyId: selectedCompanyId ?? 1,
          allowedCompanies: [],
        ),
        httpClient: ioClient,
      );

      final sessionModel = OdooSessionModel(
        sessionId: sessionId,
        userLogin: userLogin,
        password: password,
        serverUrl: normalizedUrl,
        database: database,
        userId: userId,
        userName: info['name'] ?? userLogin,
        expiresAt: DateTime.now().add(const Duration(hours: 24)),
        selectedCompanyId: selectedCompanyId,
        allowedCompanyIds: allowedCompanyIds,
        serverVersion: serverVersion,
      );

      await sessionModel.saveToPrefs();
      _cachedSession = sessionModel;
      _lastAuthTime = DateTime.now();
      _client = client;

      _onSessionUpdated?.call(sessionModel);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('isLoggedIn', true);
      await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

      return true;
    } catch (e) {
      // Unreachable says nothing about the session: the caller reports it
      // rather than asking for a new sign-in.
      if (_isUnreachable(e)) rethrow;
      return false;
    }
  }

  /// Signs in on the database [serverUrl] picks for itself (`list_db = False`
  /// with `db_name` or a single-database `dbfilter`) and returns the session
  /// Odoo's login form opened, built as [authenticate] builds one and, like
  /// it, not made current. Signing in again by name would leave a second
  /// session in Odoo's Devices list.
  ///
  /// Null when the server does not report the signed-in user. Throws as
  /// [OdooServerDatabase.signInOnServerDatabase] does.
  static Future<OdooSessionModel?> signInOnServerDatabase({
    required String serverUrl,
    required String username,
    required String password,
  }) async {
    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }
    if (normalizedUrl.endsWith('/')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
    }
    if (normalizedUrl.endsWith('/odoo')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 5);
    }

    final signedIn = await withOdooUserAgentClient(
      (client) => OdooServerDatabase.signInOnServerDatabase(
        serverUrl: normalizedUrl,
        login: username,
        password: password,
        client: client,
      ),
    );
    final info = await getSessionInfo(normalizedUrl, signedIn.sessionId);
    final userId = info['uid'];
    if (userId is! int) return null;

    int? selectedCompanyId;
    try {
      final userData = await callKwWithSession(
        url: normalizedUrl,
        sessionId: signedIn.sessionId,
        payload: {
          "jsonrpc": "2.0",
          "method": "call",
          "params": {
            "model": "res.users",
            "method": "read",
            "args": [
              [userId],
              ["company_id"],
            ],
            "kwargs": {},
          },
          "id": 1,
        },
      );
      selectedCompanyId = _parseCompany(userData[0]['company_id'])?['id'];
    } catch (_) {}
    final sessionCompany = info['company_id'];
    if (selectedCompanyId == null &&
        sessionCompany is int &&
        sessionCompany > 0) {
      selectedCompanyId = sessionCompany;
    }

    await OdooServerDatabase.rememberDatabase(normalizedUrl, signedIn.database);

    return OdooSessionModel(
      sessionId: signedIn.sessionId,
      userLogin: username,
      password: password,
      serverUrl: normalizedUrl,
      database: signedIn.database,
      userId: userId,
      userName: info['name']?.toString() ?? username,
      expiresAt: DateTime.now().add(const Duration(hours: 24)),
      selectedCompanyId: selectedCompanyId,
      allowedCompanyIds: selectedCompanyId != null ? [selectedCompanyId] : [],
      serverVersion: info['server_version']?.toString(),
    );
  }

  /// Whether [userId] is in base.group_system. `res.users.has_group` is an
  /// `@api.model` method taking just the group on Odoo 17 but a record method
  /// from 18 on, so try the shape the version calls for, then the other.
  static Future<bool> _hasSystemGroup({
    required String url,
    required String sessionId,
    required int userId,
    required int majorVersion,
  }) async {
    final recordForm = [userId, 'base.group_system'];
    final modelForm = ['base.group_system'];
    final attempts = majorVersion >= 18
        ? [recordForm, modelForm]
        : [modelForm, recordForm];

    for (final args in attempts) {
      try {
        final result = await callKwWithSession(
          url: url,
          sessionId: sessionId,
          payload: {
            "jsonrpc": "2.0",
            "method": "call",
            "params": {
              "model": "res.users",
              "method": "has_group",
              "args": args,
              "kwargs": {},
            },
            "id": 1,
          },
        );
        return result == true;
      } catch (_) {}
    }
    return false;
  }

  /// Add to every request that sends a session cookie without adopting a
  /// rotated one from the response ([_adoptRotatedSessionId]). It must not be
  /// the request that triggers Odoo 19's periodic rotation: the new id would
  /// be lost, and the old one dies two minutes later.
  static const Map<String, String> skipSessionRotationHeader = {
    'X-Odoo-Skip-Session-Rotation-Interval': '1',
  };

  /// Fetches basic session information (UID, company, context) from Odoo.
  ///
  /// Throws what [_isUnreachable] matches when the server can't tell: it
  /// cannot be reached, a proxy or Wi-Fi login page answers in its place, or
  /// Odoo reports a fault of its own. None of those ends a session. Any other
  /// exception means Odoo no longer has it: its session-expired fault, or a
  /// 404 for a database it no longer serves.
  static Future<Map<String, dynamic>> getSessionInfo(
    String url,
    String sessionId,
  ) async {
    var response = await _askForSession(url, sessionId);
    if (response.statusCode == 404) {
      // Odoo 16 and later also answer 404 while PostgreSQL is down. Asked
      // again after the health check, in case it came back in between.
      await _checkDatabaseServer(url);
      response = await _askForSession(url, sessionId);
      if (response.statusCode == 404) {
        throw Exception('Failed to get session info: 404');
      }
    }
    if (response.statusCode != 200) throw _serverFailed();

    final data = _decode(response);
    final error = data is Map ? data['error'] : null;
    if (error is Map && (error['code'] == 100 || error['code'] == 404)) {
      throw Exception(error['message'] ?? 'Session info error');
    }
    final result = data is Map ? data['result'] : null;
    if (result is! Map) throw _serverFailed();
    return Map<String, dynamic>.from(result);
  }

  static Future<http.Response> _askForSession(String url, String sessionId) =>
      ioClient.post(
        Uri.parse('$url/web/session/get_session_info'),
        headers: {
          'Content-Type': 'application/json',
          'X-Requested-With': 'XMLHttpRequest',
          'User-Agent': DeviceUserAgent.value,
          'Origin': url,
          'Cookie': 'session_id=$sessionId',
          ...skipSessionRotationHeader,
        },
        body: jsonEncode({
          "jsonrpc": "2.0",
          "method": "call",
          "params": {},
          "id": 1,
        }),
      );

  /// Throws while Odoo at [url] reports that it can't reach PostgreSQL.
  ///
  /// Odoo 15 and older have no health page (404), but they end the session
  /// themselves in that case.
  static Future<void> _checkDatabaseServer(String url) async {
    final health = await ioClient.get(
      Uri.parse('$url/web/health?db_server_status=1'),
    );
    if (health.statusCode != 200 && health.statusCode != 404) {
      throw _serverFailed();
    }
  }

  /// The JSON in [response]; a page in its place is not Odoo's answer.
  static dynamic _decode(http.Response response) {
    try {
      return jsonDecode(response.body);
    } on FormatException {
      throw _serverFailed();
    }
  }

  static http.ClientException _serverFailed() => http.ClientException(
    'Connection failed: the server may be offline or restarting.',
  );

  /// Whether the Odoo database behind [sessionId] has expired.
  ///
  /// Odoo Enterprise (17–20) reports its subscription end in `session_info`
  /// and only blocks the web client — the server keeps accepting logins and
  /// RPC calls from an expired database — so the app has to enforce it.
  static Future<bool> isDatabaseExpired(String url, String sessionId) async {
    return isSessionInfoExpired(await getSessionInfo(url, sessionId));
  }

  /// Reads the expiry out of a `session_info` result. `expiration_date` is a
  /// UTC `YYYY-MM-DD HH:MM:SS` string; it is missing or empty on Community
  /// databases, which never expire. Matches the web client's own rule: the
  /// database is blocked once the rounded number of days left reaches zero.
  @visibleForTesting
  static bool isSessionInfoExpired(Map<String, dynamic> info, {DateTime? now}) {
    final raw = info['expiration_date'];
    if (raw is! String || raw.trim().isEmpty) return false;

    final parsed = DateTime.tryParse(raw.trim());
    if (parsed == null) return false;
    final expiresAt = parsed.isUtc
        ? parsed
        : DateTime.utc(
            parsed.year,
            parsed.month,
            parsed.day,
            parsed.hour,
            parsed.minute,
            parsed.second,
          );

    final daysLeft =
        expiresAt.difference(now ?? DateTime.now().toUtc()).inSeconds /
        Duration.secondsPerDay;
    return daysLeft.round() <= 0;
  }

  /// Executes a low-level keyword-based RPC call using a specific session ID.
  static Future<dynamic> callKwWithSession({
    required String url,
    required String sessionId,
    required Map<String, dynamic> payload,
  }) async {
    final res = await ioClient.post(
      Uri.parse('$url/web/dataset/call_kw'),
      headers: {
        'Content-Type': 'application/json',
        'X-Requested-With': 'XMLHttpRequest',
        'User-Agent': DeviceUserAgent.value,
        'Origin': url,
        'Cookie': 'session_id=$sessionId',
        ...skipSessionRotationHeader,
      },
      body: jsonEncode(payload),
    );

    final data = _decode(res);

    if (data['error'] != null) {
      final error = data['error'] as Map;
      throw OdooFault('${error['message'] ?? 'RPC Error'}', error);
    }
    return normalizeOdooBinaries(data['result']);
  }

  /// Parses the major version number from an Odoo version string
  /// (`'17.0'`, `'20.0+e'`, `'saas~18.3'`), or 0 when there is none.
  static int parseMajorVersion(String version) {
    final match = RegExp(r'(\d+)').firstMatch(version);
    return match == null ? 0 : int.parse(match.group(1)!);
  }

  /// Major version of the server behind the current session, or 0 when
  /// unknown (no session yet, or the server did not report a version).
  static int get serverMajorVersion =>
      parseMajorVersion(_cachedSession?.serverVersion ?? '');

  static Map<String, dynamic>? _parseCompany(dynamic value) {
    if (value == null) return null;
    if (value is List && value.length >= 2) {
      return {'id': value[0], 'name': value[1]};
    }
    if (value is Map) {
      return {
        'id': value['id'],
        'name': value['display_name'] ?? value['name'],
      };
    }
    return null;
  }

  /// Authenticates with Odoo using username/password and returns a session model.
  static Future<OdooSessionModel?> authenticate({
    required String serverUrl,
    required String database,
    required String username,
    required String password,
    bool autoLoadCompanies = true,
  }) async {
    if (serverUrl.isEmpty || database.isEmpty || username.isEmpty) {
      throw Exception('Invalid login parameters');
    }

    String normalizedUrl = serverUrl.trim();
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      normalizedUrl = 'https://$normalizedUrl';
    }
    if (normalizedUrl.endsWith('/')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 1);
    }
    if (normalizedUrl.endsWith('/odoo')) {
      normalizedUrl = normalizedUrl.substring(0, normalizedUrl.length - 5);
    }

    final client = OdooClient(normalizedUrl, httpClient: OdooUserAgentClient());

    for (int attempt = 1; attempt <= _maxRetries; attempt++) {
      try {
        OdooSession? odooSession;
        try {
          odooSession = await client.authenticate(database, username, password);
        } catch (e) {
          if (e.toString().contains(
            "type 'Null' is not a subtype of type 'Map<String, dynamic>'",
          )) {
            try {
              final uri = Uri.parse('$normalizedUrl/web/session/authenticate');
              final response = await http.post(
                uri,
                headers: {
                  'Content-Type': 'application/json',
                  'User-Agent': DeviceUserAgent.value,
                },
                body: jsonEncode({
                  'jsonrpc': '2.0',
                  'method': 'call',
                  'params': {
                    'db': database,
                    'login': username,
                    'password': password,
                  },
                  'id': DateTime.now().millisecondsSinceEpoch,
                }),
              );

              if (response.statusCode == 200) {
                final authBody = jsonDecode(response.body);
                final result = authBody['result'];
                final error = authBody['error'];

                if (error != null) {
                  throw Exception(error['message'] ?? 'Authentication error');
                }

                if (result != null) {
                  var uid = result['uid'];
                  if (uid is bool) uid = null;

                  String? sessionId;
                  if (result['session_id'] != null) {
                    sessionId = result['session_id'];
                  } else if (response.headers['set-cookie'] != null) {
                    final cookies = response.headers['set-cookie']!;
                    final sessionMatch = RegExp(
                      r'session_id=([^;]+)',
                    ).firstMatch(cookies);
                    sessionId = sessionMatch?.group(1);
                  }

                  if (sessionId != null) {
                    if (uid == null) {
                      throw Exception('two factor authentication required');
                    }
                    odooSession = OdooSession(
                      id: sessionId,
                      userId: uid,
                      partnerId: result['partner_id'] ?? 0,
                      userLogin: result['username'] ?? username,
                      userName: result['name'] ?? '',
                      userLang: result['user_context']?['lang'] ?? 'en_US',
                      userTz: result['user_context']?['tz'] ?? 'UTC',
                      isSystem: result['is_system'] ?? false,
                      dbName: result['db'] ?? database,
                      serverVersion: result['server_version'] ?? '',
                      companyId: result['company_id'] ?? 0,
                      allowedCompanies: [],
                    );

                    try {
                      (client as dynamic).sessionId = odooSession;
                    } catch (_) {}
                  } else {
                    throw Exception('No session_id found in auth response');
                  }
                } else {
                  throw Exception('Authentication returned null result');
                }
              }
            } catch (_) {
              rethrow;
            }
          }

          if (odooSession == null) rethrow;
        }

        int? selectedCompanyId;
        List<int> allowedCompanyIds = [];

        if (autoLoadCompanies) {
          try {
            final userInfo = await _fetchUserCompanies(
              client,
              odooSession.userId,
            );

            selectedCompanyId =
                userInfo['company_id'] ??
                (odooSession.companyId > 0 ? odooSession.companyId : null);
            // Default to just the company that's active on the server
            // (res.users.company_id) instead of every company the user
            // happens to be a member of — this matches what Odoo's own web
            // session shows by default. CompanyProvider still lets the user
            // broaden this to more companies from within the app.
            allowedCompanyIds = selectedCompanyId != null
                ? [selectedCompanyId]
                : [];
          } catch (_) {}
        }

        final sessionData = OdooSessionModel(
          sessionId: odooSession.id,
          userLogin: username,
          password: password,
          serverUrl: normalizedUrl,
          database: database,
          userId: odooSession.userId,
          userName: odooSession.userName,
          expiresAt: DateTime.now().add(const Duration(hours: 24)),
          selectedCompanyId: selectedCompanyId,
          allowedCompanyIds: allowedCompanyIds,
          serverVersion: odooSession.serverVersion,
        );

        _client = client;
        await OdooServerDatabase.rememberDatabase(normalizedUrl, database);

        return sessionData;
      } catch (e) {
        if (e is FormatException && e.toString().contains('<html>')) {
          throw Exception(
            'Server returned HTML instead of JSON. Please check server URL.',
          );
        }

        if (e.toString().toLowerCase().contains('access denied') ||
            e.toString().toLowerCase().contains('wrong login/password') ||
            e.toString().toLowerCase().contains('invalid database')) {
          rethrow;
        }

        if (attempt < _maxRetries && _isRetryableError(e)) {
          final delay = _baseDelay * attempt;
          await Future.delayed(delay);
          continue;
        }

        rethrow;
      }
    }
    return null;
  }

  static Future<Map<String, dynamic>> _fetchUserCompanies(
    OdooClient client,
    int userId,
  ) async {
    try {
      // Through the client just authenticated: during an account switch the
      // "current" session is still the previous account, on another server.
      final result = await client.callKw({
        'model': 'res.users',
        'method': 'read',
        'args': [
          [userId],
          ['company_id', 'company_ids'],
        ],
        'kwargs': {},
      });

      if (result is List && result.isNotEmpty) {
        final userData = result[0];

        int? companyId;
        if (userData['company_id'] is int) {
          companyId = userData['company_id'];
        } else if (userData['company_id'] is List &&
            userData['company_id'].isNotEmpty) {
          companyId = userData['company_id'][0];
        }

        List<int> companyIds = [];
        if (userData['company_ids'] is List) {
          companyIds = (userData['company_ids'] as List)
              .map((e) => e is int ? e : null)
              .whereType<int>()
              .toList();
        }

        return {'company_id': companyId, 'company_ids': companyIds};
      }

      return {};
    } catch (_) {
      return {};
    }
  }

  /// Checks the current session with the server and rebuilds the client.
  ///
  /// Never signs in again with the saved password: a session the server has
  /// ended (Odoo's Preferences → Devices → Log out, a password change,
  /// `db_name` moving to another database) signs the user out instead
  /// ([onSessionEnded]). False when the session is gone or the server cannot
  /// be reached.
  static Future<bool> refreshSession() async {
    final session = await getCurrentSession();
    if (session == null) return false;
    try {
      if (!await _checkSessionOnce(session)) {
        await _endSession(session);
        return false;
      }
    } catch (_) {
      return false;
    }
    _client = _clientFor(session);
    _lastAuthTime = DateTime.now();
    return true;
  }

  /// An [OdooClient] carrying [session]'s cookie.
  static OdooClient _clientFor(OdooSessionModel session) => OdooClient(
    session.serverUrl,
    sessionId: session.odooSession,
    httpClient: ioClient,
  );

  /// Returns an [OdooClient], ensuring the session is refreshed if expired.
  static Future<OdooClient> getClientEnsured() async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No Odoo session available. Please login.');
    }

    if (session.isExpired) {
      final refreshed = await refreshSession();
      if (!refreshed) {
        if (_client == null) {
          _client = OdooClient(session.serverUrl, httpClient: ioClient);
        }
        return _client!;
      }
    }

    if (_client != null &&
        _lastAuthTime != null &&
        DateTime.now().difference(_lastAuthTime!) <
            _sessionCacheValidDuration) {
      return _client!;
    }

    // Bound to the saved session's cookie. `odoo_rpc` has no setter for it,
    // so it goes in through the constructor; a password sign-in here would
    // open a new session in Odoo every few minutes.
    final client = _clientFor(session);
    _client = client;
    _lastAuthTime = DateTime.now();
    return client;
  }

  /// Returns an [OdooClient] or `null` if the session is invalid.
  static Future<OdooClient?> getClient() async {
    try {
      return await getClientEnsured();
    } catch (_) {
      return null;
    }
  }

  /// Executes a keyword-based RPC call with the current company context.
  static Future<dynamic> callKwWithCompany(Map<String, dynamic> payload) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No Odoo session available. Please login.');
    }

    final kwargs = Map<String, dynamic>.from(payload['kwargs'] ?? {});
    final context = Map<String, dynamic>.from(kwargs['context'] ?? {});

    if (session.allowedCompanyIds.isNotEmpty) {
      context['allowed_company_ids'] = session.allowedCompanyIds;
    }

    if (session.selectedCompanyId != null && session.selectedCompanyId != 0) {
      context['company_id'] = session.selectedCompanyId;
    }

    context['db'] = session.database;

    kwargs['context'] = context;
    final newPayload = Map<String, dynamic>.from(payload);
    newPayload['kwargs'] = kwargs;

    return _callKw(newPayload, detailedErrors: true);
  }

  /// Executes a keyword-based RPC call without adding company context.
  static Future<dynamic> callKwWithoutCompany(Map<String, dynamic> payload) =>
      _callKw(payload);

  /// Executes a keyword-based RPC call without company context.
  static Future<dynamic> safeCallKwWithoutCompany(
    Map<String, dynamic> payload,
  ) => _callKw(payload);

  /// Runs `call_kw` with the active session.
  ///
  /// A reply that looks like a dead session is settled by asking the server
  /// ([_sessionStillValid]) rather than by signing in again with the saved
  /// password. A session the user or the server ended has to stay ended, as
  /// it does in the browser:
  /// - the session is gone: the app signs out and opens login
  ///   ([onSessionEnded]), and the call throws [SessionEndedException];
  /// - the server cannot be reached: that error is thrown, and the user stays
  ///   signed in;
  /// - the session holds: the call is retried once, and a second failure is
  ///   an ordinary error.
  static Future<dynamic> _callKw(
    Map<String, dynamic> params, {
    bool detailedErrors = false,
  }) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No Odoo session available. Please login.');
    }
    try {
      return await _sendCallKw(session, params, detailedErrors);
    } on _DeadSessionReply catch (e) {
      if (session.sessionId.isEmpty) throw e.error;
    }
    if (!await _checkSessionOnce(session)) {
      await _endSession(session);
      throw SessionEndedException();
    }
    try {
      return await _sendCallKw(
        await getCurrentSession() ?? session,
        params,
        detailedErrors,
      );
    } on _DeadSessionReply catch (e) {
      throw e.error;
    }
  }

  /// One `call_kw` request under [session]'s cookie. Throws
  /// [_DeadSessionReply] for an answer a dead session gets: Odoo's
  /// session-expired fault, an HTML page where JSON was due (its login page,
  /// or a 404 once `db_name` has moved the server to another database), or a
  /// 401/403.
  static Future<dynamic> _sendCallKw(
    OdooSessionModel session,
    Map<String, dynamic> params,
    bool detailedErrors,
  ) async {
    final response = await ioClient
        .post(
          Uri.parse('${session.serverUrl}/web/dataset/call_kw'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            'X-Requested-With': 'XMLHttpRequest',
            'User-Agent': DeviceUserAgent.value,
            'Origin': session.serverUrl,
            'Referer': '${session.serverUrl}/web',
            'Cookie': 'session_id=${session.sessionId}',
            'X-Openerp-Session-Id': session.sessionId,
          },
          body: jsonEncode({
            'jsonrpc': '2.0',
            'method': 'call',
            'params': params,
            'id': DateTime.now().millisecondsSinceEpoch,
          }),
        )
        .timeout(const Duration(seconds: 30));

    if (response.statusCode != 200) {
      final error = Exception(
        'RPC HTTP ${response.statusCode}: ${response.body}',
      );
      if (const {401, 403, 404}.contains(response.statusCode)) {
        throw _DeadSessionReply(error);
      }
      throw error;
    }
    final dynamic data;
    try {
      data = jsonDecode(response.body);
    } on FormatException catch (e) {
      throw _DeadSessionReply(e);
    }
    final error = data['error'];
    if (error != null) {
      final message = error['message']?.toString() ?? 'RPC Error';
      var shown = message;
      if (detailedErrors &&
          error['data'] != null &&
          error['data']['message'] != null) {
        shown = '${error['data']['message']}';
      }
      if (error['code'] == 100 ||
          message.toLowerCase().contains('session expired')) {
        throw _DeadSessionReply(Exception(shown));
      }
      await _adoptRotatedSessionId(session, response);
      throw OdooFault(shown, error);
    }
    await _adoptRotatedSessionId(session, response);
    return normalizeOdooBinaries(data['result']);
  }

  /// Asks the server whether the active session still holds, and signs out
  /// if it does not.
  ///
  /// For moments with no call to fail, such as the app coming back to the
  /// foreground after the user logged the device out in Odoo. An unreachable
  /// server, or no one signed in, changes nothing.
  static Future<void> verifySession() async {
    try {
      final session = await getCurrentSession();
      if (session == null || session.sessionId.isEmpty) return;
      if (!await _checkSessionOnce(session)) await _endSession(session);
    } catch (_) {
      // Unreachable is not ended; the next call will tell.
    }
  }

  static Future<bool> _checkSessionOnce(OdooSessionModel session) =>
      _check ??= _sessionStillValid(session).whenComplete(() => _check = null);

  /// Asks Odoo who [session]'s id belongs to.
  ///
  /// Throws when that can't be told (see [getSessionInfo]); only Odoo saying
  /// that the session is not the signed-in user's means it is gone.
  static Future<bool> _sessionStillValid(OdooSessionModel session) async {
    try {
      final info = await getSessionInfo(session.serverUrl, session.sessionId);
      final uid = info['uid'];
      return uid is int && uid > 0 && uid == session.userId;
    } catch (e) {
      if (_isUnreachable(e)) rethrow;
      return false;
    }
  }

  static bool _isUnreachable(Object e) =>
      e is IOException || e is TimeoutException || e is http.ClientException;

  /// Signs out of [session], once however many calls found it ended.
  static Future<void> _endSession(OdooSessionModel session) =>
      _ending ??= Future(() async {
        // A late failure, after the sign-out or from an account already
        // switched away from, ends nothing.
        final current = await getCurrentSession();
        if (current == null || current.sessionId != session.sessionId) return;
        await onSessionEnded?.call();
      }).whenComplete(() => _ending = null);

  /// Stores the id Odoo rotated [session] to, as [response]'s cookie names it.
  ///
  /// Odoo 19 and 20 rotate the id every three hours and delete the old one
  /// two minutes later, so the next launch and the logout have to use the new
  /// one. Kept only while [session] is still the active one.
  static Future<void> _adoptRotatedSessionId(
    OdooSessionModel session,
    http.Response response,
  ) async {
    final cookie = response.headers['set-cookie'];
    if (cookie == null) return;
    final id = RegExp(r'session_id=([^;,\s]+)').firstMatch(cookie)?.group(1);
    if (id == null || id == session.sessionId) return;
    final current = _cachedSession;
    if (current == null ||
        current.sessionId != session.sessionId ||
        current.serverUrl != session.serverUrl ||
        current.database != session.database) {
      return;
    }
    final rotated = current.copyWith(sessionId: id);
    _cachedSession = rotated;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('sessionId', id);
    _onSessionRotated?.call(rotated);
  }

  /// Ends [sessionId] on the server at [url]. Best effort: the local sign-out
  /// is what signs the user out, so this never throws.
  static Future<void> endServerSession({
    required String url,
    required String sessionId,
  }) async {
    if (url.isEmpty || sessionId.isEmpty) return;
    try {
      await ioClient
          .post(
            Uri.parse('$url/web/session/destroy'),
            headers: {
              'Content-Type': 'application/json',
              'X-Requested-With': 'XMLHttpRequest',
              'User-Agent': DeviceUserAgent.value,
              'Origin': url,
              'Cookie': 'session_id=$sessionId',
            },
            body: jsonEncode({
              'jsonrpc': '2.0',
              'method': 'call',
              'params': {},
              'id': 1,
            }),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  /// Updates the selected company and allowed company list in the current session.
  static Future<void> updateCompanySelection({
    required int companyId,
    required List<int> allowedCompanyIds,
  }) async {
    final session = await getCurrentSession();
    if (session == null) return;

    final updatedSession = session.copyWith(
      selectedCompanyId: companyId,
      allowedCompanyIds: allowedCompanyIds,
    );

    await updatedSession.saveToPrefs();
    _cachedSession = updatedSession;
    _onSessionUpdated?.call(updatedSession);
  }

  /// Restores a session for a specific company by updating the local state.
  static Future<bool> restoreSession({required int companyId}) async {
    final session = await getCurrentSession();
    if (session == null) return false;

    await refreshSession();
    return true;
  }

  /// Logs out the user and clears all local session data.
  static Future<void> logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('isLoggedIn');
    await prefs.remove('sessionId');
    await prefs.remove('userLogin');
    await prefs.remove('password');
    await prefs.remove('serverUrl');
    await prefs.remove('database');
    await prefs.remove('userId');
    await prefs.remove('selectedCompanyId');
    await prefs.remove('allowedCompanyIds');

    _cachedSession = null;
    _client = null;
    _onSessionCleared?.call();
  }

  /// Updates the cached session model and persists it to storage.
  static Future<void> updateSession(OdooSessionModel sessionModel) async {
    await sessionModel.saveToPrefs();
    _cachedSession = sessionModel;

    _client = null;
    _lastAuthTime = null;
    _onSessionUpdated?.call(sessionModel);
  }

  /// Makes an authenticated HTTP request to an Odoo endpoint with retries.
  static Future<http.Response> makeAuthenticatedRequest(
    String url, {
    Map<String, String>? headers,
    Object? body,
    Duration? timeout,
    int maxRetries = 3,
  }) async {
    final session = await getCurrentSession();
    if (session == null) {
      throw StateError('No active session');
    }

    await getClientEnsured();

    final uri = Uri.parse(url);
    final requestHeaders = {
      'Cookie': 'session_id=${session.sessionId}',
      ...skipSessionRotationHeader,
      ...?headers,
    };

    Exception? lastError;

    for (int attempt = 1; attempt <= maxRetries; attempt++) {
      try {
        final client = OdooUserAgentClient();
        try {
          final response = await client
              .get(uri, headers: requestHeaders)
              .timeout(timeout ?? const Duration(seconds: 30));

          return response;
        } finally {
          client.close();
        }
      } catch (e) {
        lastError = e is Exception ? e : Exception(e.toString());
        if (attempt < maxRetries && _isRetryableError(e)) {
          await Future.delayed(_baseDelay * attempt);
          continue;
        }
        rethrow;
      }
    }

    throw lastError ?? Exception('Request failed');
  }

  static OdooClient? get client => _client;
}

/// A `call_kw` answer that looks like a dead session; [error] is what the call
/// throws if the session turns out to hold.
class _DeadSessionReply implements Exception {
  _DeadSessionReply(this.error);

  final Object error;
}
