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
			Steered(e) => change(model, e.id, |it| Pipeline.steer(it, e.target, e.now, e.note))
			Listed(e) => change(model, e.id, |it| Pipeline.set_list(it, e.items))
			Assessed(e) => change(model, e.id, |it| Ok({ ..it, assessments: it.assessments.append({ round: e.round, marks: e.marks }) }))
			Began(e) => change(model, e.id, |it| Ok({ ..it, began: e.round }))
			Measured(e) => change(model, e.id, |it| Ok({ ..it, measures: it.measures.append(e.measure) }))
		}

	## Fold a journal. Lines that do not parse or apply are reported, not
	## fatal: the rest of the journal still counts. Only whole lines count: a last line with no newline
	## yet is being written, so it is left for the next read. `length` is the
	## journal's length in bytes up to there, where the next entries go
	## (`File.append_at!`).
	replay : Str -> { model : Model, problems : List(Str), length : U64 }
	replay = |text| {
		lines = Str.split_on(text, "\n")
		whole = lines.take_first(lines.len() - 1)
		# Roc's list update (`List.set`) copies the list in legion's build,
		# so folding every entry into one model would copy every item per
		# entry. Instead: the project-wide entries in order, setting each
		# item's entries aside (with the workflows as they were); then each
		# item's entries on a model of that item alone, appended (appending
		# does not copy). Each item's entries only ever touch that item.
		var $model = empty
		var $problems = []
		var $aside = []
		var $line_no = 0
		var $length = 0
		for line in whole {
			$line_no = $line_no + 1
			$length = $length + line.count_utf8_bytes() + 1
			if line != "" {
				match Journal.decode(line) {
					Ok(entry) => {
						id = Journal.item_id(entry)
						if id == "" {
							match apply($model, entry) {
								Ok(next) => { $model = next }
								Err(Refused(why)) => { $problems = $problems.append({ line: $line_no, why }) }
							}
						} else {
							# An item's project is the project's when it is created.
							match entry {
								Created(e) if workflow($model, e.workflow).is_ok() => { $model = with_repo($model, e.repo) }
								_ => {}
							}
							$aside = $aside.append({ id, order: U64.from_str(id) ?? 0, line: $line_no, entry, workflows: $model.workflows })
						}
					}
					Err(_) => { $problems = $problems.append({ line: $line_no, why: "unreadable" }) }
				}
			}
		}
		# Items in the order they were numbered (`next_id`); a line's place
		# keeps each item's entries in journal order.
		sorted = $aside.sort_with(|x, y|
			if x.order < y.order Before
			else if x.order > y.order After
			else if x.id != y.id (if bytes_before(x.id, y.id) Before else After)
			else if x.line < y.line Before
			else if x.line > y.line After
			else Same)
		var $items = []
		var $commits = []
		var $one = empty
		var $current = ""
		for e in sorted {
			if e.id != $current {
				$items = $items.concat($one.items)
				$commits = $commits.concat($one.commits)
				$one = empty
				$current = e.id
			}
			match apply({ ..$one, workflows: e.workflows }, e.entry) {
				Ok(next) => { $one = next }
				Err(Refused(why)) => { $problems = $problems.append({ line: e.line, why }) }
			}
		}
		$items = $items.concat($one.items)
		$commits = $commits.concat($one.commits)
		ordered = $problems.sort_with(|x, y| if x.line < y.line Before else if x.line > y.line After else Same)
		{
			model: { ..$model, items: $items, commits: $commits },
			problems: ordered.map(|p| "line ${p.line.to_str()}: ${p.why}"),
			length: $length,
		}
	}

	## Whether `a` sorts before `b`, byte by byte.
	bytes_before : Str, Str -> Bool
	bytes_before = |a, b| {
		xs = a.to_utf8()
		ys = b.to_utf8()
		var $i = 0
		while $i < xs.len() and $i < ys.len() {
			x = xs.get($i) ?? 0
			y = ys.get($i) ?? 0
			if x != y {
				return x < y
			}
			$i = $i + 1
		}
		xs.len() < ys.len()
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
		match at(model, id) {
			Ok(i) => model.items.get(i).map_err(|_| Refused("no item ${id}"))
			Err(_) => Err(Refused("no item ${id}"))
		}

	## Where item `id` is in the list. Ids are numbered from 1 in order
	## (`next_id`), so item N is at N - 1: a lookup costs nothing however
	## many items there are, which keeps replaying a journal linear.
	at : Model, Str -> Try(U64, [Missing])
	at = |model, id|
		match U64.from_str(id) {
			Ok(n) if n >= 1 =>
				match model.items.get(n - 1) {
					Ok(it) if it.id == id => Ok(n - 1)
					_ => scan(model, id)
				}
			_ => scan(model, id)
		}

	scan : Model, Str -> Try(U64, [Missing])
	scan = |model, id| {
		var $i = 0
		for it in model.items {
			if it.id == id {
				return Ok($i)
			}
			$i = $i + 1
		}
		Err(Missing)
	}

	## Replace the item in place (the fold's model is its only owner, so
	## nothing is copied).
	put : Model, Pipeline.Item -> Model
	put = |model, item|
		match at(model, item.id) {
			Ok(i) => { ..model, items: model.items.set(i, item) ?? model.items }
			Err(Missing) => model
		}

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
					[it] => it.state == "build" and it.flow.version == 1 and Legion.workflows(m).map(|d| d.name) == ["build", "chase", "goal", "quick"]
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
