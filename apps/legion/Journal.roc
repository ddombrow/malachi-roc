import Pipeline

## What legion writes down: everything that happened from outside the pure
## model (a request, a step's outcome, a human's decision, a commit
## landing), one entry per line. Folding the entries through `Legion.apply`
## rebuilds every item exactly, so the journal is the only state legion keeps.
##
## A line is tab-separated fields, the first naming the entry, with `\`,
## tab and newline escaped as `\\`, `\t` and `\n`.
Journal := [].{

	Entry : [
		## A workflow, defined or redefined (its next version), as DOT.
		Defined({ name : Str, dot : Str }),
		## An item, and the workflow it follows (its latest version).
		Created({ id : Str, repo : Str, request : Str, workflow : Str }),
		## A project, by its repository, added before any work order in it
		## (a work order's repository is a project anyway).
		Added({ repo : Str }),
		## A project's quality gate (`Gate`), by its repository: the command
		## legion runs on each round's work, or "" for none.
		Gated({ repo : Str, cmd : Str }),
		Based({ id : Str, base : Str }),
		Noted({ id : Str, feedback : Str }),
		## An outcome of the item's step, or `fail`.
		Fired({ id : Str, trigger : Str, note : Str }),
		Decided({ id : Str, choice : Pipeline.Choice, reason : Str }),
		Committed({ id : Str }),
		Ran({ id : Str, role : Str, round : U64, ok : Bool, spent : Pipeline.Spent }),
		Checked({ id : Str, gate : Bool, round : U64, passed : Bool, tampered : Bool }),
		## A verify or judge step's verdict, by the step's node.
		Judged({ id : Str, node : Str, round : U64, pass : Bool }),
		## What an item chases (`Pipeline.Chase`), journaled with it.
		Chasing({ id : Str, chase : Pipeline.Chase }),
		## A chase's baseline or attempt, measured.
		Measured({ id : Str, measure : Pipeline.Measure }),
		## A person's note to a chase, for every attempt or one; `now` ends
		## the attempt under way.
		Steered({ id : Str, target : Pipeline.Target, now : Bool, note : Str }),
		## A goal's checklist, drafted or changed.
		Listed({ id : Str, items : List(Str) }),
		## The judge's findings on the goal's work as kept in a round.
		Assessed({ id : Str, round : U64, marks : List(Pipeline.Mark) }),
		## An attempt's chaser is about to get its task, with the notes so far.
		Began({ id : Str, round : U64 }),
		## The step failed on a usage or rate limit: retry it on its own once
		## the clock passes `until_ms` (`Limits`).
		Paused({ id : Str, until_ms : U64 }),
		## The item is still at this version (`Pipeline.version`): written
		## first in a batch whose entries were decided on that version (a
		## step's results, a decision made on a page), so the batch is
		## refused if the item moved meanwhile.
		At({ id : Str, version : U64 }),
	]

	encode : Entry -> Str
	encode = |entry| {
		fields =
			match entry {
				Defined(e) => ["workflow", e.name, e.dot]
				Created(e) => ["created", e.id, e.repo, e.request, e.workflow]
				Added(e) => ["project", e.repo]
				Gated(e) => ["gate", e.repo, e.cmd]
				Based(e) => ["based", e.id, e.base]
				Noted(e) => ["noted", e.id, e.feedback]
				Fired(e) => ["fired", e.id, e.trigger, e.note]
				Decided(e) => ["decided", e.id, choice_name(e.choice), e.reason]
				Committed(e) => ["committed", e.id]
				Ran(e) => ["ran", e.id, e.role, e.round.to_str(), bool(e.ok), e.spent.model, e.spent.turns.to_str(), e.spent.tokens.to_str(), e.spent.cost_micros.to_str(), e.spent.ms.to_str()]
				Checked(e) => ["checked", e.id, bool(e.gate), e.round.to_str(), bool(e.passed), bool(e.tampered)]
				# The second field is what journals before workflows had: whether
				# it was the final review's.
				Judged(e) => ["judged", e.id, bool(e.node != "verify"), e.round.to_str(), bool(e.pass), e.node]
				Paused(e) => ["paused", e.id, e.until_ms.to_str()]
				Chasing(e) => {
					c = e.chase
					["chase", e.id, c.bench, c.metric, c.budget_micros.to_str(), c.tokens.to_str(), c.runs.to_str(), c.min_gain_bp.to_str(), Str.join_with(c.lock, "\n"), c.model, c.judge]
				}
				Measured(e) => ["measured", e.id, e.measure.round.to_str(), e.measure.value, e.measure.status, e.measure.note]
				Steered(e) => ["steer", e.id, target_name(e.target), bool(e.now), e.note]
				Listed(e) => ["list", e.id, Str.join_with(e.items, "\n")]
				Assessed(e) => ["assessed", e.id, e.round.to_str(), Str.join_with(e.marks.map(|m| "${bool(m.met)}\t${escape(m.item)}\t${escape(m.why)}"), "\n")]
				Began(e) => ["began", e.id, e.round.to_str()]
				At(e) => ["at", e.id, e.version.to_str()]
			}
		Str.join_with(fields.map(escape), "\t")
	}

	## The item an entry is about; "" for the project-wide ones.
	item_id : Entry -> Str
	item_id = |entry|
		match entry {
			Defined(_) => ""
			Gated(_) => ""
			Added(_) => ""
			Chasing(e) => e.id
			Measured(e) => e.id
			Steered(e) => e.id
			Listed(e) => e.id
			Assessed(e) => e.id
			Began(e) => e.id
			Created(e) => e.id
			Based(e) => e.id
			Noted(e) => e.id
			Fired(e) => e.id
			Decided(e) => e.id
			Committed(e) => e.id
			Ran(e) => e.id
			Checked(e) => e.id
			Judged(e) => e.id
			Paused(e) => e.id
			At(e) => e.id
		}

	decode : Str -> Try(Entry, [BadEntry(Str)])
	decode = |line| {
		bad = Err(BadEntry(line))
		fields = Str.split_on(line, "\t").map(unescape)
		match fields {
			["workflow", name, dot] => Ok(Defined({ name, dot }))
			# Items from before workflows follow the built-in `build`.
			["created", id, repo, request] => Ok(Created({ id, repo, request, workflow: "build" }))
			["created", id, repo, request, workflow] => Ok(Created({ id, repo, request, workflow }))
			["project", repo] => Ok(Added({ repo: repo }))
			["gate", repo, cmd] => Ok(Gated({ repo, cmd }))
			["based", id, base] => Ok(Based({ id, base }))
			["noted", id, feedback] => Ok(Noted({ id, feedback }))
			["fired", id, trigger, note] => Ok(Fired({ id, trigger: Pipeline.legacy_outcome(trigger), note }))
			["decided", id, choice, reason] =>
				match choice_of(choice) {
					Ok(c) => Ok(Decided({ id, choice: c, reason }))
					Err(_) => bad
				}
			["committed", id] => Ok(Committed({ id: id }))
			# Runs journaled before usage was kept have no usage fields.
			["ran", id, role, round, ok] => Ok(Ran({ id, role, round: num(round)?, ok: flag(ok)?, spent: Pipeline.nothing_spent }))
			["ran", id, role, round, ok, model, turns, tokens, cost, ms] =>
				Ok(Ran({ id, role, round: num(round)?, ok: flag(ok)?, spent: { model, turns: num(turns)?, tokens: num(tokens)?, cost_micros: num(cost)?, ms: num(ms)? } }))
			["checked", id, gate, round, passed, tampered] =>
				Ok(Checked({ id, gate: flag(gate)?, round: num(round)?, passed: flag(passed)?, tampered: flag(tampered)? }))
			# Before workflows, the build workflow's verify or final review.
			["judged", id, final, round, pass] =>
				Ok(Judged({ id, node: if flag(final)? "review" else "verify", round: num(round)?, pass: flag(pass)? }))
			["judged", id, _, round, pass, node] => Ok(Judged({ id, node, round: num(round)?, pass: flag(pass)? }))
			["paused", id, until] => Ok(Paused({ id, until_ms: num(until)? }))
			# Chases journaled before they had their own model.
			["chase", _, _, _, _, _, _, _, _] => decode("${line}\t")
			# Nor, before goals, a judge's.
			["chase", _, _, _, _, _, _, _, _, _] => decode("${line}\t")
			["chase", id, bench, metric, budget, tokens, runs, gain, lock, model, judge] =>
				Ok(Chasing({ id, chase: { bench, metric, budget_micros: num(budget)?, tokens: num(tokens)?, runs: num(runs)?, min_gain_bp: num(gain)?, lock: Str.split_on(lock, "\n").keep_if(|l| l != ""), model, judge } }))
			["measured", id, round, value, status, note] => Ok(Measured({ id, measure: { round: num(round)?, value, status, note } }))
			["steer", id, target, now, note] => Ok(Steered({ id, target: target_of(target)?, now: flag(now)?, note }))
			["list", id, items] => Ok(Listed({ id, items: Str.split_on(items, "\n").keep_if(|l| l != "") }))
			["assessed", id, round, marks] => Ok(Assessed({ id, round: num(round)?, marks: marks_of(marks)? }))
			["began", id, round] => Ok(Began({ id, round: num(round)? }))
			["at", id, version] => Ok(At({ id, version: num(version)? }))
			_ => bad
		}
	}

	marks_of : Str -> Try(List(Pipeline.Mark), [BadEntry(Str)])
	marks_of = |text| {
		var $marks = []
		for line in Str.split_on(text, "\n") {
			match Str.split_on(line, "\t").map(unescape) {
				[met, item, why] => { $marks = $marks.append({ item, met: flag(met)?, why }) }
				[""] => {}
				_ => return Err(BadEntry("not a judge's finding: ${line}"))
			}
		}
		Ok($marks)
	}

	target_name : Pipeline.Target -> Str
	target_name = |t|
		match t {
			Every => "every"
			Next => "next"
			Attempt(n) => n.to_str()
		}

	target_of : Str -> Try(Pipeline.Target, [BadEntry(Str)])
	target_of = |s|
		match s {
			"every" => Ok(Every)
			"next" => Ok(Next)
			_ => num(s).map_ok(|n| Attempt(n))
		}

	num : Str -> Try(U64, [BadEntry(Str)])
	num = |s|
		match U64.from_str(s) {
			Ok(n) => Ok(n)
			Err(_) => Err(BadEntry("not a number: ${s}"))
		}

	flag : Str -> Try(Bool, [BadEntry(Str)])
	flag = |s|
		match s {
			"1" => Ok(True)
			"0" => Ok(False)
			_ => Err(BadEntry("not 0 or 1: ${s}"))
		}

	bool : Bool -> Str
	bool = |b| if b "1" else "0"

	escape : Str -> Str
	escape = |s| s.replace_each("\\", "\\\\").replace_each("\t", "\\t").replace_each("\n", "\\n")

	## Undo `escape`, one byte at a time: replacing each sequence in turn
	## would read the `\t` in an escaped `\\t` as a tab.
	unescape : Str -> Str
	unescape = |s|
		if !s.contains("\\") {
			s
		} else {
			var $out = []
			var $after_backslash = False
			for b in s.to_utf8() {
				if $after_backslash {
					$out = $out.append(if b == 't' '\t' else if b == 'n' '\n' else b)
					$after_backslash = False
				} else if b == '\\' {
					$after_backslash = True
				} else {
					$out = $out.append(b)
				}
			}
			Str.from_utf8($out) ?? s
		}

	choices : List(Pipeline.Choice)
	choices = [Approve, Revise, Reject, Review]

	choice_name : Pipeline.Choice -> Str
	choice_name = |c|
		match c {
			Approve => "approve"
			Revise => "revise"
			Reject => "reject"
			Review => "review"
		}

	choice_of : Str -> Try(Pipeline.Choice, [NotFound])
	choice_of = |name| choices.find_first(|c| choice_name(c) == name)
}

# Every kind of entry survives a round trip, awkward text included.
expect {
	entries : List(Journal.Entry)
	entries = [
		At({ id: "1", version: 7 }),
		Paused({ id: "1", until_ms: 1797200000000 }),
		Chasing({ id: "1", chase: { bench: "go test -bench=. -run=^$ ./...", metric: "BenchmarkParse ns/op", budget_micros: 5_000_000, tokens: 0, runs: 3, min_gain_bp: 200, lock: [":(glob)**/*_test.go", "bench"], model: "opencode-go/claude-haiku-5-5", judge: "x/y" } }),
		Listed({ id: "1", items: ["every public function has an example", "a\tb \\ c"] }),
		Assessed({ id: "1", round: 2, marks: [{ item: "a\tb", met: True, why: "src/x.rs:3\nand \\t" }, { item: "c", met: False, why: "" }] }),
		Assessed({ id: "1", round: 3, marks: [] }),
		Steered({ id: "1", target: Every, now: False, note: "prefer\nsafe code" }),
		Steered({ id: "1", target: Next, now: True, note: "try SIMD" }),
		Steered({ id: "1", target: Attempt(9), now: False, note: "x" }),
		Began({ id: "1", round: 3 }),
		Measured({ id: "1", measure: { round: 2, value: "2400.5", status: "kept", note: "Reuse the\tbuffer" } }),
		Defined({ name: "quick", dot: "digraph quick {\n  a [kind=build];\n}" }),
		Created({ id: "1", repo: "/src/x", request: "Fix\tthe \\t bug\nin two lines\\", workflow: "build" }),
		Added({ repo: "/src/x" }),
		Gated({ repo: "/src/x", cmd: "go vet ./... && go test ./..." }),
		Gated({ repo: "/src/x", cmd: "" }),
		Based({ id: "1", base: "abc123" }),
		Noted({ id: "1", feedback: "" }),
		Fired({ id: "1", trigger: "checks_defective", note: "" }),
		Decided({ id: "1", choice: Revise, reason: "more tests" }),
		Committed({ id: "1" }),
		Ran({ id: "1", role: "builder", round: 2, ok: False, spent: Pipeline.nothing_spent }),
		Ran({ id: "1", role: "spec", round: 0, ok: True, spent: { model: "claude-haiku-5-5", turns: 12, tokens: 48_000, cost_micros: 61_250, ms: 93_400 } }),
		Checked({ id: "1", gate: True, round: 2, passed: True, tampered: False }),
		Judged({ id: "1", node: "verify", round: 2, pass: True }),
		Judged({ id: "1", node: "security", round: 2, pass: False }),
	]
	entries.map(|e| Journal.decode(Journal.encode(e))) == entries.map(|e| Ok(e))
}

expect Journal.encode(Created({ id: "1", repo: "r", request: "a\tb", workflow: "build" })) == "created\t1\tr\ta\\tb\tbuild"
# Lines from before workflows.
expect Journal.decode("created\t1\tr\tx") == Ok(Created({ id: "1", repo: "r", request: "x", workflow: "build" }))
expect Journal.decode("fired\t1\tchecks_invalid\t") == Ok(Fired({ id: "1", trigger: "invalid", note: "" }))
expect Journal.decode("judged\t1\t1\t2\t0") == Ok(Judged({ id: "1", node: "review", round: 2, pass: False }))
expect Journal.decode("").is_err()
# A run journaled before usage was kept reads as having spent nothing.
expect Journal.decode("ran\t1\tbuilder\t1\t1") == Ok(Ran({ id: "1", role: "builder", round: 1, ok: True, spent: Pipeline.nothing_spent }))

# A chase journaled before chases had their own model still reads.
expect Journal.decode("chase\t8\tjust bench\t\t5000000\t0\t3\t500\t") == Ok(Chasing({ id: "8", chase: { ..Pipeline.no_chase, bench: "just bench", budget_micros: 5_000_000, min_gain_bp: 500 } }))
