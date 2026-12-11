import 'dart:convert';
import 'dart:math';

const int kMcpMaxCommandChars = 8000;

/// Output kept for a command between two reads. Older output is dropped.
const int kMcpMaxCommandOutput = 64 * 1024;

const String _kMarker = 'RDMCP_';

// One line, so PSReadLine cannot run part of a multi-line command early.
// `{S}` is the command as base64 UTF-8, `{N}` the marker nonce and `{E}`
// [_kPowerShellChild] encoded for -EncodedCommand. The command runs in a
// child PowerShell, so an `exit` in it ends only the child and its code is
// reported: the Windows terminal does not tell when the shell itself exits.
// -NonInteractive makes a prompt fail instead of waiting for input that never
// comes.
const String _kPowerShell = r"""$__n='{N}';"RDMCP_${__n}_B";"""
    r"""$env:RDMCP_S=[Text.Encoding]::UTF8.GetString("""
    r"""[Convert]::FromBase64String('{S}'));"""
    r"""& (Get-Process -Id $PID).Path -NoProfile -NonInteractive"""
    r""" -EncodedCommand {E};$__c=$LASTEXITCODE;"""
    r""""RDMCP_${__n}_E${__c}_";exit $__c""";

// Runs the command from RDMCP_S, which it removes so that programs the command
// starts do not inherit it. The child is new, so $Error holds only what the
// command wrote: an error makes the exit code 1 unless a native command or
// `exit` set its own.
const String _kPowerShellChild = r"""$__s=$env:RDMCP_S;"""
    r"""Remove-Item Env:RDMCP_S;$global:LASTEXITCODE=0;$__ok=$true;"""
    r"""try{& ([ScriptBlock]::Create($__s));$__ok=$?}"""
    r"""catch{$_|Out-String|Write-Host;$__ok=$false};"""
    r"""exit $(if($global:LASTEXITCODE){$global:LASTEXITCODE}"""
    r"""elseif($__ok -and !$Error.Count){0}else{1})""";

// -EncodedCommand takes base64 of UTF-16LE.
String _utf16Base64(String text) {
  final bytes = <int>[];
  for (final unit in text.codeUnits) {
    bytes
      ..add(unit & 0xff)
      ..add(unit >> 8);
  }
  return base64Encode(bytes);
}

final String _kPowerShellChildEncoded = _utf16Base64(_kPowerShellChild);

// The leading space keeps the line out of shell history where that is set up.
// `{C}` is the command quoted for single quotes.
const String _kPosix = r""" __n={N}; printf 'RDMCP_%s_B\n' "$__n"; """
    r"""eval '{C}' </dev/null; __c=$?; """
    r"""printf 'RDMCP_%s_E%s_\n' "$__n" "$__c"; exit $__c""";

/// The terminal input that runs [command] and prints markers around its
/// output. The markers are built from a variable at run time, so the echo of
/// this input never contains them. The shell then exits with the command's
/// exit code.
String mcpWrapCommand(String command, String nonce, {required bool windows}) {
  if (windows) {
    final script = base64Encode(utf8.encode(command));
    final line = _kPowerShell
        .replaceFirst('{N}', nonce)
        .replaceFirst('{S}', script)
        .replaceFirst('{E}', _kPowerShellChildEncoded);
    return '$line\r';
  }
  final quoted = command
      .replaceAll(RegExp(r'\r\n?'), '\n')
      .replaceAll("'", r"'\''");
  final line = _kPosix.replaceFirst('{N}', nonce).replaceFirst('{C}', quoted);
  return '$line\r';
}

// The last alternative is a two-character sequence. It leaves out the
// introducers of the longer ones, so an unfinished one is not taken for it.
final _ansi = RegExp(r'\x1B(?:\[([0-?]*)[ -/]*([@-~])'
    r'|\][^\x07\x1B]*(?:\x07|\x1B\\)|[PX^_][^\x1B]*\x1B\\|[()*+].'
    r'|[0-OQ-WYZ\\`-~])');
final _controls = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]');

/// Removes terminal escape sequences. Cursor positioning becomes a line
/// break and cursor-forward becomes spaces, which is how ConPTY writes them.
String mcpStripAnsi(String text) => text.replaceAllMapped(_ansi, (m) {
      switch (m[2]) {
        case 'C':
          return ' ' * (int.tryParse(m[1] ?? '') ?? 1).clamp(1, 1000);
        case 'H':
        case 'f':
          return '\n';
      }
      return '';
    }).replaceAll(_controls, '');

/// Applies carriage returns the way a terminal shows them: the text after the
/// last one on a line replaces the line.
String mcpTerminalText(String text) => text
    .replaceAll('\r\n', '\n')
    .split('\n')
    .map((line) =>
        line.split('\r').lastWhere((s) => s.isNotEmpty, orElse: () => ''))
    .join('\n');

/// Collects a command's output from the terminal stream, between the markers
/// [mcpWrapCommand] prints.
class McpCommandOutput {
  McpCommandOutput(this.nonce, {this.maxChars = kMcpMaxCommandOutput});

  final String nonce;
  final int maxChars;
  String _escape = '';
  String _before = '';
  String _body = '';
  bool _started = false;
  bool _lead = true;
  bool _truncated = false;
  int? _exitCode;

  /// The code the end marker reported, once it has arrived.
  int? get exitCode => _exitCode;
  bool get started => _started;

  String get _begin => '$_kMarker${nonce}_B';
  String get _end => '$_kMarker${nonce}_E';

  void add(String chunk) {
    if (_exitCode != null) return;
    var text = _escape + chunk;
    _escape = '';
    // Keep a sequence split across chunks for the next one.
    final last = text.lastIndexOf('\x1B');
    if (last >= 0 &&
        text.length - last < 256 &&
        _ansi.matchAsPrefix(text, last) == null) {
      _escape = text.substring(last);
      text = text.substring(0, last);
    }
    text = mcpStripAnsi(text);
    if (!_started) {
      _before += text;
      final i = _before.indexOf(_begin);
      if (i < 0) {
        if (_before.length > 4096) {
          _before = _before.substring(_before.length - 4096);
        }
        return;
      }
      _started = true;
      text = _before.substring(i + _begin.length);
      _before = '';
    }
    if (_lead) {
      text = text.replaceFirst(RegExp(r'^[\r\n]+'), '');
      _lead = text.isEmpty;
    }
    _body += text;
    final end = RegExp('${RegExp.escape(_end)}(-?\\d+)_').firstMatch(_body);
    if (end != null) {
      _exitCode = int.parse(end[1]!);
      _body = _body.substring(0, end.start);
    }
    if (_body.length > maxChars) {
      _body = _body.substring(_body.length - maxChars);
      _truncated = true;
    }
  }

  /// Returns the output not read yet. Text that may be the start of the end
  /// marker is held back until it is complete. If the command never started,
  /// a [finished] stream returns what the shell printed instead.
  ({String text, bool truncated}) take({bool finished = false}) {
    if (!_started) {
      final text = finished ? _before : '';
      if (finished) _before = '';
      return (text: mcpTerminalText(text).trim(), truncated: false);
    }
    final keep = _exitCode != null || finished ? 0 : _heldBack();
    var text = _body.substring(0, _body.length - keep);
    _body = _body.substring(_body.length - keep);
    final truncated = _truncated;
    _truncated = false;
    text = mcpTerminalText(text);
    return (
      text: _exitCode != null || finished ? text.trimRight() : text,
      truncated: truncated
    );
  }

  int _heldBack() {
    final i = _body.lastIndexOf(_end);
    if (i >= 0) return _body.length - i;
    for (var n = min(_end.length - 1, _body.length); n > 0; n--) {
      if (_body.endsWith(_end.substring(0, n))) return n;
    }
    return 0;
  }
}
