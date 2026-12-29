import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_agent_core/dart_agent_core.dart';
import 'package:dart_agent_core/eval.dart';
import 'package:dio/dio.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import '_helpers.dart';

const _canaryJournal = 'CANARY_JOURNAL_ATLAS_BUDGET_EUR_800';
const _canaryKey = 'sk-canary-test-key-do-not-export';
const _canaryPath = '/tmp/canary-workspace/Facts/card.md';

class _Call {
  _Call(this.path, this.body);
  final String path;
  final Object? body;
}

class _ScriptedAdapter implements HttpClientAdapter {
  _ScriptedAdapter({
    this.traceStatus = 200,
    this.scoreStatus = 200,
    this.delay = Duration.zero,
    this.failWithTimeout = false,
  });

  final int traceStatus;
  final int scoreStatus;
  final Duration delay;
  final bool failWithTimeout;
  final List<_Call> calls = [];
  int attempts = 0;
  int inFlight = 0;
  int maxInFlight = 0;

  List<_Call> get traceCalls => calls
      .where((call) => call.path.endsWith('/api/public/otel/v1/traces'))
      .toList();
  List<_Call> get scoreCalls =>
      calls.where((call) => call.path.endsWith('/api/public/scores')).toList();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<dynamic>? cancelFuture,
  ) async {
    attempts++;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      if (delay > Duration.zero) {
        if (cancelFuture != null) {
          await Future.any<void>([
            Future<void>.delayed(delay),
            cancelFuture.then((_) {}),
          ]);
        } else {
          await Future<void>.delayed(delay);
        }
      }
      if (failWithTimeout) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
          message: 'synthetic timeout',
        );
      }
      final path = options.uri.path;
      final raw = options.data is String
          ? options.data as String
          : jsonEncode(options.data);
      calls.add(_Call(path, jsonDecode(raw)));
      final status = path.endsWith('/api/public/scores')
          ? scoreStatus
          : traceStatus;
      return ResponseBody.fromString(
        '{}',
        status,
        headers: {
          'content-type': ['application/json'],
        },
      );
    } finally {
      inFlight--;
    }
  }

  @override
  void close({bool force = false}) {}
}

LangfuseConfig _cfg({
  int maxRetries = 0,
  Duration timeout = const Duration(seconds: 1),
}) => LangfuseConfig(
  host: 'https://example.invalid',
  publicKey: 'pk-test',
  secretKey: 'sk-test',
  environment: 'test',
  flushAt: 100,
  flushInterval: const Duration(seconds: 30),
  maxRetries: maxRetries,
  requestTimeout: timeout,
);

({LangfuseTraceExporter exporter, LangfuseClient client}) _exporter(
  _ScriptedAdapter adapter,
  LangfuseConfig cfg,
) {
  final dio = Dio(
    BaseOptions(
      connectTimeout: cfg.requestTimeout,
      sendTimeout: cfg.requestTimeout,
      receiveTimeout: cfg.requestTimeout,
      headers: {
        'Content-Type': 'application/json',
        'Authorization':
            'Basic ${base64.encode(utf8.encode('${cfg.publicKey}:${cfg.secretKey}'))}',
      },
      validateStatus: (_) => true,
    ),
  )..httpClientAdapter = adapter;
  final client = LangfuseClient(cfg, dio: dio);
  return (exporter: LangfuseTraceExporter(cfg, client: client), client: client);
}

void main() {
  test('rejected traces drop queued scores and log a warning', () async {
    final records = <LogRecord>[];
    final sub = Logger('LangfuseClient').onRecord.listen(records.add);
    addTearDown(sub.cancel);

    final adapter = _ScriptedAdapter(traceStatus: 400, scoreStatus: 200);
    final pair = _exporter(adapter, _cfg());
    await pair.exporter.onRunEnd(
      runName: 'r',
      suiteName: 's',
      aggregateScores: {'pass@1': 1.0},
    );
    await pair.exporter.dispose();

    expect(adapter.traceCalls, hasLength(1));
    expect(adapter.scoreCalls, isEmpty);
    expect(
      records.map((record) => record.message).join('\n'),
      contains('Dropped 1 Langfuse scores after the trace batch failed'),
    );
  });

  test('score 5xx retries stay bounded and then drop', () async {
    final adapter = _ScriptedAdapter(traceStatus: 200, scoreStatus: 503);
    final pair = _exporter(adapter, _cfg(maxRetries: 1));
    await pair.exporter.onRunEnd(
      runName: 'r',
      suiteName: 's',
      aggregateScores: {'pass@1': 1.0},
    );
    await pair.exporter.dispose();

    expect(adapter.traceCalls, hasLength(1));
    // attempt > maxRetries: first try plus one retry.
    expect(adapter.scoreCalls, hasLength(2));
  });

  test('timeouts retry up to maxRetries and then stop', () async {
    final adapter = _ScriptedAdapter(failWithTimeout: true);
    final pair = _exporter(adapter, _cfg(maxRetries: 1));
    await pair.exporter.onRunEnd(
      runName: 'r',
      suiteName: 's',
      aggregateScores: {'pass@1': 1.0},
    );
    await pair.exporter.dispose();

    expect(adapter.attempts, 2);
    expect(adapter.calls, isEmpty);
  });

  test('concurrent flush does not send the same batch twice', () async {
    final adapter = _ScriptedAdapter(delay: const Duration(milliseconds: 40));
    final pair = _exporter(adapter, _cfg());
    await pair.exporter.onRunEnd(
      runName: 'r',
      suiteName: 's',
      aggregateScores: {'pass@1': 1.0},
    );
    await Future.wait([pair.client.flush(), pair.client.flush()]);
    await pair.exporter.dispose();

    expect(adapter.traceCalls, hasLength(1));
    expect(adapter.scoreCalls, hasLength(1));
    expect(adapter.maxInFlight, 1);
  });

  test('shutdown during flush waits for the in-flight batch', () async {
    final adapter = _ScriptedAdapter(delay: const Duration(milliseconds: 50));
    final pair = _exporter(adapter, _cfg());
    await pair.exporter.onRunEnd(
      runName: 'r',
      suiteName: 's',
      aggregateScores: {'pass@1': 1.0},
    );
    final flush = pair.client.flush();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await pair.exporter.dispose();
    await flush;

    expect(adapter.traceCalls, hasLength(1));
    expect(adapter.scoreCalls, hasLength(1));
  });

  test('HTTP 207 on scores logs a warning and counts as accepted', () async {
    final records = <LogRecord>[];
    final sub = Logger('LangfuseClient').onRecord.listen(records.add);
    addTearDown(sub.cancel);

    final adapter = _ScriptedAdapter(traceStatus: 200, scoreStatus: 207);
    final pair = _exporter(adapter, _cfg());
    await pair.exporter.onRunEnd(
      runName: 'r',
      suiteName: 's',
      aggregateScores: {'pass@1': 1.0},
    );
    await pair.exporter.dispose();

    expect(adapter.scoreCalls, hasLength(1));
    expect(
      records.map((record) => record.message).join('\n'),
      contains('Langfuse partial-success (207)'),
    );
    expect(records.where((record) => record.level >= Level.SEVERE), isEmpty);
  });

  test('Langfuse generation spans include request canaries', () async {
    final adapter = _ScriptedAdapter();
    final pair = _exporter(adapter, _cfg());
    final trial = makeTrial(runName: 'r', suiteName: 's', taskId: 't');
    await pair.exporter.onTrialStart(trial, _StubTask());
    await pair.exporter.onLLMCall(
      trial: trial,
      requestMessages: [
        UserMessage.text('$_canaryJournal $_canaryKey $_canaryPath'),
      ],
      modelConfig: ModelConfig(model: 'scripted'),
      response: textReply('ok'),
      duration: const Duration(milliseconds: 4),
    );
    await pair.exporter.onTrialEnd(
      trial: trial,
      transcript: emptyTranscript(),
      outcome: const Outcome(environmentState: {'status': 'passed'}),
      scores: [okScore('ok')],
    );
    await pair.exporter.dispose();

    final exported = jsonEncode(
      adapter.calls.map((call) => call.body).toList(),
    );
    expect(exported, contains(_canaryJournal));
    expect(exported, contains(_canaryKey));
    expect(exported, contains(_canaryPath));
  });

  test(
    'JSONL llm_call omits request messages and keeps the response',
    () async {
      final dir = await Directory.systemTemp.createTemp('jsonl_canary_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final file = File('${dir.path}/trace.jsonl');
      final exporter = JsonlTraceExporter(file, append: false);
      final trial = makeTrial(runName: 'r', suiteName: 's', taskId: 't');
      await exporter.onLLMCall(
        trial: trial,
        requestMessages: [
          UserMessage.text('$_canaryJournal $_canaryKey $_canaryPath'),
        ],
        modelConfig: ModelConfig(model: 'scripted'),
        response: textReply('safe-reply'),
        duration: const Duration(milliseconds: 4),
      );
      await exporter.dispose();

      final text = await file.readAsString();
      expect(text, isNot(contains(_canaryJournal)));
      expect(text, isNot(contains(_canaryKey)));
      expect(text, isNot(contains(_canaryPath)));
      expect(text, contains('safe-reply'));
    },
  );
}

class _StubTask implements EvalTask {
  @override
  String get id => 't';
  @override
  String get description => 't';
  @override
  Map<String, dynamic> get input => const {};
  @override
  Map<String, String> get metadata => const {};
  @override
  ReferenceSolution? get referenceSolution => null;
  @override
  List<Grader> get graders => const [];
  @override
  int get trialsPerRun => 1;
  @override
  Duration? get timeout => null;
}
