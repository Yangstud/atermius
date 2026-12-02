import 'package:aterm_client/ssh/ssh_keyboard_interactive.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final password = SSHUserInfoPrompt(' 密码： ', false);
  final otp = SSHUserInfoPrompt('OTP:', false);
  final challenge = SSHUserInfoRequest('', '', [password]);

  test('a repeated password challenge goes back to the user', () async {
    final requests = <SSHUserInfoRequest>[];
    final respond = sshKeyboardInteractiveHandler('saved', (request) {
      requests.add(request);
      return ['corrected'];
    })!;
    expect(await respond(challenge), ['saved']);
    expect(requests, isEmpty);
    expect(await respond(challenge), ['corrected']);
    expect(requests, [challenge]);
  });

  test('an interactive password answer keeps its position and respects cancellation', () async {
    final combined = SSHUserInfoRequest('', '', [otp, password]);
    final respond = sshKeyboardInteractiveHandler('saved', (request) {
      expect(request.prompts, [otp]);
      return ['123456'];
    })!;
    expect(await respond(combined), ['123456', 'saved']);
    expect(
      await sshKeyboardInteractiveHandler('saved', (_) => null)!(combined),
      isNull,
    );
  });

  test(
    'ambiguous fields, visible input and password changes stay interactive',
    () async {
      for (final request in [
        SSHUserInfoRequest('', '', [otp]),
        SSHUserInfoRequest('', '', [SSHUserInfoPrompt('Password:', true)]),
        SSHUserInfoRequest('', '', [password, password]),
        SSHUserInfoRequest('Password expired', '', [password]),
        SSHUserInfoRequest('', 'Enter your verification code', [password]),
        SSHUserInfoRequest('', '', [SSHUserInfoPrompt('New password:', false)]),
        SSHUserInfoRequest('', '', [
          password,
          ...List.filled(maxSshUserInfoPrompts, otp),
        ]),
      ]) {
        final respond = sshKeyboardInteractiveHandler('saved', (actual) {
          expect(actual, same(request));
          return null;
        })!;
        expect(await respond(request), isNull);
      }
    },
  );

  test(
    'with no applicable password the original callback handles the request',
    () {
      List<String>? ask(SSHUserInfoRequest request) => null;
      for (final password in [null, '']) {
        expect(sshKeyboardInteractiveHandler(password, ask), same(ask));
        expect(sshKeyboardInteractiveHandler(password, null), isNull);
      }
    },
  );
}
