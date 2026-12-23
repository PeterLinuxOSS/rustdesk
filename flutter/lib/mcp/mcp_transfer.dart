import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/generated_bridge.dart'
    if (dart.library.html) 'package:flutter_hbb/web/bridge.dart';
import 'package:uuid/uuid.dart';

import 'mcp_dispatcher.dart';
import 'mcp_utils.dart';

// The connection carries one job, so its id only has to be unique there.
const int _kActId = 1;
const Duration _kOpenTimeout = Duration(seconds: 60);

/// One `upload_file` or `download_file` call. It runs in a file transfer
/// connection of its own, which the native side opens with the remote
/// session's login, and closes when the job ends.
class McpTransferJob {
  McpTransferJob(this.id, this.peerId,
      {required this.upload,
      required this.localPath,
      required this.remotePath,
      required this.overwrite,
      required this.isDir});

  final String id;
  final String peerId;
  final bool upload;
  final String localPath;
  final String remotePath;
  final bool overwrite;
  final bool isDir;

  /// `waiting_for_approval`, `connecting`, `running`, `done`, `failed` or
  /// `stopped`.
  String state = 'waiting_for_approval';
  String? message;
  int bytes = 0;
  int files = 0;
  double speed = 0;
  final List<String> skipped = [];

  final _done = Completer<void>();
  UuidValue? _transfer;

  /// Bytes now at the destination on this computer, or of the source here
  /// for an upload; 0 when it cannot be read.
  int _size() {
    try {
      final type = FileSystemEntity.typeSync(localPath);
      if (type == FileSystemEntityType.file) return File(localPath).lengthSync();
      if (type != FileSystemEntityType.directory) return 0;
      return Directory(localPath)
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .fold<int>(0, (sum, f) => sum + f.lengthSync());
    } catch (_) {
      return 0;
    }
  }
  StreamSubscription<EventToUI>? _events;
  Timer? _openTimer;
  bool _sent = false;

  bool get finished => _done.isCompleted;

  /// Opens the file transfer connection. [sessionId] and [grantId] identify
  /// the agent-controlled session whose login it reuses.
  void start(String sessionId, String grantId) {
    if (finished) return;
    final transfer = Uuid().v4obj();
    final error = bind.sessionAddMcpFileTransfer(
        sessionId: UuidValue(sessionId),
        grantId: grantId,
        transferSessionId: transfer);
    if (error.isNotEmpty) throw McpToolException(error);
    _transfer = transfer;
    state = 'connecting';
    _openTimer = Timer(_kOpenTimeout, () {
      _finish('failed',
          'The peer did not accept the file transfer connection. It may have '
          'file transfer disabled, or the connection could not be made.');
    });
    _events = bind.sessionStart(sessionId: transfer, id: peerId).listen(
        _onEvent,
        onError: (e) => _finish('failed', 'The file transfer failed: $e'),
        onDone: () =>
            _finish('failed', 'The file transfer connection closed.'));
  }

  void fail(String reason) => _finish('failed', reason);

  Future<void> stop() async {
    final transfer = _transfer;
    if (!finished && transfer != null && _sent) {
      try {
        await bind.sessionCancelJob(sessionId: transfer, actId: _kActId);
      } catch (e) {
        debugPrint('Failed to cancel the MCP transfer: $e');
      }
    }
    _finish('stopped', 'Stopped.');
  }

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

  Map<String, dynamic> snapshot() => {
        'transfer_id': id,
        'state': state,
        'direction': upload ? 'upload' : 'download',
        'local_path': localPath,
        'remote_path': remotePath,
        'bytes': bytes,
        if (files > 0) 'files': files,
        if (state == 'running' && speed > 0) 'bytes_per_second': speed.round(),
        if (skipped.isNotEmpty) 'skipped_existing': skipped,
        if (message != null) 'message': message,
      };

  void _onEvent(EventToUI message) {
    if (finished || message is! EventToUI_Event) return;
    if (message.field0 == 'close') {
      _finish('failed', 'The file transfer connection closed.');
      return;
    }
    final Map<String, dynamic> evt;
    try {
      evt = jsonDecode(message.field0) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (evt['id'] != null && evt['id'] != '$_kActId') {
      if (evt['name'] != 'msgbox' && evt['name'] != 'peer_info') return;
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
                'The file transfer connection was asked for credentials. It '
                    'reuses the login of the remote session, which is not '
                    'possible when that session was accepted on the remote '
                    'side.');
          case 'error':
            _finish(
                'failed',
                'The file transfer connection failed: '
                    '${status?.message ?? 'unknown error'}.');
          case 'waiting_for_remote_accept':
            this.message = 'Waiting for the person at the remote computer to '
                'accept the file transfer connection.';
        }
      case 'peer_info':
        if (_sent) return;
        _sent = true;
        state = 'running';
        this.message = null;
        _openTimer?.cancel();
        bind
            .sessionSendFiles(
                sessionId: _transfer!,
                actId: _kActId,
                path: upload ? localPath : remotePath,
                to: upload ? remotePath : localPath,
                fileNum: 0,
                includeHidden: true,
                isRemote: !upload,
                isDir: isDir)
            .catchError(
                (e) => _finish('failed', 'Could not start the transfer: $e'));
      case 'job_progress':
        bytes = double.tryParse('${evt['finished_size']}')?.round() ?? bytes;
        speed = double.tryParse('${evt['speed']}') ?? speed;
      case 'override_file_confirm':
        final fileNum = int.tryParse('${evt['file_num']}') ?? 0;
        if (!overwrite) skipped.add('${evt['read_path']}');
        bind
            .sessionSetConfirmOverrideFile(
                sessionId: _transfer!,
                actId: _kActId,
                fileNum: fileNum,
                needOverride: overwrite,
                remember: false,
                isUpload: evt['is_upload'] == 'true')
            .catchError((e) => _finish(
                'failed', 'Could not answer the overwrite question: $e'));
      case 'job_done':
        files = int.tryParse('${evt['file_num']}') ?? files;
        _finish('done', null);
      case 'job_error':
        final err = '${evt['err'] ?? 'unknown'}';
        // Declining to overwrite the only file ends the job with this error.
        if (err == 'skipped' && skipped.isNotEmpty) {
          _finish('done', 'Files that already exist were skipped.');
        } else {
          _finish('failed', 'The transfer failed: $err.');
        }
    }
  }

  void _finish(String state, String? reason) {
    if (finished) return;
    this.state = state;
    if (reason != null) message = reason;
    // Small files can finish before any progress event.
    if (state == 'done' && skipped.isEmpty) bytes = max(bytes, _size());
    _openTimer?.cancel();
    _done.complete();
    _events?.cancel();
    final transfer = _transfer;
    if (transfer == null) return;
    () async {
      try {
        await bind.sessionClose(sessionId: transfer);
      } catch (e) {
        debugPrint('Failed to close the MCP file transfer connection: $e');
      }
    }();
  }
}
