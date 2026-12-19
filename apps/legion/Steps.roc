import pf.Clock
import pf.JsonValue
import Answers
import Bench
import Chases
import Journal
import Legion
import Pipeline
import Site
import Work
import Workflow

## legion's stages, ported from internal/pipeline: each runs one step of an
## item (agents, checks, git) and returns what happened as journal entries,
## ending with the trigger for the state machine. Nothing here changes the
## item; the driver applies and journals the entries. A step that fails
## returns `WorkFailed`, which the driver records as `Fail`; one interrupted
## leaves no entries, so it runs again.
Steps := [].{

	step! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	step! = |given, it| {
		profiles =
			match Site.profiles!(given.home) {
				Ok(ps) => ps
				Err(SiteFailed(why)) => return Err(WorkFailed(why))
			}
		ctx = { ..given, profiles, node: Pipeline.here(it) }
		made = Work.ensure_worktree!(ctx, it)?
		# Before the first agent: the work starts only from a repository that
		# passes its own gate, or every round would fail it for nothing.
		preflight = if made.made preflight!(ctx, it)? else []
		based = if made.made [Based({ id: it.id, base: made.base })].concat(preflight) else []
		item = { ..it, base: made.base }
		rest =
			match Pipeline.kind(item) {
				Specify => specify!(ctx, item)?
				WriteChecks => write_checks!(ctx, item)?
				Build => build!(ctx, item)?
				Verify => verify!(ctx, item)?
				Judge => review!(ctx, item)?
				Chase => chase!(ctx, item)?
				ListGoal => draft_list!(ctx, item)?
				Pursue => pursue!(ctx, item)?
				_ => return Err(WorkFailed("nothing runs at ${item.state}"))
			}
		Ok(based.concat(rest))
	}

	## The quality gate on the base commit, in the new worktree. When it
	## fails, the worktree and branch go, so a retry starts from the
	## repository's HEAD then, with whatever fixed it.
	preflight! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	preflight! = |ctx, it|
		if ctx.gate == "" {
			Ok([])
		} else {
			tree = Work.wt(ctx, it)
			g = Work.run_gate!(ctx, tree)?
			log = "${Work.logs_dir(ctx, it)}/gate-0.txt"
			Work.write!(log, g.output)?
			if g.passed {
				# Leave the tree as the commit has it (ignored build output stays).
				Work.clean!(ctx, it)?
				Ok([Checked({ id: it.id, gate: True, round: 0, passed: True, tampered: False })])
			} else {
				Work.unmake_worktree!(ctx, it)
				Err(WorkFailed("the repository fails its own quality gate (`${ctx.gate}`) before any agent ran, so legion did not start. Fix the repository, or change the gate (legion gate ${it.repo} CMD|none), then retry. Output: ${log}"))
			}
		}

	## The commit an accepted result asked for, on the item's branch.
	commit! : Work.Ctx, Pipeline.Item, { override : Bool, reason : Str } => Try(List(Journal.Entry), [WorkFailed(Str)])
	commit! = |ctx, it, c| {
		# A chase, or a goal, commits each attempt it keeps as it goes.
		if Pipeline.trying(it) {
			return Ok([Committed({ id: it.id })])
		}
		message = Answers.commit_message({
			id: it.id,
			request: it.request,
			report: Work.read_or_empty!("${Work.logs_dir(ctx, it)}/builder-${it.round.to_str()}-report.md"),
			goal: Answers.goal(Work.read_or_empty!("${Work.spec_dir(ctx, it)}/SPEC.md")),
			override: c.override,
			reason: c.reason,
		})
		Work.commit!(ctx, it, message)?
		Ok([Committed({ id: it.id })])
	}

	# ---- spec ------------------------------------------------------------

	specify! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	specify! = |ctx, it| {
		spec_dir = Work.spec_dir(ctx, it)
		checkout = Work.scratch!(ctx, it, "specwt")?
		result = specify_in!(ctx, it, checkout)
		Work.drop!(it, checkout)
		runs = result?
		# Like legion's finishSpec: no SPEC.md goes back to the agent while
		# the workflow allows it another try.
		if Work.exists!("${spec_dir}/SPEC.md") {
			Ok(runs.concat([Noted({ id: it.id, feedback: "" }), Fired({ id: it.id, trigger: "ready", note: "" })]))
		} else if Pipeline.leads_to(it, "invalid").is_ok() {
			Ok(runs.concat([Noted({ id: it.id, feedback: "You finished without writing .legion/SPEC.md. Write it." }), Fired({ id: it.id, trigger: "invalid", note: "" })]))
		} else {
			Err(WorkFailed("the spec agent wrote no SPEC.md"))
		}
	}

	specify_in! : Work.Ctx, Pipeline.Item, Str => Try(List(Journal.Entry), [WorkFailed(Str)])
	specify_in! = |ctx, it, checkout| {
		spec_dir = Work.spec_dir(ctx, it)
		# The scout briefs the spec agent once per item; revisions reuse it.
		brief_path = "${spec_dir}/brief.md"
		scouted =
			if Work.read_or_empty!(brief_path).trim() != "" {
				[]
			} else {
				scout = Work.ask!(ctx, "scout", checkout, "Brief the spec agent for this request:\n\n${it.request}")?
				brief = scout.reply.trim()
				if brief == "" {
					return Err(WorkFailed("the scout finished without a brief"))
				}
				Work.write!(brief_path, "${brief}\n")?
				Work.write!("${Work.logs_dir(ctx, it)}/scout-1.md", brief)?
				[Ran({ id: it.id, role: "scout", round: it.round, ok: True, spent: scout.spent })]
			}
		Work.share_spec!(ctx, it, checkout)?
		revise =
			if it.feedback == "" {
				""
			} else {
				"\n\nYou wrote a spec for this before; it is at .legion/SPEC.md. Revise it.\n\n${it.feedback}"
			}
		brief = Work.read_or_empty!(brief_path)
		task = "Request:\n\n${it.request}\n\nYour working directory is a scratch checkout of the repository at ${short(it.base)}. Write the spec to .legion/SPEC.md.\n\nThe scout's brief (also in .legion/brief.md):\n\n${brief}${revise}"
		n = count(it, "spec") + 1
		got = Work.ask_for!(ctx, "spec", checkout, task, Answers.spec_answer)?
		Work.write!("${Work.logs_dir(ctx, it)}/spec-${n.to_str()}.md", got.reply)?
		kind = Answers.spec_kind(got.answer, got.reply)
		Work.write!("${spec_dir}/summary.md", "${kind.summary}\n")?
		Work.write!("${spec_dir}/kind.txt", if kind.tests "tests\n" else "change\n")?
		written = "${checkout}/.legion/SPEC.md"
		if Work.exists!(written) {
			Work.write!("${spec_dir}/SPEC.md", Work.read!(written)?)?
		}
		Ok(scouted.append(Ran({ id: it.id, role: "spec", round: it.round, ok: True, spent: got.spent })))
	}

	# ---- checks ----------------------------------------------------------

	write_checks! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	write_checks! = |ctx, it| {
		checkout = Work.scratch!(ctx, it, "checkwt")?
		result = write_checks_in!(ctx, it, checkout)
		Work.drop!(it, checkout)
		result
	}

	write_checks_in! : Work.Ctx, Pipeline.Item, Str => Try(List(Journal.Entry), [WorkFailed(Str)])
	write_checks_in! = |ctx, it, checkout| {
		before = Work.check_files!(ctx, it)?
		_ = Work.install_checks!(ctx, it, checkout, False)?
		Work.share_spec!(ctx, it, checkout)?
		n = count(it, "checker") + 1
		got = Work.ask_for!(ctx, "checker", checkout, checker_task(it, !before.is_empty(), tests_only!(ctx, it)), Answers.checker_answer)?
		report = Answers.checks_report(got.answer)
		Work.write!("${Work.logs_dir(ctx, it)}/checker-${n.to_str()}.md", "${got.reply}\n\n---\n\n${report}")?
		Work.write!("${Work.spec_dir(ctx, it)}/checks.md", report)?
		ran = Ran({ id: it.id, role: "checker", round: it.round, ok: True, spent: got.spent })

		status = Work.git!(checkout, ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames"])?
		left = Answers.left_behind(status)
		keep = if left.script left.files.append(".checks/check.sh") else left.files
		refused = Work.collect_checks!(ctx, it, checkout, keep)?
		var $problems = left.problems.concat(refused)
		# The baseline: against the unbuilt code the checks must fail, or
		# they test nothing the spec adds. Test-only work is the other way
		# round: the tests are the work, and pin what the code does today.
		if left.script {
			git_reset!(checkout)?
			baseline = Work.run_checks!(ctx, it, checkout, False)?
			Work.write!("${Work.logs_dir(ctx, it)}/baseline-${n.to_str()}.txt", baseline.output)?
			if tests_only!(ctx, it) {
				if !baseline.passed {
					$problems = $problems.append("- The tests fail on today's code. For test-only work they must pass: fix the tests, or, if they found a bug, say so in your answer and leave that test out.")
				}
			} else if baseline.passed {
				$problems = $problems.append("- The checks already pass on the unbuilt code, so they test nothing the spec adds.")
			}
		}
		if $problems.is_empty() {
			Ok([ran, Noted({ id: it.id, feedback: "" }), Fired({ id: it.id, trigger: "ready", note: "" })])
		} else {
			list = Str.join_with($problems, "\n")
			Work.write!("${Work.spec_dir(ctx, it)}/problems.md", "${list}\n")?
			feedback =
				if comes_back(it, "invalid") {
					"Before showing your checks to the human, legion checked them and found problems. Fix them:\n\n${list}"
				} else {
					""
				}
			Ok([ran, Noted({ id: it.id, feedback }), Fired({ id: it.id, trigger: "invalid", note: "" })])
		}
	}

	## Put the checkout's tracked files back as committed (the check writer
	## may not change them), keeping new files.
	git_reset! : Str => Try({}, [WorkFailed(Str)])
	git_reset! = |checkout| {
		_ = Work.git!(checkout, ["checkout", "--", "."])?
		Ok({})
	}

	## Whether the spec asks only for tests (the spec agent says so).
	tests_only! : Work.Ctx, Pipeline.Item => Bool
	tests_only! = |ctx, it| Work.read_or_empty!("${Work.spec_dir(ctx, it)}/kind.txt").trim() == "tests"

	checker_task : Pipeline.Item, Bool, Bool -> Str
	checker_task = |it, revising, tests| {
		only = if tests "\n\nThis spec asks only for tests: the tests you write are the whole deliverable, and no builder runs after you. They must pass on the code as it is now; a test that fails because it found a bug goes in your answer's questions, not in the checks." else ""
		again = if revising "\n\nChecks written for this item before are already in place here; revise them to fit the spec as it is now." else ""
		notes =
			it.decisions
			.keep_if(|d| d.checkpoint == OnSpec and d.choice == Revise and d.reason != "")
			.map(|d| "- ${d.reason}")
		human =
			if notes.is_empty() {
				""
			} else {
				"\n\nThe human's notes on earlier versions of the spec and its checks (the spec has been revised for them):\n\n${Str.join_with(notes, "\n")}"
			}
		feedback = if it.feedback == "" "" else "\n\n${it.feedback}"
		"Request:\n\n${it.request}\n\nThe spec is at .legion/SPEC.md; a scout's notes on the relevant code are at .legion/brief.md.\n\nYour working directory is a clean checkout of the repository at ${short(it.base)}. Write the checks here: test files at their paths in the repository, and .checks/check.sh. Run them with `bash .checks/check.sh` from here.${only}${again}${human}${feedback}"
	}

	# ---- build -----------------------------------------------------------

	build! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	build! = |ctx, it| {
		tree = Work.wt(ctx, it)
		_ = Work.install_checks!(ctx, it, tree, False)?
		# Check files git shows as changed: revised since the last round (the
		# check writer's revision is in the worktree, the old one staged).
		# Stage them: a builder could take such a change for its own
		# tampering and undo it (as one did).
		revised_files = if it.round > 1 Work.unstaged!(ctx, it, Work.check_files!(ctx, it)?)? else []
		Work.stage!(ctx, it)?
		Work.share_spec!(ctx, it, tree)?
		# Test-only work: the check writer's tests are the work, now in the
		# worktree; there is nothing for a builder to do.
		if tests_only!(ctx, it) and it.round == 1 and it.feedback == "" {
			goal = Answers.goal(Work.read_or_empty!("${Work.spec_dir(ctx, it)}/SPEC.md"))
			subject = if goal != "" "Add tests: ${goal}" else "Add tests: ${it.request}"
			Work.write!("${Work.logs_dir(ctx, it)}/builder-${it.round.to_str()}-report.md", "No builder ran: the spec asks only for tests, and the check writer's tests are the work.\n\nCommit: ${subject}\n")?
			return Ok([Noted({ id: it.id, feedback: "" }), Fired({ id: it.id, trigger: "built", note: "" })])
		}
		later = if it.round > 1 "\n\nThis is round ${it.round.to_str()}. The worktree holds the previous round's work, staged; continue from it." else ""
		revised = if revised_files.is_empty() "" else "\n\nThe checks were revised since your last round; legion has put the approved versions in place and staged them: ${Str.join_with(revised_files, ", ")}. Do not restore older versions."
		feedback = if it.feedback == "" "" else "\n\n${it.feedback}"
		task = "Implement the spec at .legion/SPEC.md.\n\nAcceptance checks: run `bash .checks/check.sh` from the repository root (your working directory). The checks' test files and that script are already in place; do not change them. A scout's notes on the relevant code are in .legion/brief.md.\n\nEnd your reply with a line `Commit: <subject>`: the subject line for the commit of this work.${later}${revised}${feedback}"
		built = Work.ask!(ctx, "builder", tree, task)?
		reply = built.reply
		# Its report stays in logs/, which the verifier and reviewer never see.
		Work.write!("${Work.logs_dir(ctx, it)}/builder-${it.round.to_str()}-report.md", reply)?
		Ok([
			Ran({ id: it.id, role: "builder", round: it.round, ok: True, spent: built.spent }),
			Noted({ id: it.id, feedback: "" }),
			Fired({ id: it.id, trigger: "built", note: "" }),
		])
	}

	# ---- verify ----------------------------------------------------------

	verify! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	verify! = |ctx, it| {
		tree = Work.wt(ctx, it)
		round = it.round.to_str()
		checks = Work.run_checks!(ctx, it, tree, True)?
		Work.write!("${Work.logs_dir(ctx, it)}/checks-${round}.txt", checks.output)?
		Work.place!(tree, "${Work.logs_dir(ctx, it)}/checks-${round}.txt", ".legion/checks-${round}.txt")?
		checked = Checked({ id: it.id, gate: False, round: it.round, passed: checks.passed, tampered: !checks.tampered.is_empty() })
		# The repository's own gate, after the checks (whose files are now the
		# approved ones). With none, it passes and says nothing.
		gate =
			if ctx.gate == "" {
				{ passed: True, entries: [], said: "", feedback: "" }
			} else {
				g = Work.run_gate!(ctx, tree)?
				Work.write!("${Work.logs_dir(ctx, it)}/gate-${round}.txt", g.output)?
				Work.place!(tree, "${Work.logs_dir(ctx, it)}/gate-${round}.txt", ".legion/gate-${round}.txt")?
				line = "The repository's quality gate (`${ctx.gate}`) ${if g.passed "passed" else "failed"}; output: .legion/gate-${round}.txt"
				{ passed: g.passed, entries: [Checked({ id: it.id, gate: True, round: it.round, passed: g.passed, tampered: False })], said: "\n${line}", feedback: "${line}\n" }
			}

		diff = Work.diff!(ctx, it)?
		Work.write!("${Work.dir(ctx, it)}/review/diff-${round}.patch", diff)?
		Work.place!(tree, "${Work.dir(ctx, it)}/review/diff-${round}.patch", ".legion/diff-${round}.patch")?
		Work.share_spec!(ctx, it, tree)?

		tampered = if checks.tampered.is_empty() "" else "\n\nThe builder changed or deleted these check files (legion restored them): ${Str.join_with(checks.tampered, ", ")}"
		task = "Spec: .legion/SPEC.md\nDiff against the base commit: .legion/diff-${round}.patch\nAcceptance checks ${pass_fail(checks.passed)}; output: .legion/checks-${round}.txt${gate.said}${tampered}"
		# In plan mode: it cannot change the work it judges.
		got = Work.ask_for!(ctx, "verifier", tree, task, Answers.verifier_answer)?
		v = Answers.verdict(got.answer)
		said = Answers.verdict_text(v)
		Work.write!("${Work.logs_dir(ctx, it)}/verifier-${round}.md", "${got.reply}\n\n---\n\n${said}")?
		Work.write!("${Work.logs_dir(ctx, it)}/verifier-${round}.json", answer_json(got.answer))?
		ran = Ran({ id: it.id, role: "verifier", round: it.round, ok: True, spent: got.spent })
		judged = Judged({ id: it.id, node: it.state, round: it.round, pass: v.pass })
		head = [ran, checked].concat(gate.entries).append(judged)

		if v.checks_defective {
			# Broken checks are their writer's to fix; more builder rounds
			# cannot help.
			feedback =
				if leads_to_kind(it, "checks_defective", WriteChecks) {
					"While verifying build round ${round}, the verifier found your checks themselves defective. Fix them.\n\nThe verifier's verdict:\n\n${said}"
				} else {
					""
				}
			Ok(head.concat([Noted({ id: it.id, feedback }), Fired({ id: it.id, trigger: "checks_defective", note: v.summary })]))
		} else if checks.passed and checks.tampered.is_empty() and gate.passed and v.pass {
			Ok(head.append(Fired({ id: it.id, trigger: "passed", note: "" })))
		} else if !leads_to_kind(it, "failed", Build) {
			Ok(head.append(Fired({ id: it.id, trigger: "failed", note: v.summary })))
		} else {
			# Another round, on its own: the human is asked only once the
			# work passes or the rounds run out.
			you_tampered = if checks.tampered.is_empty() "" else "You changed check files, which is not allowed: ${Str.join_with(checks.tampered, ", ")}\n"
			feedback = "The previous round did not pass verification.\n\nAcceptance checks: ${pass_fail(checks.passed)} (output: .legion/checks-${round}.txt)\n${gate.feedback}${you_tampered}\nThe verifier's verdict:\n\n${said}"
			Ok(head.concat([Noted({ id: it.id, feedback }), Fired({ id: it.id, trigger: "failed", note: v.summary })]))
		}
	}

	# ---- chasing a benchmark ---------------------------------------------

	## Round 0 measures the baseline; every later round is one attempt: the
	## chaser changes the code, legion commits it, and keeps it only if no
	## locked file changed, the gate passes and the benchmark improves by
	## the chase's smallest gain; otherwise the commit goes. Once the budget
	## is spent the chase is done.
	chase! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	chase! = |ctx, it| {
		c = it.chase
		if c.bench == "" {
			return Err(WorkFailed("item ${it.id} has no benchmark to chase"))
		}
		tree = Work.wt(ctx, it)
		round = it.round.to_str()
		log = "${Work.logs_dir(ctx, it)}/bench-${round}.txt"
		measured = |value, status, note| Measured({ id: it.id, measure: { round: it.round, value, status, note } })
		go_on = Fired({ id: it.id, trigger: "continue", note: "" })
		# The branch holds the base and the kept attempts only: an attempt
		# committed but never measured (legion stopped midway) goes.
		if it.round > 0 {
			_ = Work.settle!(ctx, it, it.measures.count_if(|m| m.status == "kept"))?
			{}
		} else {}
		if it.round == 0 {
			b = Work.run_bench!(ctx, tree, c)?
			Work.write!(log, b.output)?
			Work.undo!(ctx, it)?
			match b.value {
				# The baseline's note is the number's unit.
				Ok(v) => Ok([measured(Bench.fixed(v.value, 4), "baseline", v.unit), go_on])
				Err(NoResult(why)) => Err(WorkFailed("legion cannot read the benchmark on the base commit: ${why}. Output: ${log}"))
			}
		} else if Pipeline.stop_asked(it) {
			attempts = Pipeline.spent_since_decision(it).attempts
			Ok([Fired({ id: it.id, trigger: "done", note: "stopped by you after ${attempts.to_str()} attempts, spent ${Chases.spent(it)}" })])
		} else if Pipeline.budget_spent(it) {
			attempts = Pipeline.spent_since_decision(it).attempts
			Ok([Fired({ id: it.id, trigger: "done", note: "budget spent: ${Chases.spent(it)}, ${attempts.to_str()} attempts" })])
		} else if Pipeline.cut_asked(it) {
			# Asked to end just as legion itself stopped.
			Ok([measured("", "ended early", ""), go_on])
		} else {
			(best, unit) =
				match (Pipeline.best(it), it.measures.find_first(|m| m.status == "baseline")) {
					(Ok(b), Ok(base)) => (F64.from_str(b.value) ?? 0.0, base.note)
					_ => return Err(WorkFailed("item ${it.id} has no baseline to beat"))
				}
			# From here a note for "the next attempt" is for the one after
			# this; read what came before, and the settings as they are now.
			told = begin!(ctx, it)?
			mine = { ..ctx, chosen_model: told.chase.model, doing: { ..ctx.doing, since_ms: Clock.now_ms!({}) } }
			got = Work.try_ask!(mine, "chaser", tree, chase_task(told, best, unit))?
			ran = Ran({ id: it.id, role: "chaser", round: it.round, ok: got.reply.is_ok(), spent: got.spent })
			reply =
				match got.reply {
					Ok(text) => text
					# Stopping the chaser stops the chase: its half-made change
					# goes, and what was kept waits for the result review.
					Err(why) if why == Work.stopped_note => {
						Work.undo!(ctx, it)?
						attempts = Pipeline.spent_since_decision(it).attempts
						return Ok([ran, measured("", "stopped", ""), Fired({ id: it.id, trigger: "done", note: "stopped by you after ${attempts.to_str()} attempts, spent ${Chases.spent(it)}" })])
					}
					Err(why) if why == Work.cut_note => {
						Work.undo!(ctx, it)?
						return Ok([ran, measured("", "ended early", ""), go_on])
					}
					Err(why) => return Err(WorkFailed("the chaser: ${why}"))
				}
			judging = { ..mine, doing: { ..mine.doing, spent: got.spent } }
			Work.write!("${Work.logs_dir(ctx, it)}/chaser-${round}.md", reply)?
			{ note, subject } = account(reply)
			touched = Work.locked_changes!(ctx, it, c.lock)?
			if !touched.is_empty() {
				Work.undo!(ctx, it)?
				return Ok([ran, measured("", "tampered", "${note} (changed locked ${Str.join_with(touched, ", ")})"), go_on])
			}
			if !Work.changed!(ctx, it)? {
				return Ok([ran, measured("", "no change", note), go_on])
			}
			# Commit the attempt first: whatever measuring leaves behind is not
			# part of it.
			Work.commit!(ctx, it, if subject != "" subject else "Attempt ${round}")?
			gate =
				if ctx.gate == "" {
					{ passed: True, entries: [] }
				} else {
					g =
						match Work.run_gate!(judging, tree) {
							Err(WorkFailed(why)) if why == Work.cut_note => {
								Work.drop_commit!(ctx, it)?
								return Ok([ran, measured("", "ended early", note), go_on])
							}
							other => other?
						}
					Work.write!("${Work.logs_dir(ctx, it)}/gate-${round}.txt", g.output)?
					{ passed: g.passed, entries: [Checked({ id: it.id, gate: True, round: it.round, passed: g.passed, tampered: False })] }
				}
			if !gate.passed {
				Work.drop_commit!(ctx, it)?
				return Ok([ran].concat(gate.entries).concat([measured("", "gate failed", note), go_on]))
			}
			b =
				match Work.run_bench!(judging, tree, c) {
					Err(WorkFailed(why)) if why == Work.cut_note => {
						Work.drop_commit!(ctx, it)?
						return Ok([ran].concat(gate.entries).concat([measured("", "ended early", note), go_on]))
					}
					other => other?
				}
			Work.write!(log, b.output)?
			result =
				match b.value {
					Err(NoResult(why)) => {
						Work.drop_commit!(ctx, it)?
						measured("", "no result", "${note} (${why})")
					}
					Ok(v) => {
						text = Bench.fixed(v.value, 4)
						if Bench.gain(best, v.value, unit) * 100.0 >= c.min_gain_bp.to_f64() {
							Work.undo!(ctx, it)?
							measured(text, "kept", note)
						} else {
							Work.drop_commit!(ctx, it)?
							measured(text, "no gain", note)
						}
					}
				}
			Ok([ran].concat(gate.entries).concat([result, go_on]))
		}
	}

	## Journal that the attempt's chaser is about to get its task, and give
	## the item as it is then, with every note before that.
	begin! : Work.Ctx, Pipeline.Item => Try(Pipeline.Item, [WorkFailed(Str)])
	begin! = |ctx, it| {
		match Site.record!(ctx.home, [At({ id: it.id, version: Pipeline.version(it) }), Began({ id: it.id, round: it.round })]) {
			Ok({}) => {}
			Err(Refused(why)) => return Err(WorkFailed(why))
			Err(SiteFailed(why)) => return Err(WorkFailed(why))
		}
		reload!(ctx, it)
	}

	## The item as the journal has it now.
	reload! : Work.Ctx, Pipeline.Item => Try(Pipeline.Item, [WorkFailed(Str)])
	reload! = |ctx, it|
		match Site.load!(ctx.home) {
			Ok(model) => Legion.find(model, it.id).map_err(|Refused(why)| WorkFailed(why))
			Err(SiteFailed(why)) => Err(WorkFailed(why))
		}

	## What the chaser is told: the goal, the benchmark, the number to beat
	## and every earlier attempt.
	chase_task : Pipeline.Item, F64, Str -> Str
	chase_task = |it, best, unit| {
		c = it.chase
		direction = if Bench.higher_better(unit) "higher" else "lower"
		baseline = (it.measures.find_first(|m| m.status == "baseline").map_ok(|m| m.value)) ?? ""
		follows = if c.metric == "" "its number" else c.metric
		gain = Bench.fixed(c.min_gain_bp.to_f64() / 100.0, 2)
		attempts = Chases.history(it)
		history = if attempts.is_empty() "None yet: this is the first." else Str.join_with(attempts.take_last(40), "\n")
		locked = if c.lock.is_empty() "" else "\nLocked (never change these; git pathspecs): ${Str.join_with(c.lock, ", ")}"
		feedback = if it.feedback == "" "" else "\n\n${it.feedback}"
		steering = steering_text(it)
		"Goal: ${it.request}\n\nBenchmark: `${c.bench}`, run from the repository root. legion follows ${follows} (${unit}, ${direction} is better), the median of ${c.runs.to_str()} runs.\nBaseline: ${baseline}. Best so far, to beat: ${Bench.show(best)}. legion keeps a change only if it improves on that by at least ${gain}%.${locked}\n\nEarlier attempts (each one's gain is on the best at the time):\n${history}\n\nDo not repeat an earlier idea, under the same or another name, unless you say what is different this time and why it should do better; an attempt marked worth trying again is the exception.\n\nThis is attempt ${it.round.to_str()}.${steering}${feedback}"
	}

	## What the person's notes say to an attempt's agent ("" for none).
	steering_text : Pipeline.Item -> Str
	steering_text = |it| {
		notes = Chases.steering(it)
		if notes.is_empty() "" else "\n\nSteering from the person you work for. Follow it: it comes before your own ideas and before the rule above, and where two notes disagree the later one wins. A note for another attempt is there so you know the plan.\n${Str.join_with(notes, "\n")}"
	}

	## What an attempt's reply says it did: its idea, and its commit's
	## subject (a subject in brackets or angles is the agent saying it has
	## none).
	account : Str -> { note : Str, subject : Str }
	account = |reply| {
		idea = said_line(reply, "Idea:")
		subject =
			match said_line(reply, "Commit:") {
				s if s.starts_with("(") or s.starts_with("<") or s.starts_with("[") => ""
				s => s
			}
		{ note: if idea != "" idea else subject, subject: if subject != "" subject else idea }
	}

	## The text after `label` on the reply's last line starting with it.
	said_line : Str, Str -> Str
	said_line = |reply, label| {
		var $found = ""
		for line in Str.split_on(reply, "\n") {
			t = line.trim().replace_each("`", "")
			if t.starts_with(label) {
				$found = t.drop_prefix(label).trim()
			}
		}
		$found
	}

	# ---- pursuing a goal -------------------------------------------------

	## The goal's checklist, for a human to approve, change or send back.
	draft_list! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	draft_list! = |ctx, it| {
		c = it.chase
		if c.budget_micros == 0 and c.tokens == 0 {
			return Err(WorkFailed("item ${it.id} has no budget; start a goal with legion goal, or from its project's page"))
		}
		tree = Work.wt(ctx, it)
		before = Pipeline.checklist(it)
		revising = if before.is_empty() "" else "\n\nYour checklist so far, perhaps edited by the person since:\n${numbered(before)}"
		feedback = if it.feedback == "" "" else "\n\n${it.feedback}"
		mine = { ..ctx, chosen_model: c.judge, doing: { ..ctx.doing, since_ms: Clock.now_ms!({}) } }
		got = Work.try_ask_for!(mine, "drafter", tree, "The goal, in the person's words:\n\n${it.request}${revising}${feedback}", Answers.checklist_answer)?
		note_run!(ctx, it, "drafter", got.reply.is_ok(), got.spent)?
		reply = got.reply.map_err(|why| WorkFailed("the drafter: ${why}"))?
		n = (it.lists.len() + 1).to_str()
		Work.write!("${Work.logs_dir(ctx, it)}/drafter-${n}.md", reply)?
		draft = Answers.checklist(got.answer)
		if draft.items.is_empty() {
			return Err(WorkFailed("the drafter gave no checklist"))
		}
		asks = if draft.questions.is_empty() "" else "The checklist writer assumed, or asks:\n\n${Str.join_with(draft.questions.map(|q| "- ${q}"), "\n")}\n"
		Work.write!("${Work.spec_dir(ctx, it)}/notes.md", asks)?
		Ok([
			Listed({ id: it.id, items: draft.items }),
			Noted({ id: it.id, feedback: "" }),
			Fired({ id: it.id, trigger: "ready", note: "" }),
		])
	}

	## One attempt at a goal: the worker changes the code, legion commits it
	## and runs the gate, and a judge who saw none of the worker's reasoning
	## checks every item of the checklist. The commit goes if the gate fails
	## or the attempt broke an item that was met; otherwise it stays, and
	## the next attempt builds on it. The goal ends when every item is met
	## and a second judge agrees, or it is stuck, or the budget is spent.
	pursue! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	pursue! = |ctx, it| {
		if Pipeline.checklist(it).is_empty() {
			return Err(WorkFailed("item ${it.id} has no checklist to judge it by"))
		}
		tree = Work.wt(ctx, it)
		round = it.round.to_str()
		attempt = |status, note| Measured({ id: it.id, measure: { round: it.round, value: "", status, note } })
		go_on = Fired({ id: it.id, trigger: "continue", note: "" })
		kept = Pipeline.kept(it)
		finish! = |why| {
			Work.write!("${Work.dir(ctx, it)}/review/diff-${round}.patch", Work.diff!(ctx, it)?)?
			Ok([Fired({ id: it.id, trigger: "done", note: why })])
		}
		# The worker did its part of this attempt and its commit is there,
		# but the judging did not finish (a usage limit, or legion stopped):
		# only the judging is left.
		unjudged = it.runs.any(|r| r.role == "worker" and r.round == it.round and r.ok) and Work.ahead!(ctx, it)? == kept + 1
		if unjudged and !Pipeline.cut_asked(it) {
			Work.undo!(ctx, it)?
			return judge_attempt!(ctx, it, True)
		}
		_ = Work.settle!(ctx, it, kept)?
		tries = Pipeline.spent_since_decision(it).attempts.to_str()
		if Pipeline.stop_asked(it) {
			finish!("stopped by you after ${tries} attempts, spent ${Chases.spent(it)}")
		} else if Pipeline.cut_asked(it) {
			Ok([attempt("ended early", ""), go_on])
		} else if Pipeline.goal_met(it) and Pipeline.chase_from(it) != it.round {
			# Met as the checklist now stands (someone changed it), but not yet
			# judged as a whole.
			judge_attempt!(ctx, it, False)
		} else if Pipeline.stuck(it) {
			finish!("stuck: the last ${Pipeline.patience.to_str()} attempts met nothing new; spent ${Chases.spent(it)}")
		} else if Pipeline.budget_spent(it) {
			finish!("budget spent: ${Chases.spent(it)}, ${tries} attempts")
		} else {
			told = begin!(ctx, it)?
			mine = { ..ctx, chosen_model: told.chase.model, doing: { ..ctx.doing, since_ms: Clock.now_ms!({}) } }
			got = Work.try_ask!(mine, "worker", tree, worker_task!(ctx, told))?
			reply =
				match got.reply {
					Ok(text) => text
					Err(why) => {
						note_run!(ctx, it, "worker", False, got.spent)?
						Work.undo!(ctx, it)?
						return if why == Work.stopped_note {
							done = finish!("stopped by you after ${tries} attempts")?
							Ok(stop_noted!(ctx, it)?.concat(done))
						} else if why == Work.cut_note {
							Ok([attempt("ended early", ""), go_on])
						} else {
							Err(WorkFailed("the worker: ${why}"))
						}
					}
				}
			Work.write!("${Work.logs_dir(ctx, it)}/worker-${round}.md", reply)?
			said = account(reply)
			changed = Work.changed!(ctx, it)?
			# Commit before journaling the run: together they say that only the
			# judging is left.
			if changed {
				Work.commit!(ctx, it, if said.subject != "" said.subject else "Attempt ${round}")?
			} else {}
			note_run!(ctx, it, "worker", True, got.spent)?
			if changed {
				judge_attempt!(ctx, told, True)
			} else if Pipeline.checklist(told).all(|item| Pipeline.mark(told, item).is_ok()) {
				Ok([attempt("no change", said.note), go_on])
			} else {
				# The worker finds nothing to do, and no judge has looked yet.
				judge_attempt!(ctx, told, False)
			}
		}
	}

	## The gate and the judges on the work as it is, and what comes of the
	## attempt. `committed`: the attempt's change is the last commit.
	judge_attempt! : Work.Ctx, Pipeline.Item, Bool => Try(List(Journal.Entry), [WorkFailed(Str)])
	judge_attempt! = |given, it, committed| {
		ctx = { ..given, chosen_model: it.chase.judge, doing: { ..given.doing, since_ms: Clock.now_ms!({}) } }
		tree = Work.wt(ctx, it)
		round = it.round.to_str()
		did = if committed account(Work.read_or_empty!("${Work.logs_dir(ctx, it)}/worker-${round}.md")).note else ""
		attempt = |value, status, note| Measured({ id: it.id, measure: { round: it.round, value, status, note } })
		go_on = Fired({ id: it.id, trigger: "continue", note: "" })
		drop! = || if committed Work.drop_commit!(ctx, it) else Work.undo!(ctx, it)
		gate =
			if ctx.gate == "" or !committed {
				{ passed: True, entries: [] }
			} else {
				g =
					match Work.run_gate!(ctx, tree) {
						Err(WorkFailed(why)) if why == Work.cut_note => {
							drop!()?
							return Ok([attempt("", "ended early", did), go_on])
						}
						other => other?
					}
				Work.write!("${Work.logs_dir(ctx, it)}/gate-${round}.txt", g.output)?
				{ passed: g.passed, entries: [Checked({ id: it.id, gate: True, round: it.round, passed: g.passed, tampered: False })] }
			}
		if !gate.passed {
			drop!()?
			return Ok(gate.entries.concat([attempt("", "gate failed", did), go_on]))
		}
		# Whatever the gate left behind is not the work.
		Work.undo!(ctx, it)?
		diff = "${Work.dir(ctx, it)}/review/diff-${round}.patch"
		Work.write!(diff, Work.diff!(ctx, it)?)?
		Work.place!(tree, diff, ".legion/goal.patch")?
		if committed {
			last = "${Work.dir(ctx, it)}/review/attempt-${round}.patch"
			Work.write!(last, Work.last_diff!(ctx, it)?)?
			Work.place!(tree, last, ".legion/attempt.patch")?
		} else {}
		findings =
			match judge_twice!(ctx, it, tree, committed) {
				Ok(f) => f
				Err(WorkFailed(why)) if why == Work.cut_note => {
					drop!()?
					return Ok(gate.entries.concat([attempt("", "ended early", did), go_on]))
				}
				# Stopped with the work done and past the gate: it stays, for the
				# human to judge.
				Err(WorkFailed(why)) if why == Work.stopped_note => {
					Work.undo!(ctx, it)?
					left = if committed [attempt("", Pipeline.unjudged, did)] else []
					return Ok(gate.entries.concat(left).concat(stop_noted!(ctx, it)?).append(Fired({ id: it.id, trigger: "done", note: "stopped by you while the judge was working" })))
				}
				Err(other) => return Err(other)
			}
		Work.undo!(ctx, it)?
		broke = findings.marks.keep_if(|m| findings.broken.contains(m.item) and Pipeline.met(it, m.item))
		if committed and !broke.is_empty() {
			drop!()?
			what = Str.join_with(broke.map(|m| "${m.item} (${m.why})"), "; ")
			return Ok(gate.entries.concat([attempt("", "undone", "${if did == "" "" else "${did}. "}It broke: ${what}"), go_on]))
		}
		marks = findings.marks
		tally = "${marks.count_if(|m| m.met).to_str()}/${marks.len().to_str()}"
		progress = marks.any(|m| m.met and !Pipeline.met(it, m.item))
		status = if !committed "judged" else if progress "kept" else Pipeline.nothing_new
		assessed = [Assessed({ id: it.id, round: it.round, marks }), attempt(tally, status, if committed did else findings.summary)]
		notes = if findings.notes.is_empty() "" else "Outside the checklist, the judge noticed:\n\n${Str.join_with(findings.notes.map(|n| "- ${n}"), "\n")}\n"
		Work.write!("${Work.spec_dir(ctx, it)}/notes.md", notes)?
		# The checklist may have changed while the attempt ran.
		now = reload!(ctx, it)?
		met = marks.all(|m| m.met) and Pipeline.goal_met({ ..now, assessments: [{ round: it.round, marks }] })
		last = if met Fired({ id: it.id, trigger: "done", note: "every item is met, and a second judge agrees" }) else go_on
		Ok(gate.entries.concat(assessed).append(last))
	}

	## A judge's findings; when it finds every item met, a second judge,
	## who is not told so, has to agree.
	judge_twice! : Work.Ctx, Pipeline.Item, Str, Bool => Try(Answers.Findings, [WorkFailed(Str)])
	judge_twice! = |ctx, it, tree, committed| {
		first = judge!(ctx, it, tree, committed, "1")?
		if first.marks.all(|m| m.met) {
			second = judge!(ctx, it, tree, committed, "2")?
			Ok(Answers.agreed(first, second))
		} else {
			Ok(first)
		}
	}

	## One judge's findings. One that ends without an answer is asked again,
	## once.
	judge! : Work.Ctx, Pipeline.Item, Str, Bool, Str => Try(Answers.Findings, [WorkFailed(Str)])
	judge! = |ctx, it, tree, committed, which| {
		items = Pipeline.checklist(it)
		var $why = ""
		for _ in [1, 2] {
			got = Work.try_ask_for!(ctx, "judge", tree, judge_task(ctx.gate, it, committed), Answers.judge_answer)?
			note_run!(ctx, it, "judge", got.reply.is_ok(), got.spent)?
			reply =
				match got.reply {
					Ok(text) => text
					Err(why) => return Err(WorkFailed(if why == Work.cut_note or why == Work.stopped_note why else "the judge: ${why}"))
				}
			log = "${Work.logs_dir(ctx, it)}/judge-${it.round.to_str()}-${which}"
			Work.write!("${log}.md", reply)?
			match got.answer {
				Ok(v) => {
					Work.write!("${log}.json", v.encode())?
					return Ok(Answers.judged(v, items))
				}
				Err(NoAnswer(why)) => { $why = why }
			}
		}
		Err(WorkFailed("the judge gave no findings (${$why})"))
	}

	## Journal an agent's run now, not with the step's results: what it
	## spent counts even if the step then fails.
	note_run! : Work.Ctx, Pipeline.Item, Str, Bool, Pipeline.Spent => Try({}, [WorkFailed(Str)])
	note_run! = |ctx, it, role, ok, spent|
		match Site.record!(ctx.home, [Ran({ id: it.id, role, round: it.round, ok, spent })]) {
			Ok({}) => Ok({})
			Err(Refused(why)) => Err(WorkFailed(why))
			Err(SiteFailed(why)) => Err(WorkFailed(why))
		}

	## The entry that says someone stopped it, unless their asking already
	## journaled it.
	stop_noted! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	stop_noted! = |ctx, it| {
		now = reload!(ctx, it)?
		Ok(if Pipeline.stop_asked(now) [] else [Measured({ id: it.id, measure: Pipeline.stop_measure(it) })])
	}

	## What the worker is told: the goal, where each item stands, and the
	## earlier attempts.
	worker_task! : Work.Ctx, Pipeline.Item => Str
	worker_task! = |ctx, it| {
		standing = Pipeline.checklist(it).map_with_index(|item, i| {
			n = (i + 1).to_str()
			match Pipeline.mark(it, item) {
				Ok(m) if m.met => "${n}. [met] ${item}"
				Ok(m) => "${n}. [NOT met] ${item}\n   The judge: ${m.why}"
				Err(_) => "${n}. [not judged yet] ${item}"
			}
		})
		attempts = Chases.goal_history(it)
		history = if attempts.is_empty() "None yet: this is the first." else Str.join_with(attempts.take_last(40), "\n")
		gate = if ctx.gate == "" "The repository has no quality gate." else "Quality gate, which every attempt must pass: `${ctx.gate}`, run from the repository root."
		failed =
			match it.measures.last() {
				Ok(m) if m.status == "gate failed" => {
					lines = Str.split_on(Work.read_or_empty!("${Work.logs_dir(ctx, it)}/gate-${m.round.to_str()}.txt"), "\n")
					"\n\nThe last attempt was undone because the gate failed. The end of its output:\n\n${Str.join_with(lines.take_last(60), "\n")}"
				}
				_ => ""
			}
		feedback = if it.feedback == "" "" else "\n\n${it.feedback}"
		"Goal: ${it.request}\n\nChecklist:\n${Str.join_with(standing, "\n")}\n\n${gate}\n\nEarlier attempts (the kept ones are in your working tree, committed):\n${history}${failed}\n\nThis is attempt ${it.round.to_str()}.${steering_text(it)}${feedback}"
	}

	## What a judge is told: never what the worker said.
	judge_task : Str, Pipeline.Item, Bool -> Str
	judge_task = |gate_cmd, it, committed| {
		items = Pipeline.checklist(it)
		before = items.map_with_index(|item, i| (item, (i + 1).to_str())).keep_if(|(item, _)| Pipeline.met(it, item)).map(|(_, n)| n)
		latest = if committed "\n- .legion/attempt.patch: the latest attempt's change alone" else ""
		earlier = if before.is_empty() or !committed "" else "\n\nBefore the latest attempt, an earlier judge found these items met: ${Str.join_with(before, ", ")}. That is a claim to check like any other; it matters only for telling `broken` from `not_met`."
		gate = if gate_cmd == "" or !committed "" else "\n\nThe repository's quality gate (`${gate_cmd}`) passes on this work."
		said = if it.steers.is_empty() "" else "\n\nNotes the person gave the worker along the way. Read the checklist in their light:\n${Str.join_with(it.steers.map(|s| "- ${s.note}"), "\n")}"
		"The goal, in the person's words:\n\n${it.request}\n\nThe checklist:\n${numbered(items)}${said}\n\nThe work is in your working directory, committed on top of ${short(it.base)}. Also there, put by legion and no part of the work:\n- .legion/goal.patch: everything changed since the work began${latest}${gate}${earlier}"
	}

	numbered : List(Str) -> Str
	numbered = |items| Str.join_with(items.map_with_index(|item, i| "${(i + 1).to_str()}. ${item}"), "\n")

	# ---- final review ----------------------------------------------------

	review! : Work.Ctx, Pipeline.Item => Try(List(Journal.Entry), [WorkFailed(Str)])
	review! = |ctx, it| {
		tree = Work.wt(ctx, it)
		round = it.round.to_str()
		spec = Work.read_or_empty!("${Work.spec_dir(ctx, it)}/SPEC.md")
		diff = Work.read_or_empty!("${Work.dir(ctx, it)}/review/diff-${round}.patch")
		max = 60_000
		shown = if diff.count_utf8_bytes() > max "${Str.from_utf8(diff.to_utf8().take_first(max)) ?? ""}\n[… cut; the whole diff is at .legion/diff-${round}.patch]\n" else diff
		status = review_status(it)
		task = "The human's original request:\n\n${it.request}\n\n---\n\nThe approved spec:\n\n${spec}\n\n---\n\n${status}\n\nThe diff against the base commit:\n\n```diff\n${shown}\n```"
		got = Work.ask_for!(ctx, "reviewer", tree, task, Answers.reviewer_answer)?
		v = Answers.verdict(got.answer)
		said = Answers.verdict_text(v)
		Work.write!("${Work.logs_dir(ctx, it)}/reviewer-${round}.md", "${got.reply}\n\n---\n\n${said}")?
		Work.write!("${Work.logs_dir(ctx, it)}/reviewer-${round}.json", answer_json(got.answer))?
		head = [
			Ran({ id: it.id, role: "reviewer", round: it.round, ok: True, spent: got.spent }),
			Judged({ id: it.id, node: it.state, round: it.round, pass: v.pass }),
		]
		if v.pass {
			Ok(head.append(Fired({ id: it.id, trigger: "passed", note: "" })))
		} else if leads_to_kind(it, "failed", Build) {
			feedback = "The work passed its checks, but the final reviewer, who compared it with the human's original request, did not accept it.\n\nThe reviewer's verdict:\n\n${said}"
			Ok(head.concat([Noted({ id: it.id, feedback }), Fired({ id: it.id, trigger: "failed", note: v.summary })]))
		} else {
			Ok(head.append(Fired({ id: it.id, trigger: "failed", note: v.summary })))
		}
	}

	## Where the round stands, for the final reviewer: a review a human asked
	## for comes on work that has not passed, with the human's reasoning.
	review_status : Pipeline.Item -> Str
	review_status = |it|
		match it.decisions.last() {
			Ok(d) if Pipeline.review_asked(it) => {
				failing = Pipeline.readiness(it).keep_if(|p| !p.starts_with("no "))
				what = if failing.is_empty() "nothing legion checks" else Str.join_with(failing, "; ")
				why = if d.reason == "" "The human gave no reasoning." else "The human's reasoning:\n\n${d.reason}"
				"This round has not passed everything: ${what}. The human is weighing accepting it anyway and asked for your review first. Judge whether the work meets the original request despite that. Weigh the human's reasoning, and say plainly where it is wrong.\n\n${why}"
			}
			_ => "The acceptance checks pass, and so did the verifier."
		}

	# ---- helpers ---------------------------------------------------------

	## A judge's answer as saved for the pages ("" when it gave none).
	answer_json : Try(JsonValue, [NoAnswer(Str)]) -> Str
	answer_json = |answer|
		match answer {
			Ok(j) => j.encode()
			Err(_) => ""
		}

	## Whether an outcome would bring the item back to the step it is at
	## (another try), so its feedback is for the same agent.
	comes_back : Pipeline.Item, Str -> Bool
	comes_back = |it, outcome|
		match Pipeline.leads_to(it, outcome) {
			Ok(n) => n.name == it.state
			Err(_) => False
		}

	## Whether an outcome would lead to a step of this kind now.
	leads_to_kind : Pipeline.Item, Str, Workflow.Kind -> Bool
	leads_to_kind = |it, outcome, k|
		match Pipeline.leads_to(it, outcome) {
			Ok(n) => n.kind == k
			Err(_) => False
		}

	count : Pipeline.Item, Str -> U64
	count = |it, role| it.runs.count_if(|r| r.role == role)

	pass_fail : Bool -> Str
	pass_fail = |ok| if ok "pass" else "fail"

	short : Str -> Str
	short = |sha| Str.from_utf8(sha.to_utf8().take_first(12)) ?? sha
}
