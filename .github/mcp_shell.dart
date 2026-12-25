import 'dart:convert';
import 'dart:io';
import '../flutter/lib/mcp/mcp_command.dart';

void main(List<String> a) {
  final data = jsonDecode(File(a[1]).readAsStringSync()) as List;
  final out = data.map((d) {
    if (a[0] == 'wrap') {
      return [
        mcpWrapCommand(d, 'deadbeef', windows: a.length > 3),
        mcpCommandText(d)
      ];
    }
    final o = McpCommandOutput('deadbeef')..add(d);
    return [o.exitCode, o.take(finished: true).text];
  }).toList();
  File(a[2]).writeAsStringSync(jsonEncode(out));
}
