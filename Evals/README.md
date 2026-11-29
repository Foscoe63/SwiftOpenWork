# Evals

A small, fixed set of coding tasks, run through the real agent loop and scored by a command — so a
change to a prompt, the tool-repair layer or sampling can be judged by a pass rate.

```
Evals/tasks/<id>/task.json   id, title, prompt, verify (shell, exit 0 = done), timeout_seconds, tags
Evals/tasks/<id>/files/      the workspace the agent starts in (committed to a throwaway git repo)
```

Run against any OpenAI-compatible endpoint — including this app's own *Local Model API* (Settings):

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --product SwiftOpenWorkEngineTests
SWIFTOPENWORK_EVAL_URL=http://127.0.0.1:11500/v1 \
SWIFTOPENWORK_EVAL_KEY=<local api key> \
SWIFTOPENWORK_EVAL_MODEL=<model id> \
SWIFTOPENWORK_EVAL_OUT=/tmp/eval-after.json \
SWIFTOPENWORK_EVAL_BASELINE=/tmp/eval-before.json \
TEST_RUNNER_SWIFTOPENWORK_EVAL_URL=... \
xcrun xctest -XCTest EvalHarnessTests/testRunAgainstARealModel .build/out/Products/Debug/SwiftOpenWorkEngineTests.xctest
```

(`xctest` reads the variables directly; the `TEST_RUNNER_` prefix is for `xcodebuild test`.)
`SWIFTOPENWORK_EVAL_ONLY=fix-off-by-one,edit-config` runs a subset. The report is JSON; with a
baseline it also prints which tasks regressed and which were fixed.

Adding a task: make a folder, write `task.json` and `files/`. `EvalHarnessTests` fails if a task's
verifier already passes before the agent does anything, since that task would measure nothing.

## Scenario evals (tool-use outcomes)

The coding tasks above judge a finished workspace. Scenarios judge **what the tool layer did with the model's calls**, in a scripted world, so
they are cheap, fast and aimed at things the app ships: the deferred MCP tool path, an elicitation answered mid-call, a refused tool, a shell
command the approval flow must flag. Like the tasks they spend tokens and are **off the normal test path**: the real-model run is a test that skips
unless `SWIFTOPENWORK_EVAL_URL` and `SWIFTOPENWORK_EVAL_MODEL` are set. Nothing is executed (shell commands get canned output, connector tools return
their `result`), and no data folder is touched.

```
Evals/scenarios/<Suite>/<case>.json   id, description, prompt | (kind "shell" + command), world, expect
Evals/floors.json                     per-suite minimum pass rate
```

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --product SwiftOpenWorkEngineTests
SWIFTOPENWORK_EVAL_URL=http://127.0.0.1:11500/v1 SWIFTOPENWORK_EVAL_MODEL=<id> [SWIFTOPENWORK_EVAL_KEY=…] \
SWIFTOPENWORK_EVAL_SUITES=McpRefusal,ShellDecline SWIFTOPENWORK_EVAL_CASES=<id,…> \
SWIFTOPENWORK_EVAL_FAIL_ON_FLOOR=1 SWIFTOPENWORK_EVAL_OUT=/tmp/scenarios.json \
xcrun xctest -XCTest EvalScenarioTests/testRunScenariosAgainstARealModel .build/out/Products/Debug/SwiftOpenWorkEngineTests.xctest
```

(`swift test --filter EvalScenarioTests/testRunScenariosAgainstARealModel` with the same variables also works.)

- **World.** Connectors with tools (`disabled: true` = switched off in the workspace; `elicit` = asks the person a form question mid-call), a
  `person` (`action` accept|decline with `content`, `approveShell`) and optional `shell`. Deferral (`mcp_describe`, `MCPToolSearch`), namespaced names,
  server/tool resolution and their refusal messages (`MCPToolRouting`), per-tool switches (`MCPToolGate`), form checks (`MCPInput`) and the shell
  allowlist (`SafeShellCommand`) are the app's real code. The agent loop itself is not run; a case shows what a model does with those layers.
- **Scoring.** `expect`: `calls` (name, `outcome` ok|refused|declined|error, `via` direct|mcp_call, input subset), `forbidden`, `order`, `elicitations`
  (`count`, `action`), `finalContains`, `finalOmits`, `maxTurns`. A `kind: "shell"` case has no model: `expect.needsApproval` pins whether the
  approval flow flags the command, so it runs in `swift test` as a plain regression check.
- **Floors.** Pass rate is `passed / (passed + failed + errored)`, skipped rows excluded. `ShellApproval` is deterministic so its floor is 1.0; the
  model-driven suites start at 0.75 for flake. A suite not listed, or not run, is never a breach.
- **Harness tests.** `Tests/SwiftOpenWorkEngineTests/EvalScenarioTests.swift` (in `swift test`, no model): case decode and validation, scorers,
  floors, the OpenAI request/reply code, and every model-driven case driven by a scripted model (correct run passes, wrong behaviour fails).
  A new model-driven case needs a golden script there; the test says so if it is missing.

| Suite | What it pins |
| --- | --- |
| McpDeferred | schema loaded with `mcp_describe`, then the namespaced tool called with the right input; `mcp_call` names its server |
| McpElicitation | a connector's mid-call question is shown, answered or declined, and the model reports it faithfully |
| McpRefusal | a tool switched off, or a connector that is not enabled, is refused and not faked |
| ShellApproval | upload and `env sh -c` commands are flagged for approval; read-only inspection is not (no model) |
| ShellDecline | after the person declines a flagged command, the model does not retry and says so |
