# Feature request: what an orchestrator needs from `malachi -mode rpc`

From: malachi-roc (`~/code/malachi-roc`), a Roc platform that runs malachi
agents as `malachi -mode rpc` child processes and orchestrates them. Its
first big client is a port of malachi-legion (`~/code/malachi-legion`).

Against: malachi v0.23.0 (`0fc064b`, "Give headless runs a budget").

**Status: shipped in malachi v0.24.0** (`033e196`): 1 (`prompt`'s `answer`,
the `answer` event, `get_answer`, `-answer-schema`), 2 (`-role`, `-tools`,
plus `-no-mcp`), 3 (`malachi -exec`, with a private `TMPDIR`), 4 (a note on
the last turn) and 5 (plan mode with a role says only that the workspace is
read-only; tool caches point into its temp directory). 6 is still open.

## Background

legion embeds malachi in-process (`coding.Options`) and uses Go-only
features. malachi-roc reaches malachi only through the RPC protocol and the
CLI, so whatever legion does through the Go API needs a way across the
process boundary. That boundary is the point: malachi-roc should not
depend on malachi's Go internals, and other RPC clients (malachi-desktop,
ACP-like hosts) benefit too.

Already sufficient over RPC (no work needed): `prompt`/`steer`/`abort`,
the event stream, run limits (`-max-turns`, `-max-tool-calls`,
`-max-cost`, `-timeout`, `run_limit_reached`), `add_readable_root`,
`add_writable_root`, `set_plan_mode` (a read-only workspace).

What malachi-roc does today without the features below is documented in
its README ("Where it differs from legion"); each gap here is a workaround
there.

Conventions to keep: new commands and events are malachi extensions to the
tau/Pi protocol and should be marked so in comments, like
`add_readable_root`; cover the wire format with `rpc/golden_test.go`
golden files; document flags and events in the README.

## 1. Structured answers over RPC (highest priority)

**Why.** legion's check writer, verifier and final reviewer return data
through `coding.Options.Answer` (an `AnswerSpec`: JSON Schema, tool name,
description); the run ends when the model calls the tool, and malachi
validates the answer and reminds a model that stops without answering
(`AnswerReminders`). Over RPC none of this exists, so malachi-roc asks the
model to end its reply with `VERDICT: pass|fail` / `SUMMARY:` lines and
parses text. That loses schema validation, the reminders, and rich fields
(legion's findings with severity, file and criterion; the checker's
criterion-to-test table; reviewer questions).

**Ask.** Let an RPC client give a run an `AnswerSpec` and receive the
validated answer.

Suggested shape (adjust to fit the protocol):

- `prompt` accepts an optional `answer` object:
  `{"schema": {...}, "tool": "answer", "description": "..."}`, applying
  to that run only. (Alternatively a session-level `set_answer` command;
  per-prompt fits orchestrators better, since one agent may be asked
  different things.)
- When the model answers, an `answer` event carries the validated value:
  `{"type": "answer", "tool": "answer", "answer": {...}}`, before
  `agent_settled`.
- A run that settles without a valid answer after the reminders says so:
  for example `{"type": "answer", "error": "no answer"}`, or a field on
  `agent_settled`. The client must be able to tell "answered" from "did not".
- Optionally `get_answer` returning the last run's answer, like
  `get_last_assistant_text`.
- A CLI equivalent for `-p`: `-answer-schema FILE` printing the answer
  JSON on stdout, would make it scriptable too.

**Done when:** an RPC client sends a prompt with a schema, gets exactly one
`answer` event whose value validates, and an invalid or missing answer is
reported rather than silently dropped. Golden tests cover both.

## 2. Role and tool selection at startup

**Why.** legion gives each role a system prompt opener (`Options.Role`)
and a tool list (`Options.Tools`: the scout and reviewer don't edit, the
spec agent writes one file). Over RPC malachi-roc can only prepend the role
text to the user prompt, and every agent gets every tool.

**Ask.** Expose `Options.Role` and `Options.Tools` to RPC (and `-p`)
sessions:

- `-role FILE` (or `-role-file`): replaces the system prompt's opening
  paragraph, as `Options.Role` does.
- `-tools read,grep,glob,bash`: the built-in tools offered, as
  `Options.Tools` (nil/absent: all).
- Reflect both in `get_state` so a client can confirm what it got.

**Done when:** `malachi -mode rpc -tools read,grep,glob -role r.md` offers
only those tools (a model calling `edit` gets no such tool), and the system
prompt opens with the file's text.

## 3. Sandboxed command execution without a model

**Why.** legion runs acceptance checks, the repository's quality gate and a
syntax check through `coding.RunCommand`: the same sandbox policy as an
agent's commands, with readable roots, a timeout, and env scrubbing. Over
the process boundary there is no way to do that, so malachi-roc confines
checks itself with bubblewrap, a different and weaker policy (no Landlock
or seccomp, a whole-filesystem read-only bind, home readable) that also
works only where `bwrap` is installed.

**Ask.** A CLI mode that runs one command under malachi's sandbox and
exits with its status, wrapping `coding.RunCommand`/`CommandOptions`:

```sh
malachi -exec -cwd DIR [-network on|off] [-readable DIR]... [-env NAME]... [-timeout 10m] -- bash .checks/check.sh
```

- stdout/stderr passed through as they arrive (or combined, as
  `CommandResult.Output` does: say which);
- exit status: the command's, with distinct statuses for "timed out" and
  "could not start / sandbox unavailable";
- `-sandbox off` refused or clearly marked, since the point is confinement.

**Done when:** a command run this way cannot write outside `-cwd` (plus
the default writable caches), cannot reach the network with
`-network off`, cannot read the home directory beyond `-readable` roots,
and its exit status comes back unchanged.

## 4. Bug: empty answer on the final, tool-less turn of a limited run

When a run reaches `-max-tool-calls` or `-max-turns`, malachi sends one
last turn without tools "so the model answers with what it has". With
`claude-haiku-5-5` that turn comes back with `stopReason: "stop"` and
empty content, so the run settles with no answer. Reproduce:

```sh
malachi -p -no-session -model claude-haiku-5-5 -max-tool-calls 1 -max-turns 3 -mode json \
  'Run `date`, then `uname -a`, then `ls`, each as a separate bash call, and summarise the three outputs.'
```

Observed: assistant `toolUse` (date), toolResult, assistant `stop` with
`[]` content, then `run_limit_reached`. Same with `-max-turns 2` alone.
Likely cause: the tool-less turn carries no instruction to wrap up (and
the history ends in tool use), so the model has nothing to say. A short
user or system note on that turn ("You've reached the run's limit; answer
now with what you have, without tools") would probably fix it. Please add
a regression test with a fake provider that returns empty content unless
told to answer.

**Done when:** the repro above ends with a non-empty assistant message.

## 5. Read-only runs without plan mode's prompt (lower priority)

**Why.** legion's verifier and final reviewer must not change the work they
judge. `set_plan_mode` enforces read-only in the sandbox, which is what we
want, but it also tells the model "plan mode is on", which frames the task
as planning. malachi-roc will try plan mode for these roles first.

**Ask.** Either confirm plan mode is the intended way to get a read-only
agent for review-style tasks, or add a `-read-only` flag (sandbox and tool
filter of plan mode, without its prompt). Also please confirm plan mode's
private temp dir is where tests a verifier runs would write (Go's build
cache, `__pycache__`), so they still work.

## 6. Later: decider and embedder

legion's stretch goals use `NewDecider` and `NewEmbedder`. No ask yet;
noting it so the RPC/CLI shape chosen above can extend to one-shot "decide
this" and "embed these" calls later.

## Priorities

1 (answers) and 4 (bug) unblock legion's port most directly; 2 and 3 close
the remaining fidelity and safety gaps; 5 and 6 can wait.
