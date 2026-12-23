import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/generated_bridge.dart'
    if (dart.library.html) 'package:flutter_hbb/web/bridge.dart';
import 'package:uuid/uuid.dart';

import 'mcp_command.dart';
import 'mcp_dispatcher.dart';
import 'mcp_utils.dart';

// Clear of the ids a terminal window numbers its tabs with, should the human
// open one on this connection while the command runs.
const int _kTerminalId = 1000;
const Duration _kOpenTimeout = Duration(seconds: 60);

/// One `run_command` call. It runs in a terminal connection of its own,
/// which the native side opens with the remote session's login, and ends
/// when the shell exits.
class McpCommandJob {
  McpCommandJob(this.id, this.peerId, this.command, {required this.windows})
      : output = McpCommandOutput(
            Random.secure().nextInt(1 << 32).toRadixString(16).padLeft(8, '0'));

  final String id;
  final String peerId;
  final String command;
  final bool windows;
  final McpCommandOutput output;

  /// `waiting_for_approval`, `connecting`, `running`, `done`, `failed` or
  /// `stopped`.
  String state = 'waiting_for_approval';
  String? message;
  int? exitCode;

  final _done = Completer<void>();
  UuidValue? _terminal;
  StreamSubscription<EventToUI>? _events;
  Timer? _openTimer;
  bool _opening = false;

  bool get finished => _done.isCompleted;

  /// Opens the terminal connection. [sessionId] and [grantId] identify the
  /// agent-controlled session whose login it reuses.
  void start(String sessionId, String grantId) {
    if (finished) return;
    final terminal = Uuid().v4obj();
    final error = bind.sessionAddMcpTerminal(
        sessionId: UuidValue(sessionId),
        grantId: grantId,
        terminalSessionId: terminal);
    if (error.isNotEmpty) throw McpToolException(error);
    _terminal = terminal;
    state = 'connecting';
    _openTimer = Timer(_kOpenTimeout, () {
      _finish('failed',
          'The peer did not open a terminal. It may have the terminal '
          'disabled, or the connection could not be made.');
    });
    _events = bind.sessionStart(sessionId: terminal, id: peerId).listen(
        _onEvent,
        onError: (e) =>
            _finish('failed', 'The terminal connection failed: $e'),
        onDone: () => _finish('failed', 'The terminal connection closed.'));
  }

  void fail(String reason) => _finish('failed', reason);

  Future<void> stop() async => _finish('stopped', 'Stopped.');

  /// Waits until the job ends or [deadline] passes.
  Future<void> wait(DateTime deadline) async {
    final left = deadline.difference(DateTime.now());
    if (finished || left <= Duration.zero) return;
    try {
      await _done.future.timeout(left);
    } on TimeoutException {
      // Still running; the caller reports its state.
    }
  }

  /// The job's state and the output produced since the previous snapshot.
  Map<String, dynamic> snapshot() {
    final out = output.take(finished: finished);
    return {
      'job_id': id,
      'state': state,
      if (exitCode != null) 'exit_code': exitCode,
      'output': out.text,
      if (out.truncated) 'truncated': true,
      if (message != null) 'message': message,
    };
  }

  void _onEvent(EventToUI message) {
    if (finished || message is! EventToUI_Event) return;
    if (message.field0 == 'close') {
      _finish('failed', 'The terminal connection closed.');
      return;
    }
    final Map<String, dynamic> evt;
    try {
      evt = jsonDecode(message.field0) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (mcpIsUnverifiedConnection(evt)) {
      _finish('failed', mcpUnverifiedMessage);
      return;
    }
    switch (evt['name']) {
      case 'msgbox':
        final status = mcpConnectionDialog(evt);
        switch (status?.state) {
          case 'needs_password':
          case 'wrong_password':
          case 'needs_2fa':
            _finish(
                'failed',
                'The terminal connection was asked for credentials. It reuses '
                    'the login of the remote session, which is not possible '
                    'when that session was accepted on the remote side.');
          case 'error':
            _finish(
                'failed',
                'The terminal connection failed: '
                    '${status?.message ?? 'unknown error'}.');
          case 'waiting_for_remote_accept':
            this.message = 'Waiting for the person at the remote computer to '
                'accept the terminal connection.';
        }
      case 'peer_info':
        if (_opening) return;
        _opening = true;
        bind
            .sessionOpenTerminal(
                sessionId: _terminal!,
                terminalId: _kTerminalId,
                rows: 50,
                cols: 250)
            .catchError(
                (e) => _finish('failed', 'Could not open a terminal: $e'));
      case 'terminal_response':
        if (evt['terminal_id'] != _kTerminalId) return;
        _onTerminal(evt);
    }
  }

  void _onTerminal(Map<String, dynamic> evt) {
    switch (evt['type']) {
      case 'opened':
        if (evt['success'] != true) {
          _finish('failed', 'Could not open a terminal: ${evt['message']}');
          return;
        }
        if (state == 'running') return;
        state = 'running';
        message = null;
        _openTimer?.cancel();
        bind
            .sessionSendTerminalInput(
                sessionId: _terminal!,
                terminalId: _kTerminalId,
                data: mcpWrapCommand(command, output.nonce, windows: windows))
            .catchError(
                (e) => _finish('failed', 'Could not send the command: $e'));
      case 'data':
        final data = evt['data'];
        if (data is! String) return;
        try {
          output.add(utf8.decode(base64Decode(data), allowMalformed: true));
        } on FormatException {
          return;
        }
        if (output.exitCode != null) {
          exitCode = output.exitCode;
          _finish('done', null);
        }
      case 'closed':
        final code = evt['exit_code'];
        exitCode = output.exitCode ?? (code is int ? code : null);
        _finish(
            'done',
            output.started
                ? 'The shell exited before the command finished; the exit '
                    'code may be wrong.'
                : 'The shell exited before running the command.');
      case 'error':
        message = '${evt['message']}';
    }
  }

  void _finish(String state, String? reason) {
    if (finished) return;
    this.state = state;
    if (reason != null) message = reason;
    _openTimer?.cancel();
    _done.complete();
    _events?.cancel();
    final terminal = _terminal;
    if (terminal == null) return;
    () async {
      try {
        // A shell that is still running is ended with the connection too, but
        // closing it first does not depend on the peer's service cleanup.
        if (state != 'done') {
          await bind.sessionCloseTerminal(
              sessionId: terminal, terminalId: _kTerminalId);
        }
        await bind.sessionClose(sessionId: terminal);
      } catch (e) {
        debugPrint('Failed to close the MCP terminal connection: $e');
      }
    }();
  }
}
