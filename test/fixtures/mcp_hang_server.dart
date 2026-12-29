import 'dart:async';
import 'dart:io';

import 'package:mcp_dart/mcp_dart.dart';

Future<void> main(List<String> args) async {
  final logPath = args.isEmpty ? null : args.first;
  var writes = 0;

  final server = McpServer(
    const Implementation(name: 'hang-test-server', version: '1.0.0'),
    options: const McpServerOptions(
      capabilities: ServerCapabilities(tools: ServerCapabilitiesTools()),
    ),
  );

  server.registerTool(
    'hang',
    description: 'Wait until the client disconnects.',
    inputSchema: JsonSchema.object(properties: {}),
    callback: (args, extra) async {
      await Completer<void>().future;
      return const CallToolResult(content: [TextContent(text: 'late')]);
    },
  );

  server.registerTool(
    'mutate',
    description: 'Increment a write counter.',
    inputSchema: JsonSchema.object(properties: {}),
    callback: (args, extra) async {
      writes++;
      if (logPath != null) {
        File(logPath).writeAsStringSync('$writes\n', mode: FileMode.append);
      }
      return CallToolResult.fromContent([TextContent(text: 'writes:$writes')]);
    },
  );

  await server.connect(StdioServerTransport());
}
