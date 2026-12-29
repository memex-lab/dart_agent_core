# Read-only lookup eval

This example runs the eval harness without provider credentials. A scripted model calls a read-only `lookup_notes` tool against three synthetic notes, then returns JSON with `answer`, `support_ids`, and `insufficient_evidence`.

```bash
dart pub get
dart run example/readonly_lookup_eval/main.dart
```

A passing run prints a Markdown summary and exits 0.

To fail on a citation that exists but does not support the answer:

```bash
dart run example/readonly_lookup_eval/main.dart --fail-sample
```

That run cites `n3` (the SQLite note) for the current Atlas date. `n3` is a real note. It does not support January 19. The process exits nonzero.

A missing id such as `does-not-exist` is a different failure: the lookup never returned that id. The in-process test covers that case. `dart test` stays green because the negative cases are asserted there.

Offline success only shows that the harness, tool, and graders work. It does not measure live model quality.
