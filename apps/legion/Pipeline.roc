import Workflow

## An item's way through its workflow, as pure data: where it is, the moves
## it made, and the human decisions that started some of them. The workflow
## (`Workflow.Def`) is the table: it says which step each node runs and
## where each outcome leads; this module follows it. It began as a port of
## malachi-legion's internal/pipeline/fsm.go, whose pipeline is now the
## built-in `build` workflow, and whose fsm_test.go is ported below against
## it.
##
## Nothing here runs anything. A step (an agent run, checks, git) reports
## what happened as an outcome, and `fire` looks up where that leads; the
## driver reads `next` to know which step to run. That keeps every change
## of state, round and failure in one place, and makes the whole item a fold
## over its outcomes and decisions: the journal can rebuild it after a
## restart without re-running anything.
Pipeline := [].{

	## What a run spent: its model, turns (model calls), tokens, cost in
	## millionths of a dollar (0 when the provider reports none) and time in
	## milliseconds.
	Spent : { model : Str, turns : U64, tokens : U64, cost_micros : U64, ms : U64 }

	nothing_spent : Spent
	nothing_spent = { model: "", turns: 0, tokens: 0, cost_micros: 0, ms: 0 }

	## An agent run, by its role (scout, spec, checker, builder, verifier,
	## reviewer, or a judge's role).
	Run : { role : Str, round : U64, ok : Bool, spent : Spent }

	## A run of acceptance checks or of the repository's quality gate.
	Checks : { gate : Bool, round : U64, passed : Bool, tampered : Bool }

	## What a chase follows (`Bench`): the benchmark command, the selector of
	## its number, the budget (millionths of a dollar, and tokens for runs
	## priced at nothing; 0: none), how many times each measurement runs, the
	## smallest gain kept (in hundredths of a percent), and the git pathspecs
	## locked against change. `bench` is "" for an item that chases no
	## benchmark; one pursuing a goal uses the budget and the models only
	## (`model` the worker's, `judge` the judge's).
	Chase : { bench : Str, metric : Str, budget_micros : U64, tokens : U64, runs : U64, min_gain_bp : U64, lock : List(Str), model : Str, judge : Str }

	no_chase : Chase
	no_chase = { bench: "", metric: "", budget_micros: 0, tokens: 0, runs: 3, min_gain_bp: 200, lock: [], model: "", judge: "" }

	## A chase's measurement: the baseline (round 0) or an attempt, its
	## number as text ("" when there was none), what came of it (baseline,
	## kept, no gain, gate failed, tampered, no change, no result) and the
	## attempt's idea.
	## `ended early` is an attempt cut short by a steering note.
	##
	## A goal's attempts are measures too: the value is how many checklist
	## items are met ("2/5"), and the statuses are kept (something new is
	## met), `nothing_new`, `unjudged`, undone (it broke an item), judged
	## (nothing changed, but the work was judged again), gate failed, no
	## change and ended early.
	Measure : { round : U64, value : Str, status : Str, note : Str }

	## A goal's checklist, as approved or changed in round `given`: the goal
	## is met when every item is. The last one counts.
	Listing : { given : U64, items : List(Str) }

	## A judge's finding on one item, with its evidence or what is missing.
	Mark : { item : Str, met : Bool, why : Str }

	## The judge's findings on the work as kept in a round.
	Assessment : { round : U64, marks : List(Mark) }

	## A person's note to a chase: which attempt it was given in, the one
	## it is for (0: every attempt), and what it says. Every later attempt
	## is told every note.
	Steer : { given : U64, round : U64, note : Str }

	## Which attempt a note is for, as it is given.
	Target : [Every, Next, Attempt(U64)]

	## A verify or judge step's verdict on a round, by the step's node.
	Verdict : { node : Str, round : U64, pass : Bool }

	Checkpoint : [OnSpec, OnList, OnResult, OnFailure]

	Choice : [Approve, Revise, Reject, Review]

	Decision : { checkpoint : Checkpoint, round : U64, choice : Choice, reason : Str, override : Bool }

	## A move: from node to node, on an outcome (or `fail`, `retry`).
	Transition : { from : Str, to : Str, trigger : Str, round : U64, note : Str }

	Item : {
		id : Str,
		request : Str,
		## The repository the work is for, and the commit it started from
		## ("" until its worktree exists).
		repo : Str,
		base : Str,
		## The workflow, as it was when the item started.
		flow : Workflow.Def,
		## The node it is at.
		state : Str,
		## The round: 0 until a move starts one, and one more each time.
		round : U64,
		## Set when the step in `state` failed; retrying clears it.
		error : Str,
		## When a failed step retries on its own (ms since the epoch; 0:
		## only when someone says): a usage limit's reset. Any move clears it.
		retry_at : U64,
		## Waiting for the next agent run.
		feedback : Str,
		runs : List(Run),
		checks : List(Checks),
		verdicts : List(Verdict),
		chase : Chase,
		measures : List(Measure),
		lists : List(Listing),
		assessments : List(Assessment),
		steers : List(Steer),
		## The last attempt whose chaser was given its task (`Began`): it
		## has read the notes so far.
		began : U64,
		## The attempt someone asked to end early (0: none).
		cut : U64,
		decisions : List(Decision),
		transitions : List(Transition),
	}

	## What the driver should do with an item next: run the step at a node,
	## or nothing.
	Next : [Step(Str), WaitForHuman, Stopped, Finished]

	## What a decision leaves for the driver: accepting work needs a commit,
	## and the item reaches its accepted end only once `committed` says it
	## landed, so a failed commit leaves it waiting.
	Then : [Nothing, Commit({ override : Bool, reason : Str })]

	new : Str, Str, Workflow.Def -> Item
	new = |id, request, flow| {
		id,
		request,
		repo: "",
		base: "",
		flow,
		state: Workflow.start(flow),
		round: 0,
		error: "",
		retry_at: 0,
		feedback: "",
		runs: [],
		checks: [],
		verdicts: [],
		chase: no_chase,
		measures: [],
		lists: [],
		assessments: [],
		steers: [],
		began: 0,
		cut: 0,
		decisions: [],
		transitions: [],
	}

	# ---- where the item is ----------------------------------------------------

	## The node the item is at.
	here : Item -> Workflow.Node
	here = |it|
		match Workflow.node(it.flow, it.state) {
			Ok(n) => n
			Err(_) => { name: it.state, kind: End, attrs: [] }
		}

	kind : Item -> Workflow.Kind
	kind = |it| here(it).kind

	waiting : Item -> Bool
	waiting = |it| kind(it) == Checkpoint

	done : Item -> Bool
	done = |it| kind(it) == End

	## Whether it ended accepted.
	accepted : Item -> Bool
	accepted = |it| done(it) and Workflow.result(here(it)) == "accepted"

	failed : Item -> Bool
	failed = |it| it.error != ""

	## A failed step waiting out a usage limit, to retry on its own.
	paused : Item -> Bool
	paused = |it| failed(it) and it.retry_at > 0

	## Whether a paused step's wait is over at `now_ms`.
	retry_due : Item, U64 -> Bool
	retry_due = |it, now_ms| paused(it) and now_ms >= it.retry_at

	## Retry the failed step on its own at `at_ms`.
	pause : Item, U64 -> Try(Item, [Refused(Str)])
	pause = |it, at_ms|
		if failed(it) {
			Ok({ ..it, retry_at: at_ms })
		} else {
			Err(Refused("item ${it.id} has not failed; there is nothing to retry"))
		}

	## The step to run, or why there is none.
	next : Item -> Next
	next = |it|
		if done(it) {
			Finished
		} else if failed(it) {
			Stopped
		} else if waiting(it) {
			WaitForHuman
		} else {
			Step(it.state)
		}

	## Which review a checkpoint is: of a spec, a goal's checklist, or a
	## result.
	reviewing : Item -> Checkpoint
	reviewing = |it|
		match Workflow.attr(here(it).attrs, "review") {
			"spec" => OnSpec
			"checklist" => OnList
			_ => OnResult
		}

	# ---- moving ---------------------------------------------------------------

	## Whether a move may be taken now.
	allowed : Item, Workflow.Edge -> Bool
	allowed = |it, e|
		(e.max_rounds == 0 or it.round < e.max_rounds)
		and (e.max_visits == 0 or entries(it, e.to, e.since) < e.max_visits)
		and (!e.not_asked or !review_asked(it))

	## How many times the item entered `node` since it last entered `since`
	## (since it started, when `since` is "" or it never did). Starting counts
	## as entering the first node; failing and retrying, which stay put, do
	## not count.
	entries : Item, Str, Str -> U64
	entries = |it, node, since| {
		var $n = if node == Workflow.start(it.flow) 1 else 0
		for t in it.transitions {
			if since != "" and t.to == since {
				$n = 0
			}
			if t.to == node and t.trigger != "fail" and t.trigger != "retry" {
				$n = $n + 1
			}
		}
		$n
	}

	## The move an outcome would make now, without making it.
	move_for : Item, Str -> Try(Workflow.Edge, [NoMove])
	move_for = |it, outcome|
		match it.flow.edges.find_first(|e| e.from == it.state and e.outcome == outcome and allowed(it, e)) {
			Ok(e) => Ok(e)
			Err(_) => Err(NoMove)
		}

	## Where an outcome would lead now.
	leads_to : Item, Str -> Try(Workflow.Node, [NoMove])
	leads_to = |it, outcome| {
		e = move_for(it, outcome)?
		match Workflow.node(it.flow, e.to) {
			Ok(n) => Ok(n)
			Err(_) => Err(NoMove)
		}
	}

	## Make the move an outcome leads to, and record it. `note` is the error
	## for `fail`, the reason for `retry`. Besides the workflow's outcomes,
	## every working step can `fail`, and a failed one can `retry` (the same
	## step, the same round) or `reject`. A move the workflow does not have
	## is refused and changes nothing.
	fire : Item, Str, Str -> Try(Item, [Refused(Str)])
	fire = |it, outcome, note| {
		moved = |to, round, error| {
			t = { from: it.state, to, trigger: outcome, round, note }
			Ok({ ..it, state: to, round, error, retry_at: 0, transitions: it.transitions.append(t) })
		}
		if failed(it) {
			match outcome {
				"retry" => moved(it.state, it.round, "")
				"reject" => moved(Workflow.rejected(it.flow), it.round, "")
				_ => Err(Refused("item ${it.id} failed at ${it.state}; retry or reject it first"))
			}
		} else if outcome == "fail" {
			if Workflow.working(kind(it)) {
				moved(it.state, it.round, note)
			} else {
				Err(Refused("item ${it.id} is at ${it.state}, where nothing runs to fail"))
			}
		} else {
			match move_for(it, outcome) {
				Ok(e) => moved(e.to, if e.new_round it.round + 1 else it.round, it.error)
				Err(NoMove) => Err(Refused("item ${it.id} is at ${it.state}: ${outcome} leads nowhere from there"))
			}
		}
	}

	# ---- what happened --------------------------------------------------------

	## Whether a human asked for this round's judging, at a result checkpoint.
	review_asked : Item -> Bool
	review_asked = |it|
		match it.decisions.last() {
			Ok(d) => d.checkpoint == OnResult and d.choice == Review and d.round == it.round
			Err(_) => False
		}

	## Whether the latest round passed everything the workflow checks, and if
	## not, what did not: the acceptance checks and each verify step's
	## verdict, when it has verify steps, and each judge's.
	readiness : Item -> List(Str)
	readiness = |it| {
		var $problems = []
		nodes = it.flow.nodes
		if nodes.any(|n| n.kind == Verify) {
			match latest_checks(it, False) {
				Ok(c) =>
					if !c.passed {
						$problems = $problems.append("acceptance checks fail")
					} else if c.tampered {
						$problems = $problems.append("the builder changed check files")
					}
				Err(_) => { $problems = $problems.append("acceptance checks fail") }
			}
			# Only this round's: a project whose gate was removed has none.
			match latest_checks(it, True) {
				Ok(g) if g.round == it.round and !g.passed => { $problems = $problems.append("the quality gate fails") }
				_ => {}
			}
		}
		if nodes.any(|n| n.kind == Chase) and !it.measures.any(|m| m.status == "kept") {
			$problems = $problems.append("no attempt improved the benchmark")
		}
		if pursuing(it) {
			list = checklist(it)
			if list.is_empty() {
				$problems = $problems.append("there is no checklist")
			} else if !goal_met(it) {
				$problems = $problems.append("${(list.len() - met_count(it)).to_str()} of ${list.len().to_str()} checklist items are not met")
			}
			match it.measures.keep_if(|m| m.status != "stopped").last() {
				Ok(m) if m.status == unjudged => { $problems = $problems.append("the last attempt was not judged") }
				_ => {}
			}
		}
		for n in nodes {
			if n.kind == Verify {
				match verdict(it, n.name, it.round) {
					Ok(v) if v.pass => {}
					_ => { $problems = $problems.append("the verifier did not pass it") }
				}
			} else if n.kind == Judge {
				name = Workflow.title(n)
				match verdict(it, n.name, it.round) {
					Ok(v) =>
						if !v.pass {
							$problems = $problems.append("the ${name} did not pass it")
						}
					Err(_) => { $problems = $problems.append("no ${name}") }
				}
			}
		}
		$problems
	}

	## Whether the item chases a benchmark.
	chasing : Item -> Bool
	chasing = |it| it.chase.bench != ""

	## Whether the item pursues a goal, judged against a checklist.
	pursuing : Item -> Bool
	pursuing = |it| it.flow.nodes.any(|n| n.kind == Pursue)

	## Whether it makes attempts on a budget: at a benchmark or a goal.
	trying : Item -> Bool
	trying = |it| chasing(it) or pursuing(it)

	## Statuses of a goal's kept attempts besides `kept`.
	nothing_new : Str
	nothing_new = "kept, nothing new met"

	unjudged : Str
	unjudged = "kept, not judged"

	## How many attempts were kept: each is a commit on the branch.
	kept : Item -> U64
	kept = |it| it.measures.count_if(|m| m.status.starts_with("kept"))

	## The goal's checklist now.
	checklist : Item -> List(Str)
	checklist = |it| (it.lists.last().map_ok(|l| l.items)) ?? []

	## Change the checklist: trimmed, without blanks or repeats.
	set_list : Item, List(Str) -> Try(Item, [Refused(Str)])
	set_list = |it, given| {
		var $items = []
		for line in given {
			item = line.replace_each("\n", " ").trim()
			if item != "" and !$items.contains(item) {
				$items = $items.append(item)
			}
		}
		if !pursuing(it) {
			Err(Refused("#${it.id} pursues no goal, so it has no checklist"))
		} else if done(it) {
			Err(Refused("#${it.id} is finished"))
		} else if $items.is_empty() {
			Err(Refused("a checklist needs at least one item"))
		} else {
			Ok({ ..it, lists: it.lists.append({ given: it.round, items: $items }) })
		}
	}

	## The judge's latest finding on a checklist item. An item reworded
	## since is a new one, not judged yet.
	mark : Item, Str -> Try(Mark, [NotFound])
	mark = |it, item|
		match it.assessments.last() {
			Ok(a) => a.marks.find_first(|m| m.item == item)
			Err(_) => Err(NotFound)
		}

	met : Item, Str -> Bool
	met = |it, item| (mark(it, item).map_ok(|m| m.met)) ?? False

	met_count : Item -> U64
	met_count = |it| checklist(it).count_if(|item| met(it, item))

	goal_met : Item -> Bool
	goal_met = |it| !checklist(it).is_empty() and checklist(it).all(|item| met(it, item))

	## Attempts in a row that may meet nothing new before a goal comes back
	## to a human.
	patience : U64
	patience = 3

	## Whether a goal is stuck: its last `patience` attempts met nothing
	## new, none of them before a human last helped (a revise, a note, or a
	## changed checklist).
	stuck : Item -> Bool
	stuck = |it| {
		from = chase_from(it)
		noted = (it.steers.last().map_ok(|s| s.given)) ?? 0
		listed = (it.lists.last().map_ok(|l| l.given)) ?? 0
		recent = it.measures.keep_if(|m| m.round >= from and m.round > noted and m.round > listed and m.status != "stopped" and m.status != "ended early").take_last(patience)
		recent.len() == patience and recent.all(|m| m.status != "kept")
	}

	## The number to beat: the last kept attempt's, else the baseline's.
	best : Item -> Try(Measure, [NotFound])
	best = |it| {
		var $found = Err(NotFound)
		for m in it.measures {
			if m.status == "baseline" or m.status == "kept" {
				$found = Ok(m)
			}
		}
		$found
	}

	## What the chase's runs spent since a human last sent it back to chase
	## more (a revise at its result review gives it its budget again).
	spent_since_decision : Item -> { cost_micros : U64, tokens : U64, attempts : U64 }
	spent_since_decision = |it| {
		from = chase_from(it)
		var $cost = 0
		var $tokens = 0
		for r in it.runs {
			if r.round >= from {
				$cost = $cost + r.spent.cost_micros
				$tokens = $tokens + r.spent.tokens
			}
		}
		{ cost_micros: $cost, tokens: $tokens, attempts: it.measures.count_if(|m| m.round >= from and m.status != "baseline" and m.status != "stopped") }
	}

	## Why a chase cannot be asked to stop now, if it cannot: it is not
	## chasing, or it is finished, or it waits for you, or it is stopping.
	stoppable : Item -> Try({}, [Refused(Str)])
	stoppable = |it|
		if !trying(it) {
			Err(Refused("#${it.id} is not chasing a benchmark or a goal"))
		} else if done(it) or waiting(it) or failed(it) or kind(it) == ListGoal {
			Err(Refused("#${it.id} is not chasing now"))
		} else if stop_asked(it) {
			Err(Refused("#${it.id} is already stopping"))
		} else {
			Ok({})
		}

	## The entry that asks a chase to stop.
	stop_measure : Item -> Measure
	stop_measure = |it| { round: it.round, value: "", status: "stopped", note: "" }

	## Whether an attempt's chaser has its task and its result is not in.
	attempt_under_way : Item -> Bool
	attempt_under_way = |it| trying(it) and it.round > 0 and it.began == it.round and !done(it) and !waiting(it) and !failed(it)

	## The next attempt that will read the notes.
	next_attempt : Item -> U64
	next_attempt = |it| if it.round == 0 or waiting(it) or attempt_under_way(it) it.round + 1 else it.round

	## Give the chase a note; `now` also ends the attempt under way, if one
	## is, so the next one starts with the note.
	steer : Item, Target, Bool, Str -> Try(Item, [Refused(Str)])
	steer = |it, target, now, note| {
		coming = next_attempt(it)
		round =
			match target {
				Every => 0
				Next => coming
				Attempt(n) => n
			}
		if !trying(it) {
			Err(Refused("#${it.id} is not chasing a benchmark or a goal"))
		} else if done(it) {
			Err(Refused("#${it.id} is finished"))
		} else if note.trim() == "" {
			Err(Refused("a steering note needs some text"))
		} else if target != Every and round < coming {
			Err(Refused("attempt ${round.to_str()} has started already; the next is ${coming.to_str()}"))
		} else {
			Ok({ ..it, steers: it.steers.append({ given: it.round, round, note: note.trim() }), cut: if now and attempt_under_way(it) it.round else it.cut })
		}
	}

	## Whether someone asked to end the attempt it is at.
	cut_asked : Item -> Bool
	cut_asked = |it| it.cut > 0 and it.cut == it.round

	## The round the chase's current budget started at: after the last
	## result review that sent it on (a retry after a failure, or an
	## approval, is no new budget).
	chase_from : Item -> U64
	chase_from = |it|
		match it.decisions.keep_if(|d| d.checkpoint == OnResult and d.choice == Revise).last() {
			Ok(d) => d.round + 1
			Err(_) => 0
		}

	## Whether someone asked the chase to stop (a `stopped` measure) since
	## it last set off: it ends at its next attempt, for the result review.
	stop_asked : Item -> Bool
	stop_asked = |it| {
		from = chase_from(it)
		it.measures.any(|m| m.status == "stopped" and m.round >= from)
	}

	## Whether the chase's budget is spent: its dollars, or its tokens, or
	## (with neither priced) its attempts' safety cap.
	budget_spent : Item -> Bool
	budget_spent = |it| {
		s = spent_since_decision(it)
		c = it.chase
		(c.budget_micros > 0 and s.cost_micros >= c.budget_micros)
		or (c.tokens > 0 and s.tokens >= c.tokens)
		or s.attempts >= max_attempts
	}

	## However cheap the runs, a chase stops after this many attempts.
	max_attempts : U64
	max_attempts = 50

	latest_checks : Item, Bool -> Try(Checks, [NotFound])
	latest_checks = |it, gate| {
		var $found = Err(NotFound)
		for c in it.checks {
			if c.gate == gate {
				$found = Ok(c)
			}
		}
		$found
	}

	verdict : Item, Str, U64 -> Try(Verdict, [NotFound])
	verdict = |it, node, round| {
		var $found = Err(NotFound)
		for v in it.verdicts {
			if v.node == node and v.round == round {
				$found = Ok(v)
			}
		}
		$found
	}

	# ---- deciding -------------------------------------------------------------

	## A human's decision on an item waiting at a checkpoint, or on a failed
	## step. It runs nothing: read `next` (and `Then`) after.
	decide : Item, Choice, Str -> Try({ item : Item, then : Then }, [Refused(Str)])
	decide = |it, choice, given| {
		reason = given.trim()
		if failed(it) {
			match choice {
				Revise => {
					feedback = if reason == "" it.feedback else "A human retried after a failure and said:\n\n${reason}"
					moved = fire({ ..it, feedback }, "retry", reason)?
					Ok({ item: record(moved, { checkpoint: OnFailure, round: moved.round, choice: Revise, reason, override: False }), then: Nothing })
				}
				Reject => {
					moved = fire(it, "reject", reason)?
					Ok({ item: record(moved, { checkpoint: OnFailure, round: moved.round, choice: Reject, reason, override: False }), then: Nothing })
				}
				_ => Err(Refused("a failed item can only be retried (revise) or rejected"))
			}
		} else if !waiting(it) {
			Err(Refused("item is at ${it.state}, not waiting for a decision"))
		} else {
			checkpoint = reviewing(it)
			outcome = choice_outcome(choice)
			to =
				match leads_to(it, outcome) {
					Ok(n) => n
					Err(NoMove) => return Err(Refused("${it.state} does not offer ${outcome}"))
				}
			if choice == Revise and reason == "" {
				return Err(Refused("a revision needs a reason: it is what the agent is told"))
			}
			d = { checkpoint, round: it.round, choice, reason, override: False }
			match choice {
				Approve =>
					if to.kind == End and Workflow.result(to) == "accepted" {
						problems = readiness(it)
						if problems.len() > 0 and reason == "" {
							Err(Refused("the work has not passed (${Str.join_with(problems, "; ")}); accepting it anyway needs a reason"))
						} else {
							Ok({ item: it, then: Commit({ override: problems.len() > 0, reason }) })
						}
					} else {
						# Notes on approving are for whoever works next.
						feedback = if reason == "" it.feedback else "The human approved, and noted:\n\n${reason}"
						moved = fire({ ..it, feedback }, outcome, "")?
						Ok({ item: record(moved, d), then: Nothing })
					}
				Revise => {
					moved = fire({ ..it, feedback: "A human reviewer asked for changes:\n\n${reason}" }, outcome, "")?
					Ok({ item: record(moved, d), then: Nothing })
				}
				Reject => {
					moved = fire(it, outcome, "")?
					Ok({ item: record(moved, d), then: Nothing })
				}
				Review =>
					if verdict(it, to.name, it.round).is_ok() {
						Err(Refused("round ${it.round.to_str()} already has a ${Workflow.title(to)}"))
					} else {
						moved = fire(it, outcome, "")?
						Ok({ item: record(moved, d), then: Nothing })
					}
			}
		}
	}

	choice_outcome : Choice -> Str
	choice_outcome = |c|
		match c {
			Approve => "approve"
			Revise => "revise"
			Reject => "reject"
			Review => "review"
		}

	## The commit accepted work asked for landed: the item is accepted.
	committed : Item, { override : Bool, reason : Str } -> Try(Item, [Refused(Str)])
	committed = |it, c| {
		checkpoint = reviewing(it)
		moved = fire(it, "approve", "")?
		Ok(record(moved, { checkpoint, round: moved.round, choice: Approve, reason: c.reason, override: c.override }))
	}

	record : Item, Decision -> Item
	record = |it, d| { ..it, decisions: it.decisions.append(d) }

	## Fire each outcome in turn, checking the node and round after each;
	## for tests. Fails with the index of the first step that went wrong.
	walk : Item, List((Str, Str, U64)) -> Try(Item, [Refused(Str), WrongAt(U64)])
	walk = |start, steps| {
		var $it = start
		var $i = 0
		for (outcome, state, round) in steps {
			$it = fire($it, outcome, "")?
			if $it.state != state or $it.round != round {
				return Err(WrongAt($i))
			}
			$i = $i + 1
		}
		Ok($it)
	}

	## How many times the item has moved: every outcome and decision adds
	## one, so two views of an item at the same version agree on it.
	version : Item -> U64
	version = |it| it.transitions.len()

	## The outcome names legion's journal used before workflows, as the
	## built-in `build` workflow names them.
	legacy_outcome : Str -> Str
	legacy_outcome = |name|
		match name {
			"spec_ready" => "ready"
			"spec_invalid" => "invalid"
			"checks_ready" => "ready"
			"checks_invalid" => "invalid"
			"verify_passed" => "passed"
			"verify_failed" => "failed"
			"review_passed" => "passed"
			"review_failed" => "failed"
			other => other
		}
}

# Ports of malachi-legion's internal/pipeline/fsm_test.go, against the
# built-in `build` workflow (3 build rounds, a final review, two tries for
# the spec agent and for the check writer per spec).

# Rounds move only when work goes back to the builder, and run out.
expect {
	got = Pipeline.walk(Pipeline.new("a", "x", Workflow.build), [
		("invalid", "spec", 0),
		("ready", "checks", 0),
		("ready", "spec_review", 0),
		("approve", "build", 1),
		("built", "verify", 1),
		("failed", "build", 2),
		("built", "verify", 2),
		("failed", "build", 3),
		("built", "verify", 3),
		("failed", "result_review", 3), # rounds used up
		("revise", "build", 4), # a human may ask for more
		("built", "verify", 4),
		("passed", "review", 4),
		("failed", "result_review", 4),
		("approve", "accepted", 4),
	])
	match got {
		Ok(it) =>
			match it.transitions.get(3) {
				Ok(t) => it.transitions.len() == 15 and t.from == "spec_review" and t.trigger == "approve"
				Err(_) => False
			}
		Err(_) => False
	}
}

# Checks go back to their writer, not the spec agent, until the writer's
# attempts for this spec are used up; a revised spec gives them back.
expect {
	go = |start| {
		at_verify = Pipeline.walk(start, [
			("ready", "checks", 0),
			("invalid", "checks", 0), # attempts left
			("ready", "spec_review", 0),
			("approve", "build", 1),
			("built", "verify", 1),
		])?
		ok1 = Pipeline.walk(at_verify, [("checks_defective", "result_review", 1)]).is_ok() # two tries used
		ok2 = Pipeline.walk(at_verify, [("failed", "build", 2), ("built", "verify", 2)]).is_ok()
		fresh = Pipeline.walk(start, [("ready", "checks", 0), ("ready", "spec_review", 0), ("approve", "build", 1), ("built", "verify", 1)])?
		ok3 = Pipeline.walk(fresh, [("checks_defective", "checks", 1), ("invalid", "spec_review", 1)]).is_ok()
		revised = Pipeline.walk(fresh, [("checks_defective", "checks", 1), ("ready", "spec_review", 1), ("revise", "spec", 1), ("ready", "checks", 1), ("invalid", "checks", 1)])
		Ok(ok1 and ok2 and ok3 and revised.is_ok())
	}
	go(Pipeline.new("a", "x", Workflow.build)) == Ok(True)
}

# The spec agent gets two tries per spec review; then the outcome leads
# nowhere, and the step fails.
expect {
	start = Pipeline.new("a", "x", Workflow.build)
	once = Pipeline.fire(start, "invalid", "")
	match once {
		Ok(it) => Pipeline.leads_to(it, "invalid") == Err(NoMove) and Pipeline.leads_to(start, "invalid").is_ok()
		Err(_) => False
	}
}

# A failure stays on its step, in its round; only retry or reject move it,
# and retry goes back to that same step.
expect {
	go = |it| {
		building = Pipeline.walk(it, [("ready", "checks", 0), ("ready", "spec_review", 0), ("approve", "build", 1)])?
		broken = Pipeline.fire(building, "fail", "HTTP 429")?
		ok1 = broken.state == "build" and broken.round == 1 and broken.error == "HTTP 429"
		ok2 = Pipeline.fire(broken, "built", "").is_err() # no moving on without a retry
		retried = Pipeline.decide(broken, Revise, "try again")?.item
		ok3 = !Pipeline.failed(retried) and retried.state == "build" and retried.round == 1
		ok4 = Pipeline.fire(retried, "retry", "").is_err() # nothing to retry
		again = Pipeline.fire(retried, "fail", "again")?
		rejected = Pipeline.decide(again, Reject, "giving up")?.item
		ok5 = rejected.state == "rejected" and !Pipeline.failed(rejected) and Pipeline.done(rejected) and !Pipeline.accepted(rejected)
		ok6 =
			match rejected.decisions.last() {
				Ok(d) => d.checkpoint == OnFailure and d.choice == Reject and d.reason == "giving up" and d.round == 1
				Err(_) => False
			}
		Ok(ok1 and ok2 and ok3 and ok4 and ok5 and ok6)
	}
	go(Pipeline.new("a", "x", Workflow.build)) == Ok(True)
}

# A move the workflow does not have is refused and changes nothing.
expect {
	it = Pipeline.new("a", "x", Workflow.build)
	refused = ["approve", "built", "passed", "retry", "nonsense"].map(|t| Pipeline.fire(it, t, "").is_err())
	refused == [True, True, True, True, True] and Pipeline.decide(it, Approve, "").is_err()
}

# A human may send a result that did not pass to the final reviewer; its
# verdict comes back to the human, never to the builder, rounds left or not.
expect {
	go = |start| {
		spec = Pipeline.walk(start, [("ready", "checks", 0), ("ready", "spec_review", 0)])?
		ok1 = Pipeline.decide(spec, Review, "").is_err() # the spec review offers none
		built = Pipeline.walk(spec, [("approve", "build", 1), ("built", "verify", 1)])?
		looking = Pipeline.walk(built, [("failed", "build", 2), ("built", "verify", 2), ("checks_defective", "checks", 2), ("ready", "spec_review", 2)])?
		# Test setup: rounds are left, but a human is looking at the result.
		at_result = { ..looking, state: "result_review" }
		asked = Pipeline.decide(at_result, Review, "the race is the existing busy() pattern")?.item
		ok2 = asked.state == "review" and asked.round == 2 and Pipeline.review_asked(asked)
		answered = Pipeline.walk(asked, [("failed", "result_review", 2)])?
		# Once this round has a review, there is nothing more to ask for.
		reviewed = { ..answered, verdicts: answered.verdicts.append({ node: "review", round: 2, pass: False }) }
		ok3 = Pipeline.decide(reviewed, Review, "").is_err()
		# A review nobody asked for still sends the work back while rounds are left.
		later = Pipeline.walk(reviewed, [("revise", "build", 3), ("built", "verify", 3)])?
		roomy = { ..later.flow, edges: later.flow.edges.map(|e| if e.max_rounds > 0 { ..e, max_rounds: 5 } else e) }
		back = Pipeline.walk({ ..later, flow: roomy }, [("passed", "review", 3), ("failed", "build", 4)])
		Ok(ok1 and ok2 and ok3 and back.is_ok())
	}
	go(Pipeline.new("a", "x", Workflow.build)) == Ok(True)
}

# Accepting a result asks for a commit first; the item is accepted only once
# the commit lands. Work that has not passed needs a reason, and says so.
expect {
	go = |start| {
		waiting = Pipeline.walk(start, [
			("ready", "checks", 0),
			("ready", "spec_review", 0),
			("approve", "build", 1),
			("built", "verify", 1),
			("passed", "review", 1),
			("passed", "result_review", 1),
		])?
		ok1 = Pipeline.decide(waiting, Approve, "").is_err() # nothing recorded as passing
		passed = {
			..waiting,
			checks: [{ gate: False, round: 1, passed: True, tampered: False }],
			verdicts: [{ node: "verify", round: 1, pass: True }, { node: "review", round: 1, pass: True }],
		}
		clean = Pipeline.decide(passed, Approve, "")?
		ok2 = clean.item.state == "result_review" and clean.then == Commit({ override: False, reason: "" })
		forced = Pipeline.decide(waiting, Approve, "good enough")?
		ok3 = forced.then == Commit({ override: True, reason: "good enough" })
		accepted = Pipeline.committed(forced.item, { override: True, reason: "good enough" })?
		ok4 =
			match accepted.decisions.last() {
				Ok(d) => Pipeline.accepted(accepted) and d.override and d.choice == Approve and d.checkpoint == OnResult
				Err(_) => False
			}
		Ok(ok1 and ok2 and ok3 and ok4)
	}
	go(Pipeline.new("a", "x", Workflow.build)) == Ok(True)
}

expect Pipeline.next(Pipeline.new("a", "x", Workflow.build)) == Step("spec")

# A step that failed on a usage limit waits for its time, then retries on
# its own; a retry or reject by hand before then clears the wait.
expect {
	go = |start| {
		building = Pipeline.walk(start, [("ready", "checks", 0), ("ready", "spec_review", 0), ("approve", "build", 1)])?
		limited = Pipeline.fire(building, "fail", "HTTP 429: usage limit reached (resets in 1h)")?
		paused = Pipeline.pause(limited, 5_000)?
		ok1 = Pipeline.paused(paused) and !Pipeline.retry_due(paused, 4_999) and Pipeline.retry_due(paused, 5_000)
		ok2 = Pipeline.next(paused) == Stopped
		retried = Pipeline.fire(paused, "retry", "the limit has reset")?
		ok3 = !Pipeline.paused(retried) and retried.retry_at == 0 and Pipeline.next(retried) == Step("build")
		ok4 = Pipeline.pause(building, 5_000).is_err() # nothing failed
		Ok(ok1 and ok2 and ok3 and ok4)
	}
	go(Pipeline.new("a", "x", Workflow.build)) == Ok(True)
}

# A failing quality gate keeps a round from being ready; one from an
# earlier round does not count.
expect {
	go = |start| {
		waiting = Pipeline.walk(start, [
			("ready", "checks", 0),
			("ready", "spec_review", 0),
			("approve", "build", 1),
			("built", "verify", 1),
			("passed", "review", 1),
			("passed", "result_review", 1),
		])?
		passed = {
			..waiting,
			checks: [{ gate: False, round: 1, passed: True, tampered: False }],
			verdicts: [{ node: "verify", round: 1, pass: True }, { node: "review", round: 1, pass: True }],
		}
		gate_fails = { ..passed, checks: passed.checks.append({ gate: True, round: 1, passed: False, tampered: False }) }
		old_gate = { ..passed, checks: passed.checks.append({ gate: True, round: 0, passed: False, tampered: False }) }
		Ok(Pipeline.readiness(gate_fails) == ["the quality gate fails"] and Pipeline.readiness(old_gate) == [])
	}
	go(Pipeline.new("a", "x", Workflow.build)) == Ok(True)
}

# A note is for every attempt or one; given with `now` while an attempt is
# under way, it ends that attempt, and "next" is then the one after.
expect {
	chasing = { ..Pipeline.new("1", "x", Workflow.chase), chase: { ..Pipeline.no_chase, bench: "b" }, round: 3 }
	check = || {
		before = Pipeline.steer(chasing, Next, True, "go")?
		ok1 = before.steers == [{ given: 3, round: 3, note: "go" }] and !Pipeline.cut_asked(before)
		during = Pipeline.steer({ ..chasing, began: 3 }, Next, True, "go")?
		ok2 = during.steers == [{ given: 3, round: 4, note: "go" }] and Pipeline.cut_asked(during)
		general = Pipeline.steer({ ..chasing, began: 3 }, Every, False, "go")?
		ok3 = general.steers == [{ given: 3, round: 0, note: "go" }] and !Pipeline.cut_asked(general)
		ok4 = Pipeline.steer({ ..chasing, began: 3 }, Attempt(3), False, "go").is_err() and Pipeline.steer(chasing, Every, False, " ").is_err()
		Ok(ok1 and ok2 and ok3 and ok4)
	}
	check() == Ok(True)
}

# A goal is met when the latest judgement says so of every item on the
# checklist as it is now; a reworded item has to be judged again.
expect {
	goal = { ..Pipeline.new("1", "x", Workflow.goal), state: "pursue", round: 1 }
	check = || {
		listed = Pipeline.set_list(goal, [" a ", "", "b", "a"])?
		ok1 = Pipeline.checklist(listed) == ["a", "b"] and !Pipeline.goal_met(listed) and Pipeline.readiness(listed) == ["2 of 2 checklist items are not met"]
		judged = { ..listed, assessments: [{ round: 1, marks: [{ item: "a", met: True, why: "f:1" }, { item: "b", met: True, why: "f:2" }] }] }
		ok2 = Pipeline.goal_met(judged) and Pipeline.readiness(judged).is_empty()
		reworded = Pipeline.set_list(judged, ["a", "b and c"])?
		ok3 = !Pipeline.goal_met(reworded) and Pipeline.met_count(reworded) == 1
		ok4 = Pipeline.set_list(goal, [" "]).is_err() and Pipeline.set_list(Pipeline.new("2", "x", Workflow.chase), ["a"]).is_err()
		Ok(ok1 and ok2 and ok3 and ok4)
	}
	check() == Ok(True)
}

# Three attempts in a row that meet nothing new stop a goal, unless a human
# helped since.
expect {
	tried = |round, status| { round, value: "1/3", status, note: "" }
	goal = { ..Pipeline.new("1", "x", Workflow.goal), state: "pursue", round: 5, lists: [{ given: 0, items: ["a", "b", "c"] }], measures: [tried(1, "kept"), tried(2, Pipeline.nothing_new), tried(3, "gate failed"), tried(4, "undone")] }
	helped = { ..goal, steers: [{ given: 3, round: 0, note: "look at x" }] }
	Pipeline.stuck(goal) and !Pipeline.stuck(helped) and !Pipeline.stuck({ ..goal, measures: goal.measures.append(tried(5, "kept")) }) and Pipeline.kept(goal) == 2
}
