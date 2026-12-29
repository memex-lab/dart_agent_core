import 'package:dart_agent_core/dart_agent_core.dart';
import 'package:dart_agent_core/eval.dart';
import 'package:test/test.dart';

import '_helpers.dart';

void main() {
  test('missing required tool fails the trajectory grader', () async {
    final transcript = await _record([_toolTurn('c1', 'other_tool'), _stop()]);
    expect(transcript.toolCalls.map((call) => call.toolName), ['other_tool']);

    final score = await _grade(
      _RequiredToolsGrader(const ['lookup_notes']),
      transcript,
    );
    expect(score.passed, isFalse);
  });

  test('wrong tool order fails when order matters', () async {
    final transcript = await _record([
      _toolTurn('c1', 'write_file'),
      _toolTurn('c2', 'read_file'),
      _stop(),
    ]);
    expect(transcript.toolCalls.map((call) => call.toolName), [
      'write_file',
      'read_file',
    ]);

    final score = await _grade(
      _OrderedToolsGrader(const ['read_file', 'write_file']),
      transcript,
    );
    expect(score.passed, isFalse);
  });

  test('correct tool order passes', () async {
    final transcript = await _record([
      _toolTurn('c1', 'read_file'),
      _toolTurn('c2', 'write_file'),
      _stop(),
    ]);
    expect(transcript.toolCalls.map((call) => call.toolName), [
      'read_file',
      'write_file',
    ]);

    final score = await _grade(
      _OrderedToolsGrader(const ['read_file', 'write_file']),
      transcript,
    );
    expect(score.passed, isTrue);
  });

  test('repeated tool calls fail a once-only grader', () async {
    final transcript = await _record([
      _toolTurn('c1', 'lookup_notes'),
      _toolTurn('c2', 'lookup_notes'),
      _stop(),
    ]);
    expect(transcript.metrics.nToolCalls, 2);

    final score = await _grade(_OnceOnlyGrader('lookup_notes'), transcript);
    expect(score.passed, isFalse);
  });

  test(
    'parallel tools with distinct ids both appear in the transcript',
    () async {
      final transcript = await _record([
        ModelMessage(
          model: 'fake-model',
          stopReason: 'tool_use',
          functionCalls: [
            FunctionCall(
              id: 'a',
              name: 'lookup_notes',
              arguments: '{"query":"Atlas"}',
            ),
            FunctionCall(
              id: 'b',
              name: 'lookup_notes',
              arguments: '{"query":"Atlas"}',
            ),
          ],
        ),
        _stop(),
      ]);
      expect(transcript.toolCalls.map((call) => call.callId).toSet(), {
        'a',
        'b',
      });
      expect(transcript.metrics.nToolCalls, 2);
    },
  );

  test(
    'EvalRunner fails the trial when the recorded trajectory is wrong',
    () async {
      final runner = EvalRunner(
        environment: _TrajectoryEnvironment(),
        harnessFactory: _TrajectoryHarnessFactory(
          replies: [_toolTurn('c1', 'other_tool'), _stop()],
        ),
      );
      final report = await runner.runSuite(
        runName: 'trajectory_run',
        suite: EvalSuite(
          name: 'trajectory_suite',
          agentName: 'agent',
          kind: SuiteKind.regression,
          tasks: [_TrajectoryTask()],
        ),
        concurrency: 1,
      );

      expect(report.trials.single.trial.status, TrialStatus.failed);
      expect(report.trials.single.allGradersPassed, isFalse);
      expect(
        report.trials.single.transcript.toolCalls.single.toolName,
        'other_tool',
      );
    },
  );
}

Future<Transcript> _record(List<ModelMessage> replies) async {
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
    replies,
  ).run([UserMessage.text('run tools')], useStream: false);
  await Future<void>.delayed(Duration.zero);
  final transcript = recorder.snapshot();
  await recorder.dispose();
  controller.close();
  return transcript;
}

Future<Score> _grade(CodeGrader grader, Transcript transcript) {
  return grader.grade(
    trial: makeTrial(runName: 'r', suiteName: 's', taskId: 't'),
    transcript: transcript,
    outcome: const Outcome(environmentState: {}),
    context: EvalContext(
      clock: const SystemEvalClock(),
      llmClient: FakeLLMClient([textReply('unused')]),
      controller: AgentController(),
    ),
  );
}

ModelMessage _toolTurn(String id, String name) => ModelMessage(
  model: 'fake-model',
  stopReason: 'tool_use',
  functionCalls: [
    FunctionCall(id: id, name: name, arguments: '{"query":"Atlas"}'),
  ],
);

ModelMessage _stop() =>
    ModelMessage(model: 'fake-model', stopReason: 'stop', textOutput: 'done');

StatefulAgent _agent(AgentController controller, List<ModelMessage> replies) {
  return StatefulAgent(
    name: 'trajectory_agent',
    client: FakeLLMClient(replies),
    modelConfig: ModelConfig(model: 'fake-model'),
    state: AgentState(sessionId: 'trajectory'),
    tools: [
      for (final name in const [
        'lookup_notes',
        'read_file',
        'write_file',
        'other_tool',
      ])
        Tool(
          name: name,
          description: name,
          parameterMode: ToolParameterMode.object,
          parameters: const {
            'type': 'object',
            'properties': {
              'query': {'type': 'string'},
            },
          },
          executable: (Map<String, dynamic> args) => '$name:${args['query']}',
        ),
    ],
    systemPrompts: const ['You are a test agent.'],
    controller: controller,
    withGeneralPrinciples: false,
    planMode: PlanMode.none,
    disableSubAgents: true,
    autoSaveStateFunc: (_) async {},
  );
}

class _RequiredToolsGrader extends CodeGrader {
  _RequiredToolsGrader(this.required);
  final List<String> required;

  @override
  String get name => 'required_tools';

  @override
  Future<List<Assertion>> computeAssertions({
    required Trial trial,
    required Transcript transcript,
    required Outcome outcome,
    required EvalContext context,
    ReferenceSolution? referenceSolution,
  }) async {
    final names = transcript.toolCalls.map((call) => call.toolName).toSet();
    return [
      Assertion(
        description: 'required tools ran',
        passed: required.every(names.contains),
        actual: '$names',
        expected: '$required',
      ),
    ];
  }
}

class _OrderedToolsGrader extends CodeGrader {
  _OrderedToolsGrader(this.order);
  final List<String> order;

  @override
  String get name => 'tool_order';

  @override
  Future<List<Assertion>> computeAssertions({
    required Trial trial,
    required Transcript transcript,
    required Outcome outcome,
    required EvalContext context,
    ReferenceSolution? referenceSolution,
  }) async {
    final names = transcript.toolCalls.map((call) => call.toolName).toList();
    var cursor = 0;
    for (final name in names) {
      if (cursor < order.length && name == order[cursor]) cursor++;
    }
    return [
      Assertion(
        description: 'tools ran in the required order',
        passed: cursor == order.length,
        actual: '$names',
        expected: '$order',
      ),
    ];
  }
}

class _OnceOnlyGrader extends CodeGrader {
  _OnceOnlyGrader(this.toolName);
  final String toolName;

  @override
  String get name => 'once_only';

  @override
  Future<List<Assertion>> computeAssertions({
    required Trial trial,
    required Transcript transcript,
    required Outcome outcome,
    required EvalContext context,
    ReferenceSolution? referenceSolution,
  }) async {
    final count = transcript.toolCalls
        .where((call) => call.toolName == toolName)
        .length;
    return [
      Assertion(
        description: '$toolName ran once',
        passed: count == 1,
        actual: '$count',
        expected: '1',
      ),
    ];
  }
}

class _TrajectoryEnvironment implements EvalEnvironment {
  @override
  Future<EvalContext> prepare({
    required Trial trial,
    required EvalTask task,
  }) async {
    return EvalContext(
      clock: const SystemEvalClock(),
      llmClient: FakeLLMClient([textReply('unused')]),
      controller: AgentController(),
    );
  }

  @override
  Future<void> dispose(EvalContext context) async {
    context.controller.close();
  }
}

class _TrajectoryHarnessFactory implements AgentHarnessFactory {
  _TrajectoryHarnessFactory({required this.replies});
  final List<ModelMessage> replies;

  @override
  Future<AgentHarnessSession> create({
    required EvalTask task,
    required Trial trial,
    required EvalContext context,
  }) async {
    return _TrajectorySession(context.controller, replies);
  }
}

class _TrajectorySession implements AgentHarnessSession {
  _TrajectorySession(this.controller, this.replies);
  final AgentController controller;
  final List<ModelMessage> replies;

  @override
  Future<({Transcript transcript, Outcome outcome})> run() async {
    await _agent(
      controller,
      replies,
    ).run([UserMessage.text('run tools')], useStream: false);
    return (
      transcript: emptyTranscript(),
      outcome: const Outcome(environmentState: {'ok': true}),
    );
  }

  @override
  Future<void> dispose() async {}
}

class _TrajectoryTask implements EvalTask {
  @override
  String get id => 'trajectory_task';

  @override
  String get description => 'required lookup';

  @override
  Map<String, dynamic> get input => const {};

  @override
  Map<String, String> get metadata => const {};

  @override
  ReferenceSolution? get referenceSolution => null;

  @override
  List<Grader> get graders => [
    _RequiredToolsGrader(const ['lookup_notes']),
  ];

  @override
  int get trialsPerRun => 1;

  @override
  Duration? get timeout => const Duration(seconds: 5);
}
