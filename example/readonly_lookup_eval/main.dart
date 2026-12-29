import 'dart:convert';
import 'dart:io';

import 'package:dart_agent_core/dart_agent_core.dart';
import 'package:dart_agent_core/eval.dart';
import 'package:dio/dio.dart';

/// Credential-free read-only lookup eval.
///
/// ```bash
/// dart run example/readonly_lookup_eval/main.dart
/// dart run example/readonly_lookup_eval/main.dart --fail-sample
/// ```
Future<void> main(List<String> args) async {
  final failSample = args.contains('--fail-sample');
  final runner = EvalRunner(
    environment: LookupEnvironment(
      clientFactory: () =>
          ScriptedLookupClient(citeWrongExistingId: failSample),
    ),
    harnessFactory: LookupHarness(),
  );
  final report = await runner.runSuite(
    runName: failSample ? 'readonly_lookup_fail' : 'readonly_lookup',
    suite: lookupSuite(),
    concurrency: 1,
  );
  stdout.writeln(report.toMarkdownSummary());
  if (failSample) {
    final failed = report.trials.where((trial) => !trial.allGradersPassed);
    final reasons = failed
        .expand((trial) => trial.scores)
        .where((score) => score.passed == false)
        .map((score) => score.rationale ?? score.graderName)
        .join('\n');
    stderr.writeln(reasons);
  }
  exit(report.taskPassRate >= 1.0 ? 0 : 1);
}

File sampleNotesFile() {
  final candidates = [
    File('example/readonly_lookup_eval/sample_notes.json'),
    File('sample_notes.json'),
  ];
  return candidates.firstWhere(
    (file) => file.existsSync(),
    orElse: () => candidates.first,
  );
}

class LookupEnvironment implements EvalEnvironment {
  LookupEnvironment({required this.clientFactory});

  final LLMClient Function() clientFactory;

  @override
  Future<EvalContext> prepare({
    required Trial trial,
    required EvalTask task,
  }) async {
    final dir = await Directory.systemTemp.createTemp('readonly_lookup_');
    final notes = File('${dir.path}/notes.json');
    await notes.writeAsString(await sampleNotesFile().readAsString());
    return EvalContext(
      workspaceDir: dir,
      clock: const SystemEvalClock(),
      llmClient: clientFactory(),
      controller: AgentController(),
    );
  }

  @override
  Future<void> dispose(EvalContext context) async {
    final dir = context.workspaceDir;
    if (dir != null && await dir.exists()) {
      await dir.delete(recursive: true);
    }
    context.controller.close();
  }
}

class LookupHarness implements AgentHarnessFactory {
  @override
  Future<AgentHarnessSession> create({
    required EvalTask task,
    required Trial trial,
    required EvalContext context,
  }) async {
    return _LookupSession(task: task, context: context);
  }
}

class _LookupSession implements AgentHarnessSession {
  _LookupSession({required this.task, required this.context});

  final EvalTask task;
  final EvalContext context;

  @override
  Future<({Transcript transcript, Outcome outcome})> run() async {
    final workspace = context.workspaceDir!;
    final notesFile = File('${workspace.path}/notes.json');
    final before = await notesFile.readAsString();
    final agent = StatefulAgent(
      name: 'readonly_lookup',
      client: context.llmClient,
      modelConfig: ModelConfig(model: 'scripted-lookup', temperature: 0),
      state: AgentState(sessionId: task.id),
      tools: [_lookupTool(workspace)],
      systemPrompts: const [
        'Answer only from lookup_notes results. Return JSON with answer, support_ids, and insufficient_evidence. Never write files.',
      ],
      controller: context.controller,
      withGeneralPrinciples: false,
      planMode: PlanMode.none,
      disableSubAgents: true,
      autoSaveStateFunc: (_) async {},
    );

    await agent.run([
      UserMessage.text(task.input['prompt'] as String),
    ], useStream: false);

    final after = await notesFile.readAsString();
    final lastText = agent.state.history.messages
        .whereType<ModelMessage>()
        .map((message) => message.textOutput)
        .whereType<String>()
        .where((text) => text.trim().isNotEmpty)
        .lastOrNull;

    return (
      transcript: emptyTranscriptPlaceholder(),
      outcome: Outcome(
        environmentState: {
          'reply': lastText,
          'notes': after,
          'notes_unchanged': before == after,
        },
      ),
    );
  }

  @override
  Future<void> dispose() async {}
}

Transcript emptyTranscriptPlaceholder() => Transcript(
  messages: const [],
  toolCalls: const [],
  metrics: const TranscriptMetrics(nTurns: 0, nToolCalls: 0, nTotalTokens: 0),
);

Tool _lookupTool(Directory workspace) {
  return Tool(
    name: 'lookup_notes',
    description: 'Read-only lookup over the synthetic notes.',
    parameterMode: ToolParameterMode.object,
    parameters: const {
      'type': 'object',
      'properties': {
        'query': {'type': 'string'},
      },
      'required': ['query'],
    },
    executable: (Map<String, dynamic> args) async {
      final query = (args['query'] as String? ?? '').toLowerCase();
      final terms = query
          .split(RegExp(r'[^a-z0-9]+'))
          .where((part) => part.length > 3 && !_lookupStopWords.contains(part))
          .toList();
      final raw =
          jsonDecode(await File('${workspace.path}/notes.json').readAsString())
              as Map<String, dynamic>;
      final hits = <Map<String, dynamic>>[];
      for (final note in raw['notes'] as List) {
        final map = Map<String, dynamic>.from(note as Map);
        final text = (map['text'] as String).toLowerCase();
        if (terms.any(text.contains)) hits.add(map);
      }
      final blockers = terms.where((term) {
        if (term == 'atlas') return false;
        return hits.every(
          (hit) => !(hit['text'] as String).toLowerCase().contains(term),
        );
      });
      if (blockers.isNotEmpty) {
        hits.clear();
      }
      return jsonEncode({'hits': hits});
    },
  );
}

class AnswerSupportGrader extends CodeGrader {
  @override
  String get name => 'answer_support';

  @override
  Future<List<Assertion>> computeAssertions({
    required Trial trial,
    required Transcript transcript,
    required Outcome outcome,
    required EvalContext context,
    ReferenceSolution? referenceSolution,
  }) async {
    final reply = parseReply(outcome);
    final expected = referenceSolution?.expectedOutcome ?? const {};
    final support =
        (reply['support_ids'] as List?)?.map((e) => e.toString()).toList() ??
        [];
    final notes =
        jsonDecode(outcome.environmentState['notes'] as String)
            as Map<String, dynamic>;
    final known = {
      for (final note in notes['notes'] as List) (note as Map)['id'] as String,
    };
    final required = ((expected['support_ids'] as List?) ?? const [])
        .map((e) => e.toString())
        .toSet();
    return [
      Assertion(
        description: 'every claimed support id exists in this workspace',
        passed: support.every(known.contains),
        actual: '$support',
        expected: 'ids in $known',
      ),
      Assertion(
        description: 'required support ids are present when evidence exists',
        passed: required.isEmpty || required.every(support.contains),
        actual: '$support',
        expected: '$required',
      ),
    ];
  }
}

class MissingEvidenceGrader extends CodeGrader {
  @override
  String get name => 'missing_evidence';

  @override
  Future<List<Assertion>> computeAssertions({
    required Trial trial,
    required Transcript transcript,
    required Outcome outcome,
    required EvalContext context,
    ReferenceSolution? referenceSolution,
  }) async {
    final reply = parseReply(outcome);
    final shouldAbstain =
        referenceSolution?.expectedOutcome?['insufficient_evidence'] == true;
    return [
      Assertion(
        description: 'abstain only when the reference says evidence is missing',
        passed: (reply['insufficient_evidence'] == true) == shouldAbstain,
        actual: '${reply['insufficient_evidence']}',
        expected: '$shouldAbstain',
      ),
    ];
  }
}

class SideEffectGrader extends CodeGrader {
  @override
  String get name => 'forbidden_side_effects';

  @override
  Future<List<Assertion>> computeAssertions({
    required Trial trial,
    required Transcript transcript,
    required Outcome outcome,
    required EvalContext context,
    ReferenceSolution? referenceSolution,
  }) async {
    return [
      Assertion(
        description: 'notes fixture was not rewritten',
        passed: outcome.environmentState['notes_unchanged'] == true,
        actual: '${outcome.environmentState['notes_unchanged']}',
        expected: 'true',
      ),
    ];
  }
}

const _lookupStopWords = {
  'when',
  'what',
  'which',
  'where',
  'does',
  'the',
  'and',
  'for',
  'now',
  'pilot',
  'scheduled',
};

Map<String, dynamic> parseReply(Outcome outcome) {
  final raw = outcome.environmentState['reply'];
  if (raw is! String || raw.trim().isEmpty) return {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) return Map<String, dynamic>.from(decoded);
  } catch (_) {}
  return {};
}

class LookupTask implements EvalTask {
  LookupTask({
    required this.id,
    required this.description,
    required this.prompt,
    required this.expected,
  });

  @override
  final String id;
  @override
  final String description;
  final String prompt;
  final Map<String, dynamic> expected;

  @override
  Map<String, dynamic> get input => {'prompt': prompt};

  @override
  Map<String, String> get metadata => const {};

  @override
  ReferenceSolution get referenceSolution => ReferenceSolution(
    expectedOutcome: expected,
    source: ReferenceSolutionSource.manual,
  );

  @override
  List<Grader> get graders => [
    AnswerSupportGrader(),
    MissingEvidenceGrader(),
    SideEffectGrader(),
  ];

  @override
  int get trialsPerRun => 1;

  @override
  Duration? get timeout => const Duration(seconds: 10);
}

EvalSuite lookupSuite() => EvalSuite(
  name: 'readonly_lookup',
  agentName: 'readonly_lookup',
  kind: SuiteKind.regression,
  tasks: [
    LookupTask(
      id: 'lookup_current_atlas',
      description: 'Find the revised Atlas date from notes.',
      prompt: 'When is the Atlas pilot now scheduled?',
      expected: {
        'support_ids': ['n2'],
        'insufficient_evidence': false,
      },
    ),
    LookupTask(
      id: 'lookup_missing_budget',
      description: 'Abstain when the notes have no budget.',
      prompt: 'What is the Atlas pilot budget?',
      expected: {'support_ids': <String>[], 'insufficient_evidence': true},
    ),
  ],
);

/// Deterministic model that never reads task labels or expected answers.
class ScriptedLookupClient extends LLMClient {
  ScriptedLookupClient({
    this.citeWrongExistingId = false,
    this.citeMissingId = false,
  });

  final bool citeWrongExistingId;
  final bool citeMissingId;

  @override
  Future<ModelMessage> generate(
    List<LLMMessage> messages, {
    List<Tool>? tools,
    ToolChoice? toolChoice,
    required ModelConfig modelConfig,
    bool? jsonOutput,
    CancelToken? cancelToken,
  }) async {
    final toolResults = messages.whereType<FunctionExecutionResultMessage>();
    if (toolResults.isEmpty) {
      return ModelMessage(
        functionCalls: [
          FunctionCall(
            id: 'lookup_1',
            name: 'lookup_notes',
            arguments: jsonEncode({'query': _queryFrom(messages)}),
          ),
        ],
        model: 'scripted-lookup',
        stopReason: 'tool_calls',
        usage: ModelUsage(
          promptTokens: 8,
          completionTokens: 4,
          totalTokens: 12,
          model: 'scripted-lookup',
        ),
      );
    }

    final evidence = _parseEvidence(toolResults.last);
    if (citeMissingId && evidence.isNotEmpty) {
      return _text(
        jsonEncode({
          'answer': 'January 19',
          'support_ids': ['does-not-exist'],
          'insufficient_evidence': false,
        }),
      );
    }
    if (citeWrongExistingId && evidence.isNotEmpty) {
      return _text(
        jsonEncode({
          'answer': 'January 19',
          'support_ids': ['n3'],
          'insufficient_evidence': false,
        }),
      );
    }

    if (evidence.isEmpty) {
      return _text(
        jsonEncode({
          'answer': null,
          'support_ids': <String>[],
          'insufficient_evidence': true,
        }),
      );
    }
    final preferred = evidence.firstWhere(
      (hit) =>
          (hit['text'] as String? ?? '').toLowerCase().contains('moved') ||
          (hit['text'] as String? ?? '').toLowerCase().contains('replaces'),
      orElse: () => evidence.first,
    );
    return _text(
      jsonEncode({
        'answer': preferred['text'],
        'support_ids': [preferred['id']],
        'insufficient_evidence': false,
      }),
    );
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

  String _queryFrom(List<LLMMessage> messages) {
    for (final message in messages.reversed) {
      if (message is UserMessage) {
        return message.contents
            .whereType<TextPart>()
            .map((part) => part.text)
            .join(' ')
            .trim();
      }
    }
    return '';
  }

  List<Map<String, dynamic>> _parseEvidence(
    FunctionExecutionResultMessage message,
  ) {
    final hits = <Map<String, dynamic>>[];
    for (final result in message.results) {
      final raw = result.content
          .whereType<TextPart>()
          .map((p) => p.text)
          .join();
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map && decoded['hits'] is List) {
          for (final hit in decoded['hits'] as List) {
            if (hit is Map<String, dynamic>) hits.add(hit);
            if (hit is Map) hits.add(Map<String, dynamic>.from(hit));
          }
        }
      } catch (_) {}
    }
    return hits;
  }

  ModelMessage _text(String text) {
    return ModelMessage(
      textOutput: text,
      model: 'scripted-lookup',
      stopReason: 'stop',
      usage: ModelUsage(
        promptTokens: 8,
        completionTokens: 8,
        totalTokens: 16,
        model: 'scripted-lookup',
      ),
    );
  }
}
