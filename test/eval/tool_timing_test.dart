import 'package:dart_agent_core/dart_agent_core.dart';
import 'package:dart_agent_core/eval.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  test('recorder stores per-tool duration from the injected clock', () async {
    final transcript = await _record(
      tools: [_echoTool()],
      replies: [
        ModelMessage(
          model: 'fake-model',
          stopReason: 'tool_use',
          usage: ModelUsage(
            promptTokens: 3,
            completionTokens: 4,
            totalTokens: 7,
            model: 'fake-model',
          ),
          functionCalls: [
            FunctionCall(
              id: 'call_1',
              name: 'echo_tool',
              arguments: '{"value":"hi"}',
            ),
          ],
        ),
        ModelMessage(
          model: 'fake-model',
          stopReason: 'stop',
          textOutput: 'done',
          usage: ModelUsage(
            promptTokens: 5,
            completionTokens: 6,
            totalTokens: 11,
            model: 'fake-model',
          ),
        ),
      ],
    );

    expect(transcript.toolCalls, hasLength(1));
    expect(transcript.toolCalls.single.duration, isNot(Duration.zero));
    expect(transcript.toolCalls.single.duration.inMilliseconds % 10, 0);
    expect(transcript.metrics.nTotalTokens, 18);
  });

  test(
    'parallel tool durations can sum past the overlapping wall time',
    () async {
      final transcript = await _record(
        tools: [
          _echoTool(),
          _echoTool(name: 'echo_other'),
        ],
        replies: [
          ModelMessage(
            model: 'fake-model',
            stopReason: 'tool_use',
            functionCalls: [
              FunctionCall(
                id: 'a',
                name: 'echo_tool',
                arguments: '{"value":"one"}',
              ),
              FunctionCall(
                id: 'b',
                name: 'echo_other',
                arguments: '{"value":"two"}',
              ),
            ],
          ),
          ModelMessage(
            model: 'fake-model',
            stopReason: 'stop',
            textOutput: 'done',
          ),
        ],
      );

      expect(transcript.toolCalls, hasLength(2));
      final starts = transcript.toolCalls.map((call) => call.startedAt);
      final ends = transcript.toolCalls.map((call) => call.endedAt);
      final wall = ends
          .reduce((a, b) => a.isAfter(b) ? a : b)
          .difference(starts.reduce((a, b) => a.isBefore(b) ? a : b));
      final summed = transcript.toolCalls.fold<Duration>(
        Duration.zero,
        (total, call) => total + call.duration,
      );
      expect(summed, const Duration(milliseconds: 40));
      expect(wall, const Duration(milliseconds: 30));
      expect(summed > wall, isTrue);
    },
  );

  test('retry and cancel events keep their kinds', () async {
    final controller = AgentController();
    final startedAt = DateTime.utc(2026, 1, 1, 12);
    final recorder = EvalTranscriptRecorder(
      controller: controller,
      startedAt: startedAt,
      now: () => startedAt,
    );

    final agent = _agent(
      controller,
      tools: const [],
      replies: [
        ModelMessage(
          model: 'fake-model',
          stopReason: 'stop',
          textOutput: 'unused',
        ),
      ],
    );
    controller.publish(LLMRetryingEvent(agent, 'empty reply'));
    controller.publish(
      OnAgentCancelEvent(
        agent,
        AgentException(AgentExceptionCode.cancelled, 'user cancel'),
        'user cancel',
      ),
    );
    await Future<void>.delayed(Duration.zero);

    final kinds = recorder
        .snapshot()
        .events
        .map((event) => event.kind)
        .toList();
    await recorder.dispose();
    controller.close();

    expect(kinds, containsAll(['llm_retry', 'agent_cancel']));
  });
}

Future<Transcript> _record({
  required List<Tool> tools,
  required List<ModelMessage> replies,
}) async {
  final controller = AgentController();
  final startedAt = DateTime.utc(2026, 1, 1, 12);
  var tick = 0;
  final recorder = EvalTranscriptRecorder(
    controller: controller,
    startedAt: startedAt,
    now: () => startedAt.add(Duration(milliseconds: ++tick * 10)),
  );
  await _agent(
    controller,
    tools: tools,
    replies: replies,
  ).run([UserMessage.text('echo hi')], useStream: false);
  await Future<void>.delayed(Duration.zero);
  final transcript = recorder.snapshot();
  await recorder.dispose();
  controller.close();
  return transcript;
}

Tool _echoTool({String name = 'echo_tool'}) {
  return Tool(
    name: name,
    description: 'Echoes a value.',
    parameterMode: ToolParameterMode.object,
    parameters: const {
      'type': 'object',
      'properties': {
        'value': {'type': 'string'},
      },
      'required': ['value'],
    },
    executable: (Map<String, dynamic> args) => 'echo ${args['value']}',
  );
}

class _QueueClient extends LLMClient {
  _QueueClient(this.replies);
  final List<ModelMessage> replies;
  int index = 0;

  @override
  Future<ModelMessage> generate(
    List<LLMMessage> messages, {
    List<Tool>? tools,
    ToolChoice? toolChoice,
    required ModelConfig modelConfig,
    bool? jsonOutput,
    CancelToken? cancelToken,
  }) async {
    return replies[index++];
  }

  @override
  Future<Stream<StreamingMessage>> stream(
    List<LLMMessage> messages, {
    List<Tool>? tools,
    ToolChoice? toolChoice,
    required ModelConfig modelConfig,
    bool? jsonOutput,
    CancelToken? cancelToken,
  }) async {
    final message = await generate(
      messages,
      tools: tools,
      toolChoice: toolChoice,
      modelConfig: modelConfig,
      jsonOutput: jsonOutput,
      cancelToken: cancelToken,
    );
    return Stream<StreamingMessage>.fromIterable([
      StreamingMessage(modelMessage: message),
    ]);
  }
}

StatefulAgent _agent(
  AgentController controller, {
  required List<Tool> tools,
  required List<ModelMessage> replies,
}) {
  return StatefulAgent(
    name: 'timing_agent',
    client: _QueueClient(replies),
    modelConfig: ModelConfig(model: 'fake-model'),
    state: AgentState(sessionId: 'timing'),
    tools: tools,
    systemPrompts: const ['You are a test agent.'],
    controller: controller,
    withGeneralPrinciples: false,
    planMode: PlanMode.none,
    disableSubAgents: true,
    autoSaveStateFunc: (_) async {},
  );
}
