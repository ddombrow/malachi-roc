app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Clock
import pf.Cmd
import pf.File
import pf.Stderr
import pf.Stdout
import pf.Viewer
import Gate
import Bench
import Chases
import Journal
import Legion
import Pages
import Pipeline
import Limits
import Profiles
import Site
import Steps
import Workflow
import Work

# legion's pipeline over a journal. `run` drives items through their steps
# (agents, checks, git) until each waits for a human; the other commands
# show items and record decisions, and may run beside it: the driver reads
# the journal again before every step. Every command replays the journal
# from scratch, so each is a restart: what it shows is what the journal
# alone rebuilds.
usage : Str
usage =
	\\usage: legion [--home=DIR] COMMAND
	\\
	\\  run [--model=PROVIDER/MODEL] [--once] [--viewer=ADDR]
	\\                                     run items' steps; --once: until every item waits, then exit
	\\  show [ID]                          items, or one item's history
	\\  add REPO                           add the git repository REPO as a project, with no work order yet
	\\  new [--workflow=W] REPO REQUEST    start an item for the git repository REPO (workflow build)
	\\  chase [--budget=DOLLARS] [--tokens=N] [--metric=SEL] [--runs=3] [--min-gain=2] [--lock=PATHSPEC]... [--model=PROVIDER/MODEL] REPO BENCH GOAL
	\\                                     chase a benchmark: attempts until the budget is spent; BENCH is the command
	\\  goal [--budget=DOLLARS] [--tokens=N] [--model=PROVIDER/MODEL] [--judge=PROVIDER/MODEL] REPO GOAL
	\\                                     pursue a goal: you approve a checklist, then attempts until a judge finds
	\\                                     every item met; --model is the worker's
	\\  checklist ID [FILE]                show a goal's checklist, or set it from FILE, one item a line
	\\  stop ID                            end a chase or goal after its current attempt, for the result review
	\\  steer ID [--now] [--attempt=N|next] NOTE
	\\                                     a note for a chase's or goal's agents: for every attempt, or one; --now ends the attempt
	\\                                     under way, so the next one starts with the note
	\\  tune ID [--budget=DOLLARS] [--tokens=N] [--runs=N] [--min-gain=PERCENT] [--model=PROVIDER/MODEL|default] [--judge=...]
	\\                                     change a running chase's or goal's settings, from its next attempt
	\\                                     (go test -bench, cargo bench, hyperfine), SEL picks its number ("BenchmarkX ns/op")
	\\  gate REPO [CMD|none]               show or set the repository's quality gate, run on each round's work
	\\  workflow NAME FILE.dot             define a workflow, or its next version, from DOT
	\\  decide ID approve|revise|reject|review [REASON]
	\\
	\\By hand, standing in for steps:
	\\  fire ID OUTCOME [NOTE]             the step's outcome: ready, invalid, built, passed, fail, ...
	\\  ran ID ROLE ok|fail                spec, checker, builder, verifier, reviewer
	\\  checks ID pass|fail [gate|tampered]
	\\  verdict ID NODE pass|fail          a verify or judge step's verdict
	\\  commit ID                          the commit for an accepted result landed
	\\
	\\legion keeps its journal and items in DIR (default .legion).

main! : List(Str) => Try({}, _)
main! = |args| {
	(home_arg, rest) =
		match args.drop_first(1) {
			[first, .. as more] if first.starts_with("--home=") => (first.drop_prefix("--home="), more)
			more => (".legion", more)
		}
	_ = Cmd.exec!(Cmd.new("mkdir", ["-p", home_arg]))?
	home = Cmd.exec!(Cmd.new("realpath", [home_arg]))?.trim()
	model = load!(home)?

	batch : Legion.Model -> List(Journal.Entry)
	batch =
		match rest {
			["run", .. as flags] => return drive!(home, flags)
			["new", .. as given] if given.len() > 1 => {
				(workflow, rest_args) =
					match given {
						[first, .. as more] if first.starts_with("--workflow=") => (first.drop_prefix("--workflow="), more)
						_ => ("build", given)
					}
				(repo, words) =
					match rest_args {
						[r, .. as w] if w.len() > 0 => (r, w)
						_ => {
							Stderr.line!(usage)?
							return Err(Exit(2))
						}
					}
				match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: repo }) {
					Ok(out) => {
						top = out.trim()
						# A project's first work order sets its gate.
						found = Gate.detect!(top)
						if Legion.gate(model, top).is_err() Stdout.line!(gate_line(top, found))? else {}
						|m| {
							created = Created({ id: Legion.next_id(m), repo: top, request: Str.join_with(words, " "), workflow })
							if Legion.gate(m, top).is_err() [created, Gated({ repo: top, cmd: found.cmd })] else [created]
						}
					}
					Err(_) => {
						Stderr.line!("${repo} is not a git repository")?
						return Err(Exit(2))
					}
				}
			}
			["chase", .. as given] => {
				flags = given.keep_if(|a| a.starts_with("--"))
				(repo, bench, words) =
					match given.keep_if(|a| !a.starts_with("--")) {
						[r, b, .. as w] if w.len() > 0 => (r, b, w)
						_ => {
							Stderr.line!(usage)?
							return Err(Exit(2))
						}
					}
				chase =
					match chase_of(flags, bench) {
						Ok(c) => c
						Err(why) => {
							Stderr.line!(why)?
							return Err(Exit(2))
						}
					}
				top =
					match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: repo }) {
						Ok(out) => out.trim()
						Err(_) => {
							Stderr.line!("${repo} is not a git repository")?
							return Err(Exit(2))
						}
					}
				found = Gate.detect!(top)
				if Legion.gate(model, top).is_err() Stdout.line!(gate_line(top, found))? else {}
				|m| {
					id = Legion.next_id(m)
					created = [Created({ id, repo: top, request: Str.join_with(words, " "), workflow: "chase" }), Chasing({ id, chase })]
					if Legion.gate(m, top).is_err() created.append(Gated({ repo: top, cmd: found.cmd })) else created
				}
			}
			["goal", .. as given] => {
				flags = given.keep_if(|a| a.starts_with("--"))
				(repo, words) =
					match given.keep_if(|a| !a.starts_with("--")) {
						[r, .. as w] if w.len() > 0 => (r, w)
						_ => {
							Stderr.line!(usage)?
							return Err(Exit(2))
						}
					}
				value = |name| flags.find_first(|f| f.starts_with("--${name}=")).map_ok(|f| f.drop_prefix("--${name}=")) ?? ""
				chase =
					match Chases.goal_settings({ budget: value("budget"), tokens: value("tokens"), model: value("model"), judge: value("judge") }) {
						Ok(c) => c
						Err(why) => {
							Stderr.line!(why)?
							return Err(Exit(2))
						}
					}
				top =
					match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: repo }) {
						Ok(out) => out.trim()
						Err(_) => {
							Stderr.line!("${repo} is not a git repository")?
							return Err(Exit(2))
						}
					}
				found = Gate.detect!(top)
				if Legion.gate(model, top).is_err() Stdout.line!(gate_line(top, found))? else {}
				|m| {
					id = Legion.next_id(m)
					created = [Created({ id, repo: top, request: Str.join_with(words, " "), workflow: "goal" }), Chasing({ id, chase })]
					if Legion.gate(m, top).is_err() created.append(Gated({ repo: top, cmd: found.cmd })) else created
				}
			}
			["checklist", id] => {
				match Legion.find(model, id) {
					Ok(it) =>
						for item in Pipeline.checklist(it) {
							Stdout.line!(item)?
						}
					Err(Refused(why)) => {
						Stderr.line!(why)?
						return Err(Exit(1))
					}
				}
				return Ok({})
			}
			["checklist", id, file] =>
				match File.read!(file) {
					Ok(text) => |_| [Listed({ id, items: Str.split_on(text, "\n") })]
					Err(_) => {
						Stderr.line!("cannot read ${file}")?
						return Err(Exit(2))
					}
				}
			["add", repo] => {
				top =
					match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: repo }) {
						Ok(out) => out.trim()
						Err(_) => {
							Stderr.line!("${repo} is not a git repository")?
							return Err(Exit(2))
						}
					}
				if model.repos.contains(top) {
					Stdout.line!("${top} is already a project")?
					return Ok({})
				}
				found = Gate.detect!(top)
				if Legion.gate(model, top).is_err() Stdout.line!(gate_line(top, found))? else {}
				|m| if Legion.gate(m, top).is_err() [Added({ repo: top }), Gated({ repo: top, cmd: found.cmd })] else [Added({ repo: top })]
			}
			["gate", repo, .. as words] => {
				top =
					match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: repo }) {
						Ok(out) => out.trim()
						Err(_) => {
							Stderr.line!("${repo} is not a git repository")?
							return Err(Exit(2))
						}
					}
				given = Str.join_with(words, " ").trim()
				if given == "" {
					match Legion.gate(model, top) {
						Ok("") => Stdout.line!("${top}: no quality gate")?
						Ok(cmd) => Stdout.line!("${top}: quality gate `${cmd}`")?
						Err(NotSet) => {
							found = Gate.detect!(top)
							what = if found.cmd == "" "none (${found.why})" else "`${found.cmd}` (from ${found.why})"
							Stdout.line!("${top}: no quality gate set yet; its first work order would get ${what}")?
						}
					}
					return Ok({})
				}
				cmd = if given == "none" "" else given
				|_| [Gated({ repo: top, cmd })]
			}
			["workflow", name, file] =>
				match File.read!(file) {
					Ok(dot) => |_| [Defined({ name, dot })]
					Err(_) => {
						Stderr.line!("cannot read ${file}")?
						return Err(Exit(2))
					}
				}
			_ =>
				match command(model, rest) {
					Ok(Show(id)) => {
						show!(model, id)?
						return Ok({})
					}
					Ok(Record(e)) => |_| [e]
					Err(Usage(msg)) => {
						Stderr.line!(msg)?
						Stderr.line!(usage)?
						return Err(Exit(2))
					}
				}
		}
	# Work starts from the last commit: say what it leaves out.
	match rest {
		["new", .. as given] | ["chase", .. as given] | ["goal", .. as given] =>
			match given.keep_if(|a| !a.starts_with("--")).first() {
				Ok(repo) => {
					dirty = Site.uncommitted!(repo)
					if !dirty.is_empty() Stderr.line!("warning:${Pages.left_out(dirty)}")? else {}
				}
				Err(_) => {}
			}
		_ => {}
	}
	match Site.record_with!(home, batch) {
		Ok(after) =>
			# A new item's id was chosen at the write; it is the last item.
			match (batch(model), after.items.last()) {
				([Created(_), ..], Ok(it)) => show!(after, it.id)
				([Added(a), ..], _) => Stdout.line!("${a.repo}: added")
				([Gated(g)], _) => Stdout.line!(if g.cmd == "" "${g.repo}: no quality gate" else "${g.repo}: quality gate `${g.cmd}`")
				([entry, ..], _) => show!(after, Journal.item_id(entry))
				_ => Ok({})
			}
		Err(Refused(why)) => {
			Stderr.line!("refused: ${why}")?
			Err(Exit(1))
		}
		Err(SiteFailed(msg)) => {
			Stderr.line!(msg)?
			Err(Exit(1))
		}
	}
}

load! : Str => Try(Legion.Model, _)
load! = |home|
	match Site.load!(home) {
		Ok(m) => Ok(m)
		Err(SiteFailed(msg)) => {
			Stderr.line!(msg)?
			Err(Exit(1))
		}
	}

## Journal a batch of entries, all or none (`Site.record!`); a refused one
## is reported and the batch dropped.
record! : Str, List(Journal.Entry) => Try({}, _)
record! = |home, entries|
	match Site.record!(home, entries) {
		Ok({}) => Ok({})
		Err(Refused(why)) => {
			Stderr.line!("not recorded: ${why}")?
			Ok({})
		}
		Err(SiteFailed(msg)) => {
			Stderr.line!(msg)?
			Err(Exit(1))
		}
	}

## The item is at this version: the first entry of a batch decided on it.
at : Pipeline.Item -> Journal.Entry
at = |it| At({ id: it.id, version: Pipeline.version(it) })

## Run steps, oldest item first, finishing accepted commits before anything
## else. Sequential for now: one step of one item at a time.
drive! : Str, List(Str) => Try({}, _)
drive! = |home, flags| {
	model_name = flags.find_first(|f| f.starts_with("--model=")).map_ok(|f| f.drop_prefix("--model=")) ?? ""
	if model_name != "" and !Profiles.is_model_ref(model_name) {
		Stderr.line!("--model is provider/model, as malachi names it (such as opencode-go/claude-haiku-5-5), not ${model_name}")?
		return Err(Exit(2))
	}
	once = flags.contains("--once")
	serving =
		match flags.find_first(|f| f.starts_with("--viewer=")) {
			Ok(f) => {
				url = Viewer.serve!(f.drop_prefix("--viewer="))?
				Site.tick!(home, model_name, idle)
				Stdout.line!("legion at ${url}")?
				True
			}
			Err(_) => False
		}
	trees = Work.trees_for!(home)
	var $going = True
	while $going {
		model = load!(home)?
		ctx = { home, trees, model: model_name, gate: "", roles: "${home}/roles", agent_timeout_s: 1800, checks_timeout_s: 900, serving, doing: idle, profiles: [], node: Pipeline.here(Pipeline.new("", "", Workflow.build)), chosen_model: "" }
		match model.commits.first() {
			Ok(c) => {
				it = Legion.find(model, c.id)?
				Stdout.line!("#${it.id}: committing on ${Work.branch(it)}")?
				if serving Site.tick!(home, model_name, { ..idle, id: it.id, what: "committing" }) else {}
				match Steps.commit!(ctx, it, { override: c.override, reason: c.reason }) {
					Ok(entries) => record!(home, [at(it)].concat(entries))?
					Err(WorkFailed(msg)) => {
						Stderr.line!("#${it.id}: commit failed: ${msg}")?
						return Err(Exit(1))
					}
				}
			}
			Err(_) => {
				now_ms = Clock.now_ms!({})
				match model.items.find_first(|it| Pipeline.retry_due(it, now_ms)) {
					# A step paused by a usage limit whose time is up.
					Ok(it) => {
						Stdout.line!("#${it.id}: retrying ${it.state}: its usage limit should have reset")?
						record!(home, [at(it), Fired({ id: it.id, trigger: "retry", note: "its usage limit should have reset" })])?
					}
					Err(_) =>
						match model.items.find_first(|it| Pipeline.next(it) == Step(it.state)) {
							Ok(it) => {
								Stdout.line!("#${it.id}: ${it.state}, round ${it.round.to_str()}")?
								doing = { ..idle, id: it.id, what: Workflow.title(Pipeline.here(it)) }
								if serving Site.tick!(home, model_name, doing) else {}
								# The step's results are journaled only if the item is still
								# where the step started.
								gate = gate_of!(home, model, it.repo)?
								match Steps.step!({ ..ctx, doing, gate }, it) {
									Ok(entries) => record!(home, [at(it)].concat(entries))?
									Err(WorkFailed(msg)) => {
										failed = [at(it), Fired({ id: it.id, trigger: "fail", note: msg })]
										match Limits.wait_s(msg) {
											Ok(wait) => {
												Stderr.line!("#${it.id}: hit a usage limit; retrying on its own in ${Limits.describe(wait)}: ${msg}")?
												record!(home, failed.append(Paused({ id: it.id, until_ms: Clock.now_ms!({}) + wait * 1000 })))?
											}
											Err(NotALimit) => {
												Stderr.line!("#${it.id}: failed: ${msg}")?
												record!(home, failed)?
											}
										}
									}
								}
								if serving Site.tick!(home, model_name, idle) else {}
								after = load!(home)?
								match Legion.find(after, it.id) {
									Ok(now) => Stdout.line!(summary(after, now, Clock.now_ms!({})))?
									Err(_) => {}
								}
							}
							Err(_) =>
								if once {
									$going = False
								} else if serving {
									# Pages answer within half a second while idle.
									for _ in [1, 2, 3, 4] {
										Site.tick!(home, model_name, idle)
										Clock.sleep_ms!(500)
									}
								} else {
									Clock.sleep_ms!(2000)
								}
						}
				}
			}
		}
	}
	show!(load!(home)?, "")
}

## A chase's settings from `legion chase`'s flags (`Chases.settings`).
chase_of : List(Str), Str -> Try(Pipeline.Chase, Str)
chase_of = |flags, bench| {
	value = |name| flags.find_first(|f| f.starts_with("--${name}=")).map_ok(|f| f.drop_prefix("--${name}=")) ?? ""
	Chases.settings({
		bench,
		metric: value("metric"),
		budget: value("budget"),
		tokens: value("tokens"),
		runs: value("runs"),
		min_gain: value("min-gain"),
		lock: flags.keep_if(|f| f.starts_with("--lock=")).map(|f| f.drop_prefix("--lock=")),
		model: value("model"),
		judge: "",
	})
}

## The repository's quality gate; one never set (a project from before
## gates) is detected and journaled now.
gate_of! : Str, Legion.Model, Str => Try(Str, _)
gate_of! = |home, model, repo|
	match Legion.gate(model, repo) {
		Ok(cmd) => Ok(cmd)
		Err(NotSet) => {
			found = Gate.detect!(repo)
			Stdout.line!(gate_line(repo, found))?
			record!(home, [Gated({ repo, cmd: found.cmd })])?
			Ok(found.cmd)
		}
	}

gate_line : Str, { cmd : Str, why : Str } -> Str
gate_line = |repo, found|
	if found.cmd == "" {
		"${repo}: no quality gate (${found.why}); set one with: legion gate ${repo} CMD"
	} else {
		"${repo}: quality gate `${found.cmd}` (from ${found.why}); change it with: legion gate ${repo} CMD|none"
	}

idle : Pages.Doing
idle = Pages.idle

command : Legion.Model, List(Str) -> Try([Show(Str), Record(Journal.Entry)], [Usage(Str)])
command = |model, args| {
	item = |id| Legion.find(model, id).map_err(|Refused(why)| Usage(why))
	round_of = |id| Ok(item(id)?.round)
	match args {
		[] | ["show"] => Ok(Show(""))
		["show", id] => Ok(Show(id))
		["decide", id, choice, .. as words] =>
			match Journal.choice_of(choice) {
				Ok(c) => Ok(Record(Decided({ id, choice: c, reason: Str.join_with(words, " ") })))
				Err(_) => Err(Usage("not a decision: ${choice}"))
			}
		["fire", id, trigger, .. as words] => Ok(Record(Fired({ id, trigger, note: Str.join_with(words, " ") })))
		["ran", id, role, outcome] => Ok(Record(Ran({ id, role, round: round_of(id)?, ok: outcome == "ok", spent: Pipeline.nothing_spent })))
		["checks", id, outcome, .. as flags] =>
			Ok(Record(Checked({ id, gate: flags.contains("gate"), round: round_of(id)?, passed: outcome == "pass", tampered: flags.contains("tampered") })))
		["verdict", id, node, outcome] => Ok(Record(Judged({ id, node, round: round_of(id)?, pass: outcome == "pass" })))
		["commit", id] => Ok(Record(Committed({ id: id })))
		["stop", id] => {
			it = item(id)?
			match Pipeline.stoppable(it) {
				Ok({}) => Ok(Record(Measured({ id, measure: Pipeline.stop_measure(it) })))
				Err(Refused(why)) => Err(Usage(why))
			}
		}
		["steer", id, .. as given] => {
			attempt = given.find_first(|a| a.starts_with("--attempt=")).map_ok(|a| a.drop_prefix("--attempt=")) ?? ""
			note = Str.join_with(given.keep_if(|a| a != "--now" and !a.starts_with("--attempt=")), " ")
			target =
				match attempt {
					"" => Every
					"next" => Next
					n => Attempt(U64.from_str(n).map_err(|_| Usage("--attempt is a number, or next"))?)
				}
			Ok(Record(Steered({ id, target, now: given.contains("--now"), note })))
		}
		["tune", id, .. as flags] if !flags.is_empty() => {
			it = item(id)?
			value = |name| flags.find_first(|f| f.starts_with("--${name}=")).map_ok(|f| f.drop_prefix("--${name}=")) ?? ""
			if !Pipeline.trying(it) {
				Err(Usage("#${id} is not chasing a benchmark or a goal"))
			} else {
				match Chases.tune(it.chase, { budget: value("budget"), tokens: value("tokens"), runs: value("runs"), min_gain: value("min-gain"), model: value("model"), judge: value("judge") }) {
					Ok(chase) => Ok(Record(Chasing({ id, chase })))
					Err(why) => Err(Usage(why))
				}
			}
		}
		_ => Err(Usage("unknown command: ${Str.join_with(args, " ")}"))
	}
}

show! : Legion.Model, Str => Try({}, _)
show! = |model, id|
	if id == "" {
		if model.items.is_empty() {
			Stdout.line!("no items")
		} else {
			for it in model.items {
				Stdout.line!(summary(model, it, Clock.now_ms!({})))?
			}
			Ok({})
		}
	} else {
		match Legion.find(model, id) {
			Ok(it) => {
				Stdout.line!(summary(model, it, Clock.now_ms!({})))?
				Stdout.line!("  request: ${it.request}")?
				for t in it.transitions {
					note = if t.note == "" "" else "  (${t.note})"
					Stdout.line!("  ${t.from} --${t.trigger}--> ${t.to}, round ${t.round.to_str()}${note}")?
				}
				if Pipeline.chasing(it) {
					Stdout.line!("  chase: `${it.chase.bench}`${if it.chase.metric == "" "" else ", ${it.chase.metric}"}")?
					t = Chases.tunable(it.chase)
					Stdout.line!("  settings: budget ${if t.budget == "" "none" else "$${t.budget}"}, token cap ${if t.tokens == "" "none" else t.tokens}, runs ${t.runs}, smallest gain ${t.min_gain}%${if t.model == "" "" else ", model ${t.model}"}")?
					for s in it.steers {
						Stdout.line!("  note for ${Chases.steer_for(s)}: ${s.note}")?
					}
					match Chases.summary(it) {
						Ok(c) => Stdout.line!("  best ${c.best} ${c.unit} (${c.gain} on ${c.baseline}), ${c.kept.to_str()} kept of ${c.attempts.to_str()} attempts; spent ${c.spent}")?
						Err(NoBaseline) => {}
					}
					for line in Chases.lines(it) {
						Stdout.line!("    ${line}")?
					}
				}
				if Pipeline.pursuing(it) {
					t = Chases.tunable(it.chase)
					Stdout.line!("  settings: budget ${if t.budget == "" "none" else "$${t.budget}"}, token cap ${if t.tokens == "" "none" else t.tokens}${if t.model == "" "" else ", worker ${t.model}"}${if t.judge == "" "" else ", judge ${t.judge}"}")?
					for s in it.steers {
						Stdout.line!("  note for ${Chases.steer_for(s)}: ${s.note}")?
					}
					Stdout.line!("  ${Chases.goal_summary(it)}")?
					for item in Pipeline.checklist(it) {
						Stdout.line!(
							match Pipeline.mark(it, item) {
								Ok(m) => "    [${if m.met "x" else " "}] ${item}: ${m.why.replace_each("\n", " ")}"
								Err(_) => "    [ ] ${item}"
							},
						)?
					}
					for line in Chases.goal_lines(it) {
						Stdout.line!("    ${line}")?
					}
				}
				problems = Pipeline.readiness(it)
				if Pipeline.waiting(it) and Pipeline.reviewing(it) == OnResult and !problems.is_empty() {
					Stdout.line!("  not passed: ${Str.join_with(problems, "; ")}")?
				}
				if it.feedback != "" {
					Stdout.line!("  feedback for the next run: ${it.feedback.replace_each("\n", " ")}")?
				}
				Ok({})
			}
			Err(Refused(why)) => Stdout.line!(why)
		}
	}

summary : Legion.Model, Pipeline.Item, U64 -> Str
summary = |model, it, now_ms| {
	next =
		if model.commits.any(|c| c.id == it.id) {
			"commit waiting"
		} else {
			match Pipeline.next(it) {
				Step(s) => "next: run the ${s} step"
				WaitForHuman => "waiting for a human"
				Stopped =>
					if Pipeline.paused(it) {
						left = if it.retry_at > now_ms Limits.describe((it.retry_at - now_ms) // 1000) else "0s"
						"paused by a usage limit, retrying on its own in ${left} (or now: decide revise; or reject): ${it.error}"
					} else {
						"failed: ${it.error}; retry (decide revise) or reject"
					}
				Finished => "done"
			}
		}
	"#${it.id} ${it.state} (${it.flow.name}), round ${it.round.to_str()}: ${next}"
}
