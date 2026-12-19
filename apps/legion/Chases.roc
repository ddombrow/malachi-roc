import Bench
import Pipeline
import Profiles

## A chase as people read it (`legion show` and the item page): where the
## number started, where it is, what the attempts did, and what was spent.
## And a goal (`Pipeline.pursuing`), whose attempts are judged, not measured:
## it shares the budget, the notes and the settings.
Chases := [].{

	Summary : { unit : Str, baseline : Str, best : Str, gain : Str, kept : U64, attempts : U64, spent : Str }

	summary : Pipeline.Item -> Try(Summary, [NoBaseline])
	summary = |it| {
		base =
			match it.measures.find_first(|m| m.status == "baseline") {
				Ok(m) => m
				Err(_) => return Err(NoBaseline)
			}
		best = (Pipeline.best(it).map_ok(|m| m.value)) ?? base.value
		b = F64.from_str(base.value) ?? 0.0
		now = F64.from_str(best) ?? 0.0
		Ok({
			unit: base.note,
			baseline: Bench.show(b),
			best: Bench.show(now),
			gain: Bench.percent(Bench.gain(b, now, base.note)),
			kept: it.measures.count_if(|m| m.status == "kept"),
			attempts: it.measures.count_if(|m| m.status != "baseline" and m.status != "stopped"),
			spent: spent(it),
		})
	}

	## "$0.42 of $5 · 81000 tokens" since the last result review.
	spent : Pipeline.Item -> Str
	spent = |it| {
		s = Pipeline.spent_since_decision(it)
		c = it.chase
		dollars = if c.budget_micros > 0 "${money(s.cost_micros)} of ${money(c.budget_micros)}" else money(s.cost_micros)
		tokens = if c.tokens > 0 "${s.tokens.to_str()} of ${c.tokens.to_str()} tokens" else "${s.tokens.to_str()} tokens"
		"${dollars} · ${tokens}"
	}

	money : U64 -> Str
	money = |micros| Str.concat("$", Bench.fixed(micros.to_f64() / 1_000_000.0, 4))

	## A chase's settings as people give them (flags, or the form): empty
	## text takes the default. A budget is needed: dollars, tokens or both.
	Given : { bench : Str, metric : Str, budget : Str, tokens : Str, runs : Str, min_gain : Str, lock : List(Str), model : Str, judge : Str }

	settings : Given -> Try(Pipeline.Chase, Str)
	settings = |g| {
		bench = g.bench.trim()
		budget_micros =
			match g.budget.trim().drop_prefix("$") {
				"" => 0
				t =>
					match F64.from_str(t) {
						Ok(d) if d > 0.0 => (d * 1_000_000.0).to_u64_wrap()
						_ => return Err("the budget is dollars, such as 5 or 0.50")
					}
			}
		whole = |text, what, default|
			match text.trim().replace_each("_", "").replace_each(",", "") {
				"" => Ok(default)
				t => U64.from_str(t).map_err(|_| "${what} is a whole number")
			}
		tokens = whole(g.tokens, "the token cap", 0)?
		runs = whole(g.runs, "runs", 3)?
		min_gain_bp =
			match g.min_gain.trim().drop_suffix("%") {
				"" => 200
				t =>
					match F64.from_str(t) {
						Ok(x) if x >= 0.0 => (x * 100.0 + 0.5).to_u64_wrap()
						_ => return Err("the smallest gain is a percentage, such as 2")
					}
			}
		model = g.model.trim()
		judge = g.judge.trim()
		not_a_model = |m| "the model is provider/model, such as opencode-go/claude-haiku-5-5, not ${m}"
		if bench == "" {
			Err("a chase needs a benchmark command")
		} else if budget_micros == 0 and tokens == 0 {
			Err("it needs a budget: dollars, and a token cap for a provider that prices runs at nothing")
		} else if model != "" and !Profiles.is_model_ref(model) {
			Err(not_a_model(model))
		} else if judge != "" and !Profiles.is_model_ref(judge) {
			Err(not_a_model(judge))
		} else if runs == 0 {
			Err("runs is at least 1")
		} else {
			Ok({ bench, metric: g.metric.trim(), budget_micros, tokens, runs, min_gain_bp, lock: Bench.default_lock(bench).concat(g.lock.map(Str.trim).keep_if(|l| l != "")), model, judge })
		}
	}

	## A goal's settings: the budget, and the worker's and judge's models.
	goal_settings : { budget : Str, tokens : Str, model : Str, judge : Str } -> Try(Pipeline.Chase, Str)
	goal_settings = |g| {
		c = settings({ bench: "goal", metric: "", budget: g.budget, tokens: g.tokens, runs: "", min_gain: "", lock: [], model: g.model, judge: g.judge })?
		Ok({ ..c, bench: "", lock: [] })
	}

	## Changes to a running chase's settings: empty text keeps the setting,
	## and the model "default" goes back to the chaser's profile's.
	Tune : { budget : Str, tokens : Str, runs : Str, min_gain : Str, model : Str, judge : Str }

	## The chase (or goal) with the changes; legion applies them from its next attempt.
	tune : Pipeline.Chase, Tune -> Try(Pipeline.Chase, Str)
	tune = |c, t| {
		pick = |text, now|
			match text.trim() {
				"" => now
				"default" => ""
				m => m
			}
		keep = |text, now| if text.trim() == "" now.to_str() else text
		changed = settings({
			# A goal has none; `settings` wants one.
			bench: if c.bench == "" "goal" else c.bench,
			metric: c.metric,
			budget: if t.budget.trim() == "" (if c.budget_micros == 0 "" else Bench.fixed(c.budget_micros.to_f64() / 1_000_000.0, 6)) else t.budget,
			tokens: keep(t.tokens, c.tokens),
			runs: keep(t.runs, c.runs),
			min_gain: if t.min_gain.trim() == "" Bench.fixed(c.min_gain_bp.to_f64() / 100.0, 2) else t.min_gain,
			lock: [],
			model: pick(t.model, c.model),
			judge: pick(t.judge, c.judge),
		})?
		# The lock stays as it was: the benchmark's files cannot be unlocked midway.
		Ok({ ..changed, bench: c.bench, lock: c.lock })
	}

	## The settings a person can tune, as the form shows them.
	tunable : Pipeline.Chase -> Tune
	tunable = |c| {
		budget: if c.budget_micros == 0 "" else Bench.fixed(c.budget_micros.to_f64() / 1_000_000.0, 2),
		tokens: if c.tokens == 0 "" else c.tokens.to_str(),
		runs: c.runs.to_str(),
		min_gain: Bench.fixed(c.min_gain_bp.to_f64() / 100.0, 2),
		model: c.model,
		judge: c.judge,
	}

	## Every note, for the chaser of the attempt it is at.
	steering : Pipeline.Item -> List(Str)
	steering = |it|
		it.steers.map(|s| {
			n = s.round.to_str()
			whom =
				if s.round == 0 {
					"every attempt"
				} else if s.round == it.round {
					"THIS attempt"
				} else if s.round > it.round {
					"attempt ${n}, still to come"
				} else {
					"attempt ${n}, already made"
				}
			"- for ${whom}: ${s.note}"
		})

	## Who a note is for, for people.
	steer_for : Pipeline.Steer -> Str
	steer_for = |s| if s.round == 0 "every attempt" else "attempt #${s.round.to_str()}"

	## The earlier attempts, for the chaser: what each tried, what came of
	## it, and its gain on the best at the time. A "no gain" that clears
	## today's smallest gain (it was set lower since) is worth trying again.
	history : Pipeline.Item -> List(Str)
	history = |it| {
		bar = it.chase.min_gain_bp.to_f64() / 100.0
		var $best = 0.0
		var $unit = ""
		var $out = []
		for m in it.measures {
			v = F64.from_str(m.value) ?? 0.0
			if m.status == "baseline" {
				$best = v
				$unit = m.note
			} else if m.status != "stopped" {
				idea = if m.note != "" m.note else if m.status == "ended early" "(cut short by the person steering; not judged)" else "(nothing tried)"
				line =
					if m.value == "" {
						"- attempt ${m.round.to_str()}: ${m.status}: ${idea}"
					} else {
						g = Bench.gain($best, v, $unit)
						again = if m.status == "no gain" and g >= bar " (enough for today's ${Bench.fixed(bar, 2)}% bar: worth trying again)" else ""
						"- attempt ${m.round.to_str()}: ${m.status}, ${Bench.show(v)} (${Bench.percent(g)})${again}: ${idea}"
					}
				$out = $out.append(line)
				if m.status == "kept" {
					$best = v
				}
			}
		}
		$out
	}

	## A goal's earlier attempts, for the worker.
	goal_history : Pipeline.Item -> List(Str)
	goal_history = |it|
		it.measures.keep_if(|m| m.status != "stopped").map(|m| {
			what = if m.note != "" m.note else if m.status == "ended early" "(cut short by the person steering; not judged)" else "(nothing done)"
			count = if m.value == "" "" else ", ${m.value} items met"
			"- attempt ${m.round.to_str()}: ${m.status}${count}: ${what}"
		})

	## The same, for people: "#3 kept, 2/5 met: document the parser".
	goal_lines : Pipeline.Item -> List(Str)
	goal_lines = |it|
		it.measures.map(|m|
			if m.status == "stopped" {
				"#${m.round.to_str()} stopped by you"
			} else {
				"#${m.round.to_str()} ${m.status}${if m.value == "" "" else ", ${m.value} met"}${if m.note == "" "" else ": ${m.note}"}"
			})

	## "2 of 5 items met · 3 attempts · spent $0.42 of $5 · 81000 tokens".
	goal_summary : Pipeline.Item -> Str
	goal_summary = |it| {
		tries = it.measures.count_if(|m| m.status != "stopped")
		"${Pipeline.met_count(it).to_str()} of ${Pipeline.checklist(it).len().to_str()} items met · ${tries.to_str()} attempt${if tries == 1 "" else "s"} · spent ${spent(it)}"
	}

	## One line per attempt: "#3 kept 2310 (+3.8%): reuse the buffer".
	lines : Pipeline.Item -> List(Str)
	lines = |it| {
		var $best = 0.0
		var $unit = ""
		var $out = []
		for m in it.measures {
			v = F64.from_str(m.value) ?? 0.0
			if m.status == "baseline" {
				$best = v
				$unit = m.note
				$out = $out.append("baseline ${Bench.show(v)} ${m.note}")
			} else if m.status == "stopped" {
				$out = $out.append("#${m.round.to_str()} stopped by you")
			} else {
				vs = if m.value == "" "" else " ${Bench.show(v)} (${Bench.percent(Bench.gain($best, v, $unit))})"
				$out = $out.append("#${m.round.to_str()} ${m.status}${vs}${if m.note == "" "" else ": ${m.note}"}")
				if m.status == "kept" {
					$best = v
				}
			}
		}
		$out
	}
}

expect {
	it = {
		..Pipeline.new("1", "x", Pipeline.new("", "", { name: "", version: 0, label: "", graph: [], nodes: [], edges: [], dot: "" }).flow),
		chase: { ..Pipeline.no_chase, bench: "b", budget_micros: 5_000_000 },
		measures: [
			{ round: 0, value: "1000", status: "baseline", note: "ns/op" },
			{ round: 1, value: "900", status: "kept", note: "cache" },
			{ round: 2, value: "", status: "gate failed", note: "skip checks" },
		],
	}
	Chases.lines(it) == ["baseline 1000 ns/op", "#1 kept 900 (+10%): cache", "#2 gate failed: skip checks"]
	and Chases.summary(it).map_ok(|s| (s.best, s.gain, s.kept, s.attempts, s.spent)) == Ok(("900", "+10%", 1, 2, "$0 of $5 · 0 tokens"))
}

given : Chases.Given
given = { bench: "go test -bench=. ./...", metric: "", budget: "", tokens: "", runs: "", min_gain: "", lock: [], model: "", judge: "" }

expect Chases.settings({ ..given, budget: "5", lock: ["bench.sh"] }) == Ok({ bench: "go test -bench=. ./...", metric: "", budget_micros: 5_000_000, tokens: 0, runs: 3, min_gain_bp: 200, lock: [":(glob)**/*_test.go", "bench.sh"], model: "", judge: "" })
expect Chases.settings({ ..given, tokens: "2_000_000", min_gain: "0.5%", metric: "BenchmarkParse ns/op" }).map_ok(|c| (c.tokens, c.min_gain_bp, c.metric)) == Ok((2_000_000, 50, "BenchmarkParse ns/op"))
expect Chases.settings(given).is_err() and Chases.settings({ ..given, bench: " ", budget: "1" }).is_err()

running : Pipeline.Chase
running = { bench: "just bench", metric: "", budget_micros: 5_000_000, tokens: 0, runs: 3, min_gain_bp: 500, lock: ["benches"], model: "", judge: "" }
expect Chases.tune(running, { budget: "", tokens: "", runs: "", min_gain: "2", model: "", judge: "" }) == Ok({ ..running, min_gain_bp: 200 })
expect Chases.tune(running, { budget: "8", tokens: "", runs: "5", min_gain: "", model: "", judge: "" }) == Ok({ ..running, budget_micros: 8_000_000, runs: 5 })
expect Chases.tune(running, { budget: "", tokens: "", runs: "0", min_gain: "", model: "", judge: "" }).is_err()
expect Chases.tune(running, { budget: "", tokens: "", runs: "", min_gain: "", model: "", judge: "" }) == Ok(running)
expect Chases.tunable(running) == { budget: "5", tokens: "", runs: "3", min_gain: "5", model: "", judge: "" }

expect {
	it = {
		..Pipeline.new("1", "x", Pipeline.new("", "", { name: "", version: 0, label: "", graph: [], nodes: [], edges: [], dot: "" }).flow),
		chase: { ..Pipeline.no_chase, bench: "b", budget_micros: 5_000_000, min_gain_bp: 200 },
		measures: [
			{ round: 0, value: "1000", status: "baseline", note: "ns/op" },
			{ round: 1, value: "900", status: "kept", note: "cache" },
			{ round: 2, value: "870", status: "no gain", note: "skip checks" },
			{ round: 3, value: "", status: "no change", note: "" },
			{ round: 3, value: "", status: "stopped", note: "" },
		],
	}
	Chases.history(it) == [
		"- attempt 1: kept, 900 (+10%): cache",
		"- attempt 2: no gain, 870 (+3.3%) (enough for today's 2% bar: worth trying again): skip checks",
		"- attempt 3: no change: (nothing tried)",
	]
}
expect {
	set = Chases.tune(running, { budget: "", tokens: "", runs: "", min_gain: "", model: "a/b", judge: "" }) ?? running
	set == { ..running, model: "a/b", judge: "" }
	and Chases.tune(set, { budget: "", tokens: "", runs: "4", min_gain: "", model: "", judge: "" }) == Ok({ ..set, runs: 4 })
	and Chases.tune(set, { budget: "", tokens: "", runs: "", min_gain: "", model: "default", judge: "" }) == Ok(running)
	and Chases.tune(set, { budget: "", tokens: "", runs: "", min_gain: "", model: "nonsense", judge: "" }).is_err()
}

# Every note reaches every later attempt, saying which it was for.
expect {
	steers = [{ given: 1, round: 0, note: "a" }, { given: 1, round: 2, note: "b" }, { given: 1, round: 3, note: "c" }, { given: 1, round: 4, note: "d" }]
	it = { ..Pipeline.new("1", "x", Pipeline.new("", "", { name: "", version: 0, label: "", graph: [], nodes: [], edges: [], dot: "" }).flow), round: 3, steers }
	Chases.steering(it) == ["- for every attempt: a", "- for attempt 2, already made: b", "- for THIS attempt: c", "- for attempt 4, still to come: d"]
}

# A goal has a budget and two models, each changed on its own; it needs the budget.
expect {
	goal = Chases.goal_settings({ budget: "2", tokens: "", model: "a/b", judge: "c/d" }) ?? Pipeline.no_chase
	goal == { ..Pipeline.no_chase, budget_micros: 2_000_000, model: "a/b", judge: "c/d" }
	and Chases.tune(goal, { budget: "3", tokens: "", runs: "", min_gain: "", model: "", judge: "default" }) == Ok({ ..goal, budget_micros: 3_000_000, judge: "" })
	and Chases.goal_settings({ budget: "", tokens: "", model: "", judge: "" }).is_err()
	and Chases.goal_settings({ budget: "1", tokens: "", model: "", judge: "nonsense" }).is_err()
}
