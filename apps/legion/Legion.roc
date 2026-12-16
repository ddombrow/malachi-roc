import Pipeline
import Journal
import Workflow

## Every item legion knows about, rebuilt from the journal. `apply` is the
## only way this changes, live and on replay alike: the driver journals an
## entry only once `apply` accepted it, and a restart folds the journal
## through `apply` again without re-running any step.
Legion := [].{

	Model : {
		## Every version of every workflow the journal defined, oldest first.
		## The built-in ones count as version 0 until redefined.
		workflows : List(Workflow.Def),
		items : List(Pipeline.Item),
		## Results a human accepted whose commit has not landed yet. They
		## survive a restart, so the driver can finish them.
		commits : List({ id : Str, override : Bool, reason : Str }),
		## Each project's quality gate, by repository (`Gate`; "" for none).
		gates : List({ repo : Str, cmd : Str }),
		## The projects' repositories, in the order they first appeared (added,
		## or a work order's): the journal only grows, so their numbers hold.
		repos : List(Str),
	}

	empty : Model
	empty = { workflows: [], items: [], commits: [], gates: [], repos: [] }

	with_repo : Model, Str -> Model
	with_repo = |model, repo| if model.repos.contains(repo) model else { ..model, repos: model.repos.append(repo) }

	## The repository's quality gate, if one was ever set (even to none).
	gate : Model, Str -> Try(Str, [NotSet])
	gate = |model, repo|
		match model.gates.find_first(|g| g.repo == repo) {
			Ok(g) => Ok(g.cmd)
			Err(_) => Err(NotSet)
		}

	## The latest version of a workflow: the journal's, or a built-in one.
	workflow : Model, Str -> Try(Workflow.Def, [NotFound])
	workflow = |model, name| {
		var $found = Workflow.builtins.find_first(|d| d.name == name)
		for d in model.workflows {
			if d.name == name {
				$found = Ok(d)
			}
		}
		$found
	}

	## Every workflow's latest version: the built-in ones, then the
	## journal's others, in the order they were first defined.
	workflows : Model -> List(Workflow.Def)
	workflows = |model| {
		var $names = Workflow.builtins.map(|d| d.name)
		for d in model.workflows {
			if !$names.contains(d.name) {
				$names = $names.append(d.name)
			}
		}
		$names.keep_oks(|name| workflow(model, name))
	}

	apply : Model, Journal.Entry -> Try(Model, [Refused(Str)])
	apply = |model, entry|
		match entry {
			Defined(e) =>
				match Workflow.parse(e.dot) {
					Ok(def) =>
						if def.name != e.name {
							Err(Refused("the DOT defines ${def.name}, not ${e.name}"))
						} else {
							version = model.workflows.count_if(|d| d.name == e.name) + 1
							Ok({ ..model, workflows: model.workflows.append({ ..def, version }) })
						}
					Err(BadWorkflow(why)) => Err(Refused("workflow ${e.name}: ${why}"))
				}
			At(e) => {
				it = find(model, e.id)?
				now = Pipeline.version(it)
				if now == e.version {
					Ok(model)
				} else {
					Err(Refused("the item has moved on since (it is now at ${it.state}, round ${it.round.to_str()})"))
				}
			}
			Created(e) =>
				if find(model, e.id).is_ok() {
					Err(Refused("there is already an item ${e.id}"))
				} else {
					match workflow(model, e.workflow) {
						Ok(flow) => Ok(with_repo({ ..model, items: model.items.append({ ..Pipeline.new(e.id, e.request, flow), repo: e.repo }) }, e.repo))
						Err(_) => Err(Refused("there is no workflow ${e.workflow}"))
					}
				}
			Fired(e) => change(model, e.id, |it| Pipeline.fire(it, e.trigger, e.note))
			Decided(e) => {
				it = find(model, e.id)?
				if model.commits.any(|c| c.id == e.id) {
					return Err(Refused("item ${e.id} is being committed"))
				}
				decided = Pipeline.decide(it, e.choice, e.reason)?
				commits =
					match decided.then {
						Commit(c) => model.commits.append({ id: e.id, override: c.override, reason: c.reason })
						Nothing => model.commits
					}
				Ok({ ..put(model, decided.item), commits })
			}
			Committed(e) =>
				match model.commits.find_first(|c| c.id == e.id) {
					Ok(c) => {
						it = find(model, e.id)?
						accepted = Pipeline.committed(it, { override: c.override, reason: c.reason })?
						Ok({ ..put(model, accepted), commits: model.commits.keep_if(|p| p.id != e.id) })
					}
					Err(_) => Err(Refused("item ${e.id} has no commit waiting"))
				}
			Added(e) => Ok(with_repo(model, e.repo))
			Gated(e) => Ok({ ..model, gates: model.gates.keep_if(|g| g.repo != e.repo).append({ repo: e.repo, cmd: e.cmd.trim() }) })
			Based(e) => change(model, e.id, |it| Ok({ ..it, base: e.base }))
			Noted(e) => change(model, e.id, |it| Ok({ ..it, feedback: e.feedback }))
			Ran(e) => change(model, e.id, |it| Ok({ ..it, runs: it.runs.append({ role: e.role, round: e.round, ok: e.ok, spent: e.spent }) }))
			Checked(e) => change(model, e.id, |it| Ok({ ..it, checks: it.checks.append({ gate: e.gate, round: e.round, passed: e.passed, tampered: e.tampered }) }))
			Judged(e) => change(model, e.id, |it| Ok({ ..it, verdicts: it.verdicts.append({ node: e.node, round: e.round, pass: e.pass }) }))
			Paused(e) => change(model, e.id, |it| Pipeline.pause(it, e.until_ms))
			Chasing(e) => change(model, e.id, |it| Ok({ ..it, chase: e.chase }))
			Measured(e) => change(model, e.id, |it| Ok({ ..it, measures: it.measures.append(e.measure) }))
		}

	## Fold a journal. Lines that do not parse or apply are reported, not
	## fatal: the rest of the journal still counts. Only whole lines count: a last line with no newline
	## yet is being written, so it is left for the next read. `length` is the
	## journal's length in bytes up to there, where the next entries go
	## (`File.append_at!`).
	replay : Str -> { model : Model, problems : List(Str), length : U64 }
	replay = |text| {
		var $model = empty
		var $problems = []
		var $line_no = 0
		var $length = 0
		lines = Str.split_on(text, "\n")
		for line in lines.take_first(lines.len() - 1) {
			$line_no = $line_no + 1
			$length = $length + line.count_utf8_bytes() + 1
			if line != "" {
				match Journal.decode(line) {
					Ok(entry) =>
						match apply($model, entry) {
							Ok(next) => { $model = next }
							Err(Refused(why)) => { $problems = $problems.append("line ${$line_no.to_str()}: ${why}") }
						}
					Err(_) => { $problems = $problems.append("line ${$line_no.to_str()}: unreadable") }
				}
			}
		}
		{ model: $model, problems: $problems, length: $length }
	}

	## Apply a batch: all of it, or (at the first entry refused) none.
	apply_all : Model, List(Journal.Entry) -> Try(Model, [Refused(Str)])
	apply_all = |model, entries| {
		var $model = model
		for entry in entries {
			$model = apply($model, entry)?
		}
		Ok($model)
	}

	find : Model, Str -> Try(Pipeline.Item, [Refused(Str)])
	find = |model, id|
		match model.items.find_first(|it| it.id == id) {
			Ok(it) => Ok(it)
			Err(_) => Err(Refused("no item ${id}"))
		}

	put : Model, Pipeline.Item -> Model
	put = |model, item| { ..model, items: model.items.map(|it| if it.id == item.id item else it) }

	change : Model, Str, (Pipeline.Item -> Try(Pipeline.Item, [Refused(Str)])) -> Try(Model, [Refused(Str)])
	change = |model, id, f| {
		it = find(model, id)?
		Ok(put(model, f(it)?))
	}

	## The id for the next item.
	next_id : Model -> Str
	next_id = |model| (model.items.len() + 1).to_str()
}

# A journal rebuilds the item it recorded: a full pass through the pipeline,
# a commit that landed, and a refused line that changes nothing.
expect {
	lines = [
		"created\t1\t/src/x\tadd a flag",
		"fired\t1\tspec_ready\t",
		"fired\t1\tchecks_ready\t",
		"decided\t1\tapprove\t",
		"ran\t1\tbuilder\t1\t1",
		"fired\t1\tbuilt\t",
		"checked\t1\t0\t1\t1\t0",
		"judged\t1\t0\t1\t1",
		"judged\t1\t1\t1\t1",
		"fired\t1\tverify_passed\t",
		"fired\t1\treview_passed\t",
		"fired\t1\tbuilt\t", # refused: the item is waiting for a human
		"decided\t1\tapprove\tlooks right",
	]
	waiting = Legion.replay("${Str.join_with(lines, "\n")}\n")
	done = Legion.replay("${Str.join_with(lines.append("committed\t1"), "\n")}\n")
	waiting_ok =
		match waiting.model.items {
			[it] => it.state == "result_review" and waiting.model.commits.len() == 1 and waiting.problems.len() == 1
			_ => False
		}
	done_ok =
		match done.model.items {
			[it] => Pipeline.accepted(it) and it.state == "accepted" and it.round == 1 and done.model.commits.len() == 0
			_ => False
		}
	waiting_ok and done_ok
}

# A decision on an item whose commit is waiting is refused.
expect {
	model = Legion.replay("created\t1\t/src/x\tx\nfired\t1\tspec_ready\t\nfired\t1\tchecks_ready\t\ndecided\t1\tapprove\t\nfired\t1\tbuilt\t\nfired\t1\tverify_passed\t\nfired\t1\treview_failed\t\ndecided\t1\tapprove\tship it\n").model
	Legion.apply(model, Decided({ id: "1", choice: Reject, reason: "" })).is_err()
}

# A batch stamped with the item's version applies only at that version.
expect {
	model = Legion.replay("created\t1\t/r\tx\nfired\t1\tspec_ready\t\n").model
	ok = Legion.apply_all(model, [At({ id: "1", version: 1 }), Noted({ id: "1", feedback: "f" })]).is_ok()
	stale = Legion.apply_all(model, [At({ id: "1", version: 0 }), Noted({ id: "1", feedback: "f" })])
	ok and stale == Err(Refused("the item has moved on since (it is now at checks, round 0)"))
}
# A line still being written is left for the next read.
expect {
	r = Legion.replay("created\t1\t/r\tx\nfired\t1\tspec_re")
	r.length == 15 and r.problems.is_empty() and r.model.items.len() == 1
}

# A workflow defined in the journal is what new items follow, by name; one
# that does not check out is refused, and changes nothing.
expect {
	quick =
		\\digraph quick {
		\\  build  [kind=build];
		\\  verify [kind=verify];
		\\  look   [kind=checkpoint];
		\\  done   [kind=end, result=accepted];
		\\  no     [kind=end, result=rejected];
		\\  build -> verify [label=built];
		\\  verify -> look [label=passed];
		\\  verify -> look [label=failed];
		\\  verify -> look [label=checks_defective];
		\\  look -> done [label=approve];
		\\  look -> no [label=reject];
		\\}
	model = Legion.apply_all(Legion.empty, [Defined({ name: "quick", dot: quick }), Created({ id: "1", repo: "/r", request: "x", workflow: "quick" })])
	bad = Legion.apply(Legion.empty, Defined({ name: "quick", dot: "digraph quick {}" }))
	none = Legion.apply(Legion.empty, Created({ id: "1", repo: "/r", request: "x", workflow: "nope" }))
	ok =
		match model {
			Ok(m) =>
				match m.items {
					[it] => it.state == "build" and it.flow.version == 1 and Legion.workflows(m).map(|d| d.name) == ["build", "chase", "quick"]
					_ => False
				}
			Err(_) => False
		}
	ok and bad.is_err() and none == Err(Refused("there is no workflow nope"))
}

# A gate set again replaces the last; "" is none, and still set.
expect {
	match Legion.apply_all(Legion.empty, [Gated({ repo: "/r", cmd: "just test" }), Gated({ repo: "/r", cmd: "" })]) {
		Ok(m) => Legion.gate(m, "/r") == Ok("") and Legion.gate(m, "/other") == Err(NotSet) and m.gates.len() == 1
		Err(_) => False
	}
}
