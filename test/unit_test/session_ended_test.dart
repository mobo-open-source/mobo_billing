import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobo_billing/services/odoo_session_manager.dart';
import 'package:mobo_billing/services/self_signed.dart';
import 'package:mobo_billing/services/session_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A session Odoo has ended must stay ended in the app.
///
/// Odoo's Preferences → Devices → Log out deletes the device's session, and a
/// new `db_name` makes the server drop sessions of the old database. The app
/// used to answer the resulting failure by signing in again with the saved
/// password, so the browser was logged out and the app carried on.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const url = 'http://odoo.test';
  late _Server server;
  late int endedCalls;

  setUp(() async {
    // A password is saved, so a quiet re-login would be possible. It must not
    // happen.
    SharedPreferences.setMockInitialValues({
      'isLoggedIn': true,
      'sessionId': 'old-sid',
      'userLogin': 'billing@example.com',
      'password': 'secret',
      'serverUrl': url,
      'database': 'demo',
      'userId': 2,
    });
    OdooSessionManager.clearCache();
    server = _Server();
    ioClient = MockClient(server.handle);
    endedCalls = 0;
    // As the app does: the sign-out clears the session.
    OdooSessionManager.onSessionEnded = () async {
      endedCalls++;
      await OdooSessionManager.logout();
    };
  });

  tearDown(() {
    OdooSessionManager.onSessionEnded = null;
  });

  Future<String?> prefsSessionId() async =>
      (await SharedPreferences.getInstance()).getString('sessionId');

  Future<dynamic> readUser() => OdooSessionManager.callKwWithCompany({
    'model': 'res.users',
    'method': 'read',
    'args': [
      [2],
      ['id'],
    ],
    'kwargs': {},
  });

  group('a call on a session the server ended', () {
    test('signs out, and never signs in again by password', () async {
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.sessionExpired;

      await expectLater(readUser(), throwsA(isA<SessionEndedException>()));

      expect(endedCalls, 1);
      expect(server.paths, isNot(contains('/web/session/authenticate')));
      expect(
        SessionEndedException().toString(),
        'Your session has expired. Please sign in again.',
      );
    });

    test(
      'a 404 page once db_name moved the server is an ended session',
      () async {
        server.callKw = _Answer.notFoundPage;
        server.sessionInfo = _Answer.notFoundPage;

        await expectLater(readUser(), throwsA(isA<SessionEndedException>()));
        expect(endedCalls, 1);
      },
    );

    test('concurrent failures ask the server once and sign out once', () async {
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.sessionExpired;

      await Future.wait([
        for (var i = 0; i < 3; i++)
          expectLater(readUser(), throwsA(isA<SessionEndedException>())),
      ]);
      expect(endedCalls, 1);
      expect(
        server.paths.where((p) => p == '/web/session/get_session_info'),
        hasLength(1),
      );
    });

    test('a rotated id is not taken from a dead session\'s answer', () async {
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.sessionExpired;
      // Not signed out here, so what is stored can be read afterwards.
      OdooSessionManager.onSessionEnded = null;

      await expectLater(readUser(), throwsA(isA<SessionEndedException>()));
      expect(await prefsSessionId(), 'old-sid');
    });

    test('the session check on refresh signs out too', () async {
      server.sessionInfo = _Answer.sessionExpired;

      expect(await OdooSessionManager.refreshSession(), isFalse);
      expect(endedCalls, 1);
      expect(server.paths, isNot(contains('/web/session/authenticate')));
    });
  });

  group('a call that only looked like an ended session', () {
    test('retries once when the session still holds', () async {
      server.callKw = _Answer.htmlOnce;

      expect(await readUser(), [
        {'id': 2},
      ]);
      expect(endedCalls, 0);
    });

    test('an unreachable server keeps the session', () async {
      server.callKw = _Answer.sessionExpired;
      server.sessionInfo = _Answer.unreachable;

      await expectLater(readUser(), throwsA(isA<SocketException>()));
      expect(endedCalls, 0);
      expect(await OdooSessionManager.getCurrentSession(), isNotNull);
    });

    test('an ordinary server error is not a session problem', () async {
      server.callKw = _Answer.serverError;

      await expectLater(readUser(), throwsA(isA<Exception>()));
      expect(server.paths, isNot(contains('/web/session/get_session_info')));
      expect(endedCalls, 0);
    });
  });

  group('verifySession, for the app coming back to the foreground', () {
    test('signs out when the session was ended', () async {
      server.sessionInfo = _Answer.sessionExpired;

      await OdooSessionManager.verifySession();
      expect(endedCalls, 1);
    });

    test('does nothing while the session holds', () async {
      await OdooSessionManager.verifySession();
      expect(endedCalls, 0);
    });

    test('does nothing when the server cannot be reached', () async {
      server.sessionInfo = _Answer.unreachable;

      await OdooSessionManager.verifySession();
      expect(endedCalls, 0);
    });

    test('does nothing when no one is signed in', () async {
      SharedPreferences.setMockInitialValues({});
      OdooSessionManager.clearCache();

      await OdooSessionManager.verifySession();
      expect(server.paths, isEmpty);
      expect(endedCalls, 0);
    });
  });

  group('switching to a saved account', () {
    test('whose session the server ended fails, without a password', () async {
      server.sessionInfo = _Answer.sessionExpired;

      final switched = await OdooSessionManager.loginWithSessionId(
        serverUrl: url,
        database: 'other',
        userLogin: 'billing@example.com',
        password: 'secret',
        sessionId: 'other-sid',
      );

      expect(switched, isFalse);
      expect(server.paths, isNot(contains('/web/session/authenticate')));
      expect(
        (await OdooSessionManager.getCurrentSession())?.sessionId,
        'old-sid',
      );
      expect(endedCalls, 0);
    });

    test('on an unreachable server reports the network error', () async {
      server.sessionInfo = _Answer.unreachable;

      await expectLater(
        OdooSessionManager.loginWithSessionId(
          serverUrl: url,
          database: 'other',
          userLogin: 'billing@example.com',
          password: 'secret',
          sessionId: 'other-sid',
        ),
        throwsA(isA<SocketException>()),
      );
    });
  });

  group('logout ends the sessions in Odoo', () {
    late SessionService service;

    setUp(() async {
      service = SessionService.instance;
      // Let its start-up finish before the test changes what it reads.
      await pumpEventQueue();
      server.paths.clear();
      final active = (await OdooSessionManager.getCurrentSession())!;
      await service.storeAccount(active, null, 'avatar');
      await service.storeAccount(
        active.copyWith(database: 'other', sessionId: 'other-sid'),
        null,
        'avatar',
      );
    });

    test('the active one under the id Odoo rotated it to, and the saved '
        'accounts the Logout button forgets', () async {
      server.setCookie = 'session_id=new-sid; HttpOnly; Path=/';
      await readUser();
      server.setCookie = null;
      expect(
        (await OdooSessionManager.getCurrentSession())!.sessionId,
        'new-sid',
      );

      await service.logout();
      await pumpEventQueue();

      expect(
        server.destroyed,
        unorderedEquals(['session_id=new-sid', 'session_id=other-sid']),
      );
      expect(service.storedAccounts, isEmpty);
    });

    test('not when the server already ended the active one', () async {
      await service.logout(endedByServer: true);
      await pumpEventQueue();

      expect(server.destroyed, isEmpty);
      expect(await OdooSessionManager.getCurrentSession(), isNull);
      expect(service.storedAccounts.map((a) => a['database']), ['other']);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('isLoggedIn'), isNull);
    });
  });
}

enum _Answer {
  ok,
  sessionExpired,
  notFoundPage,
  htmlOnce,
  serverError,
  unreachable,
}

class _Server {
  _Answer callKw = _Answer.ok;
  _Answer sessionInfo = _Answer.ok;

  /// `Set-Cookie` header to attach to `call_kw` answers.
  String? setCookie;

  final paths = <String>[];

  /// `Cookie` header of every `/web/session/destroy` request.
  final destroyed = <String?>[];

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    paths.add(path);
    if (path == '/web/session/destroy') {
      destroyed.add(request.headers['Cookie']);
      return _json({'result': null});
    }
    if (path == '/web/session/get_session_info') {
      return _answer(sessionInfo, {
        'uid': 2,
        'db': 'demo',
        'name': 'Billing User',
        'server_version': '19.0',
        'is_system': false,
      });
    }
    if (path.startsWith('/web/dataset/call_kw')) {
      final answer = callKw;
      if (answer == _Answer.htmlOnce) callKw = _Answer.ok;
      return _answer(answer, [
        {'id': 2},
      ], setCookie: setCookie);
    }
    return http.Response('not found', 404);
  }

  Future<http.Response> _answer(
    _Answer answer,
    Object result, {
    String? setCookie,
  }) async {
    switch (answer) {
      case _Answer.ok:
        return _json({'result': result}, setCookie: setCookie);
      case _Answer.sessionExpired:
        return _json({
          'error': {'code': 100, 'message': 'Odoo Session Expired'},
        }, setCookie: 'session_id=anonymous-sid; HttpOnly; Path=/');
      case _Answer.notFoundPage:
        return http.Response(
          '<html><body>404 Not Found</body></html>',
          404,
          headers: {'content-type': 'text/html'},
        );
      case _Answer.htmlOnce:
        return http.Response(
          '<html><body>Login</body></html>',
          200,
          headers: {'content-type': 'text/html'},
        );
      case _Answer.serverError:
        return _json({
          'error': {
            'code': 200,
            'message': 'Odoo Server Error',
            'data': {'message': 'You can only enter positive quantities.'},
          },
        });
      case _Answer.unreachable:
        throw const SocketException('Connection refused');
    }
  }

  http.Response _json(Map<String, dynamic> body, {String? setCookie}) =>
      http.Response(
        jsonEncode({'jsonrpc': '2.0', 'id': 1, ...body}),
        200,
        headers: {'content-type': 'application/json', 'set-cookie': ?setCookie},
      );
}
