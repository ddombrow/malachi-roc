# malachi-roc

A [Roc](https://www.roc-lang.org/) platform for orchestrating coding agents
run by [malachi](../malachi). Roc code starts agents, gives them work, and
decides what happens next; the Rust host runs the agents concurrently.

```roc
app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Agent
import pf.Stdout

main! = |_args| {
	cfg = { ..Agent.config, model: "opencode-go/claude-haiku-5-5", session: False }
	var $pending = []
	for question in ["What is this repo for?", "Which crates does it use?"] {
		agent = Agent.spawn!(cfg)?
		agent.prompt!(question)?           # returns at once; the agent works in the background
		$pending = $pending.append(agent)
	}
	while !$pending.is_empty() {
		match Agent.wait_any!($pending, 0) {   # whichever finishes first
			Finished(agent, Ok(text)) => { ... }
			...
		}
	}
	Ok({})
}
```

## How it works

```text
Roc app ──hosted calls──▶ Rust host (tokio) ──JSONL over stdio──▶ malachi -mode rpc   (one per agent)
```

- **Agents are processes.** Each agent is a `malachi -mode rpc` child that the
  host speaks malachi's RPC protocol to. malachi keeps its own rules (one run
  at a time, the sandbox, project trust), and a crashed agent doesn't take the
  others with it. `src/agents.rs` is backend-agnostic, so an in-process
  backend can be added beside `src/rpc.rs` later without changing the Roc API.
- **Roc runs on one thread; the host does the concurrency.** `prompt!` starts
  a run and returns. `wait!`, `wait_any!`, `wait_all!` and `next_event!`
  block until something happens, with optional timeouts.

## Watching a run

Every run writes `runs/<UTC time>-<pid>/trace.jsonl`: one JSON event per
line for everything the agents did (prompts, tool calls, replies, token
usage, how each run ended) and what the program did with them (spawned,
steered, aborted, closed). Set `MALACHI_ROC_RUNS` to put runs elsewhere, or
`MALACHI_ROC_TRACE=off` to skip the trace.

`Viewer.serve!("127.0.0.1:7777")` puts the run on a web page: a card per
agent with its timeline, tokens and cost, updated live over one
server-sent-event stream ([Datastar](https://data-star.dev) patches the cards
in place). A working agent's card has a box to steer it and a button to
abort it. `Viewer.hold!({})` keeps the page up after the program's work is
done, until Ctrl-C. `Viewer.replay!(trace, addr)` serves a finished run,
read-only; `just view` does that for the latest run (`tools/view/main.roc`).

The page is written in Roc: `platform/Ui.roc` folds events into agent cards
and renders them, and turns each new event into Datastar patches. It's pure;
the host calls it and only does transport (HTTP, SSE framing, the trace,
the controls) plus Markdown-to-HTML for replies. `viewer/` is that transport,
with no Roc in it.

### Writing pages: `Html` and `Datastar`

Pages are built as trees with `pf.Html` and rendered to text once, at the
end; `pf.Datastar` makes Datastar's attributes. The rules, so pages stay
safe as they grow:

- **Text is escaped when rendered.** `H.text(s)` and attribute values are
  always escaped; there is no `esc` to forget. The one way in for HTML is
  `H.raw(s)`, for HTML that is already safe (the host's rendered Markdown,
  an SVG), so checking a page for injection means reading its `raw`s.
- **A signal is a value.** `D.signal("reason${id}")` names it once; the same
  value goes to `D.init_text` (starts it), `D.bind` (the input), `D.blank` /
  `D.ref` (expressions) and the `D.post([...])` path that names it.
- **Paths are segments.** `D.post(["act", "decide", id, choice])`
  URL-encodes each one.
- **Prose boxes** are `Pages.markdown_box`: a textarea bound to a signal,
  with a Markdown editor drawn over it by
  [OverType](https://github.com/panphora/overtype) (MIT, `viewer/assets/overtype.min.js`)
  and legion's glue (`viewer/assets/editor.js`), which copies edits into the
  textarea so the signal follows. Without the scripts the textarea works
  as it is.
- **Optional parts** are `H.when(cond, node)` or `H.none`; Roc builds the
  node either way, so use `if` when building it could fail.

```roc
import pf.Html as H
import pf.Datastar as D

reason = D.signal("reason${id}")
H.section([H.class("checkpoint"), D.init_text(reason)], [
    H.textarea([D.bind(reason), H.rows(3)], []),
    H.button([D.on_click(D.post(["act", "decide", id, "revise", reason.name])), D.disabled_when(D.blank(reason))], [H.text("Revise")]),
]).render()
```

legion's pages (`apps/legion/Pages.roc`) and the agent viewer
(`platform/Ui.roc`) are both written this way.

### From another machine (Tailscale)

`MALACHI_ROC_VIEWER_ADDR` overrides the address a program passes to
`Viewer.serve!`, and `just view` uses it too. To watch from your tailnet,
bind to this machine's Tailscale address:

```sh
MALACHI_ROC_VIEWER_ADDR=$(tailscale ip -4):7777 just run watch opencode-go/claude-haiku-5-5
# then open http://<machine>.<tailnet>.ts.net:7777/ from any device on the tailnet
```

Only the tailnet can reach that address (and WireGuard encrypts it), but
anyone on the tailnet can steer and abort your agents: the viewer has no
login of its own. For HTTPS instead, keep the viewer on localhost and let
Tailscale proxy it: `tailscale serve --bg --https=7777 http://127.0.0.1:7777`
(as yourself, once you are Tailscale's operator: `sudo tailscale set
--operator=$USER`, run once, is the only sudo involved).
`just tailnet --model=opencode-go/claude-haiku-5-5` does that for legion: it runs
`legion run` with its viewer on `127.0.0.1:7777` (`MALACHI_ROC_PORT`), shared
at `https://<machine>.<tailnet>.ts.net:7777/`; `just untailnet` stops sharing.
Tailscale sends the whole serve config on each change, and only root may
send one holding a path or Unix socket share, so if your machine already has
one, `tailscale serve` is refused even for its operator. `just tailnet` then
binds the viewer to the tailnet address instead, over plain HTTP, and says so.

## The `Agent` module

| Function | What it does |
| --- | --- |
| `Agent.spawn!(cfg)` | start an agent (`Agent.config` holds the defaults) |
| `Agent.models!({})` | the models malachi can run, as provider and id (its `get_available_models`, asked once in the background; empty until answered) |
| `agent.prompt!(msg)` | start a run; fails if one is in progress |
| `agent.wait!()`, `agent.wait_for!(ms)` | the run's final reply, or why it failed |
| `agent.ask!(msg)` | prompt and wait |
| `agent.prompt_for!(msg, spec)`, `agent.ask_for!(msg, spec)` | the same, asking for an answer that fits a JSON Schema (`{ schema, description }`) |
| `agent.answer!()` | the latest run's answer, a `JsonValue`, or `NoAnswer(why)` |
| `agent.usage!()` | what the latest run used: `{ model, turns, tokens, cost, ms }` (so far, while it runs) |
| `Agent.wait_any!(agents, ms)` | the first agent to finish, with its result |
| `Agent.wait_all!(agents)` | every agent's result, in list order |
| `Agent.next_event!(agents, ms)` | `RunStarted`, `ToolStarted`, `ToolEnded`, `Replied`, `LimitReached`, `Answered`, `NoAnswer`, `Settled`, `Failed`, `Exited` |
| `agent.steer!(msg)` | redirect a run in progress before its next model call |
| `agent.abort!()` | stop a run in progress (it fails with "aborted") |
| `agent.close!()` | stop the agent's process (all are stopped when `main!` returns) |

An app can publish pages of its own beside the agent viewer:
`Viewer.publish!(path, title, body)` (a page at `/` becomes the front page;
the agents move to `/agents`), with buttons whose actions it collects with
`Viewer.actions!`, `Viewer.toast!` for messages, `Viewer.go!(tab, path)`
to send the tab that posted an action to another page (each page load has
its own `tab` signal, posted with every action), and `Viewer.markdown!`.
legion uses it to open a work order's page when you start it.
An element with a `data-graphviz` attribute gets that DOT drawn in it by
Graphviz in the browser (`viewer/assets/graph.js`, Graphviz as
WebAssembly from `@hpcc-js/wasm-graphviz`, loaded only by pages with a
graph); make it `data-ignore-morph` and give it an id that changes with
the graph.

`Agent.Config` also sets an agent's `role` (text opening its system
prompt), `tools` (the built-in tools it is offered), `no_mcp`, `plan_mode`
(a read-only workspace whose commands can still build and test) and run
limits. `JsonValue` reads answers: `v.text_of("verdict")`,
`v.field("findings").items()`. `Cmd` runs programs, with `sandbox: True`
under malachi's sandbox (`malachi -exec`): writable only in `cwd`, no
network unless asked. `examples/answer` puts these together.

## Build and run

Needs Roc 0.1.0 (`just` uses `.tools/bin/roc`, the release binary, and
`.tools/roc-source-0.1.0` for `just glue`; build with `--opt=size`, since
0.1.0's default `--opt=speed` still has the miscompile roc-net's
`tests/specialization_bug` shows), Rust (pinned in `rust-toolchain.toml`), `just`, and
`malachi` with a provider key. `just malachi` builds malachi from
`../malachi` (`MALACHI_REV`, default `origin/main`) into `.tools/bin`
without touching that checkout; `just` recipes put it first on the PATH.
Run limits (`max_turns`, `max_tool_calls`, `max_cost`, `timeout_s` in
`Agent.Config`) need malachi 0.23 or later; answers, `role`, `tools`,
`no_mcp` and sandboxed `Cmd`s need 0.24. Linux x86-64 only for now. The
musl C runtime is copied from a built `../roc-net` checkout (see `build.sh`).

```sh
just run hello_agent opencode-go/claude-haiku-5-5   # one agent, streaming its tool calls
just run fan_out opencode-go/claude-haiku-5-5       # three agents at once, in finishing order
just run watch opencode-go/claude-haiku-5-5         # the same, live at http://127.0.0.1:7777/
just run budget opencode-go/claude-haiku-5-5        # a run that stops at its tool call limit
just run answer opencode-go/claude-haiku-5-5        # a read-only reviewer with a role, answering as data
just run cmd                            # commands, plain and sandboxed
just view                               # replay the latest run
just glue                               # after changing platform/Host.roc
```

Build apps with `roc build --opt=size` until Roc's specialization bug is fixed.

`just e2e` tests legion end to end without a model: `tools/fake-malachi`
stands in for malachi (its RPC agents and `-exec`), playing each role from
a script, and `tools/fake-malachi/tests/legion.rs` drives scripted work
orders on throwaway repositories through legion's CLI: the happy path,
checks revised mid-build, a builder tampering with a check, a usage
limit pausing a step. Each takes
about a third of a second. A new scenario is a script of steps per role
(files to write, a command to run, a reply, an answer, a failure); see the
fake's doc comment.

## legion, in Roc (`apps/legion`)

A port of [malachi-legion](../malachi-legion): a request goes through a
scout, a spec agent and a check writer to a human, then a builder and a
verifier (and a final reviewer) in rounds until the work passes or the
rounds run out, then to a human again; accepted work is committed on the
branch `legion/<id>`.

```sh
just legion run --model=opencode-go/claude-haiku-5-5 --viewer=127.0.0.1:7777   # then open http://127.0.0.1:7777/
```

The pages follow legion's web UI (its layout and stylesheet, as
`viewer/assets/site.css`): a sidebar with the project switcher and the
work orders, and beside it the overview (`/`: a card per project, with
what waits for you there), a project (`/projects/<n>`: its form for a new
work order), the page that adds a project (`/new`, with a picker for the folders on
legion's machine, git repositories marked; it opens beside the directory
legion runs in and remembers where it was in `.legion/browse`), or an item
(`/items/<id>`): the checkpoint it waits at (approve, revise with a
reason, reject, run the final review, retry after a failure), the
verifier's and final reviewer's verdicts with their findings, the checks,
the diff, the spec with the spec agent's summary and the check writer's
account, the runs, your decisions and the item's transitions. Pages update live.
While an agent works, its item's page says which, with **watch live** (the
agent viewer at `/agents`, with a way back: its prompts, tool calls and
replies as they happen, and steering) and **Stop** (the agent is aborted
and the step fails, to be retried or rejected). Everything also works from a terminal,
beside the driver:

```sh
just legion new ../some-repo "Add a --version flag"
just legion show 1
just legion decide 1 approve "keep it to one line"                    # at the spec review
just legion decide 1 approve                                          # at the result review
```

`apps/legion/legion` is one static Linux x86-64 executable: the Roc
code, the Rust host, the viewer's pages and the role prompts are all in
it. To run it elsewhere, copy it over; the machine needs `malachi` (with
its provider keys) and `git` on the PATH, and legion keeps its state in
`.legion/` where it runs.

A decision made on the page is recorded within a second, and the driver
acts on it after the step in progress (while legion runs the checks or
git, the pages wait too).

A step that fails on a provider's usage or rate limit is **paused**, not
left failed: legion reads when the limit resets from the error ("resets in
3h 53m", "retry in 30s"; 15 minutes when it does not say), and the driver
retries the step on its own then. Until then the item's page says when, in
your time zone, with **Retry now** and **Abandon**; `legion decide ID revise`
retries it from a terminal. An exhausted balance (a 402, "insufficient
balance") stays an ordinary failure, since waiting does not refill it.
`Limits.roc` reads the errors; malachi classifies them too, but its RPC
does not pass the kind on.

How it is built:

- `Pipeline.roc`: legion's state machine (`internal/pipeline/fsm.go`) and
  human decisions, as data and pure functions, with legion's
  `fsm_test.go` ported as `expect`s. Accepting a result returns
  `Commit(...)`; the item is accepted when `Committed` says it landed.
- `Journal.roc`, `Legion.roc`: everything that happens from outside (a
  request, a step's outcome, feedback, a decision, a commit) is a line in
  `.legion/journal`; every item is rebuilt by folding it through `apply`.
  The driver reads the journal again before each step, so `decide` and
  `show` work from another terminal, and a restart loses nothing but the
  step in progress, which runs again.
  Writers share it safely: a batch of entries is applied to the journal as
  it stands and appended in one write only if nothing was appended since
  (`File.append_at!`, under a lock), else read again and retried, so the
  driver, `legion` commands and the pages can all write at once. A batch
  decided on an item as it was (a step's results, a decision made on a
  page) starts with `at ID VERSION` (`Pipeline.version`, the item's count
  of transitions), and is refused whole if the item has moved on: a
  decision from a stale tab, or a step result for a round that is gone.
- `Steps.roc`: the stages (`specify`, `writeChecks`, `build`, `verify`,
  `review`, and the commit), each returning journal entries.
- `Work.roc`: worktrees, scratch checkouts, the checks, agent runs, and
  each role's tools (legion's registry). Every agent gets its role prompt
  as its system prompt's opening (`-role`), only its built-in tools, no
  MCP servers; the verifier runs in plan mode, so it cannot change the work
  it judges. Checks run under `malachi -exec` (writable worktree, private
  temp directory, no network); legion's own file operations in agents'
  trees run sandboxed too, and its git commands without hooks.
- `Pages.roc`, `Site.roc`: the project and item pages, rendered in Roc
  from the journal and the items' files and published beside the agent
  viewer (`Viewer.publish!`); buttons post actions that `Site` records in
  the journal, as `legion decide` and `legion new` would.
- `Answers.roc`: the answer schemas (legion's) and what legion reads from
  answers, the check writer's leftovers, commit messages.
- `roles/`, `Roles.roc`: legion's role prompts (with the paths changed,
  see below), built into the binary. A `.legion/roles/<role>.md` replaces
  one, to try a prompt without rebuilding.
- `Workflow.roc`: workflows as DOT (below): parsing, checking, writing.
- `Profiles.roc`: agent profiles, and which one each agent uses.
- `Limits.roc`: usage and rate limits in a failed step's error, and how
  long to wait them out.
- `Gate.roc`: a project's quality gate, and detecting it.
- `Bench.roc`: benchmark output (Go, cargo, hyperfine) read into numbers;
  `Chases.roc`: a chase's settings and how it reads for people.

### Quality gate

Each project has a **quality gate**: the repository's own check, such as
its CI command (`Gate.roc`). It is detected when the project's first work
order starts, as legion does: a `ci`, `check` or `test` recipe in the
justfile, else such a Makefile target, else `go vet ./... && go test
./...`, `cargo test --offline` or `npm test`. The project page edits it,
and `legion gate REPO [CMD|none]` shows or sets it (a `gate` journal entry;
empty is none). legion runs it:

- first, on the base commit in the new worktree, before any agent: a
  repository that fails its own gate would fail every round, so the step
  fails there (output in `logs/gate-0.txt`), the worktree and branch go,
  and a retry starts over from the repository's HEAD then;
- in every verify step, after the acceptance checks: its result goes to
  the verifier (`.legion/gate-N.txt`), a round passes only if the gate
  does, and a failing gate sends the round back to the builder with it.

It runs sandboxed like the checks, with no network, so it must work from
what is on disk: malachi's sandbox reads `~/.cargo` and `~/.rustup` and
writes cargo's registry and Go's caches, so dependencies already fetched
build offline; gitignored ones in the repository (`node_modules`) are not
linked into worktrees yet.

Worktrees and scratch checkouts live outside legion's home, under
`$LEGION_WORKTREES` (default `~/.cache/legion/worktrees/<home>/`), and
`items/<id>/wt` links to the worktree: with legion's home inside a
repository, tools that search parent directories (cargo's workspaces,
`go.work`) would otherwise find that repository's.

### Chasing a benchmark

A work order can chase a benchmark instead of building to a spec: the
built-in `chase` workflow. An agent (the `chaser` role) tries one change
after another to improve a number, and legion measures each itself, until
the budget is spent; then it waits at a result review.

    legion chase --budget=5 [--tokens=N] [--metric="BenchmarkParse ns/op"] \
                 [--runs=3] [--min-gain=2] [--lock=PATHSPEC]... \
                 REPO "go test -run='^$' -bench=. ./..." Make parsing faster

or the project page's **Chase a benchmark** form. A running chase's
budget, token cap, runs and smallest gain can be changed with
`legion tune ID [--budget=5] [--tokens=N] [--runs=N] [--min-gain=2] [--model=PROVIDER/MODEL|default]`, or
**Change the settings** on its page: a new `chase` entry, applied from the
next attempt (the locked files stay as they were). The model is the
chase's own, over the chaser's profile; `legion chase --model=` or the form
picks it at the start, and what every model spent counts against the one
budget.

Steer a chase at any time from its page, or with
`legion steer ID [--now] [--attempt=N|next] NOTE`. A note is for every
attempt or for one; every later attempt is told all of them, and which each
was for. It is read when an attempt starts, so a note given during one
reaches the next; `--now` (**End attempt now and use it**) drops the attempt
under way, whether its agent, the gate or the benchmark is running, and
starts the next with the note. An attempt ended early is not judged, but
what it spent counts. legion reads the output
of `go test -bench`, `cargo bench` (libtest and criterion) and `hyperfine`
(`Bench.roc`); `--metric` picks a benchmark by name and/or a unit, and
several results become their geometric mean. Units say which way is better
(rates up, time, bytes and allocations down).

- Round 0 measures the baseline on the base commit (after the gate's
  preflight). Every later round is one attempt: the chaser changes the
  code; legion commits it, then keeps it only if no locked file changed
  (Go's `*_test.go`, cargo's `benches/`, and `--lock` pathspecs), the gate
  passes, and the median of `--runs` runs beats the best so far by
  `--min-gain` percent. Otherwise the commit is dropped. Each attempt is
  journaled (`measured`: its number, kept, no gain, gate failed, tampered,
  no change or no result) and the chaser is told every earlier one.
- The budget is dollars (from the cost malachi reports per run), with
  `--tokens` for providers that price runs at nothing, and at most 50
  attempts whatever the price. It is checked before each attempt, so the
  last one can go over by its own cost.
- At the result review, approve keeps the branch as it is (one commit per
  kept attempt); revise chases on with the budget again, the note going to
  the chaser; reject ends it. The item page charts every measurement and
  lists the attempts (`Chases.roc`).

### Pursuing a goal

For work that is easy to recognise but hard to test (docs, cleanups,
migrations), a work order can pursue a goal: the built-in `goal` workflow.

    legion goal --budget=5 [--tokens=N] [--model=PROVIDER/MODEL] \
                [--judge=PROVIDER/MODEL] REPO Every public function has a tested example

or the project page's **Pursue a goal** form.

- First the `drafter` role turns the goal into a checklist, which waits for
  you: reword, remove or add items on the page (or with
  `legion checklist ID FILE`, one item a line), then approve it, or ask for
  another draft with a note.
- Every round is then one attempt. The `worker` changes the code, legion
  commits it and runs the quality gate, and the `judge`, in plan mode,
  checks every item against the repository. The judge is told the goal, the
  checklist, your notes and the diffs, never what the worker said; an item
  counts as met only with evidence (a file and line, or a command and its
  output), and one it skips is not met. The worker gets its findings.
- Attempts add up: one is undone only if the gate fails or the judge says
  its change broke an item that was met before. When a judge finds every
  item met, a second one, not told so, has to agree.
- It ends at the result review when every item is met, when three attempts
  in a row met nothing new (a revise, a note or a changed checklist starts
  that count again), when the budget is spent, or when you stop it. The
  budget covers the worker and the judge; `steer`, `tune` (with `--judge=`)
  and `stop` work as for a chase.
- The checklist can change at any time, from the item's page; an item
  reworded is judged again. What the judge notices outside the checklist is
  shown to you and never counts against the work.
- The worker's run is journaled as soon as it ends, so a usage limit or a
  restart during the judging repeats only the judging.

The judge (and the drafter) use the `judge` profile unless the goal names a
model; one from another provider than the worker's is best, so that they do
not share blind spots.

### Workflows and agent profiles

An item follows a **workflow**: a graph of steps written in a subset of
Graphviz's DOT, so any DOT tool can draw it. A node is a step (`kind` is
`specify`, `write_checks`, `build`, `verify`, `judge`, `chase`,
`checklist`, `pursue`, `checkpoint` or `end`); an edge says where an outcome leads, and when it may be taken
(`max_rounds`, `max_visits` with `since`, `not_asked`, `new_round`).
legion's own pipeline is the built-in `build` workflow
(`Workflow.build_dot`). Workflows live in the journal (`workflow` entries,
each a new version), and an item keeps the version it started with.
`legion workflow NAME FILE.dot` defines one; `legion new --workflow=NAME`
starts an item on it.

Each step's agents run on an **agent profile**: a model and harness
settings (thinking, timeout, turn, tool-call and cost caps, network).
Profiles are configuration, in `.legion/profiles.json`, read before every
step. A node names its profile (`profile=deep`), or one per role
(`scout_profile=cheap`). Where a node names none, each of legion's agents
uses the built-in profile named after it (`scout`, `spec`, `checker`,
`builder`, `verifier`, `reviewer`, `judge`), with legion's thinking levels and cost
caps ($0.50, $1.50, $0.75, $1.00, $0.50, $0.40, none); any other role uses
`default`. What a profile leaves empty, `default` gives, and what that
leaves empty keeps legion's defaults (a profile with no model anywhere uses
`--model`). Built-in profiles can be changed but not deleted; a file
without them gets them.
Roles keep their tools and read-only workspaces whatever the profile.

The pages: **Agent Profiles** (`/profiles`) edits them, the model as a provider
then a box offering that provider's models from malachi's list as you
type (saved as `provider/model`; a text box until the list comes), and shows which workflow steps use each; **Workflows** (`/workflows/<name>`) draws the
workflow first, with Graphviz in the browser (agent steps naming any
profile other than `default`, checkpoints in violet, ends in green or red,
each move with its outcome and limits), from a DOT made for drawing
(`Workflow.graphviz`, styled by `site.css`), not the stored one. Its DOT is
folded under it, then its steps and moves, with a profile picker for each
step (saving it as a new version, which redraws it). A new work order can pick its workflow once there is more
than one.

Where it differs from legion:

- The spec, brief, diffs and check output are copied into `.legion/` in
  the tree an agent works in (never committed), and the scout, spec agent
  and check writer work in scratch checkouts whose code changes are thrown
  away, where legion gives agents read-only roots of their own.
- A project is just a repository: added on its own (`legion add REPO`, or
  the New project page) or by its first work order, numbered in the order
  it first appears (`project` journal entries).
- Models and caps come from agent profiles, assigned per workflow step
  (above), instead of legion's tiers; one step at a time across items.
  Each run's model, turns, tokens, cost and time
  are journaled with it (`ran`, from `agent.usage!()`) and shown on the
  item page; a running step shows no live timer yet.
- No syntax check, linked directories, or Go-specific baseline reading (only "the checks already pass" is caught).
- Test-only work (an addition): the spec agent answers whether the
  request asks only for tests (`spec/kind.txt`). If so, the check writer's
  tests are the work: they must pass on today's code rather than fail, and
  after the spec is approved no builder runs; the tests go straight to
  verification and review.

## Next

- legion: steps of different items at once; linked dependency directories for the
  gate; a live timer for the
  running step; editing workflow graphs on the page, a
  test-only workflow in place of `spec/kind.txt`; profile presets;
  role-prompt overrides on nodes.

- Pure-Roc orchestration patterns: judge, vote, retry with feedback, budgets.
- Which agent started which: a parent on `spawn!`, drawn as a tree in the viewer.
- A run index page listing `runs/`.

## License

MIT, like malachi: see [LICENSE](LICENSE). The vendored viewer assets keep their own licenses (see `viewer/assets/README.md`).
