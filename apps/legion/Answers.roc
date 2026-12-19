import pf.JsonValue
import Pipeline

## What legion asks agents for, and reads out of what agents and git leave
## behind. Pure, so it is tested here rather than discovered in a run.
Answers := [].{

	# ---- structured answers (malachi's answer tool) ------------------------

	## What the verifier answers in; legion's verdictAnswer(false).
	verifier_answer : { schema : Str, description : Str }
	verifier_answer = {
		description: "Your verdict on this round's work. Call it once, last.",
		schema: verdict_schema("\"checksDefective\": {\"type\": \"boolean\", \"description\": \"The acceptance checks themselves are broken, so the spec must change.\"}"),
	}

	## What the final reviewer answers in; legion's verdictAnswer(true).
	reviewer_answer : { schema : Str, description : Str }
	reviewer_answer = {
		description: "Your final review. Call it once, last.",
		schema: verdict_schema("\"questions\": {\"type\": \"array\", \"items\": {\"type\": \"string\", \"description\": \"A decision the human should make on purpose, answerable in a sentence.\"}}"),
	}

	verdict_schema : Str -> Str
	verdict_schema = |extra|
		Str.join_with(
			[
				"{\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"verdict\", \"summary\", \"findings\"], \"properties\": {",
				"\"verdict\": {\"type\": \"string\", \"enum\": [\"pass\", \"fail\"]},",
				"\"summary\": {\"type\": \"string\", \"description\": \"One or two sentences.\"},",
				"\"findings\": {\"type\": \"array\", \"items\": {\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"severity\", \"detail\"], \"properties\": {",
				"\"severity\": {\"type\": \"string\", \"enum\": [\"blocking\", \"minor\"]},",
				"\"criterion\": {\"type\": \"string\", \"description\": \"The spec's acceptance criterion it concerns, if any.\"},",
				"\"file\": {\"type\": \"string\", \"description\": \"The file it is in, if any.\"},",
				"\"detail\": {\"type\": \"string\", \"description\": \"What is wrong and what would fix it.\"}}}},",
				extra,
				"}}",
			],
			"\n",
		)

	## What the spec agent answers in (a malachi-roc addition): whether the
	## spec asks only for tests, and its summary for the human.
	spec_answer : { schema : Str, description : Str }
	spec_answer = {
		description: "What the spec asks for, and its summary for the human. Call it once, last.",
		schema: Str.join_with(
			[
				"{\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"kind\", \"summary\"], \"properties\": {",
				"\"kind\": {\"type\": \"string\", \"enum\": [\"change\", \"tests\"], \"description\": \"tests: the request asks only for tests, and no change to the code under test; change: anything else.\"},",
				"\"summary\": {\"type\": \"string\", \"description\": \"A short summary of the spec, and what the human reviewer should look at closely.\"}",
				"}}",
			],
			"\n",
		),
	}

	## The spec agent's answer: whether the spec asks only for tests, and its
	## summary (the reply when it gave no answer).
	spec_kind : Try(JsonValue, [NoAnswer(Str)]), Str -> { tests : Bool, summary : Str }
	spec_kind = |answer, reply|
		match answer {
			Ok(j) => {
				summary = j.field("summary").text() ?? ""
				{ tests: (j.field("kind").text() ?? "") == "tests", summary: if summary.trim() == "" reply.trim() else summary.trim() }
			}
			Err(_) => { tests: False, summary: reply.trim() }
		}

	## What the check writer answers in; legion's checkerAnswer.
	checker_answer : { schema : Str, description : Str }
	checker_answer = {
		description: "Your account of the checks. Call it once, last.",
		schema: Str.join_with(
			[
				"{\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"tests\"], \"properties\": {",
				"\"tests\": {\"type\": \"array\", \"items\": {\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"criterion\", \"test\", \"failsBecause\"], \"properties\": {",
				"\"criterion\": {\"type\": \"string\", \"description\": \"The spec's acceptance criterion, by number.\"},",
				"\"test\": {\"type\": \"string\", \"description\": \"The test that covers it, e.g. internal/x/y_test.go TestZ.\"},",
				"\"failsBecause\": {\"type\": \"string\", \"description\": \"Why it fails on today's code: what the builder must add.\"}}}},",
				"\"untested\": {\"type\": \"array\", \"items\": {\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"criterion\", \"why\"], \"properties\": {",
				"\"criterion\": {\"type\": \"string\", \"description\": \"A [checked] criterion you could not test.\"},",
				"\"why\": {\"type\": \"string\", \"description\": \"Why not.\"}}}},",
				"\"questions\": {\"type\": \"array\", \"items\": {\"type\": \"string\", \"description\": \"A decision the human should make, answerable in a sentence.\"}}",
				"}}",
			],
			"\n",
		),
	}

	## A verifier's or final reviewer's verdict, from its answer. No answer
	## is a fail. `findings` is Markdown, for feedback and logs.
	Verdict : { pass : Bool, checks_defective : Bool, summary : Str, given : Bool, findings : Str, questions : List(Str) }

	verdict : Try(JsonValue, [NoAnswer(Str)]) -> Verdict
	verdict = |answer|
		match answer {
			Ok(v) => {
				findings =
					v.field("findings").items().map(|f| {
						locs = [f.text_of("file"), f.text_of("criterion")].keep_if(|x| x != "")
						at = if locs.is_empty() "" else " (${Str.join_with(locs, "; ")})"
						"- **${f.text_of("severity")}**${at}: ${f.text_of("detail")}"
					})
				{
					pass: v.text_of("verdict") == "pass",
					checks_defective: v.field("checksDefective").flag() ?? False,
					summary: v.text_of("summary"),
					given: True,
					findings: Str.join_with(findings, "\n"),
					questions: v.field("questions").items().map(|q| q.text() ?? "").keep_if(|q| q != ""),
				}
			}
			Err(NoAnswer(why)) => { pass: False, checks_defective: False, summary: "gave no verdict (${why})", given: False, findings: "", questions: [] }
		}

	## The verdict as Markdown: what legion logs and sends back as feedback.
	verdict_text : Verdict -> Str
	verdict_text = |v| {
		head = "**Verdict**: ${if v.pass "pass" else "fail"}. ${v.summary}"
		defective = if v.checks_defective "\n\nThe acceptance checks themselves are defective." else ""
		findings = if v.findings == "" "" else "\n\n### Findings\n\n${v.findings}"
		questions = if v.questions.is_empty() "" else "\n\n### Questions\n\n${Str.join_with(v.questions.map(|q| "- ${q}"), "\n")}"
		"${head}${defective}${findings}${questions}\n"
	}

	## The check writer's account of its checks, as Markdown for the spec
	## review (legion's writeChecksReport).
	checks_report : Try(JsonValue, [NoAnswer(Str)]) -> Str
	checks_report = |answer|
		match answer {
			Err(NoAnswer(why)) => "The check writer gave no account of its checks (${why}).\n"
			Ok(v) => {
				tests = v.field("tests").items().map(|t| "- **${t.text_of("criterion")}**: `${t.text_of("test")}`. Fails today: ${t.text_of("failsBecause")}")
				untested = v.field("untested").items().map(|u| "- **${u.text_of("criterion")}**: ${u.text_of("why")}")
				questions = v.field("questions").items().map(|q| "- ${q.text() ?? ""}")
				section = |title, lines| if lines.is_empty() "" else "\n\n### ${title}\n\n${Str.join_with(lines, "\n")}"
				"### What the checks test\n\n${Str.join_with(tests, "\n")}${section("Not tested", untested)}${section("Questions", questions)}\n"
			}
		}

	# ---- a goal's checklist and judge --------------------------------------

	## What the checklist writer answers in.
	checklist_answer : { schema : Str, description : Str }
	checklist_answer = {
		description: "The goal's checklist. Call it once, last.",
		schema: Str.join_with(
			[
				"{\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"items\"], \"properties\": {",
				"\"items\": {\"type\": \"array\", \"minItems\": 1, \"items\": {\"type\": \"string\", \"description\": \"One condition, on one line, that a stranger could check in the repository.\"}},",
				"\"questions\": {\"type\": \"array\", \"items\": {\"type\": \"string\", \"description\": \"Something you had to assume about the goal, for the human to confirm or correct.\"}}",
				"}}",
			],
			"\n",
		),
	}

	## The checklist writer's items and assumptions; no items without an
	## answer.
	checklist : Try(JsonValue, [NoAnswer(Str)]) -> { items : List(Str), questions : List(Str) }
	checklist = |answer|
		match answer {
			Ok(v) => { items: texts(v.field("items")), questions: texts(v.field("questions")) }
			Err(_) => { items: [], questions: [] }
		}

	texts : JsonValue -> List(Str)
	texts = |list| list.items().map(|q| (q.text() ?? "").trim()).keep_if(|q| q != "")

	## What a goal's judge answers in: a finding per item, by number.
	judge_answer : { schema : Str, description : Str }
	judge_answer = {
		description: "Your finding on every checklist item. Call it once, last.",
		schema: Str.join_with(
			[
				"{\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"items\", \"summary\"], \"properties\": {",
				"\"items\": {\"type\": \"array\", \"items\": {\"type\": \"object\", \"additionalProperties\": false, \"required\": [\"number\", \"status\", \"evidence\"], \"properties\": {",
				"\"number\": {\"type\": \"integer\", \"description\": \"The item's number in the checklist.\"},",
				"\"status\": {\"type\": \"string\", \"enum\": [\"met\", \"not_met\", \"broken\"], \"description\": \"broken: it was met before the latest attempt, and that attempt's own change is what broke it.\"},",
				"\"evidence\": {\"type\": \"string\", \"description\": \"met: the file and line, or the command and its output, that shows it. Otherwise: what exactly is missing, and where.\"}}}},",
				"\"summary\": {\"type\": \"string\", \"description\": \"One or two sentences.\"},",
				"\"notes\": {\"type\": \"array\", \"items\": {\"type\": \"string\", \"description\": \"A problem outside the checklist that the human should know of. It does not count against the work.\"}}",
				"}}",
			],
			"\n",
		),
	}

	## A judge's findings on `items`, in their order. An item counts as met
	## only if the judge says so and gives evidence; one it left out, or
	## answered twice in two ways, is not.
	Findings : { marks : List(Pipeline.Mark), broken : List(Str), summary : Str, notes : List(Str) }

	judged : JsonValue, List(Str) -> Findings
	judged = |v, items| {
		given = v.field("items").items().map(|f| { number: number(f.field("number")), status: f.text_of("status"), evidence: f.text_of("evidence").trim() })
		of = |i| given.keep_if(|f| f.number == i + 1)
		marks = items.map_with_index(|item, i| {
			on = of(i)
			against = on.find_first(|f| f.status != "met")
			match (against, on.first()) {
				(Ok(f), _) => { item, met: False, why: if f.evidence == "" "the judge did not say why" else f.evidence }
				(_, Ok(f)) if f.evidence != "" => { item, met: True, why: f.evidence }
				(_, Ok(_)) => { item, met: False, why: "called met without evidence" }
				_ => { item, met: False, why: "the judge gave no finding on it" }
			}
		})
		indexed = items.map_with_index(|item, i| (item, i))
		broken = indexed.keep_if(|(_, i)| of(i).any(|f| f.status == "broken")).map(|(item, _)| item)
		{ marks, broken, summary: v.text_of("summary"), notes: texts(v.field("notes")) }
	}

	## A JSON whole number, also when a model wrote it as text; 0 if neither.
	number : JsonValue -> U64
	number = |j|
		match j {
			Num(t) => U64.from_str(t) ?? 0
			String(t) => U64.from_str(t.trim()) ?? 0
			_ => 0
		}

	## Two judges on the same work: an item is met only if both say so, and
	## the one who does not says why.
	agreed : Findings, Findings -> Findings
	agreed = |a, b| {
		marks = a.marks.map(|m|
			match b.marks.find_first(|n| n.item == m.item) {
				Ok(n) if m.met and !n.met => n
				_ => m
			})
		{ marks, broken: a.broken.concat(b.broken.keep_if(|x| !a.broken.contains(x))), summary: b.summary, notes: a.notes.concat(b.notes.keep_if(|x| !a.notes.contains(x))) }
	}

	# ---- text -------------------------------------------------------------

	## The value of a `NAME: value` line, the name in any case.
	field : Str, Str -> Try(Str, [NotFound])
	field = |line, name|
		match Str.split_first(line, ":") {
			Ok({ before, after }) if same(bare(before), name) => Ok(bare(after))
			_ => Err(NotFound)
		}

	## ASCII letters compared without case.
	same : Str, Str -> Bool
	same = |a, b| lower(a) == lower(b)

	lower : Str -> Str
	lower = |s| Str.from_utf8(s.to_utf8().map(|c| if c >= 'A' and c <= 'Z' c + 32 else c)) ?? s

	## What the check writer left in its checkout, from
	## `git status --porcelain=v1 -z --untracked-files=all --no-renames`.
	## legion keeps new test files and `.checks/check.sh`; `.legion/` is its
	## own; anything else is a problem to send back.
	Left : { files : List(Str), script : Bool, problems : List(Str) }

	left_behind : Str -> Left
	left_behind = |status| {
		var $files = []
		var $script = False
		var $changed = []
		var $problems = []
		for entry in status.to_utf8().split_on(0) {
			if entry.len() >= 4 {
				code = Str.from_utf8(entry.take_first(2)) ?? ""
				path = Str.from_utf8(entry.drop_first(3)) ?? ""
				if path.starts_with(".legion/") {
					{}
				} else if code != "??" {
					$changed = $changed.append(path)
				} else if path == ".checks/check.sh" {
					$script = True
				} else if path.starts_with(".checks/") {
					$problems = $problems.append("- ${path}: only .checks/check.sh belongs in .checks/; legion ignored this file.")
				} else {
					if lower(path).contains("legion") {
						$problems = $problems.append("- ${path} is named after the factory. Name test files after what they test, as the project names its tests.")
					}
					$files = $files.append(path)
				}
			}
		}
		if !$changed.is_empty() {
			$problems = $problems.append("- You changed or deleted existing files, which checks may not do (legion discarded those changes): ${Str.join_with($changed, ", ")}")
		}
		if !$script {
			$problems = $problems.append("- There is no .checks/check.sh.")
		}
		{ files: $files, script: $script, problems: $problems }
	}

	## The commit for an accepted item: the subject from the builder's last
	## `Commit:` line, else the spec's goal, else the request.
	commit_message : { id : Str, request : Str, report : Str, goal : Str, override : Bool, reason : Str } -> Str
	commit_message = |c| {
		var $subject = ""
		for line in Str.split_on(c.report, "\n") {
			match field(bare(line), "commit") {
				Ok(value) if value != "" => { $subject = value.replace_each("\"", "").trim() }
				_ => {}
			}
		}
		subject =
			if $subject != "" {
				$subject
			} else {
				match Str.split_first(c.goal, ". ") {
					Ok({ before, after: _ }) if before != "" => before
					_ => if c.goal != "" c.goal else c.request
				}
			}
		body = if c.goal != "" "\n\n${c.goal}" else ""
		why = if c.override "\n\nAccepted although it had not passed everything: ${c.reason}" else ""
		"${clip(no_period(subject.trim()), 72)}${body}${why}\n\nlegion item ${c.id}"
	}

	## The spec's Goal: a `**Goal**: ...` line, or the paragraph under a
	## `## Goal` heading.
	goal : Str -> Str
	goal = |spec| {
		var $goal = ""
		var $under_heading = False
		for line in Str.split_on(spec, "\n") {
			text = bare(line)
			if $goal != "" {
				{}
			} else if $under_heading {
				if text.starts_with("#") {
					$under_heading = False
				} else if text != "" {
					$goal = text
				}
			} else if text.starts_with("#") {
				$under_heading = same(text.replace_each("#", "").trim(), "goal")
			} else {
				match field(text.drop_prefix("- "), "goal") {
					Ok(value) => { $goal = value }
					Err(_) => {}
				}
			}
		}
		$goal
	}

	## A line without Markdown's emphasis and code marks, trimmed.
	bare : Str -> Str
	bare = |s| s.replace_each("*", "").replace_each("`", "").trim()

	no_period : Str -> Str
	no_period = |s| if s.ends_with(".") Str.from_utf8(s.to_utf8().drop_last(1)) ?? s else s

	clip : Str, U64 -> Str
	clip = |s, n|
		if s.count_utf8_bytes() <= n {
			s
		} else {
			Str.from_utf8(s.to_utf8().take_first(n - 1)) ?? s
		}
}

expect {
	v = Answers.verdict(JsonValue.parse("{\"verdict\": \"fail\", \"summary\": \"The flag is never used.\", \"findings\": [{\"severity\": \"blocking\", \"file\": \"main.go\", \"detail\": \"unused\"}], \"checksDefective\": false}").map_err(|_| NoAnswer("bad")))
	v.given and !v.pass and !v.checks_defective and v.summary == "The flag is never used." and v.findings == "- **blocking** (main.go): unused"
}
expect Answers.verdict(JsonValue.parse("{\"verdict\": \"pass\", \"summary\": \"ok\", \"findings\": [], \"questions\": [\"Keep it?\"]}").map_err(|_| NoAnswer("bad"))).questions == ["Keep it?"]
expect Answers.verdict(JsonValue.parse("{\"verdict\": \"pass\", \"summary\": \"\", \"findings\": [], \"checksDefective\": true}").map_err(|_| NoAnswer("bad"))).checks_defective
expect {
	v = Answers.verdict(Err(NoAnswer("no answer: the run stopped at the turn limit (3)")))
	!v.pass and !v.given and v.summary == "gave no verdict (no answer: the run stopped at the turn limit (3))"
}
expect Answers.verdict_text(Answers.verdict(JsonValue.parse("{\"verdict\": \"pass\", \"summary\": \"Fine.\", \"findings\": []}").map_err(|_| NoAnswer("bad")))) == "**Verdict**: pass. Fine.\n"
expect Answers.checks_report(JsonValue.parse("{\"tests\": [{\"criterion\": \"1\", \"test\": \"t.py test_a\", \"failsBecause\": \"no slugify\"}], \"untested\": [], \"questions\": [\"Unicode?\"]}").map_err(|_| NoAnswer("bad")))
	== "### What the checks test\n\n- **1**: `t.py test_a`. Fails today: no slugify\n\n### Questions\n\n- Unicode?\n"
expect Answers.checks_report(Err(NoAnswer("x"))) == "The check writer gave no account of its checks (x).\n"
expect JsonValue.parse(Answers.spec_answer.schema).is_ok()
expect Answers.spec_kind(JsonValue.parse("{\"kind\": \"tests\", \"summary\": \"s\"}").map_err(|_| NoAnswer("")), "r") == { tests: True, summary: "s" }
expect Answers.spec_kind(Err(NoAnswer("none")), " r ") == { tests: False, summary: "r" }
expect JsonValue.parse(Answers.verifier_answer.schema).is_ok() and JsonValue.parse(Answers.reviewer_answer.schema).is_ok() and JsonValue.parse(Answers.checker_answer.schema).is_ok()

expect {
	status = Str.join_with(["?? cmd/version_test.go", "?? .checks/check.sh", "?? .checks/notes.txt", " M main.go", "?? .legion/SPEC.md", ""], "\u(0)")
	left = Answers.left_behind(status)
	left.files == ["cmd/version_test.go"] and left.script and left.problems.len() == 2
}
expect Answers.left_behind("").problems == ["- There is no .checks/check.sh."]

expect Answers.commit_message({ id: "3", request: "add a flag", report: "Done.\n\nCommit: `Add a --version flag`", goal: "Print the version. And exit.", override: False, reason: "" })
	== "Add a --version flag\n\nPrint the version. And exit.\n\nlegion item 3"
expect Answers.commit_message({ id: "3", request: "add a flag", report: "", goal: "", override: True, reason: "close enough" })
	== "add a flag\n\nAccepted although it had not passed everything: close enough\n\nlegion item 3"
expect Answers.goal("# Spec\n\n- **Goal**: Print the version.\n- **Scope**: main.go") == "Print the version."
expect Answers.goal("# SPEC\n\n## Goal\n\nAdd a pure function.\n\n## Scope\n") == "Add a pure function."

# A judge's word is not enough: met needs evidence, and every item a finding.
expect {
	v = JsonValue.parse("{\"items\": [{\"number\": 1, \"status\": \"met\", \"evidence\": \"a.rs:3\"}, {\"number\": 2, \"status\": \"met\", \"evidence\": \" \"}, {\"number\": \"4\", \"status\": \"broken\", \"evidence\": \"gone\"}], \"summary\": \"s\", \"notes\": [\"n\"]}")
	match v {
		Ok(j) => {
			f = Answers.judged(j, ["a", "b", "c", "d"])
			f.marks.map(|m| m.met) == [True, False, False, False] and f.broken == ["d"] and f.notes == ["n"]
			and (f.marks.get(1).map_ok(|m| m.why)) == Ok("called met without evidence")
		}
		Err(_) => False
	}
}
expect {
	one = |met, why| { marks: [{ item: "a", met, why }], broken: [], summary: "", notes: ["n"] }
	Answers.agreed(one(True, "x"), one(False, "y")).marks == [{ item: "a", met: False, why: "y" }]
	and Answers.agreed(one(True, "x"), one(True, "y")).marks == [{ item: "a", met: True, why: "x" }]
	and Answers.agreed(one(True, "x"), one(True, "y")).notes == ["n"]
}
