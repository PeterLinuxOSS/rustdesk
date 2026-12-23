import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:window_manager/window_manager.dart';

import 'mcp_backend.dart';
import 'mcp_dispatcher.dart';
import 'mcp_input.dart';

/// Requests from `rustdesk --mcp` processes, relayed by the native listener.
const String _kMcpRequestEvent = 'mcp_request';

class McpServerManager {
  McpServerManager._();
  static final McpServerManager instance = McpServerManager._();

  RustDeskMcpBackend? _backend;
  McpDispatcher? _dispatcher;
  final _operations = McpOperationQueue();
  String? lastError;
  bool _listening = false;

  bool get running => _listening;

  /// The entry an MCP client needs to start this RustDesk over stdio.
  Map<String, dynamic> clientConfig() => {
        'mcpServers': {
          'rustdesk': {
            'command': Platform.resolvedExecutable,
            'args': ['--mcp'],
          }
        }
      };

  Future<void> sync() async {
    await _run(_sync);
  }

  Future<String?> _run(Future<void> Function() operation) =>
      _operations.run(() async {
        try {
          await operation();
          lastError = null;
        } catch (e) {
          lastError = '$e';
          debugPrint('Failed to update MCP server: $e');
        }
        return lastError;
      });

  Future<void> _sync() async {
    final enabled = mainGetLocalBoolOptionSync(kOptionEnableMcpServer) &&
        !bind.isIncomingOnly();
    if (!enabled) {
      await _stop();
      return;
    }
    if (_dispatcher != null) return;
    final backend = RustDeskMcpBackend(
        approveConnect: _askUser,
        approveCommand: _askCommand,
        approveTransfer: _askTransfer);
    _backend = backend;
    _dispatcher = McpDispatcher(backend);
    platformFFI.registerEventHandler(
        _kMcpRequestEvent, _kMcpRequestEvent, _onRequest);
    final error = await bind.mainStartMcpServer();
    if (error.isNotEmpty) {
      await _stop();
      throw error;
    }
    _listening = true;
  }

  Future<void> _onRequest(Map<String, dynamic> evt) async {
    final dispatcher = _dispatcher;
    final client = evt['client'];
    final body = evt['body'];
    if (dispatcher == null || client is! int || body is! String) return;
    final reply = await dispatcher.handleRaw(body);
    if (reply != null) await bind.mainMcpReply(client: client, body: reply);
  }

  /// The user took a session back from the agent in its window.
  Future<void> onControlTakenOver(String sessionId, String grantId) async {
    await _backend?.takeOver(sessionId, grantId);
  }

  Future<void> _stop() async {
    if (_dispatcher == null) return;
    final backend = _backend;
    _dispatcher = null;
    _backend = null;
    _listening = false;
    platformFFI.unregisterEventHandler(_kMcpRequestEvent, _kMcpRequestEvent);
    try {
      await bind.mainStopMcpServer();
    } finally {
      await backend?.stop();
    }
  }

  /// A dialog in a hidden, minimized or covered window would never be seen.
  Future<void> _showMainWindow() async {
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
    await RdPlatformChannel.instance.raiseWindow();
  }

  Future<bool?> _askUser(String peerId) async {
    final context = globalKey.currentContext;
    if (context == null) return false;
    await _showMainWindow();
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(translate('MCP connection request')),
        content: Text(translate(
            'An MCP client wants to connect to {$peerId} and take initial control. Your input is blocked until you take over. Allow?')),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(translate('Cancel'))),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(translate('OK'))),
        ],
      ),
    );
    // Remove this dialog only, even if other routes were pushed above it.
    final allowed = await navigator
        .push(route)
        .then<bool?>((allowed) => allowed ?? false)
        .timeout(const Duration(seconds: 60), onTimeout: () {
      if (route.isActive) navigator.removeRoute(route);
      return null;
    });
    return allowed;
  }

  Future<bool?> _askCommand(String peerId, String command) => _askText(
      command,
      'MCP command request',
      'An MCP client wants to run this command on {$peerId} and read its output. Allow?');

  Future<bool?> _askTransfer(String peerId, String description) => _askText(
      description,
      'MCP file transfer request',
      'An MCP client wants to copy files between this computer and {$peerId}. Allow?');

  // `translate` looks up a text with `{value}` as `{}` and puts the value back.
  Future<bool?> _askText(String detail, String title, String question) async {
    final context = globalKey.currentContext;
    if (context == null) return false;
    await _showMainWindow();
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(translate(title)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(translate(question)),
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240, maxWidth: 560),
              child: SingleChildScrollView(
                child: SelectableText(detail,
                    style: const TextStyle(fontFamily: 'monospace')),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(translate('Cancel'))),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(translate('OK'))),
        ],
      ),
    );
    return navigator
        .push(route)
        .then<bool?>((allowed) => allowed ?? false)
        .timeout(const Duration(seconds: 60), onTimeout: () {
      if (route.isActive) navigator.removeRoute(route);
      return null;
    });
  }
}
