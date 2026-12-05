// Time spent waiting for a person to answer a sign-in question (a password,
// a keyboard-interactive code), possibly on another device (spawn.session,
// design §7.7a), does not count against the SSH sign-in time limits: neither
// dartssh2's `authTimeout` (20 s) nor SshService's own limit (35 s). The time
// the server takes still does. A server that ends the sign-in while the
// question is open is reported as such, not as a network problem.
//
// Driven in fake time against an in-memory SSH server (support/
// fake_ssh_server.dart) with the real dartssh2 client.
import 'dart:async';

import 'package:aterm_client/domain/models.dart';
import 'package:aterm_client/ssh/ssh_service.dart';
import 'package:dartssh2/dartssh2.dart';
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_ssh_server.dart';
import 'support/l10n_fixture.dart';

const _limit = Duration(seconds: 20);
final _passwordPrompt = [SSHUserInfoPrompt('Password: ', false)];

SSHClient _client(
  FakeSshServer server, {
  SSHUserInfoRequestHandler? onUserInfoRequest,
  SSHPasswordRequestHandler? onPasswordRequest,
}) => SSHClient(
  server.clientSocket,
  username: 'alice',
  onVerifyHostKey: (_, _) => true,
  onUserInfoRequest: onUserInfoRequest,
  onPasswordRequest: onPasswordRequest,
  keepAliveInterval: null,
  authTimeout: _limit,
);

/// How [future] settled, without leaving its error unhandled.
class _Outcome<T> {
  _Outcome(Future<T> future) {
    future.then<void>(
      (value) {
        done = true;
        this.value = value;
      },
      onError: (Object e) => error = e,
    );
  }

  bool done = false;
  T? value;
  Object? error;

  bool get settled => done || error != null;
}

Matcher _timedOut() => isA<SSHAuthAbortError>().having(
  (e) => e.message,
  'message',
  'Authentication timed out',
);

void main() {
  useAppLocaleFixture('en');

  group('dartssh2 SSHClient.authTimeout', () {
    test('a keyboard-interactive question answered after a minute still '
        'signs in', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          onAuth: fakeSshAuthScript([
            FakeSshAuthStep.infoRequest(prompts: _passwordPrompt),
            FakeSshAuthStep.success(),
          ]),
        );
        final answer = Completer<List<String>?>();
        var asked = 0;
        final client = _client(
          server,
          onUserInfoRequest: (_) {
            asked++;
            return answer.future;
          },
        );
        final auth = _Outcome(client.authenticated);
        async.elapse(const Duration(seconds: 60));
        expect(asked, 1);
        expect(auth.error, isNull, reason: 'the question is still open');
        expect(auth.done, isFalse);

        answer.complete(['secret']);
        async.flushMicrotasks();
        expect(auth.error, isNull);
        expect(auth.done, isTrue);
        expect(server.infoResponses, [
          ['secret'],
        ]);
        unawaited(client.close());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a password callback that waits for a person is not timed', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['password'],
          onAuth: (request) => request.password == 'hunter2'
              ? FakeSshAuthStep.success()
              : FakeSshAuthStep.failure(),
        );
        final answer = Completer<String?>();
        final client = _client(server, onPasswordRequest: () => answer.future);
        final auth = _Outcome(client.authenticated);
        async.elapse(const Duration(minutes: 2));
        expect(auth.settled, isFalse);
        answer.complete('hunter2');
        async.flushMicrotasks();
        expect(auth.error, isNull);
        expect(auth.done, isTrue);
        unawaited(client.close());
        async.flushMicrotasks();
      });
    });

    test('time the server takes before and after the question still counts: '
        'the limit resumes with what was left', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          // 15 s to ask, then no reply to the answer at all.
          onAuth: fakeSshAuthScript([
            FakeSshAuthStep.infoRequest(
              prompts: _passwordPrompt,
              delay: const Duration(seconds: 15),
            ),
          ]),
        );
        final answer = Completer<List<String>?>();
        final client = _client(server, onUserInfoRequest: (_) => answer.future);
        final auth = _Outcome(client.authenticated);
        async.elapse(const Duration(seconds: 15));
        async.elapse(const Duration(seconds: 100));
        expect(auth.settled, isFalse, reason: 'waiting for the person');

        answer.complete(['secret']);
        async.elapse(const Duration(milliseconds: 4900));
        expect(auth.settled, isFalse, reason: '5 s of the 20 s were left');
        async.elapse(const Duration(milliseconds: 200));
        expect(auth.error, _timedOut());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a server that never answers still times out after 20 s', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          onAuth: fakeSshAuthScript(const []),
        );
        final client = _client(server, onUserInfoRequest: (_) => ['x']);
        final auth = _Outcome(client.authenticated);
        async.elapse(_limit - const Duration(milliseconds: 100));
        expect(auth.settled, isFalse);
        async.elapse(const Duration(milliseconds: 200));
        expect(auth.error, _timedOut());
        async.flushMicrotasks();
      });
    });
  });

  group('SshService sign-in', () {
    const host = HostRecord(
      id: 'host-1',
      name: 'Build box',
      address: 'build.example.test',
      username: 'alice',
    );
    const credential = CredentialRecord(
      id: 'cred-1',
      name: 'No saved password',
      username: 'alice',
    );

    /// Connects [host] to [server] the way the app does (a direct socket;
    /// the egress of another device and Jump Host hops go through the same
    /// sign-in code), answering its question through [ask].
    _Outcome<SshConnection> connect(
      FakeSshServer server,
      Future<List<String>?> Function(SSHUserInfoRequest request) ask,
    ) => _Outcome(
      SshService(
        api: null,
        deviceId: 'device-1',
        useRelay: false,
        directSocketConnector: (_, _) async => server.clientSocket,
      ).connect(
        host: host,
        credential: credential,
        verifyHostKey: (_, _) async => true,
        onUserInfoRequest: (_, request) => ask(request),
      ),
    );

    test('a password asked for, answered after 90 s (past both the 20 s and '
        'the 35 s limit), opens the session', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          onAuth: fakeSshAuthScript([
            FakeSshAuthStep.infoRequest(prompts: _passwordPrompt),
            FakeSshAuthStep.success(),
          ]),
        );
        final answer = Completer<List<String>?>();
        final connection = connect(server, (_) => answer.future);
        async.elapse(const Duration(seconds: 90));
        expect(connection.error, isNull);
        expect(connection.settled, isFalse);

        answer.complete(['secret']);
        async.elapse(const Duration(seconds: 1));
        expect(connection.error, isNull);
        expect(connection.done, isTrue);
        expect(server.channels.single.requestTypes, contains('shell'));
        unawaited(connection.value!.close());
        async.elapse(const Duration(seconds: 1));
      });
    });

    test('the server ending the sign-in while the question is open is the '
        'server, not the network', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          // OpenSSH's LoginGraceTime: 120 s, then the connection is closed.
          onAuth: fakeSshAuthScript([
            FakeSshAuthStep.custom(
              (s) => s.sendInfoRequest(prompts: _passwordPrompt),
            ),
          ]),
        );
        Timer(const Duration(seconds: 120), server.closeConnection);
        final answer = Completer<List<String>?>();
        final connection = connect(server, (_) => answer.future);
        async.elapse(const Duration(seconds: 119));
        expect(connection.settled, isFalse);
        async.elapse(const Duration(seconds: 2));
        final error = connection.error;
        expect(error, isA<SshSignInEndedByServer>());
        expect(
          sshConnectionFriendlyError(error!),
          'The SSH server ended the sign-in before it finished. Servers limit '
          'how long signing in may take; connect again.',
        );
        answer.complete(null);
        async.elapse(const Duration(seconds: 1));
      });
    });

    test('a server that disconnects with a reason during the sign-in is the '
        'server too', () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          onAuth: fakeSshAuthScript([
            FakeSshAuthStep.infoRequest(prompts: _passwordPrompt),
            FakeSshAuthStep.disconnect(
              description: 'Too many authentication failures',
            ),
          ]),
        );
        final connection = connect(server, (_) async => ['wrong']);
        async.elapse(const Duration(seconds: 1));
        expect(connection.error, isA<SshSignInEndedByServer>());
        expect(
          (connection.error! as SshSignInEndedByServer).reason,
          isA<SSHDisconnectError>(),
        );
      });
    });

    test('a server that stops answering during the sign-in still fails it',
        () {
      fakeAsync((async) {
        final server = FakeSshServer(
          authMethods: const ['keyboard-interactive'],
          onAuth: fakeSshAuthScript(const []),
        );
        final connection = connect(server, (_) async => ['x']);
        async.elapse(const Duration(seconds: 19));
        expect(connection.settled, isFalse);
        async.elapse(const Duration(seconds: 2));
        expect(connection.error, isA<SSHAuthAbortError>());
        expect(connection.error, isNot(isA<SshSignInEndedByServer>()));
      });
    });
  });
}
