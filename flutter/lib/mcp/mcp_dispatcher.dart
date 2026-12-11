import 'dart:async';
import 'dart:convert';

import 'mcp_command.dart';
import 'mcp_image.dart';
import 'mcp_utils.dart';
import 'mcp_windows_ui.dart';

const String kMcpProtocolVersion = '2025-06-18';

const List<String> kMcpSupportedProtocolVersions = [
  '2025-06-18',
  '2025-03-26',
  '2024-11-05',
];

/// Thrown by a [McpBackend] to report a failure to the model as a tool error
/// (`isError: true`) instead of a protocol error.
class McpToolException implements Exception {
  final String message;
  McpToolException(this.message);

  @override
  String toString() => message;
}

class McpImage {
  final List<int> pngBytes;
  McpImage(this.pngBytes);
}

/// Operations an MCP client may perform. The dispatcher is independent of the
/// RustDesk FFI so that it can be unit tested without the native library.
abstract class McpBackend {
  Future<List<Map<String, dynamic>>> listPeers();

  /// Opens a remote desktop session and returns its description. While the
  /// user has not answered or the window is still opening, returns a
  /// description with state `opening` and no `session_id`.
  Future<Map<String, dynamic>> connect(String peerId, {String? password});

  /// Lists every open session with its `mode`: `agent` or `human`.
  Future<List<Map<String, dynamic>>> listSessions();

  Future<String> requestControl(String sessionId);

  Future<String> releaseControl(String sessionId);

  /// Returns one session's status. With [waitMs] > 0, waits until it is ready
  /// or needs credentials, and throws if the connection failed.
  Future<Map<String, dynamic>> getSession(String sessionId, {int waitMs = 0});

  Future<Map<String, dynamic>> authenticate(String sessionId,
      {String? password, String? twoFactorCode});

  Future<McpImage> screenshot(String sessionId, {int display = 0});

  /// [action] is one of [kMcpMouseActions]. Coordinates are pixels from the
  /// top-left of [display]. [button] applies to `down`, `up` and `drag`;
  /// `drag` ends at ([toX], [toY]).
  Future<void> mouse(String sessionId, String action, int x, int y,
      {int display = 0,
      String button = 'left',
      int? toX,
      int? toY,
      List<String> modifiers = const []});

  Future<void> scroll(
      String sessionId, int x, int y, String direction, int amount,
      {int display = 0, List<String> modifiers = const []});

  Future<void> typeText(String sessionId, String text, {int delayMs = 0});

  /// Puts [text] on the remote clipboard and, with [paste], presses the
  /// paste shortcut.
  Future<void> pasteText(String sessionId, String text, {bool paste = true});

  /// [action] is one of [kMcpRemoteActions].
  Future<void> remoteAction(String sessionId, String action);

  /// [key] uses RustDesk key names such as `VK_RETURN` or `VK_A`. [action] is
  /// one of [kMcpKeyActions].
  Future<void> pressKey(String sessionId, String key, List<String> modifiers,
      {String action = 'press'});

  Future<void> disconnect(String sessionId);

  /// Runs [command] on the peer of [sessionId] once the user approves it.
  /// Waits up to [timeoutMs] and returns the job's state and output so far;
  /// [commandOutput] reads a job that is still running. With [windowsOnly] it
  /// fails at once on a peer that is not Windows.
  Future<Map<String, dynamic>> runCommand(String sessionId, String command,
      {int timeoutMs = 0, bool windowsOnly = false});

  /// Returns a job's state and the output since the previous result, waiting
  /// up to [waitMs] for it to end. [stop] ends the job first.
  Future<Map<String, dynamic>> commandOutput(String jobId,
      {int waitMs = 0, bool stop = false});

  /// Copies [localPath] on this computer to [remotePath] on the peer of
  /// [sessionId] with [upload], or the other way round, once the user
  /// approves it. Waits up to [timeoutMs] and returns the transfer's state;
  /// [transferStatus] reads one that is still running.
  Future<Map<String, dynamic>> transferFile(String sessionId,
      {required bool upload,
      required String localPath,
      required String remotePath,
      bool overwrite = false,
      int timeoutMs = 0});

  /// Returns a transfer's state, waiting up to [waitMs] for it to end.
  /// [stop] cancels it first.
  Future<Map<String, dynamic>> transferStatus(String transferId,
      {int waitMs = 0, bool stop = false});
}

class _Tool {
  final String name;
  final String description;
  final Map<String, dynamic> properties;
  final List<String> required;
  final Map<String, dynamic> annotations;
  final Map<String, dynamic>? outputSchema;

  final Future<Map<String, dynamic>> Function(Map<String, dynamic> args) run;

  _Tool(this.name, this.description, this.properties, this.required,
      this.annotations, this.run,
      {this.outputSchema});

  Map<String, dynamic> toJson() => {
        'name': name,
        'description': description,
        'inputSchema': {
          'type': 'object',
          'properties': properties,
          if (required.isNotEmpty) 'required': required,
        },
        if (outputSchema != null) 'outputSchema': outputSchema,
        'annotations': annotations,
      };
}

const _readOnly = {'readOnlyHint': true};
const _safeWrite = {'readOnlyHint': false, 'destructiveHint': false};
const _input = {'readOnlyHint': false, 'destructiveHint': true};

const _kTransferNote = 'Needs agent control. The user approves each '
    'transfer unless automatic approval of file transfers is enabled. The '
    'remote side must allow file transfer, and no RustDesk file transfer '
    'window to that peer may be open. Waits up to `timeout_ms`; if the '
    'transfer is still running then, or still waiting for approval, call '
    'get_transfer with the returned `transfer_id`.';

const _transferSchema = {
  'type': 'object',
  'properties': {
    'transfer_id': {'type': 'string'},
    'state': {
      'type': 'string',
      'enum': [
        'waiting_for_approval',
        'connecting',
        'running',
        'done',
        'failed',
        'stopped',
      ],
    },
    'direction': {
      'type': 'string',
      'enum': ['upload', 'download'],
    },
    'local_path': {'type': 'string'},
    'remote_path': {'type': 'string'},
    'bytes': {
      'type': 'integer',
      'description': 'Bytes copied so far.',
    },
    'files': {'type': 'integer'},
    'bytes_per_second': {'type': 'integer'},
    'skipped_existing': {
      'type': 'array',
      'items': {'type': 'string'},
    },
    'message': {'type': 'string'},
  },
  'required': ['transfer_id', 'state'],
};

const _kWindowToolsNote = 'Windows peers only. Needs agent control. It runs '
    'a PowerShell script like run_command, so the same approval and terminal '
    'permission apply, and it waits up to 20 seconds; '
    'windows of programs that draw their own controls (games, Flutter apps, '
    'remote desktops) and the secure desktop (UAC, sign-in) show nothing.';

const _windowProp = {
  'type': 'integer',
  'description': 'The window `window` handle from list_windows.',
};

const _kElementActions = [
  'invoke',
  'toggle',
  'select',
  'expand',
  'collapse',
  'set_value',
  'focus',
  'close',
  'minimize',
  'maximize',
  'restore',
];

const _sessionIdProp = {
  'type': 'string',
  'description': 'Session id returned by `connect` or `list_sessions`.',
};

const _displayProp = {
  'type': 'integer',
  'description': 'Remote display index, default 0. Coordinates are '
      'measured from this display\'s top-left corner.',
};

const _xProp = {
  'type': 'integer',
  'description': 'X coordinate in remote screen pixels.',
};

const _yProp = {
  'type': 'integer',
  'description': 'Y coordinate in remote screen pixels.',
};

final _modifiersProp = {
  'type': 'array',
  'items': {
    'type': 'string',
    'enum': kMcpKeyModifiers.toList(),
  },
  'description': 'Modifier keys held during this input, e.g. [`shift`] for a '
      'shift-click. `win` and `meta` are aliases for `command`. '
      'They apply to this call only.',
};

const _screenshotAfterProp = {
  'type': 'integer',
  'description': 'If set, wait this many milliseconds (0 to 5000) after the '
      'input and return a screenshot of `display`. Choose an index from '
      '`screenshot_displays`. The delay is a fixed wait.',
};

const _sessionSchema = {
  'type': 'object',
  'properties': {
    'peer_id': {'type': 'string'},
    'session_id': {'type': 'string'},
    'mode': {
      'type': 'string',
      'enum': ['agent', 'human'],
    },
    'ready': {'type': 'boolean'},
    'is_wayland': {'type': 'boolean'},
    'state': {
      'type': 'string',
      'enum': [
        'opening',
        'connecting',
        'ready',
        'needs_password',
        'wrong_password',
        'needs_2fa',
        'waiting_for_remote_accept',
        'error',
      ],
    },
    'message': {'type': 'string'},
    'next_step': {'type': 'string'},
    'screenshot_supported': {'type': 'boolean'},
    'screenshot_displays': {
      'type': 'array',
      'items': {'type': 'integer'},
      'description':
          'Display indices available for screenshots on this connection.',
    },
    'displays': {
      'type': 'array',
      'items': {
        'type': 'object',
        'properties': {
          'index': {'type': 'integer'},
          'x': {'type': 'integer'},
          'y': {'type': 'integer'},
          'width': {'type': 'integer'},
          'height': {'type': 'integer'},
          'input_scale': {
            'type': 'number',
            'description':
                'Physical pixels per input unit. RustDesk applies this factor.',
          },
        },
        'required': ['index', 'x', 'y', 'width', 'height'],
      },
    },
  },
  'required': ['peer_id', 'state'],
};

const _commandSchema = {
  'type': 'object',
  'properties': {
    'job_id': {'type': 'string'},
    'state': {
      'type': 'string',
      'enum': [
        'waiting_for_approval',
        'connecting',
        'running',
        'done',
        'failed',
        'stopped',
      ],
    },
    'exit_code': {'type': 'integer'},
    'output': {
      'type': 'string',
      'description': 'Output since the previous result for this job.',
    },
    'truncated': {
      'type': 'boolean',
      'description': 'Older output was dropped because it exceeded '
          '$kMcpMaxCommandOutput characters between two results.',
    },
    'message': {'type': 'string'},
  },
  'required': ['job_id', 'state', 'output'],
};

class McpDispatcher {
  final McpBackend backend;
  late final Map<String, _Tool> _tools;

  /// The last screenshot returned for the most recently captured session
  /// displays, which `wait_for` compares with.
  final Map<String, List<int>> _lastScreen = {};

  McpDispatcher(this.backend) {
    _tools = {for (final t in _buildTools()) t.name: t};
  }

  Future<McpImage> _capture(String sessionId, int display) async {
    final image = await backend.screenshot(sessionId, display: display);
    final key = '$sessionId/$display';
    _lastScreen.remove(key);
    if (_lastScreen.length >= 8) _lastScreen.remove(_lastScreen.keys.first);
    _lastScreen[key] = image.pngBytes;
    return image;
  }

  List<_Tool> _buildTools() {
    Map<String, dynamic> text(String value) => {
          'content': <Map<String, dynamic>>[
            {'type': 'text', 'text': value}
          ],
        };
    // Structured results also go out as text for clients that ignore
    // `structuredContent`.
    Map<String, dynamic> structured(Map<String, dynamic> value) => {
          'content': [
            {'type': 'text', 'text': jsonEncode(value)}
          ],
          'structuredContent': value,
        };
    String sid(Map<String, dynamic> a) => _requireString(a, 'session_id');
    Future<Map<String, dynamic>> windowsUi(
        String session, String summary, Map<String, dynamic> args) async {
      final result = await backend.runCommand(
          session, mcpWindowsUiCommand(summary, args),
          timeoutMs: 20000, windowsOnly: true);
      final displays = (await backend.getSession(session))['displays'];
      return mcpWindowsUiResult(result, displays is List ? displays : const []);
    }
    Future<Map<String, dynamic>> input(
        Map<String, dynamic> a, Future<void> Function() send) async {
      final after = a['screenshot_after_ms'];
      final delay =
          after == null ? null : _requireInt(a, 'screenshot_after_ms');
      final display = _optionalInt(a, 'display');
      await send();
      final result = text('ok');
      if (delay != null) {
        await Future.delayed(Duration(milliseconds: delay.clamp(0, 5000)));
        try {
          final image = await _capture(sid(a), display);
          (result['content'] as List).addAll(_imageContent(image, display));
        } on McpToolException catch (e) {
          (result['content'] as List).add({
            'type': 'text',
            'text': 'The input was sent, but the screenshot failed: '
                '${e.message}',
          });
        }
      }
      return result;
    }

    return [
      _Tool(
        'list_peers',
        'List recently connected RustDesk peers (remote computers).',
        {},
        [],
        _readOnly,
        (a) async => structured({'peers': await backend.listPeers()}),
        outputSchema: {
          'type': 'object',
          'properties': {
            'peers': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {
                  'id': {'type': 'string'},
                  'alias': {'type': 'string'},
                  'hostname': {'type': 'string'},
                  'username': {'type': 'string'},
                  'platform': {'type': 'string'},
                  'online': {'type': 'boolean'},
                },
                'required': ['id'],
              },
            },
          },
          'required': ['peers'],
        },
      ),
      _Tool(
        'connect',
        'Open a remote desktop session to a peer. The user approves the '
            'new connection and its initial agent control unless automatic '
            'approval of new connections is enabled. The separate takeover '
            'setting applies to sessions that are already open. Returns a '
            '`session_id` for the other tools. A new session starts under '
            'agent control. If the peer is already open, that session is '
            'returned unchanged. Waits up to about 25 seconds: returns once '
            'the session is ready, fails with the reason if the connection '
            'fails, or returns early with a `state` such as `needs_password` '
            'and a `next_step`. State `opening` means the user has not '
            'answered yet or the window is still opening; call connect again '
            'with the same peer_id to keep waiting.',
        {
          'peer_id': {
            'type': 'string',
            'description': 'RustDesk ID of the peer.'
          },
          'password': {
            'type': 'string',
            'description': 'Optional password. Omit to use a saved one.',
          },
        },
        ['peer_id'],
        {..._safeWrite, 'idempotentHint': true},
        (a) async => structured(await backend.connect(
            _requireString(a, 'peer_id'),
            password: _optionalString(a, 'password'))),
        outputSchema: _sessionSchema,
      ),
      _Tool(
        'list_sessions',
        'List all open remote desktop sessions with their mode. `agent` means '
            'you have exclusive control and the human is blocked. `human` means '
            'the human is in control: you may only read (screenshot) until '
            'request_control is granted. `state` is `connecting`, `ready`, '
            '`needs_password`, `wrong_password`, `needs_2fa`, '
            '`waiting_for_remote_accept` or `error`, with a '
            '`next_step` when it is not ready. `displays` gives each '
            'display\'s size and position.',
        {},
        [],
        _readOnly,
        (a) async => structured({'sessions': await backend.listSessions()}),
        outputSchema: {
          'type': 'object',
          'properties': {
            'sessions': {'type': 'array', 'items': _sessionSchema},
          },
          'required': ['sessions'],
        },
      ),
      _Tool(
        'get_session',
        'Get the status of one session: mode, state, displays and a '
            '`next_step` when it is not ready. With `wait_ms` it waits until '
            'the session is ready or needs credentials, and fails with the '
            'reason if the connection failed.',
        {
          'session_id': _sessionIdProp,
          'wait_ms': {
            'type': 'integer',
            'description': 'Milliseconds to wait, 0 to 25000. Default 0.',
          },
        },
        ['session_id'],
        _readOnly,
        (a) async => structured(await backend.getSession(sid(a),
            waitMs: _optionalInt(a, 'wait_ms'))),
        outputSchema: _sessionSchema,
      ),
      _Tool(
        'authenticate',
        'Submit a password or two-factor code to a session whose state is '
            '`needs_password`, `wrong_password` or `needs_2fa`. Needs agent '
            'control. Credentials are used once and never saved. Prefer asking '
            'the user to type secrets in the RustDesk window.',
        {
          'session_id': _sessionIdProp,
          'password': {'type': 'string'},
          'two_factor_code': {'type': 'string'},
        },
        ['session_id'],
        _safeWrite,
        (a) async {
          final password = _optionalString(a, 'password');
          final code = _optionalString(a, 'two_factor_code');
          if ((password == null || password.isEmpty) &&
              (code == null || code.isEmpty)) {
            throw McpToolException('Provide password or two_factor_code.');
          }
          return structured(await backend.authenticate(sid(a),
              password: password, twoFactorCode: code));
        },
        outputSchema: _sessionSchema,
      ),
      _Tool(
        'request_control',
        'Ask for exclusive control of a session that is under human control. '
            'The user must approve unless automatic takeover of existing '
            'sessions is enabled; this is separate from new-connection '
            'approval. Waits up '
            'to about 25 seconds for the answer; if the user has not answered '
            'by then, says so, and calling request_control again keeps '
            'waiting for the same request. The human can take control back '
            'at any time, after which writes fail again.',
        {'session_id': _sessionIdProp},
        ['session_id'],
        {..._safeWrite, 'idempotentHint': true},
        (a) async => text(await backend.requestControl(sid(a))),
      ),
      _Tool(
        'release_control',
        'Hand a session back to the human, for example when your task is '
            'done or you need them to act. Afterwards you can only read it. '
            'Call request_control to get control again.',
        {'session_id': _sessionIdProp},
        ['session_id'],
        {..._safeWrite, 'idempotentHint': true},
        (a) async => text(await backend.releaseControl(sid(a))),
      ),
      _Tool(
        'screenshot',
        'Capture the current screen of a remote session as a PNG image. '
            'Optional `scale` reduces the returned image size (e.g. 0.5). '
            'Mouse coordinates always use original remote display pixels: '
            'multiply image coordinates by coordinate_scale_x/y from the '
            'result before clicking. Scaling reduces returned image bytes, '
            'not the peer capture time. Allowed in either mode. Take one before '
            'clicking and another afterwards to check the result, or pass '
            '`screenshot_after_ms` to an input tool.',
        {
          'session_id': _sessionIdProp,
          'display': {
            'type': 'integer',
            'description':
                'Choose an index in the session\'s screenshot_displays. Default 0.',
          },
          'scale': {
            'type': 'number',
            'exclusiveMinimum': 0,
            'maximum': 1,
            'description': 'Output size factor, greater than 0 and at most 1. '
                'Default 1 (original image). Mouse input still uses original pixels.',
          },
        },
        ['session_id'],
        _readOnly,
        (a) async {
          final value = a['scale'] ?? 1;
          if (value is! num || !value.isFinite || value <= 0 || value > 1) {
            throw McpToolException(
                '`scale` must be greater than 0 and at most 1.');
          }
          final display = _optionalInt(a, 'display');
          final original = await _capture(sid(a), display);
          final remoteSize = pngSize(original.pngBytes);
          final McpImage image;
          try {
            image = McpImage(
                await scaleMcpPng(original.pngBytes, value.toDouble()));
          } catch (_) {
            throw McpToolException('Could not scale the screenshot.');
          }
          final size = pngSize(image.pngBytes);
          return {
            'content': _imageContent(image, display,
                remoteSize: value == 1 ? null : remoteSize),
            'structuredContent': {
              'display': display,
              if (size != null) 'width': size.width,
              if (size != null) 'height': size.height,
              if (remoteSize != null && size != null) ...{
                'remote_width': remoteSize.width,
                'remote_height': remoteSize.height,
                'coordinate_scale_x': remoteSize.width / size.width,
                'coordinate_scale_y': remoteSize.height / size.height,
              },
            },
          };
        },
        outputSchema: {
          'type': 'object',
          'properties': {
            'display': {'type': 'integer'},
            'width': {'type': 'integer'},
            'height': {'type': 'integer'},
            'remote_width': {'type': 'integer'},
            'remote_height': {'type': 'integer'},
            'coordinate_scale_x': {'type': 'number'},
            'coordinate_scale_y': {'type': 'number'},
          },
          'required': ['display'],
        },
      ),
      _Tool(
        'mouse',
        'Move the pointer, click, press or release a button, or drag on the '
            'remote screen. Needs agent control. Coordinates are pixels as '
            'seen in a screenshot of the same display. `drag` presses '
            '`button` at (x, y), moves to (to_x, to_y) and releases it there. '
            '`down` and `up` press or release `button` at (x, y) for gestures '
            'drag cannot express; always release what you press.',
        {
          'session_id': _sessionIdProp,
          'display': _displayProp,
          'action': {
            'type': 'string',
            'enum': kMcpMouseActions.toList(),
          },
          'x': _xProp,
          'y': _yProp,
          'button': {
            'type': 'string',
            'enum': kMcpMouseButtons.keys.toList(),
            'description': 'Button for `down`, `up` and `drag`. Default left.',
          },
          'to_x': {
            'type': 'integer',
            'description': 'End X of a `drag`, on the same display.',
          },
          'to_y': {
            'type': 'integer',
            'description': 'End Y of a `drag`, on the same display.',
          },
          'modifiers': _modifiersProp,
          'screenshot_after_ms': _screenshotAfterProp,
        },
        ['session_id', 'action', 'x', 'y'],
        _input,
        (a) async {
          final action = _requireString(a, 'action');
          if (!kMcpMouseActions.contains(action)) {
            throw McpToolException('Unknown mouse action: $action');
          }
          final button = a['button'] ?? 'left';
          if (!kMcpMouseButtons.containsKey(button)) {
            throw McpToolException('Unknown mouse button: $button');
          }
          final isDrag = action == 'drag';
          final x = _requireInt(a, 'x'), y = _requireInt(a, 'y');
          final toX = isDrag ? _requireInt(a, 'to_x') : null;
          final toY = isDrag ? _requireInt(a, 'to_y') : null;
          return input(
              a,
              () => backend.mouse(sid(a), action, x, y,
                  display: _optionalInt(a, 'display'),
                  button: button as String,
                  toX: toX,
                  toY: toY,
                  modifiers: _modifiers(a)));
        },
      ),
      _Tool(
        'scroll',
        'Scroll the mouse wheel at a position. Needs agent control.',
        {
          'session_id': _sessionIdProp,
          'display': _displayProp,
          'x': _xProp,
          'y': _yProp,
          'direction': {
            'type': 'string',
            'enum': kMcpScrollDirections.toList(),
          },
          'amount': {
            'type': 'integer',
            'description': 'Wheel notches, 1 to 50.',
          },
          'modifiers': _modifiersProp,
          'screenshot_after_ms': _screenshotAfterProp,
        },
        ['session_id', 'x', 'y', 'direction', 'amount'],
        _input,
        (a) async {
          final direction = _requireString(a, 'direction');
          if (!kMcpScrollDirections.contains(direction)) {
            throw McpToolException('Unknown scroll direction: $direction');
          }
          final amount = _requireInt(a, 'amount');
          if (amount < 1 || amount > 50) {
            throw McpToolException('amount must be between 1 and 50.');
          }
          final x = _requireInt(a, 'x'), y = _requireInt(a, 'y');
          return input(
              a,
              () => backend.scroll(sid(a), x, y, direction, amount,
                  display: _optionalInt(a, 'display'),
                  modifiers: _modifiers(a)));
        },
      ),
      _Tool(
        'type_text',
        'Type text through the remote keyboard input path. Use this when '
            'the app needs per-character input events or cannot accept paste. '
            'Prefer `paste_text` for long text, code and PowerShell prompts '
            'when clipboard sharing and application paste are available. '
            'For `ssh.exe` in the classic Windows console, prefer this tool: '
            'Ctrl+V may reach the remote terminal as literal ^V instead of pasting. '
            'Default delay_ms is 0 (send at once); add a delay only when '
            'the app needs paced input. Each '
            'line break (LF, CRLF or CR) is normally pressed as Enter, which '
            'may submit a single-line field or form. On Wayland, text containing '
            'non-ASCII characters is sent as one whole text batch: delay_ms '
            'is ignored and normalized line breaks are pasted as text rather '
            'than pressed as Enter. This avoids the peer clipboard being '
            'overwritten between asynchronous pastes. Terminals may execute '
            'pasted newlines immediately. PowerShell 5.1 with PSReadLine '
            'may ignore this Unicode keyboard input. If this tool returns ok '
            'but the text is missing, incomplete or garbled in the target app, '
            'use `paste_text` instead of repeatedly retrying keyboard input. '
            'If paste is unavailable and the app drops fast keyboard input, '
            'set `delay_ms` to 20-30 to type one character at a time '
            '(slower, at most $kMcpMaxTypeChars '
            'characters and 60 seconds per call). Check the result with '
            '`screenshot_after_ms`. Needs agent control.',
        {
          'session_id': _sessionIdProp,
          'text': {'type': 'string'},
          'delay_ms': {
            'type': 'integer',
            'description': 'Pause between characters, 0 to 200. Default 0 '
                '(send everything at once). Ignored for a Wayland text batch '
                'containing non-ASCII characters.',
          },
          'display': {
            'type': 'integer',
            'description': 'Display captured by `screenshot_after_ms`, '
                'default 0.',
          },
          'screenshot_after_ms': _screenshotAfterProp,
        },
        ['session_id', 'text'],
        _input,
        (a) async {
          final value = _requireString(a, 'text');
          final delay = _optionalInt(a, 'delay_ms').clamp(0, 200);
          if (delay > 0 && value.runes.length > kMcpMaxTypeChars) {
            throw McpToolException('`text` is longer than $kMcpMaxTypeChars '
                'characters; split it into several calls.');
          }
          // Clients give up on a call long before 1000 slow characters finish.
          if (delay * value.runes.length > 60000) {
            throw McpToolException('Typing this with `delay_ms` $delay takes '
                'over 60 seconds; split it into several calls.');
          }
          return input(
              a, () => backend.typeText(sid(a), value, delayMs: delay));
        },
      ),
      _Tool(
        'paste_text',
        'Prefer this tool for long text, code and PowerShell prompts when '
            'clipboard sharing and application paste are available; no need '
            'to try `type_text` first. Also use it when `type_text` input is '
            'missing, incomplete or garbled even though the tool returned ok. '
            'Windows PowerShell 5.1 with PSReadLine can ignore typed Unicode '
            'and leave the prompt empty. Put text on the remote clipboard '
            'and paste with Ctrl+V (Command+V on macOS). For apps that block '
            'paste or need per-character input events, use `type_text`. '
            'It replaces '
            'the remote user\'s clipboard. Clipboard delivery is asynchronous '
            'and not acknowledged by the peer; verify the pasted text before '
            'submitting it. Line breaks are pasted unchanged and terminals '
            'may execute them immediately. To review a command first, paste '
            'one line without a line break, then press VK_RETURN. Where '
            'Ctrl+V does not paste (Linux terminals or a legacy console), '
            'prefer `type_text`. In particular, `ssh.exe` in the classic '
            'Windows console may send literal ^V to the remote terminal. '
            'Alternatively, set `paste` false and paste with the app\'s own '
            'shortcut or a right click. Fails if clipboard sharing is off '
            'for the session. Needs '
            'agent control.',
        {
          'session_id': _sessionIdProp,
          'text': {'type': 'string'},
          'paste': {
            'type': 'boolean',
            'description': 'Press the paste shortcut, default true. False only '
                'sets the clipboard.',
          },
          'display': {
            'type': 'integer',
            'description': 'Display captured by `screenshot_after_ms`, '
                'default 0.',
          },
          'screenshot_after_ms': _screenshotAfterProp,
        },
        ['session_id', 'text'],
        _input,
        (a) async {
          final value = _requireString(a, 'text');
          final paste = a['paste'] ?? true;
          if (paste is! bool) {
            throw McpToolException('Missing or invalid argument: paste');
          }
          return input(a, () => backend.pasteText(sid(a), value, paste: paste));
        },
      ),
      _Tool(
        'press_key',
        'Press a key, optionally with modifiers, e.g. key `VK_C` with '
            'modifiers [`ctrl`]. `action` `down` holds the key and `up` '
            'releases it. Linux peers do not support holding ordinary keys; '
            'use `press` on Linux. Always release what '
            'you hold. Modifier keys cannot be held this way: pass '
            '`modifiers` to the input that needs them. `Meta` is the Windows '
            'or Command key. The modifiers `command`, `win` and `meta` '
            'all name that same key. `shift` '
            'does not change a letter or digit key into a capital or symbol: '
            'use `type_text` for those characters. Common navigation names '
            'such as End, Home, PageUp, PageDown and ArrowLeft are also '
            'accepted. Needs agent control.',
        {
          'session_id': _sessionIdProp,
          'key': {
            'type': 'string',
            'description': 'A key name such as VK_RETURN, VK_TAB, VK_ESCAPE, '
                'VK_BACK, VK_DELETE, VK_SPACE, VK_HOME, VK_END, VK_PRIOR, '
                'VK_NEXT, VK_LEFT, VK_UP, VK_F5, VK_A or '
                'VK_0, or a single character.',
          },
          'modifiers': _modifiersProp,
          'action': {
            'type': 'string',
            'enum': kMcpKeyActions.toList(),
            'description': 'Default `press`: down then up.',
          },
          'display': {
            'type': 'integer',
            'description': 'Display captured by `screenshot_after_ms`, '
                'default 0.',
          },
          'screenshot_after_ms': _screenshotAfterProp,
        },
        ['session_id', 'key'],
        _input,
        (a) async {
          final mods = _modifiers(a);
          final key = mcpKeyName(_requireString(a, 'key'));
          if (!isValidMcpKey(key)) {
            throw McpToolException(
                'Unknown key: $key. Use a name like VK_RETURN, VK_TAB, VK_ESCAPE, '
                'VK_BACK, VK_LEFT, VK_F5 or VK_A, or a single character.');
          }
          final action = a['action'] ?? 'press';
          if (!kMcpKeyActions.contains(action)) {
            throw McpToolException('Unknown key action: $action');
          }
          if (action != 'press' && kMcpModifierKeys.contains(key)) {
            throw McpToolException(
                'A modifier key cannot be held across calls: the remote side '
                'resets modifiers on every input. Pass `modifiers` to the '
                'input that needs it instead.');
          }
          return input(
              a,
              () => backend.pressKey(sid(a), key, mods,
                  action: action as String));
        },
      ),
      _Tool(
        'remote_action',
        'Send a session toolbar action that ordinary keys cannot express. '
            '`ctrl_alt_del` sends Ctrl+Alt+Del (the secure attention '
            'sequence), e.g. to reach the Windows sign-in screen. '
            '`lock_screen` locks the remote session. `os_password` sends the '
            'OS password saved for this peer through its guarded OS login '
            'path; you never see the password. Requires Windows or macOS '
            '1.5.1 or newer; older and other peers are refused. The peer '
            'types it and presses Enter only at its login or lock screen. '
            'Show the sign-in screen first. Success means the action was '
            'sent, not that the OS accepted it; check a screenshot. '
            'Ctrl+Alt+Del requires Windows secure attention support or Linux. '
            'Needs agent control and remote keyboard permission.',
        {
          'session_id': _sessionIdProp,
          'action': {
            'type': 'string',
            'enum': kMcpRemoteActions.toList(),
          },
          'display': {
            'type': 'integer',
            'description': 'Display captured by `screenshot_after_ms`, '
                'default 0.',
          },
          'screenshot_after_ms': _screenshotAfterProp,
        },
        ['session_id', 'action'],
        _input,
        (a) async {
          final action = _requireString(a, 'action');
          if (!kMcpRemoteActions.contains(action)) {
            throw McpToolException('Unknown action: $action');
          }
          return input(a, () => backend.remoteAction(sid(a), action));
        },
      ),
      _Tool(
        'disconnect',
        'Close a remote desktop session. Needs agent control.',
        {'session_id': _sessionIdProp},
        ['session_id'],
        _input,
        (a) async {
          await backend.disconnect(sid(a));
          return text('ok');
        },
      ),
      _Tool(
        'run_command',
        'Run a shell command on the remote computer and return its output '
            'and exit code, instead of typing it and reading the screen. '
            'Needs agent control. The user approves each command unless '
            'automatic approval of commands is enabled. It runs in a separate '
            'RustDesk terminal connection that reuses the login of this '
            'session and does not show on the remote screen: a new '
            'PowerShell without profile on Windows, the login shell on macOS '
            'and Linux, as the user the '
            'remote RustDesk opens terminals for, usually the signed-in user. '
            'The peer needs RustDesk 1.4.1 or newer with the terminal '
            'permission enabled. stdout and stderr arrive together as terminal '
            'text with escape sequences removed. There is no input: on '
            'Windows a prompt fails, elsewhere a command that waits for input '
            'runs until it is stopped. On Windows the exit code is the last '
            'native exit code if not 0, else 1 when the command recorded a '
            'PowerShell error, even one hidden with `-ErrorAction '
            'SilentlyContinue` (use `Ignore` to leave it out). One '
            'command per peer at a time, and not while a RustDesk terminal '
            'window to that peer is open. Waits up to `timeout_ms`; if the '
            'command is still running then, or still waiting for approval, '
            'call get_command_output with the returned `job_id`.',
        {
          'session_id': _sessionIdProp,
          'command': {
            'type': 'string',
            'description': 'The command, at most $kMcpMaxCommandChars '
                'characters. Several lines are run as one script.',
          },
          'timeout_ms': {
            'type': 'integer',
            'description': 'Milliseconds to wait for the command to finish, '
                '0 to 20000. Default 20000. The command keeps running after.',
          },
        },
        ['session_id', 'command'],
        _input,
        (a) async {
          final command = _requireString(a, 'command');
          if (command.length > kMcpMaxCommandChars) {
            throw McpToolException('`command` is longer than '
                '$kMcpMaxCommandChars characters.');
          }
          final timeout = a['timeout_ms'] == null
              ? 20000
              : _requireInt(a, 'timeout_ms').clamp(0, 20000);
          return structured(
              await backend.runCommand(sid(a), command, timeoutMs: timeout));
        },
        outputSchema: _commandSchema,
      ),
      _Tool(
        'get_command_output',
        'Get the state and new output of a command started by run_command. '
            'Each result holds the output since the previous one for that job. '
            'With `wait_ms` it waits for the command to end. `stop` ends the '
            'command and its shell first.',
        {
          'job_id': {
            'type': 'string',
            'description': 'Job id returned by `run_command`.',
          },
          'wait_ms': {
            'type': 'integer',
            'description': 'Milliseconds to wait, 0 to 20000. Default 0.',
          },
          'stop': {
            'type': 'boolean',
            'description': 'End the command. Default false.',
          },
        },
        ['job_id'],
        _safeWrite,
        (a) async {
          final stop = a['stop'] ?? false;
          if (stop is! bool) {
            throw McpToolException('Missing or invalid argument: stop');
          }
          return structured(await backend.commandOutput(
              _requireString(a, 'job_id'),
              waitMs: _optionalInt(a, 'wait_ms').clamp(0, 20000),
              stop: stop));
        },
        outputSchema: _commandSchema,
      ),
      for (final upload in [true, false])
        _Tool(
          upload ? 'upload_file' : 'download_file',
          upload
              ? 'Copy a file or folder from this computer to the remote '
                  'computer through a RustDesk file transfer connection that '
                  'reuses the login of this session. $_kTransferNote'
              : 'Copy a file from the remote computer to this computer '
                  'through a RustDesk file transfer connection that reuses the '
                  'login of this session. $_kTransferNote',
          {
            'session_id': _sessionIdProp,
            'local_path': {
              'type': 'string',
              'description': upload
                  ? 'Absolute path of the file or folder on this computer.'
                  : 'Absolute path on this computer to write the file to, '
                      'including its name. Its folder must exist.',
            },
            'remote_path': {
              'type': 'string',
              'description': upload
                  ? 'Absolute path on the remote computer to copy to, '
                      'including the file or folder name, e.g. '
                      r'C:\Users\Public\Desktop\report.pdf.'
                  : 'Absolute path of the file on the remote computer.',
            },
            'overwrite': {
              'type': 'boolean',
              'description': 'Replace files that already exist. Default false: '
                  'they are skipped and listed in `skipped_existing`.',
            },
            'timeout_ms': {
              'type': 'integer',
              'description': 'Milliseconds to wait for the transfer to end, '
                  '0 to 20000. Default 20000. It keeps running after.',
            },
          },
          ['session_id', 'local_path', 'remote_path'],
          _input,
          (a) async {
            final overwrite = a['overwrite'] ?? false;
            if (overwrite is! bool) {
              throw McpToolException('Missing or invalid argument: overwrite');
            }
            final timeout = a['timeout_ms'] == null
                ? 20000
                : _requireInt(a, 'timeout_ms').clamp(0, 20000);
            return structured(await backend.transferFile(sid(a),
                upload: upload,
                localPath: _requireString(a, 'local_path'),
                remotePath: _requireString(a, 'remote_path'),
                overwrite: overwrite,
                timeoutMs: timeout));
          },
          outputSchema: _transferSchema,
        ),
      _Tool(
        'get_transfer',
        'Get the state of a transfer started by upload_file or download_file. '
            'With `wait_ms` it waits for the transfer to end. `stop` cancels '
            'it.',
        {
          'transfer_id': {
            'type': 'string',
            'description': 'Transfer id returned by upload_file or '
                'download_file.',
          },
          'wait_ms': {
            'type': 'integer',
            'description': 'Milliseconds to wait, 0 to 20000. Default 0.',
          },
          'stop': {
            'type': 'boolean',
            'description': 'Cancel the transfer. Default false.',
          },
        },
        ['transfer_id'],
        _safeWrite,
        (a) async {
          final stop = a['stop'] ?? false;
          if (stop is! bool) {
            throw McpToolException('Missing or invalid argument: stop');
          }
          return structured(await backend.transferStatus(
              _requireString(a, 'transfer_id'),
              waitMs: _optionalInt(a, 'wait_ms').clamp(0, 20000),
              stop: stop));
        },
        outputSchema: _transferSchema,
      ),
      _Tool(
        'list_windows',
        'List the top-level windows on a Windows peer with their handle, '
            'title, program, position in display pixels, state and which one '
            'has the focus. Faster than reading a screenshot to find a window. '
            '$_kWindowToolsNote',
        {'session_id': _sessionIdProp},
        ['session_id'],
        _readOnly,
        (a) async => structured(await windowsUi(
            sid(a), 'MCP: list the windows (UI Automation)', {'op': 'list'})),
      ),
      _Tool(
        'read_window',
        'List the controls of one window on a Windows peer: buttons, fields, '
            'list items, menus and text, each with an `id`, type, name, value, '
            'position in display pixels and the `actions` act_element can do '
            'with it. Use it to find what to click or fill in without a '
            'screenshot. Controls that are scrolled out of view are left out '
            'unless `include_offscreen` is set. A window that runs as '
            'administrator shows almost nothing: Windows hides it from this '
            'tool, so use a screenshot there. $_kWindowToolsNote',
        {
          'session_id': _sessionIdProp,
          'window': _windowProp,
          'name': {
            'type': 'string',
            'description': 'Only controls whose name or value contains this '
                'text, case ignored. Wildcards * and ? are allowed.',
          },
          'type': {
            'type': 'string',
            'description': 'Only controls of this type, e.g. Button, Edit, '
                'ListItem, MenuItem, CheckBox, TabItem.',
          },
          'max_elements': {
            'type': 'integer',
            'description': 'At most this many controls, 1 to 300. Default '
                '100. `more` tells when some were left out.',
          },
          'include_offscreen': {
            'type': 'boolean',
            'description': 'Also list controls that are not visible. Default '
                'false.',
          },
        },
        ['session_id', 'window'],
        _readOnly,
        (a) async {
          final offscreen = a['include_offscreen'] ?? false;
          if (offscreen is! bool) {
            throw McpToolException(
                'Missing or invalid argument: include_offscreen');
          }
          final name = a['name'] == null ? '' : _requireString(a, 'name');
          final type = a['type'] == null ? '' : _requireString(a, 'type');
          final window = _requireInt(a, 'window');
          return structured(await windowsUi(sid(a), 'MCP: read window $window '
              '(UI Automation)', {
            'op': 'read',
            'window': window,
            'name': name,
            'type': type,
            'max': a['max_elements'] == null
                ? 100
                : _requireInt(a, 'max_elements').clamp(1, 300),
            'offscreen': offscreen,
          }));
        },
      ),
      _Tool(
        'act_element',
        'Act on a control from read_window, or on the window itself when '
            '`element` is left out, without moving the mouse: `invoke` '
            'presses a button or menu item, `toggle` a check box, `select` a '
            'list or tab item, `expand` and `collapse` a tree or combo box, '
            '`set_value` replaces the text of a field, `focus` moves the '
            'keyboard focus there. For the window: `focus`, `close`, '
            '`minimize`, `maximize` and `restore`. It returns once the action '
            'is done, or after 5 seconds with `finished` false, e.g. when it '
            'opened a dialog that waits. Check the result with read_window or '
            'a screenshot. Needs agent control. $_kWindowToolsNote',
        {
          'session_id': _sessionIdProp,
          'window': _windowProp,
          'element': {
            'type': 'string',
            'description': 'The control `id` from read_window. Ids change when '
                'a window is rebuilt; read it again if one is not found.',
          },
          'action': {
            'type': 'string',
            'enum': _kElementActions,
          },
          'value': {
            'type': 'string',
            'description': 'The text for `set_value`.',
          },
        },
        ['session_id', 'window', 'action'],
        _input,
        (a) async {
          final action = _requireString(a, 'action');
          if (!_kElementActions.contains(action)) {
            throw McpToolException('Invalid action: $action');
          }
          final element =
              a['element'] == null ? '' : _requireString(a, 'element');
          if (element.isNotEmpty &&
              !RegExp(r'^-?\d+(\.-?\d+)*$').hasMatch(element)) {
            throw McpToolException('Invalid element id: $element');
          }
          if (element.isEmpty &&
              !const ['focus', 'close', 'minimize', 'maximize', 'restore']
                  .contains(action)) {
            throw McpToolException('`$action` needs an `element`.');
          }
          final value = a['value'] == null ? '' : _requireString(a, 'value');
          if (action == 'set_value' && a['value'] == null) {
            throw McpToolException('`set_value` needs a `value`.');
          }
          final window = _requireInt(a, 'window');
          final target =
              element.isEmpty ? 'window' : 'control $element in window';
          return structured(await windowsUi(
              sid(a),
              'MCP: $action $target $window (UI Automation)',
              {
                'op': 'act',
                'window': window,
                'element': element,
                'action': action,
                'value': value,
              }));
        },
      ),
      _Tool(
        'wait_for',
        'Wait until the remote screen changes, or until it stops changing, '
            'and return a screenshot. Use it instead of guessing a '
            '`screenshot_after_ms` delay, e.g. while a window opens or a '
            'program installs. `until` `change` (default) compares with the '
            'last screenshot you received of this display, so a change that '
            'already happened since then counts, and then waits for the '
            'screen to settle. Without an earlier screenshot it compares with '
            'its first capture. `stable` waits until two captures in a row '
            'match. `region` limits the comparison to part of the display. '
            'Small changes such as a blinking caret are ignored. Returns at '
            '`timeout_ms` at the latest with the newest screenshot; `changed` '
            'and `stable` tell what happened. Allowed in either mode.',
        {
          'session_id': _sessionIdProp,
          'display': {
            'type': 'integer',
            'description':
                'Choose an index in the session\'s screenshot_displays. Default 0.',
          },
          'until': {
            'type': 'string',
            'enum': kMcpWaitConditions.toList(),
            'description': 'Default `change`.',
          },
          'region': {
            'type': 'object',
            'properties': {
              'x': _xProp,
              'y': _yProp,
              'width': {'type': 'integer'},
              'height': {'type': 'integer'},
            },
            'required': ['x', 'y', 'width', 'height'],
            'description': 'Part of the display to watch, in remote screen '
                'pixels. Default the whole display.',
          },
          'timeout_ms': {
            'type': 'integer',
            'description': 'Longest wait, 0 to 20000. Default 10000.',
          },
        },
        ['session_id'],
        _readOnly,
        _waitFor,
        outputSchema: {
          'type': 'object',
          'properties': {
            'display': {'type': 'integer'},
            'changed': {'type': 'boolean'},
            'stable': {'type': 'boolean'},
            'elapsed_ms': {'type': 'integer'},
          },
          'required': ['display', 'changed', 'stable', 'elapsed_ms'],
        },
      ),
    ];
  }

  Future<Map<String, dynamic>> _waitFor(Map<String, dynamic> a) async {
    final sessionId = _requireString(a, 'session_id');
    final display = _optionalInt(a, 'display');
    final until = a['until'] ?? 'change';
    if (!kMcpWaitConditions.contains(until)) {
      throw McpToolException('Unknown until: $until');
    }
    final region = _region(a);
    final timeout = a['timeout_ms'] == null
        ? 10000
        : _requireInt(a, 'timeout_ms').clamp(0, 20000);
    final started = DateTime.now();
    final deadline = started.add(Duration(milliseconds: timeout));
    Future<McpThumbnail> thumbnail(List<int> png) async {
      try {
        return await mcpThumbnail(png);
      } catch (_) {
        throw McpToolException('Could not compare screenshots.');
      }
    }

    final last = until == 'change' ? _lastScreen['$sessionId/$display'] : null;
    var image = await _capture(sessionId, display);
    var current = await thumbnail(image.pngBytes);
    final reference = last == null ? current : await thumbnail(last);
    var changed = mcpScreenChanged(reference, current, region: region);
    var stable = false;
    while (true) {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) break;
      await Future.delayed(
          left < kMcpWaitInterval ? left : kMcpWaitInterval);
      image = await _capture(sessionId, display);
      final next = await thumbnail(image.pngBytes);
      final moved = mcpScreenChanged(current, next, region: region);
      current = next;
      if (until == 'change' && !changed) {
        changed = mcpScreenChanged(reference, current, region: region);
      } else if (moved) {
        changed = true;
      } else {
        stable = true;
        break;
      }
    }
    return {
      'content': [
        ..._imageContent(image, display),
        {
          'type': 'text',
          'text': stable
              ? (changed
                  ? 'The screen changed and then stopped changing.'
                  : 'The screen did not change.')
              : (changed
                  ? 'The screen was still changing at the timeout.'
                  : 'The screen did not change before the timeout.'),
        },
      ],
      'structuredContent': {
        'display': display,
        'changed': changed,
        'stable': stable,
        'elapsed_ms': DateTime.now().difference(started).inMilliseconds,
      },
    };
  }

  List<Map<String, dynamic>> _imageContent(McpImage image, int display,
      {({int width, int height})? remoteSize}) {
    final size = pngSize(image.pngBytes);
    return [
      {
        'type': 'image',
        'data': base64Encode(image.pngBytes),
        'mimeType': 'image/png',
      },
      if (size != null)
        {
          'type': 'text',
          'text': remoteSize == null
              ? 'Display $display: ${size.width}x${size.height} px. '
                  'Mouse coordinates are pixels in this image.'
              : 'Display $display: image ${size.width}x${size.height} px, '
                  'remote ${remoteSize.width}x${remoteSize.height} px. '
                  'Mouse coordinates use remote pixels: multiply image x by '
                  '${remoteSize.width / size.width} and image y by '
                  '${remoteSize.height / size.height}.',
        },
    ];
  }

  Future<Map<String, dynamic>?> handle(Object? message) async {
    if (message is! Map<String, dynamic>) {
      return _error(null, -32600, 'Invalid Request');
    }
    final id = message['id'];
    final method = message['method'];
    if (method is! String) {
      // A response from the client to a server request; we send none.
      return id != null &&
              (message.containsKey('result') || message.containsKey('error'))
          ? null
          : _error(id, -32600, 'Invalid Request');
    }
    final isNotification = !message.containsKey('id');
    final params = message['params'] is Map<String, dynamic>
        ? message['params'] as Map<String, dynamic>
        : <String, dynamic>{};
    try {
      final result = await _dispatch(method, params);
      return isNotification
          ? null
          : {'jsonrpc': '2.0', 'id': id, 'result': result};
    } on _RpcError catch (e) {
      return isNotification ? null : _error(id, e.code, e.message);
    } catch (e) {
      return isNotification ? null : _error(id, -32603, 'Internal error: $e');
    }
  }

  Future<String?> handleRaw(String body) async {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return jsonEncode(_error(null, -32700, 'Parse error'));
    }
    if (decoded is List) {
      if (decoded.isEmpty) {
        return jsonEncode(_error(null, -32600, 'Invalid Request'));
      }
      final out = <Map<String, dynamic>>[];
      for (final m in decoded) {
        final r = await handle(m);
        if (r != null) out.add(r);
      }
      return out.isEmpty ? null : jsonEncode(out);
    }
    final r = await handle(decoded);
    return r == null ? null : jsonEncode(r);
  }

  Future<Map<String, dynamic>> _dispatch(
      String method, Map<String, dynamic> params) async {
    switch (method) {
      case 'initialize':
        final requested = params['protocolVersion'];
        return {
          'protocolVersion': kMcpSupportedProtocolVersions.contains(requested)
              ? requested
              : kMcpProtocolVersion,
          'capabilities': {
            'tools': {'listChanged': false},
          },
          'serverInfo': {'name': 'rustdesk', 'version': '1.0.0'},
          'instructions':
              'Controls remote computers through RustDesk together with a human. '
                  'Call `connect`, then `screenshot` to see the screen before '
                  'using mouse or keyboard tools. If a write is refused because '
                  'the human is in control, call `request_control`; call '
                  '`release_control` when you are done. Input tools accept '
                  '`screenshot_after_ms` to return a screenshot of the result. '
                  'To work faster, start programs and read system state with '
                  '`run_command` instead of clicking through menus, wait with '
                  '`wait_for` instead of fixed delays, and on Windows find and '
                  'press controls with `list_windows`, `read_window` and '
                  '`act_element` before falling back to screenshots and '
                  'coordinates. Pass `scale` to `screenshot` when a smaller '
                  'image is enough.',
        };
      case 'ping':
        return {};
      case 'tools/list':
        return {'tools': _tools.values.map((t) => t.toJson()).toList()};
      case 'tools/call':
        final name = params['name'];
        final tool = name is String ? _tools[name] : null;
        if (tool == null) {
          throw _RpcError(-32602, 'Unknown tool: $name');
        }
        final args = params['arguments'] is Map<String, dynamic>
            ? params['arguments'] as Map<String, dynamic>
            : <String, dynamic>{};
        try {
          return {...await tool.run(args), 'isError': false};
        } on McpToolException catch (e) {
          return {
            'content': [
              {'type': 'text', 'text': e.message}
            ],
            'isError': true,
          };
        }
      default:
        if (method.startsWith('notifications/')) return {};
        throw _RpcError(-32601, 'Method not found: $method');
    }
  }

  Map<String, dynamic> _error(Object? id, int code, String message) => {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      };
}

const Set<String> kMcpMouseActions = {
  'move',
  'click',
  'double_click',
  'right_click',
  'middle_click',
  'down',
  'up',
  'drag',
};

const Map<String, String> kMcpMouseButtons = {
  'left': 'left',
  'right': 'right',
  'middle': 'wheel',
};

const Set<String> kMcpScrollDirections = {'up', 'down', 'left', 'right'};

const Set<String> kMcpKeyActions = {'press', 'down', 'up'};

const Set<String> kMcpRemoteActions = {
  'ctrl_alt_del',
  'lock_screen',
  'os_password',
};

const Map<String, String> kMcpModifierKeyNames = {
  'ctrl': 'VK_CONTROL',
  'shift': 'VK_SHIFT',
  'alt': 'VK_MENU',
  'command': 'Meta',
};

const Map<String, String> kMcpModifierAliases = {
  'win': 'command',
  'meta': 'command',
};

final Set<String> kMcpKeyModifiers = {
  ...kMcpModifierKeyNames.keys,
  ...kMcpModifierAliases.keys,
};

const int kMcpMaxTypeChars = 1000;

const Set<String> kMcpWaitConditions = {'change', 'stable'};

const Duration kMcpWaitInterval = Duration(milliseconds: 500);

McpRegion? _region(Map<String, dynamic> a) {
  final r = a['region'];
  if (r == null) return null;
  if (r is! Map<String, dynamic>) {
    throw McpToolException(
        '`region` must be an object with x, y, width and height.');
  }
  final region = (
    x: _requireInt(r, 'x'),
    y: _requireInt(r, 'y'),
    width: _requireInt(r, 'width'),
    height: _requireInt(r, 'height'),
  );
  if (region.width < 1 || region.height < 1) {
    throw McpToolException('`region` needs a positive width and height.');
  }
  return region;
}

const Set<String> kMcpModifierKeys = {
  'VK_SHIFT',
  'VK_CONTROL',
  'VK_MENU',
  'Meta'
};

List<String> _modifiers(Map<String, dynamic> a) {
  final raw = a['modifiers'];
  if (raw == null) return const [];
  if (raw is! List) {
    throw McpToolException('`modifiers` must be an array of strings.');
  }
  for (final m in raw) {
    if (!kMcpKeyModifiers.contains(m)) {
      throw McpToolException('Unknown modifier: $m');
    }
  }
  return raw
      .cast<String>()
      .map((m) => kMcpModifierAliases[m] ?? m)
      .toSet()
      .toList();
}

class _RpcError implements Exception {
  final int code;
  final String message;
  _RpcError(this.code, this.message);
}

int _optionalInt(Map<String, dynamic> args, String key) =>
    args[key] == null ? 0 : _requireInt(args, key);

String? _optionalString(Map<String, dynamic> args, String key) {
  final v = args[key];
  if (v == null || v is String) return v as String?;
  throw McpToolException('Missing or invalid argument: $key');
}

String _requireString(Map<String, dynamic> args, String key) {
  final v = args[key];
  if (v is String && v.isNotEmpty) return v;
  throw McpToolException('Missing or invalid argument: $key');
}

int _requireInt(Map<String, dynamic> args, String key) {
  final v = args[key];
  if (v is int) return v;
  if (v is double && v == v.roundToDouble()) return v.toInt();
  throw McpToolException('Missing or invalid argument: $key');
}
