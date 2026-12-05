import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_ssh_server.dart';

SSHClient _client(
  FakeSshServer server, {
  String username = 'alice',
  SSHHostkeyVerifyHandler? onVerifyHostKey,
  SSHPasswordRequestHandler? onPasswordRequest,
  SSHUserInfoRequestHandler? onUserInfoRequest,
}) => SSHClient(
  server.clientSocket,
  username: username,
  onVerifyHostKey: onVerifyHostKey ?? (_, _) => true,
  onPasswordRequest: onPasswordRequest,
  onUserInfoRequest: onUserInfoRequest,
  keepAliveInterval: null,
);

/// Records how [future] settled without leaving its error unhandled.
class _Outcome {
  _Outcome(Future<void> future) {
    future.then<void>(
      (_) => done = true,
      onError: (Object e) {
        error = e;
      },
    );
  }

  bool done = false;
  Object? error;
}

void main() {
  test('keyboard-interactive login, then a pty shell with output and echo', () {
    fakeAsync((async) {
      final server = FakeSshServer(
        echo: true,
        shellOutput: 'welcome\r\n',
        onAuth: fakeSshAuthScript([
          FakeSshAuthStep.infoRequest(
            name: 'login',
            instruction: 'Answer the prompt',
            prompts: [SSHUserInfoPrompt('Password: ', false)],
          ),
          FakeSshAuthStep.success(),
        ]),
      );
      String? fingerprint;
      final asked = <SSHUserInfoRequest>[];
      final client = _client(
        server,
        onVerifyHostKey: (type, key) {
          fingerprint = '$type ${utf8.decode(key)}';
          return true;
        },
        onUserInfoRequest: (request) {
          asked.add(request);
          return ['secret'];
        },
      );
      final auth = _Outcome(client.authenticated);
      async.flushMicrotasks();

      expect(auth.error, isNull);
      expect(auth.done, isTrue);
      expect(
        fingerprint,
        'ssh-ed25519 SHA256:258gS6mqGinyvPWERgFQBYFV/4aKR0j2PQO8DAxaAk4',
      );
      expect(FakeSshServer.hostKeyFingerprint, fingerprint!.split(' ').last);
      expect(server.clientVersion, 'SSH-2.0-DartSSH_2.0');
      expect(server.methodsTried, ['keyboard-interactive']);
      expect(server.usernames, ['alice']);
      expect(server.infoResponses, [
        ['secret'],
      ]);
      expect(asked.single.name, 'login');
      expect(asked.single.instruction, 'Answer the prompt');
      expect(asked.single.prompts.single.promptText, 'Password: ');
      expect(asked.single.prompts.single.echo, isFalse);

      SSHSession? session;
      client
          .shell(pty: const SSHPtyConfig(width: 100, height: 30))
          .then((value) => session = value);
      async.flushMicrotasks();
      expect(session, isNotNull);
      final channel = server.channels.single;
      expect(channel.requestTypes, ['pty-req', 'shell']);
      expect(channel.requests.first.termWidth, 100);

      final stdout = BytesBuilder();
      session!.stdout.listen(stdout.add);
      session!.write(Uint8List.fromList(utf8.encode('ls\n')));
      async.flushMicrotasks();
      expect(channel.receivedText, 'ls\n');
      expect(utf8.decode(stdout.toBytes()), 'welcome\r\nls\n');

      unawaited(client.close());
      async.flushMicrotasks();
      expect(server.isClientClosed, isTrue);
      expect(server.isClosed, isTrue);
      expect(server.errors, isEmpty);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('password login with a delayed reply, then a global request', () {
    fakeAsync((async) {
      final server = FakeSshServer(
        authMethods: ['password'],
        onAuth: (request) => request.password == 'hunter2'
            ? FakeSshAuthStep.success(delay: const Duration(seconds: 5))
            : FakeSshAuthStep.failure(),
      );
      final client = _client(
        server,
        username: 'bob',
        onPasswordRequest: () => 'hunter2',
      );
      final auth = _Outcome(client.authenticated);
      async.elapse(const Duration(seconds: 4));
      expect(auth.done, isFalse);
      expect(server.passwords, ['hunter2']);
      expect(server.usernames, ['bob']);

      async.elapse(const Duration(seconds: 1));
      expect(auth.done, isTrue);
      expect(server.authenticated, isTrue);

      final ping = _Outcome(client.ping());
      async.flushMicrotasks();
      expect(ping.error, isNull);
      expect(ping.done, isTrue);
      expect(server.globalRequests, ['keepalive@openssh.com']);

      unawaited(client.close());
      async.flushMicrotasks();
      expect(server.errors, isEmpty);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('a wrong password is refused with the configured methods', () {
    fakeAsync((async) {
      final server = FakeSshServer(
        authMethods: ['password', 'publickey'],
        onAuth: (_) => FakeSshAuthStep.failure(),
      );
      final client = _client(server, onPasswordRequest: () => 'wrong');
      final auth = _Outcome(client.authenticated);
      async.flushMicrotasks();

      expect(auth.error, isA<SSHAuthFailError>());
      expect(server.methodsTried, ['password']);
      expect(server.isClientClosed, isTrue);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('closing the connection while a prompt is open aborts auth', () {
    fakeAsync((async) {
      // Ask once, then hang up 120 s later whatever the client does, like
      // OpenSSH's LoginGraceTime.
      final server = FakeSshServer(
        onAuth: (request) {
          request.server.sendInfoRequest(
            prompts: [SSHUserInfoPrompt('Verification code: ', true)],
          );
          return FakeSshAuthStep.closeConnection(
            delay: const Duration(seconds: 120),
          );
        },
      );
      final answer = Completer<List<String>?>();
      var prompted = 0;
      final client = _client(
        server,
        onUserInfoRequest: (_) {
          prompted++;
          return answer.future;
        },
      );
      final auth = _Outcome(client.authenticated);
      async.elapse(const Duration(seconds: 119));
      expect(prompted, 1);
      expect(auth.error, isNull);

      async.elapse(const Duration(seconds: 1));
      final error = auth.error;
      expect(error, isA<SSHAuthAbortError>());
      // A plain EOF closes the transport normally, so there is no reason.
      expect((error! as SSHAuthAbortError).reason, isNull);
      expect(server.isClientClosed, isTrue);

      // A late answer must not reach the server or throw.
      answer.complete(['123456']);
      async.flushMicrotasks();
      expect(server.infoResponses, isEmpty);
      expect(server.errors, isEmpty);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('SSH_MSG_DISCONNECT during auth aborts with SSHDisconnectError', () {
    fakeAsync((async) {
      final server = FakeSshServer(
        authMethods: ['password'],
        onAuth: (_) => FakeSshAuthStep.disconnect(
          description: 'Too many authentication failures',
        ),
      );
      final client = _client(server, onPasswordRequest: () => 'pw');
      final auth = _Outcome(client.authenticated);
      async.flushMicrotasks();

      final error = auth.error;
      expect(error, isA<SSHAuthAbortError>());
      final reason = (error! as SSHAuthAbortError).reason;
      expect(reason, isA<SSHDisconnectError>());
      final disconnect = reason! as SSHDisconnectError;
      expect(disconnect.reasonCode, 2);
      expect(disconnect.message, 'Too many authentication failures');
      expect(server.isClientClosed, isTrue);
      expect(server.isClosed, isTrue);
      expect(server.errors, isEmpty);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('a stalled server keeps the client waiting until closed', () {
    fakeAsync((async) {
      final server = FakeSshServer(
        onAuth: fakeSshAuthScript([const FakeSshAuthStep.stall()]),
      );
      final client = _client(server, onUserInfoRequest: (_) => ['x']);
      final auth = _Outcome(client.authenticated);
      async.elapse(const Duration(hours: 1));
      expect(auth.done, isFalse);
      expect(auth.error, isNull);
      expect(server.methodsTried, ['keyboard-interactive']);

      unawaited(server.close());
      async.flushMicrotasks();
      expect(auth.error, isA<SSHAuthAbortError>());
      expect(async.pendingTimers, isEmpty);
    });
  });

  test(
    'also works with real async and the default accept-all handler',
    () async {
      final server = FakeSshServer();
      final client = _client(server, onUserInfoRequest: (_) => ['anything']);
      await client.authenticated;
      final session = await client.shell();
      expect(server.infoResponses, [
        ['anything'],
      ]);
      expect(server.channels.single.requestTypes, ['pty-req', 'shell']);
      session.close();
      client.close();
      await server.clientClosed;
      expect(server.errors, isEmpty);
    },
  );
}
