import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobo_billing/providers/auth_provider.dart';
import 'package:mobo_billing/services/device_user_agent.dart';
import 'package:mobo_billing/services/odoo_server_database.dart';
import 'package:mobo_billing/services/odoo_session_manager.dart';
import 'package:mobo_billing/services/self_signed.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../mocks/mock_services.dart';

/// A server that hides its database list but picks a database itself
/// (`db_name`, single-database `dbfilter`) is signed into once: the session
/// Odoo's login form opens is the app's sign-in. A second sign-in by name
/// would show the phone twice in Odoo's Devices list.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const url = 'https://erp.example.com';
  late _Server server;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    OdooSessionManager.clearCache();
    server = _Server();
    ioClient = MockClient(server.handle);
  });

  /// Runs [body] with every `http.Client()` it opens answered by [server].
  Future<T> onServer<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => MockClient(server.handle));

  int loginPosts() => server.requests
      .where((r) => r.method == 'POST' && r.url.path == '/web/login')
      .length;

  group('login on a server that picks its own database', () {
    test(
      'signs in once, through the login form, and keeps that session',
      () async {
        final provider = AuthProvider(
          apiService: MockOdooApiService(),
          sessionService: MockSessionService(),
        );

        final database = await onServer(
          () =>
              provider.loginOnServerDatabase(url, 'billing@example.com', 'pw'),
        );

        expect(database, 'picked');
        expect(loginPosts(), 1);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
        expect(server.paths, isNot(contains('/web/session/destroy')));

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('sessionId'), 'form-sid');
        expect(prefs.getString('database'), 'picked');
        final session = await OdooSessionManager.getCurrentSession();
        expect(session?.sessionId, 'form-sid');
        expect(session?.database, 'picked');
        expect(provider.user?.sessionId, 'form-sid');
        expect(provider.user?.database, 'picked');
        expect(await OdooServerDatabase.rememberedDatabase(url), 'picked');

        final sessionInfo = server.requests.firstWhere(
          (r) => r.url.path == '/web/session/get_session_info',
        );
        expect(sessionInfo.headers['Cookie'], 'session_id=form-sid');
        final post = server.requests.firstWhere((r) => r.method == 'POST');
        expect(post.headers['User-Agent'], DeviceUserAgent.value);
      },
    );

    test("shows Odoo's refusal and keeps no session", () async {
      server.refuse = true;
      final provider = AuthProvider(
        apiService: MockOdooApiService(),
        sessionService: MockSessionService(),
      );

      await expectLater(
        onServer(() => provider.loginOnServerDatabase(url, 'x', 'bad')),
        throwsA(
          isA<ServerDatabaseSignInException>().having(
            (e) => e.message,
            'message',
            'Incorrect email or password. Please check your login '
                'credentials.',
          ),
        ),
      );

      expect(provider.isAuthenticated, isFalse);
      expect(await OdooSessionManager.getCurrentSession(), isNull);
      expect(server.paths, isNot(contains('/web/session/authenticate')));
    });

    test(
      'asks for the two-factor code on the half-signed-in session',
      () async {
        server.twoFactor = true;
        final provider = AuthProvider(
          apiService: MockOdooApiService(),
          sessionService: MockSessionService(),
        );

        await expectLater(
          onServer(() => provider.loginOnServerDatabase(url, 'x', 'pw')),
          throwsA(
            isA<ServerDatabaseTwoFactorRequired>().having(
              (e) => e.sessionId,
              'sessionId',
              'form-sid',
            ),
          ),
        );

        expect(await OdooSessionManager.getCurrentSession(), isNull);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
      },
    );
  });

  group('adding an account on a server that picks its own database', () {
    test(
      'keeps the login-form session and leaves the current account',
      () async {
        SharedPreferences.setMockInitialValues({
          'isLoggedIn': true,
          'sessionId': 'current-sid',
          'userLogin': 'current@example.com',
          'password': 'secret',
          'serverUrl': 'https://other.example.com',
          'database': 'other',
          'userId': 7,
        });

        final added = await onServer(
          () => OdooSessionManager.signInOnServerDatabase(
            serverUrl: url,
            username: 'billing@example.com',
            password: 'pw',
          ),
        );

        expect(added?.sessionId, 'form-sid');
        expect(added?.database, 'picked');
        expect(added?.serverUrl, url);
        expect(added?.userId, 2);
        expect(added?.userName, 'Billing User');
        expect(added?.password, 'pw');
        expect(added?.selectedCompanyId, 1);
        expect(added?.allowedCompanyIds, [1]);
        expect(added?.serverVersion, '19.0');

        expect(loginPosts(), 1);
        expect(server.paths, isNot(contains('/web/session/authenticate')));
        expect(server.paths, isNot(contains('/web/session/destroy')));
        expect(await OdooServerDatabase.rememberedDatabase(url), 'picked');

        final current = await OdooSessionManager.getCurrentSession();
        expect(current?.sessionId, 'current-sid');
      },
    );
  });
}

/// Odoo's answers to a login-form sign-in on its own database.
class _Server {
  bool refuse = false;
  bool twoFactor = false;

  final requests = <http.Request>[];

  List<String> get paths => requests.map((r) => r.url.path).toList();

  Future<http.Response> handle(http.Request request) async {
    requests.add(request);
    final path = request.url.path;
    if (path == '/web/login' && request.method == 'GET') {
      return http.Response(
        '<form><input type="hidden" name="csrf_token" value="tok"/></form>',
        200,
        headers: {'set-cookie': 'session_id=page-sid; HttpOnly; Path=/'},
      );
    }
    if (path == '/web/login') {
      if (refuse) {
        return http.Response(
          '<p class="alert alert-danger">Wrong login/password</p>',
          200,
        );
      }
      return http.Response(
        '',
        303,
        headers: {
          'location': twoFactor ? '/web/login/totp' : '/odoo',
          'set-cookie': 'session_id=form-sid; HttpOnly; Path=/',
        },
      );
    }
    if (path == '/web/session/get_session_info') {
      return _json({
        'uid': 2,
        'db': 'picked',
        'name': 'Billing User',
        'partner_id': 3,
        'server_version': '19.0',
        'is_system': false,
        'user_context': {'lang': 'en_US', 'tz': 'UTC'},
      });
    }
    if (path.startsWith('/web/dataset/call_kw')) {
      return _json([
        {
          'id': 2,
          'company_id': [1, 'My Company'],
        },
      ]);
    }
    if (path == '/web/session/authenticate' || path == '/web/session/destroy') {
      return _json(null);
    }
    return http.Response('not found', 404);
  }

  http.Response _json(Object? result) => http.Response(
    jsonEncode({'jsonrpc': '2.0', 'id': 1, 'result': result}),
    200,
    headers: {'content-type': 'application/json'},
  );
}
