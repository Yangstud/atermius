import 'package:dartssh2/dartssh2.dart';

const maxSshUserInfoPrompts = 8;

final _passwordLabel = RegExp(
  r'^(?:password|enter (?:your )?password|密码|密碼|パスワード|пароль)\s*[:：]?$',
  caseSensitive: false,
);

// The same hidden "Password:" field can be used for a password change or
// another factor. Leave requests with unfamiliar instructions to the user.
const _loginHeaders = {
  '',
  'login',
  'router login',
  'ssh login',
  'keyboard-interactive authentication',
  'login authentication',
  'pam authentication',
  'ssh server',
  'authentication',
  'user authentication',
  'password authentication',
  'ssh server authentication',
  'ssh authentication',
  'user access verification',
  'password',
  'please enter password authentication data',
  'please enter your password',
  'enter your password',
};

final _trailingPunctuation = RegExp(r'[.:：]$');

bool _isLoginHeader(String text) => _loginHeaders.contains(
  text.trim().toLowerCase().replaceFirst(_trailingPunctuation, ''),
);

/// Called once per SSH client, so each verified hop and each new connection
/// gets its own credential and one opportunity to supply it automatically.
SSHUserInfoRequestHandler? sshKeyboardInteractiveHandler(
  String? savedPassword,
  SSHUserInfoRequestHandler? askUser,
) {
  if (savedPassword == null || savedPassword.isEmpty) return askUser;
  var usedPassword = false;
  return (request) async {
    final prompts = request.prompts;
    if (prompts.isEmpty &&
        request.name.isEmpty &&
        request.instruction.isEmpty) {
      return const <String>[];
    }
    if (usedPassword ||
        prompts.length > maxSshUserInfoPrompts ||
        !_isLoginHeader(request.name) ||
        !_isLoginHeader(request.instruction)) {
      return askUser?.call(request);
    }

    final passwordFields = prompts.indexed.where(
      (entry) =>
          !entry.$2.echo && _passwordLabel.hasMatch(entry.$2.promptText.trim()),
    );
    final field = passwordFields.singleOrNull;
    if (field == null) return askUser?.call(request);

    usedPassword = true;
    if (prompts.length == 1) return [savedPassword];
    if (askUser == null) return null;
    final remaining = List.of(prompts)..removeAt(field.$1);
    final responses = await askUser(
      SSHUserInfoRequest(request.name, request.instruction, remaining),
    );
    if (responses == null) return null;
    if (responses.length != remaining.length) {
      throw StateError('Incorrect number of keyboard-interactive responses');
    }
    return List.of(responses)..insert(field.$1, savedPassword);
  };
}
