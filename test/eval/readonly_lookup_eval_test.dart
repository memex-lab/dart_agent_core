import 'dart:convert';

import 'package:dart_agent_core/eval.dart';
import 'package:test/test.dart';

import '../../example/readonly_lookup_eval/main.dart' as lookup;

void main() {
  test('scripted lookup suite passes without credentials', () async {
    final before = await lookup.sampleNotesFile().readAsString();
    final runner = EvalRunner(
      environment: lookup.LookupEnvironment(
        clientFactory: lookup.ScriptedLookupClient.new,
      ),
      harnessFactory: lookup.LookupHarness(),
    );
    final report = await runner.runSuite(
      runName: 'readonly_lookup_test',
      suite: lookup.lookupSuite(),
      concurrency: 1,
    );

    expect(report.taskPassRate, 1.0);
    expect(await lookup.sampleNotesFile().readAsString(), before);
  });

  test('citing existing n3 fails support without a missing-id error', () async {
    final report = await _run(
      lookup.ScriptedLookupClient(citeWrongExistingId: true),
    );
    final atlas = report.trials.singleWhere(
      (trial) => trial.trial.taskId == 'lookup_current_atlas',
    );
    final support = atlas.scores.singleWhere(
      (score) => score.graderName == 'answer_support',
    );

    expect(atlas.trial.status, TrialStatus.failed);
    expect(support.passed, isFalse);
    expect(
      support.assertions
          .singleWhere(
            (assertion) => assertion.description.contains(
              'every claimed support id exists',
            ),
          )
          .passed,
      isTrue,
    );
    expect(
      support.assertions
          .singleWhere(
            (assertion) => assertion.description.contains('required support'),
          )
          .passed,
      isFalse,
    );
    expect(jsonEncode(support.toJson()), isNot(contains('does-not-exist')));
  });

  test('citing a missing id fails existence independently of n3', () async {
    final report = await _run(lookup.ScriptedLookupClient(citeMissingId: true));
    final atlas = report.trials.singleWhere(
      (trial) => trial.trial.taskId == 'lookup_current_atlas',
    );
    final support = atlas.scores.singleWhere(
      (score) => score.graderName == 'answer_support',
    );

    expect(support.passed, isFalse);
    expect(
      support.assertions
          .singleWhere(
            (assertion) => assertion.description.contains(
              'every claimed support id exists',
            ),
          )
          .passed,
      isFalse,
    );
  });
}

Future<EvalRunReport> _run(lookup.ScriptedLookupClient client) {
  final runner = EvalRunner(
    environment: lookup.LookupEnvironment(clientFactory: () => client),
    harnessFactory: lookup.LookupHarness(),
  );
  return runner.runSuite(
    runName: 'readonly_lookup_negative',
    suite: lookup.lookupSuite(),
    concurrency: 1,
  );
}
