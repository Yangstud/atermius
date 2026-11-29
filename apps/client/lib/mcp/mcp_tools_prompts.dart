part of 'mcp_tools.dart';

/// How long opening a tab is waited for before the call returns with the
/// session as it is.
const _openWait = {
  'type': 'integer',
  'minimum': 0,
  'maximum': 60,
  'description':
      'Most seconds to wait for the session to connect, ask a question or '
      'fail before returning it as it is (default 10).',
};

const mcpPromptTools = [
  McpToolDefinition(
    'session_wait',
    'Wait until a session stops connecting: it is connected, it failed (error says why), it waits for an answer (state waiting with prompt: answer with session_answer_prompt) or a dialog opened over its pane (dialog_open: use ui_snapshot with this session_id). Returns at once when that is already so. Gives up after wait_seconds (default 10, max 60) with timed_out true, which is not an error: call again. Returns session (as in sessions_list), timed_out and waited_ms. Use it after host_connect returned pending, after answering a prompt, and instead of polling sessions_list. Requires read_only access.',
    {
      'session_id': _id,
      'wait_seconds': {
        'type': 'integer',
        'minimum': 0,
        'maximum': 60,
        'description': 'Most seconds to wait (default 10).',
      },
    },
    required: ['session_id'],
    title: 'Wait for a session',
  ),
  McpToolDefinition(
    'session_answer_prompt',
    'Answer the question a session waits on (state waiting): the prompt object in sessions_list, host_connect and session_wait results. Required: session_id, prompt_id (the id of that prompt; an answer for a prompt that is no longer open fails with prompt_changed and answers nothing) and approve (true to accept, false to reject). kind ssh_host_key: approving saves the host key fingerprint as trusted; compare the fingerprint with one the user or the host\'s administrator gave you when you can. kind rdp_certificate: approving saves the certificate fingerprint. A prompt with dangerous true (key_status changed: the server\'s identity differs from the saved one; key_status revoked: the user revoked this key before) may be an attack: STOP and ask the user; approve it only when the user told you, for this host, to accept it, and then pass confirm_dangerous true (without it the call fails with confirmation_required). Rejecting ends the connection attempt. After the answer the call waits up to wait_seconds (default 10) for what happens next and returns answered (approved or rejected), the answered prompt, the session as it is now (it may wait on another prompt: jump hosts ask one after another) and timed_out. Requires read_write access to the session\'s machine. Never retry automatically.',
    {
      'session_id': _id,
      'prompt_id': {
        'type': 'string',
        'minLength': 1,
        'maxLength': 40,
        'description': 'id of the prompt being answered.',
      },
      'approve': {
        'type': 'boolean',
        'description': 'true approves (trusts), false rejects.',
      },
      'confirm_dangerous': {
        'type': 'boolean',
        'description':
            'Must be true to approve a prompt whose dangerous is true.',
      },
      'wait_seconds': {
        'type': 'integer',
        'minimum': 0,
        'maximum': 60,
        'description':
            'Most seconds to wait for the session afterwards (default 10).',
      },
    },
    required: ['session_id', 'prompt_id', 'approve'],
    mutating: true,
    title: 'Answer a session prompt',
  ),
];

const _sessionClosed = McpToolException(
  'session_unavailable',
  'Session closed while the request was running.',
);

/// The facts of an answered prompt worth keeping in a result (and in the AI
/// activity panel): never more than its dialog showed.
Map<String, Object?> _promptFacts(McpSessionPrompt prompt) => {
  'id': prompt.id,
  'kind': prompt.kind,
  for (final key in const [
    'host',
    'port',
    'key_type',
    'fingerprint',
    'key_status',
    'known_fingerprint',
  ])
    if (prompt.details[key] != null) key: prompt.details[key],
  'dangerous': prompt.dangerous,
};

extension _SessionFlow on McpToolRunner {
  /// Waits until [done] says so or [limit] has passed, looking again every
  /// few moments. The call's authorization is checked every time, so a
  /// revocation or cancellation ends the wait.
  /// Completes with whether [done] was reached.
  Future<bool> _waitFor(
    McpCallContext context,
    Duration limit,
    bool Function() done,
  ) async {
    final started = clock.now();
    Completer<void>? sleeping;
    Timer? timer;
    context.onCancel(() {
      timer?.cancel();
      final current = sleeping;
      if (current != null && !current.isCompleted) current.complete();
    });
    while (true) {
      context.check();
      if (done()) return true;
      if (clock.now().difference(started) >= limit) return false;
      final wake = sleeping = Completer<void>();
      timer = Timer(const Duration(milliseconds: 50), () {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
    }
  }

  /// Starts opening a tab with [start] and returns the new sessions [mine]
  /// accepts once they are connected, ask something or failed, or after
  /// `wait_seconds` as they are then. The tab goes on connecting in the
  /// application either way: a connection that needs an answer must never
  /// hold the call (and the client) until somebody clicks.
  Future<({List<McpSession> sessions, bool pending})> _openBounded(
    McpCallContext context,
    Map<String, dynamic> args,
    Future<void> Function() start,
    bool Function(McpSession) mine,
  ) async {
    final before = workspace.sessions().map((s) => s.id).toSet();
    var finished = false;
    Object? failure;
    StackTrace? failureTrace;
    // Its errors are reported through the session (state failed) or, when no
    // tab was opened, rethrown below; never as an unhandled error.
    unawaited(
      Future<void>.sync(start).then<void>(
        (_) {
          finished = true;
        },
        onError: (Object error, StackTrace trace) {
          finished = true;
          failure = error;
          failureTrace = trace;
        },
      ),
    );
    List<McpSession> added() => workspace
        .sessions()
        .where((s) => !before.contains(s.id) && s.isAlive() && mine(s))
        .toList();
    await _waitFor(
      context,
      Duration(seconds: args['wait_seconds'] as int? ?? 10),
      () {
        if (finished) return true;
        final sessions = added();
        return sessions.isNotEmpty && !sessions.any((s) => s.settling);
      },
    );
    context.check();
    final sessions = added();
    if (sessions.isEmpty && finished && failure != null) {
      Error.throwWithStackTrace(failure!, failureTrace ?? StackTrace.current);
    }
    return (
      sessions: sessions,
      pending: sessions.isEmpty ? !finished : sessions.any((s) => s.settling),
    );
  }

  McpSession? _liveSession(String id) => workspace
      .sessions()
      .where((s) => s.id == id && s.isAlive())
      .firstOrNull;

  Future<Map<String, Object?>> _promptCall(
    String name,
    Map<String, dynamic> args,
    McpCallContext context,
    McpSession session,
  ) async {
    final started = clock.now();
    final limit = Duration(seconds: args['wait_seconds'] as int? ?? 10);
    Future<Map<String, Object?>> outcome() async {
      // The session exactly as it was when the wait ended: what it shows a
      // moment later (the next call answered its prompt) is another state.
      Map<String, Object?>? seen;
      var closed = false;
      final reached = await _waitFor(context, limit, () {
        final now = _liveSession(session.id);
        closed = now == null;
        if (now != null && now.settling) return false;
        seen = now == null ? null : _sessionJson(now);
        return true;
      });
      context.check();
      if (!reached) {
        final now = _liveSession(session.id);
        closed = now == null;
        seen = now == null ? null : _sessionJson(now);
      }
      return {
        'session': seen,
        if (closed) 'closed': true,
        'timed_out': !reached && !closed,
        'waited_ms': clock.now().difference(started).inMilliseconds,
      };
    }

    if (name == 'session_wait') {
      final result = await outcome();
      if (result['session'] == null) throw _sessionClosed;
      return result;
    }
    final prompt = session.prompt?.call();
    if (prompt == null) {
      throw const McpToolException(
        'no_prompt',
        'This session is not waiting for an answer. Read its state with session_wait; a dialog over its pane (dialog_open) is operated with ui_snapshot and ui_click.',
      );
    }
    if (prompt.id != args['prompt_id']) {
      throw const McpToolException(
        'prompt_changed',
        'That prompt is no longer open: the session waits on a different one now. Nothing was answered. Read the session again and decide anew.',
      );
    }
    final approve = args['approve'] as bool;
    if (approve && prompt.dangerous && args['confirm_dangerous'] != true) {
      throw McpToolException(
        'confirmation_required',
        '${prompt.warning} Nothing was answered. Ask the user. To approve anyway, repeat the call with confirm_dangerous: true.',
      );
    }
    final facts = _promptFacts(prompt);
    final applied = await prompt.answer(approve);
    if (!applied) {
      // Still the same question: answering itself failed (the certificate
      // could not be saved). Otherwise somebody answered it first.
      if (_liveSession(session.id)?.prompt?.call()?.id == prompt.id) {
        throw const McpToolException(
          'prompt_failed',
          'Atermius could not apply the answer; the prompt is still open. Look at the session in Atermius before trying again.',
        );
      }
      throw const McpToolException(
        'prompt_changed',
        'The prompt was answered or dropped before this answer arrived. Nothing was answered by this call. Read the session again.',
      );
    }
    return {
      'answered': approve ? 'approved' : 'rejected',
      'prompt': facts,
      ...await outcome(),
    };
  }
}
