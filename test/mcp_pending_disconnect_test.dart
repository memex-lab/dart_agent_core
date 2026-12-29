import 'dart:io';

import 'package:dart_agent_core/dart_agent_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    'disconnect while a tool is pending returns an error and cleans up',
    () async {
      final session = _hangSession();
      addTearDown(session.disconnect);
      await session.connect();

      final pending = session.callToolResult('hang', {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await session.disconnect();
      final result = await pending.timeout(const Duration(seconds: 5));

      expect(result.isError, isTrue);
      expect(session.isConnected, isFalse);
      expect(session.tools, isEmpty);
    },
  );

  test('reconnect after disconnect restores tools', () async {
    final session = McpSession(
      serverName: 'echo',
      config: McpConnectionConfig(
        serverName: 'echo',
        type: McpTransportType.stdio,
        command: Platform.resolvedExecutable,
        args: const ['run', 'test/fixtures/mcp_echo_server.dart'],
      ),
    );
    addTearDown(session.disconnect);

    await session.connect();
    expect(session.tools.map((tool) => tool.name), contains('echo'));
    await session.disconnect();
    expect(session.isConnected, isFalse);

    await session.connect();
    expect(session.isConnected, isTrue);
    final echoed = await session.callToolResult('echo', {'message': 'hi'});
    expect(echoed.isError, isFalse);
    expect(echoed.text, contains('echo:hi'));
  });

  test('stdio exit during a pending call returns an error', () async {
    final session = _hangSession();
    addTearDown(session.disconnect);
    await session.connect();

    final pending = session.callToolResult('hang', {});
    await session.disconnect();
    final result = await pending.timeout(const Duration(seconds: 5));
    expect(result.isError, isTrue);
  });

  test('concurrent echo calls keep their own results', () async {
    final session = McpSession(
      serverName: 'echo',
      config: McpConnectionConfig(
        serverName: 'echo',
        type: McpTransportType.stdio,
        command: Platform.resolvedExecutable,
        args: const ['run', 'test/fixtures/mcp_echo_server.dart'],
      ),
    );
    addTearDown(session.disconnect);
    await session.connect();

    final results = await Future.wait([
      session.callToolResult('echo', {'message': 'one'}),
      session.callToolResult('echo', {'message': 'two'}),
    ]);
    expect(results[0].isError, isFalse);
    expect(results[1].isError, isFalse);
    expect(results[0].text, contains('echo:one'));
    expect(results[1].text, contains('echo:two'));
  });

  test('call after disconnect throws and does not retry', () async {
    final session = McpSession(
      serverName: 'echo',
      config: McpConnectionConfig(
        serverName: 'echo',
        type: McpTransportType.stdio,
        command: Platform.resolvedExecutable,
        args: const ['run', 'test/fixtures/mcp_echo_server.dart'],
      ),
    );
    addTearDown(session.disconnect);
    await session.connect();
    await session.disconnect();

    await expectLater(
      session.callToolResult('echo', {'message': 'late'}),
      throwsStateError,
    );
    expect(session.isConnected, isFalse);
  });

  test('mutating tool is invoked once and is not retried', () async {
    final dir = Directory.systemTemp.createTempSync('mcp-mutate-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final log = File('${dir.path}/writes.log');
    final session = McpSession(
      serverName: 'hang',
      config: McpConnectionConfig(
        serverName: 'hang',
        type: McpTransportType.stdio,
        command: Platform.resolvedExecutable,
        args: ['run', 'test/fixtures/mcp_hang_server.dart', log.path],
      ),
    );
    addTearDown(session.disconnect);
    await session.connect();

    final result = await session.callToolResult('mutate', {});
    expect(result.isError, isFalse);
    expect(result.text, contains('writes:1'));
    expect(log.readAsLinesSync(), ['1']);
  });
}

McpSession _hangSession() {
  return McpSession(
    serverName: 'hang',
    config: McpConnectionConfig(
      serverName: 'hang',
      type: McpTransportType.stdio,
      command: Platform.resolvedExecutable,
      args: const ['run', 'test/fixtures/mcp_hang_server.dart'],
    ),
  );
}
