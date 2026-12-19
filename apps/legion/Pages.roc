import pf.Html as H
import pf.Datastar as D
import pf.JsonValue
import Bench
import Chases
import Legion
import Pipeline
import Profiles
import Workflow

## legion's pages in the viewer, laid out like legion's own web UI: a
## sidebar listing the work orders, and a main pane with either the form for
## a new one ("/") or one item ("/items/<id>"): its checkpoint, verdicts,
## checks, diff, spec, runs, decisions and activity. Pure: the driver reads
## the files and renders the Markdown (`Site`), and publishes what this
## returns. Buttons post to `/act/...`, which `Site` acts on.
##
## Pages are built as `Html` and rendered once, by the public functions:
## text is escaped there, and the only unescaped HTML is what goes through
## `H.raw` (the host's rendered Markdown and the brand's SVG).
Pages := [].{

	## What the driver is doing now, for the pages: the item and the step,
	## or nothing; `agent`, the role whose agent is working, if one is.
	## `spent` is what its agent has used so far, and `since_ms` when the work
	## started (0: not shown).
	Doing : { id : Str, what : Str, agent : Str, spent : Pipeline.Spent, since_ms : U64 }

	idle : Doing
	idle = { id: "", what: "", agent: "", spent: Pipeline.nothing_spent, since_ms: 0 }

	## A verifier's or final reviewer's verdict, from its answer.
	Judgement : {
		pass : Bool,
		checks_defective : Bool,
		summary : Str,
		findings : List({ severity : Str, file : Str, criterion : Str, detail : Str }),
		questions : List(Str),
	}

	## A verdict for the page: from the judge's answer, or (for rounds from
	## before answers were saved) the Markdown legion wrote, or nothing.
	Said : [Judged(Judgement), Written(Str), Nothing]

	## An item's files, read and rendered for its page. Markdown is already
	## HTML; the rest is text.
	Files : {
		summary : Str,
		spec : Str,
		brief : Str,
		checks : Str,
		problems : Str,
		baseline : Str,
		tests_only : Bool,
		verdict : Said,
		review : Said,
		check_output : Str,
		## The latest quality gate run's output, and its round (0: the base
		## commit, before any agent).
		gate_output : Str,
		gate_round : U64,
		## What a goal's checklist writer assumed, then what its judge noticed
		## outside the checklist.
		notes : Str,
		diff : Str,
	}

	no_files : Files
	no_files = { summary: "", spec: "", brief: "", checks: "", problems: "", baseline: "", tests_only: False, verdict: Nothing, review: Nothing, check_output: "", gate_output: "", gate_round: 0, notes: "", diff: "" }

	## The page title: legion's, with how many items wait for you.
	title : Legion.Model -> Str
	title = |model| {
		n = model.items.count_if(|it| needs_you(model, it))
		if n == 0 "legion" else "(${n.to_str()}) legion"
	}

	# ---- projects ----------------------------------------------------------

	## A project: a repository, added on its own or by its first work
	## order, numbered in the order it first appeared (`Legion.Model.repos`).
	Project : { n : U64, name : Str, repo : Str, items : List(Pipeline.Item) }

	projects : Legion.Model -> List(Project)
	projects = |model|
		model.repos.map_with_index(|repo, i| { n: i + 1, name: base_name(repo), repo, items: model.items.keep_if(|it| it.repo == repo) })

	project_of : Legion.Model, Pipeline.Item -> Try(Project, [NotFound])
	project_of = |model, it| projects(model).find_first(|p| p.repo == it.repo)

	base_name : Str -> Str
	base_name = |path|
		match Str.split_on(path.trim(), "/").keep_if(|x| x != "").last() {
			Ok(name) => name
			Err(_) => path
		}

	# ---- the overview ("/") ------------------------------------------------

	## legion's overview: a card per project, and one to start another.
	overview : Legion.Model, Doing -> Str
	overview = |model, doing| {
		cards = projects(model).map(|p| card(model, p, doing))
		add = H.a([H.class("card add"), H.href("/new")], [H.span([], [H.text("+")]), H.text(" New project")])
		body = H.div([H.id("overview"), H.class("overview")], [
			H.h2([], [H.text("Projects")]),
			H.div([H.class("cards")], cards.append(add)),
			H.p([H.class("empty")], [H.text("Open a project to start a work order. Each one stops for you twice: after the spec, and after the work is verified.")]),
		])
		frame(model, None, "", doing, body)
	}

	card : Legion.Model, Project, Doing -> H.Html
	card = |model, p, doing| {
		waiting = p.items.keep_if(|it| needs_you(model, it))
		running = p.items.count_if(|it| doing.id == it.id or (Pipeline.next(it) |> is_step and !Pipeline.failed(it)) or committing(model, it))
		accepted = p.items.count_if(|it| Pipeline.accepted(it))
		stopped = p.items.count_if(|it| Pipeline.failed(it))
		shown = waiting.take_first(3).map(waiting_link)
		more = if waiting.len() > 3 H.li([H.class("meta")], [H.text("and ${(waiting.len() - 3).to_str()} more")]) else H.none
		list = H.when(!waiting.is_empty(), H.ul([H.class("waiting")], shown.append(more)))
		count = |n, cls, what| H.when(n > 0, H.span([H.class("n ${cls}")], [H.b([], [H.text(n.to_str())]), H.text(" ${what}")]))
		H.article([H.classes(["card", if waiting.is_empty() "" else "needs-you"])], [
			H.a([H.class("cover"), H.href("/projects/${p.n.to_str()}"), H.attr("aria-label", "Open ${p.name}")], []),
			H.header([], [H.h3([], [H.text(p.name)])]),
			H.p([H.class("mono repo"), H.title(p.repo)], [H.text(p.repo)]),
			list,
			H.footer([], [
				count(waiting.len(), "wait", "waiting on you"),
				count(running, "run", "running"),
				count(accepted, "ok", "accepted"),
				count(stopped, "bad", "stopped"),
				H.span([H.class("meta")], [H.text("${p.items.len().to_str()} item${if p.items.len() == 1 "" else "s"}")]),
			]),
		])
	}

	is_step : Pipeline.Next -> Bool
	is_step = |n|
		match n {
			Step(_) => True
			_ => False
		}

	waiting_label : Pipeline.Item -> Str
	waiting_label = |it| if Pipeline.paused(it) "paused" else if Pipeline.failed(it) "failed" else review_of(it)

	## What a checkpoint reviews.
	review_of : Pipeline.Item -> Str
	review_of = |it|
		match Pipeline.reviewing(it) {
			OnSpec => "spec"
			OnList => "checklist"
			_ => "result"
		}

	## A link to an item waiting for you, labelled with what it waits for.
	waiting_link : Pipeline.Item -> H.Html
	waiting_link = |it|
		H.li([], [H.a([H.href("/items/${it.id}")], [state_pill(it, waiting_label(it)), H.text(" ${title_of(it.request)}")])])

	# ---- a project ("/projects/<n>") and a new one ("/new") -----------------

	## A project's page: the form for a new work order in its repository.
	## What a work order started now leaves out, for its confirmation: ""
	## when the repository has no uncommitted changes.
	left_out : List(Str) -> Str
	left_out = |files|
		if files.is_empty() "" else " It starts from the last commit, without your uncommitted changes: ${some(files)}."

	## A few of the files, and how many more.
	some : List(Str) -> Str
	some = |files| {
		shown = Str.join_with(files.take_first(6), ", ")
		more = files.len() - files.take_first(6).len()
		if more > 0 "${shown} and ${more.to_str()} more" else shown
	}

	## A warning, on a project's page, that its repository has uncommitted
	## changes, which work orders will not see.
	uncommitted : List(Str) -> H.Html
	uncommitted = |files|
		H.when(!files.is_empty(), H.div([H.class("uncommitted")], [
			H.b([], [H.text("Uncommitted changes. ")]),
			H.text("Work orders start from the repository's last commit, so they will not see: "),
			H.span([H.class("mono")], [H.text(some(files))]),
			H.text(". Commit what the work needs first."),
		]))

	project : Legion.Model, Project, List(Str), Models, Doing -> Str
	project = |model, p, dirty, models, doing| {
		request = D.signal("newrequest${Legion.next_id(model)}")
		post = D.post(["act", "newin", p.n.to_str(), request.name])
		form = H.section([H.class("workorder"), D.init_text(request), D.init_text(flow_signal)], [
			H.h2([], [H.text("New work order")]),
			H.p([H.class("in")], [H.text("for "), H.b([], [H.text(p.name)]), H.text(" "), H.span([H.class("mono")], [H.text(p.repo)])]),
			flow_picker(model),
			request_box(request, post, D.blank(request)),
		])
		frame(model, Some(p), "", doing, H.many([uncommitted(dirty), form, chase_form(p, Legion.gate(model, p.repo) ?? "", models), goal_form(p, Legion.gate(model, p.repo) ?? "", models), gate_form(model, p), waiting_you(model, p.items)]))
	}

	## What legion runs as the gate now, said plainly.
	gate_now : Str -> H.Html
	gate_now = |cmd|
		if cmd == "" {
			H.span([H.class("hint")], [H.text("legion runs no gate for this project.")])
		} else {
			H.span([H.class("hint")], [H.text("legion runs "), H.code([], [H.text(cmd)]), H.text(".")])
		}

	## A work order that chases a benchmark (`Site` starts it from these).
	chase_form : Project, Str, Models -> H.Html
	chase_form = |p, gate, models| {
		n = p.n.to_str()
		sig = |name| D.signal("chase${name}${n}")
		field = |label, control, hint| H.label([H.class("field")], [H.span([H.class("name")], [H.text(label)]), control, H.span([H.class("hint")], [H.text(hint)])])
		input = |name, holder| H.input([D.bind(sig(name)), H.placeholder(holder)])
		names = ["bench", "metric", "budget", "tokens", "gain", "lock", "goal", "provider", "modelid", "model"]
		H.details([H.class("workorder chase-form"), D.preserve("open")].concat(names.map(|name| D.init_text(sig(name)))), [
			H.summary([], [H.h2([], [H.text("Chase a benchmark")])]),
			H.p([H.class("in")], [
				H.text("An agent tries one change after another to improve a benchmark's number, until the budget is spent. legion measures each itself (the median of 3 runs) and keeps it, as a commit, only if the quality gate passes, the benchmark's own files are untouched and the number improves by the smallest gain; then you review what was kept."),
			]),
			H.div([H.class("fields")], [
				field("benchmark command", H.input([H.class("mono"), D.bind(sig("bench")), H.placeholder("go test -run='^$' -bench=. ./...")]), "go test -bench, cargo bench or hyperfine, run from the repository root"),
				field("number to follow", input("metric", "default: every result, in the first one's unit"), "a benchmark's name and/or a unit, such as BenchmarkParse ns/op"),
				field("budget", input("budget", "dollars, such as 5"), "USD for the whole chase"),
				field("token cap", input("tokens", "none"), "for providers that price runs at nothing"),
				field("smallest gain", input("gain", "default: 2"), "percent; smaller changes are noise"),
				field("locked files", H.input([H.class("mono"), D.bind(sig("lock")), H.placeholder("default: Go's *_test.go, cargo's benches/")]), "more git pathspecs the agent may not change, space-separated"),
				field("model", model_picker(models, "", { provider: sig("provider"), id: sig("modelid"), model: sig("model") }, profile_model), model_hint(models)),
			]),
			model_lists(models),
			H.textarea([D.bind(sig("goal")), H.placeholder("The goal, for the agent: what to make faster or smaller, and anything it must not do.")], []),
			H.p([H.class("gate-now")], [H.text("Quality gate: "), gate_now(gate), H.span([H.class("hint")], [H.text(" Change it below.")])]),
			H.div([H.class("actions")], [
				H.span([H.class("hint")], [H.text("It stops for you once, when the budget is spent.")]),
				H.button([H.class("primary"), D.on_click(D.post(["act", "chasein", n])), D.disabled_when("${D.blank(sig("bench"))} || ${D.blank(sig("goal"))} || (${D.blank(sig("budget"))} && ${D.blank(sig("tokens"))})")], [H.text("Start chasing")]),
			]),
		])
	}

	## A work order that pursues a goal no benchmark measures.
	goal_form : Project, Str, Models -> H.Html
	goal_form = |p, gate, models| {
		n = p.n.to_str()
		sig = |name| D.signal("goal${name}${n}")
		field = |label, control, hint| H.label([H.class("field")], [H.span([H.class("name")], [H.text(label)]), control, H.span([H.class("hint")], [H.text(hint)])])
		names = ["goal", "budget", "tokens", "provider", "modelid", "model", "judgeprovider", "judgeid", "judge"]
		H.details([H.class("workorder chase-form"), D.preserve("open")].concat(names.map(|name| D.init_text(sig(name)))), [
			H.summary([], [H.h2([], [H.text("Pursue a goal")])]),
			H.p([H.class("in")], [
				H.text("For work that is easy to recognise but hard to test: docs, cleanups, migrations. You approve a checklist first. Then one agent works on it, attempt after attempt, and a separate judge, who never sees the worker's reasoning, checks every item against the code. It ends when every item is met and a second judge agrees, when it is stuck, or when the budget is spent; then you review the result."),
			]),
			H.textarea([D.bind(sig("goal")), H.placeholder("The goal: what should be true of the repository when this is done, and anything the work must not touch.")], []),
			H.div([H.class("fields")], [
				field("budget", H.input([D.bind(sig("budget")), H.placeholder("dollars, such as 5")]), "USD for the worker and the judge together"),
				field("token cap", H.input([D.bind(sig("tokens")), H.placeholder("none")]), "for providers that price runs at nothing"),
				field("worker's model", model_picker(models, "", { provider: sig("provider"), id: sig("modelid"), model: sig("model") }, worker_profile), model_hint(models)),
				field("judge's model", model_picker(models, "", { provider: sig("judgeprovider"), id: sig("judgeid"), model: sig("judge") }, judge_profile), "best from another provider than the worker's, so they do not share blind spots"),
			]),
			model_lists(models),
			H.p([H.class("gate-now")], [H.text("Quality gate: "), gate_now(gate), H.span([H.class("hint")], [H.text(" Change it below.")])]),
			H.div([H.class("actions")], [
				H.span([H.class("hint")], [H.text("It stops for you twice: for the checklist, and at the end.")]),
				H.button([H.class("primary"), D.on_click(D.post(["act", "goalin", n])), D.disabled_when("${D.blank(sig("goal"))} || (${D.blank(sig("budget"))} && ${D.blank(sig("tokens"))})")], [H.text("Draft the checklist")]),
			]),
		])
	}

	worker_profile : Str
	worker_profile = "as the worker's profile"

	judge_profile : Str
	judge_profile = "as the judge's profile"

	## The model picker's "none chosen", for a chase.
	profile_model : Str
	profile_model = "as the chaser's profile"

	model_hint : Models -> Str
	model_hint = |models| if models.is_empty() "provider/model as malachi names it, such as opencode-go/claude-haiku-5-5" else ""

	## The project's quality gate, to change (`Site` saves it as `Gated`).
	gate_form : Legion.Model, Project -> H.Html
	gate_form = |model, p| {
		sig = D.signal("gate${p.n.to_str()}")
		current = Legion.gate(model, p.repo) ?? ""
		save = D.post(["act", "gate", p.n.to_str(), sig.name])
		H.section([H.class("workorder gate"), D.init(sig, JsonValue.quote(current))], [
			H.h2([], [H.text("Quality gate")]),
			H.p([H.class("hint")], [
				H.text("The repository's own check, such as its CI command. legion runs it on the base commit before a work order's first agent (a failing repository gets no agents), then on each round's work beside the acceptance checks; work does not pass while it fails. It runs sandboxed, with no network. Empty for none."),
			]),
			H.div([H.class("gate-row")], [
				# Saved on Enter or on leaving the box, as well as by the button.
				H.input([H.class("mono"), D.bind(sig), H.value(current), D.on("change", save), H.placeholder("none, such as just test")]),
				H.button([H.class("primary"), D.on_click(save)], [H.text("Save")]),
			]),
			H.p([H.class("gate-now")], [gate_now(current)]),
		])
	}

	## A directory on legion's machine, for the new-project picker: its
	## path, its parent ("" at the root), whether it is a git repository,
	## and the directories in it.
	Dir : { path : Str, parent : Str, repo : Bool, entries : List({ name : Str, path : Str, repo : Bool }) }

	no_dir : Dir
	no_dir = { path: "", parent: "", repo: False, entries: [] }

	## A work order in a repository legion has no items for yet. The picker
	## lists legion's machine's directories: a click puts one in the box and
	## opens it (`Site` remembers where the picker is).
	new_project : Legion.Model, Dir, Doing -> Str
	new_project = |model, dir, doing| {
		repo = D.signal("newrepo")
		pick = |path| D.on_click("${D.ref(repo)} = ${JsonValue.quote(path)}; ${D.post(["act", "browse"])}")
		entry = |e|
			H.li([], [
				H.button([H.class(if e.repo "dir repo" else "dir"), H.type("button"), pick(e.path)], [
					H.span([H.class("name")], [H.text(e.name)]),
					H.when(e.repo, H.span([H.class("kind")], [H.text("git")])),
				]),
			])
		up = H.when(dir.parent != "", H.li([], [H.button([H.class("dir up"), H.type("button"), pick(dir.parent)], [H.span([H.class("name")], [H.text("..")])])]))
		picker = H.when(dir.path != "", H.div([H.class("picker")], [
			H.div([H.class("where")], [
				H.span([H.class("mono")], [H.text(dir.path)]),
				if dir.repo {
					H.button([H.class("primary small"), H.type("button"), D.on_click("${D.ref(repo)} = ${JsonValue.quote(dir.path)}; ${D.post(["act", "add"])}")], [H.text("Add this project")])
				} else {
					H.span([H.class("hint")], [H.text("not a git repository: open one below")])
				},
			]),
			H.ul([], [up].concat(dir.entries.map(entry))),
			H.when(dir.entries.is_empty(), H.p([H.class("hint")], [H.text("No folders here.")])),
		]))
		# The box holds the folder the picker is in: a patch of the page
		# redraws it, and so would empty it otherwise.
		form = H.section([H.class("workorder"), D.init(repo, JsonValue.quote(dir.path))], [
			H.h2([], [H.text("New project")]),
			H.p([H.class("in")], [H.text("A project is a git repository. Pick its folder below, or type its path; then start work orders from its page.")]),
			H.div([H.class("gate-row")], [
				H.input([H.class("mono"), D.bind(repo), H.value(dir.path), D.on("change", D.post(["act", "browse"])), H.placeholder("Repository path, such as ../some-repo (relative to where legion runs)")]),
				H.button([H.class("primary"), D.on_click(D.post(["act", "add"])), D.disabled_when(D.blank(repo))], [H.text("Add project")]),
			]),
			picker,
		])
		frame(model, None, "", doing, form)
	}

	## The workflow a new work order follows (`Site.flow_of` reads it).
	flow_signal : D.Signal
	flow_signal = D.signal("newflow")

	## A choice of workflow, when there is more than the built-in one.
	flow_picker : Legion.Model -> H.Html
	flow_picker = |model| {
		# Chases and goals start from their own forms, which give them a budget.
		flows = Legion.workflows(model).keep_if(|d| !d.nodes.any(|n| n.kind == Chase or n.kind == Pursue))
		if flows.len() < 2 {
			H.none
		} else {
			H.label([H.class("field")], [
				H.span([H.class("name")], [H.text("workflow")]),
				H.select([D.bind(flow_signal)], flows.map(|d| H.option([H.value(if d.name == "build" "" else d.name)], [H.text(if d.label == "" d.name else "${d.name}: ${d.label}")]))),
			])
		}
	}

	## The request's text box and Start button; `post` starts it, and
	## `disabled` says when it cannot.
	request_box : D.Signal, Str, Str -> H.Html
	request_box = |request, post, disabled|
		H.many([
			markdown_box(request, 4, "What should be built? Markdown works.", ".workorder button.primary", [D.on("keydown", "(evt.ctrlKey || evt.metaKey) && evt.key == 'Enter' && ${D.ref(request)}.trim() && ${post}")]),
			H.div([H.class("actions")], [
				H.span([H.class("hint")], [H.text("It stops for you twice: after the spec, and after the work is verified. Ctrl+Enter starts it.")]),
				H.button([H.class("primary"), D.on_click(post), D.disabled_when(disabled)], [H.text("Start")]),
			]),
		])

	## A box for Markdown: a textarea bound to the signal, which the page's
	## editor script (OverType, `viewer/assets/editor.js`) draws a Markdown
	## editor over, in the box after it. Ctrl+Enter in the editor presses the
	## button `submit` selects, if any. Without the script, the textarea
	## shows as it is.
	markdown_box : D.Signal, U64, Str, Str, List(H.Attr) -> H.Html
	markdown_box = |signal, rows, placeholder, submit, attrs|
		H.many([
			H.textarea([H.class("md"), D.bind(signal), H.rows(rows), H.placeholder(placeholder)].concat(H.attrs_when(submit != "", [H.attr("md-submit", submit)])).concat(attrs), []),
			H.div([H.id("${signal.name}-editor"), H.class("md-editor")].concat(D.ignore), []),
		])

	waiting_you : Legion.Model, List(Pipeline.Item) -> H.Html
	waiting_you = |model, list|
		match list.keep_if(|it| needs_you(model, it)) {
			[] => H.div([H.class("empty")], [H.p([], [H.text("Pick a work order on the left, or start one above.")])])
			for_you => H.section([H.class("waiting-you")], [H.h2([], [H.text("Waiting for you")]), H.ul([H.class("waiting")], for_you.map(waiting_link))])
		}

	## Whether the item waits for a decision (and is not being committed).
	needs_you : Legion.Model, Pipeline.Item -> Bool
	needs_you = |model, it| {
		n = Pipeline.next(it)
		(n == WaitForHuman or n == Stopped) and !committing(model, it)
	}

	# ---- an item -----------------------------------------------------------

	## An item's page body.
	item : Legion.Model, Pipeline.Item, Files, Models, Doing -> Str
	item = |model, it, files, models, doing| {
		spending = with_run_so_far(it, doing)
		at_spec = Pipeline.waiting(it) and Pipeline.reviewing(it) == OnSpec
		at_result = Pipeline.waiting(it) and Pipeline.reviewing(it) == OnResult
		checks =
			match Pipeline.latest_checks(it, False) {
				Ok(c) if files.check_output != "" => checks_box("checks", "round ${c.round.to_str()}", c.passed, c.tampered, files.check_output)
				_ => H.none
			}
		gate_label = if files.gate_round == 0 "base commit" else "round ${files.gate_round.to_str()}"
		gate = H.when(files.gate_output != "", checks_box("quality gate", gate_label, baseline_passed(files.gate_output), False, files.gate_output))
		baseline = H.when(files.baseline != "" and (at_spec or Pipeline.kind(it) == WriteChecks), checks_box("checks", "baseline", baseline_passed(files.baseline), False, files.baseline))
		diff = H.when(files.diff != "", folded("diff", at_result, H.text("diff (round ${it.round.to_str()})"), [diff_html(files.diff)]))
		spec = H.when(files.spec != "", folded("spec", at_spec, H.text("spec"), [
			H.when(files.summary != "", H.div([H.class("summary")], [H.raw(files.summary)])),
			H.div([H.class("md")], [H.raw(files.spec)]),
			H.when(files.checks != "", H.div([H.class("md checks-report")], [H.raw(files.checks)])),
		]))
		brief = H.when(files.brief != "", folded("spec", False, H.text("scout's brief"), [H.div([H.class("md")], [H.raw(files.brief)])]))
		current =
			match project_of(model, it) {
				Ok(p) => Some(p)
				Err(_) => None
			}
		frame(model, current, it.id, doing, H.div([H.id("detail")], [
			head(model, spending, files, doing),
			checkpoint(model, it, files),
			verdict_box("Verifier", files.verdict),
			verdict_box("Final review", files.review),
			chase_box(spending, models),
			goal_box(spending, files, models),
			checks,
			gate,
			baseline,
			diff,
			spec,
			brief,
			runs(it, doing),
			decisions(it),
			activity(it),
		]))
	}

	## A `details` that stays as the reader left it when the page is patched.
	folded : Str, Bool, H.Html, List(H.Html) -> H.Html
	folded = |class, open, label, children|
		H.details([H.class(class), D.preserve("open")].concat(H.attrs_when(open, [H.flag("open")])), [H.summary([], [label])].concat(children))

	head : Legion.Model, Pipeline.Item, Files, Doing -> H.Html
	head = |model, it, files, doing|
		H.div([H.class("head")], [
			H.h1([], [H.text(title_of(it.request)), H.when(files.tests_only, H.many([H.text(" "), H.span([H.class("kind")], [H.text("tests only")])]))]),
			H.p([H.class("sub")], [
				pills(it),
				H.when(it.round > 0, H.many([H.text(" "), H.span([H.class("meta")], [H.text("round ${it.round.to_str()}")])])),
				H.text(" "),
				H.when(doing.id == it.id, live(it, doing)),
				H.text(" ${state_help(model, it)}"),
			]),
			H.p([H.class("sub mono")], [
				H.text("${it.repo} · legion/${it.id}${if it.base == "" "" else " from ${short(it.base)}"} · #${it.id} · "),
				H.a([H.href("/workflows/${it.flow.name}")], [H.text(it.flow.name)]),
				H.text(if it.flow.version == 0 "" else " v${it.flow.version.to_str()}"),
			]),
			totals(it),
		])

	running_now : Doing -> H.Html
	running_now = |doing| H.span([H.class("running")], [H.text(doing.what)])

	## The step running on this item, and while an agent works, a way to
	## watch it (the agent viewer, which comes back here) and to stop it
	## (the step then fails, to be retried or rejected).
	live : Pipeline.Item, Doing -> H.Html
	live = |it, doing|
		if doing.agent == "" {
			running_now(doing)
		} else {
			H.many([
				running_now(doing),
				H.text(" "),
				H.a([H.class("watch"), H.href("/agents?back=/items/${it.id}"), H.title("Its prompts, tool calls and replies as they happen")], [H.text("watch live")]),
				H.text(" "),
				H.button([H.class("danger small"), H.title("Stop the ${doing.agent}; the step fails, and can be retried"), D.on_click(D.post(["act", "stop", it.id]))], [H.text("Stop")]),
			])
		}

	## The decision the item waits for.
	checkpoint : Legion.Model, Pipeline.Item, Files -> H.Html
	checkpoint = |model, it, files| {
		at_spec = Pipeline.reviewing(it) == OnSpec
		reason = D.signal("reason${it.id}at${it.round.to_str()}${it.state}")
		post = |choice| D.post(["act", "decide", it.id, choice, Pipeline.version(it).to_str(), reason.name])
		act = |choice, attrs, label| H.button([D.on_click(post(choice))].concat(attrs), [H.text(label)])
		needs_reason = [D.disabled_when(D.blank(reason)), H.title("Give a reason first")]
		box = |placeholder| markdown_box(reason, 3, placeholder, "", [])
		wrap = |children| H.section([H.class("checkpoint"), D.init_text(reason)], children)
		hint = |children| H.p([H.class("hint")], children)
		why = box("Why? (needed to revise; kept with the decision either way)")
		at_list = Pipeline.reviewing(it) == OnList
		if committing(model, it) {
			H.section([H.class("checkpoint")], [
				H.h2([], [H.text("Committing")]),
				H.p([], [H.text("Accepted; legion is committing the work to "), H.code([], [H.text("legion/${it.id}")]), H.text(".")]),
			])
		} else if Pipeline.paused(it) {
			wrap([
				H.h2([], [H.text("${step_name(it)} paused: usage limit")]),
				H.p([], [H.text("legion retries it on its own at "), local_time(it.retry_at), H.text(", when the limit should have reset.")]),
				H.pre([H.class("err")], [H.text(it.error)]),
				box("Optional note for the agent on retry"),
				H.div([H.class("actions")], [act("revise", [], "Retry now"), act("reject", [H.class("danger")], "Abandon")]),
			])
		} else if Pipeline.failed(it) {
			in_round = if it.round > 0 " in round ${it.round.to_str()}" else ""
			wrap([
				H.h2([], [H.text("${step_name(it)} failed${in_round}")]),
				H.pre([H.class("err")], [H.text(it.error)]),
				box("Optional note for the agent on retry"),
				H.div([H.class("actions")], [act("revise", [], "Retry"), act("reject", [H.class("danger")], "Abandon")]),
			])
		} else if Pipeline.next(it) != WaitForHuman {
			H.none
		} else if at_list {
			list = list_signal(it)
			note = D.signal("reason${list.name}")
			version = Pipeline.version(it).to_str()
			blank = [D.disabled_when(D.blank(note)), H.title("Say what to change first")]
			H.section([H.class("checkpoint"), D.init_text(note), D.init(list, JsonValue.quote(list_text(it)))], [
				H.h2([], [H.text("Approve the checklist?")]),
				hint([H.text("The goal is met when every item is, and the judge goes by nothing else. One item a line (blank lines do not count): reword, remove or add any. Approving takes your edits as they are and starts the work.")]),
				H.when(files.notes != "", H.div([H.class("questions md")], [H.raw(files.notes)])),
				list_editor(it, list),
				H.textarea([H.id(note.name), D.bind(note), H.rows(2), H.placeholder("A note: for the worker if you approve, or what to change if you ask for another draft.")], []),
				H.div([H.class("actions")], [
					H.button([H.class("primary"), D.on_click(D.post(["act", "list", it.id, "approve", version, list.name])), D.disabled_when(D.blank(list))], [H.text("Approve and start")]),
					H.button([D.on_click(D.post(["act", "decide", it.id, "revise", version, note.name]))].concat(blank), [H.text("Ask for another draft")]),
					H.button([H.class("danger"), D.on_click(D.post(["act", "decide", it.id, "reject", version, note.name]))], [H.text("Reject")]),
				]),
			])
		} else if at_spec {
			after = if files.tests_only "Approving takes the check writer's tests as the work and goes straight to verifying; no builder runs." else "Approving starts the builder against these checks; a note with it goes to the builder."
			wrap([
				H.h2([], [H.text("Approve the spec?")]),
				H.when(files.problems != "", H.div([H.class("problem")], [
					H.b([], [H.text("legion still finds the checks invalid")]),
					H.text(" after the check writer's attempts. Building against them will fail; revise unless you know better."),
					H.pre([], [H.text(files.problems)]),
				])),
				baseline_says(files),
				hint([H.text("${after} Revise sends your note to the spec agent, then the check writer.")]),
				why,
				H.div([H.class("actions")], [
					act("approve", [H.class("primary")], "Approve spec"),
					act("revise", needs_reason, "Revise"),
					act("reject", [H.class("danger")], "Reject"),
				]),
			])
		} else {
			problems = Pipeline.readiness(it)
			ready = problems.is_empty()
			reviewed = files.review != Nothing
			questions =
				match files.review {
					Judged(j) if !j.questions.is_empty() =>
						H.div([H.class("questions")], [H.b([], [H.text("The final reviewer asks you:")]), H.ul([], j.questions.map(|q| H.li([], [H.text(q)])))])
					_ => H.none
				}
			review_hint = if reviewed "" else " Final review sends your note, as your reasoning, to the final reviewer, and brings its verdict back here."
			wrap([
				H.h2([], [H.text("Accept the work?")]),
				H.when(!ready, H.div([H.class("problem")], [
					H.b([], [H.text("This has not passed:")]),
					H.text(" ${Str.join_with(problems, "; ")}. Accepting anyway needs a reason, which goes into the commit message."),
				])),
				questions,
				hint([
					H.text("Accepting commits the worktree to "),
					H.code([], [H.text("legion/${it.id}")]),
					H.text(if Pipeline.trying(it) "; merging is up to you. Revise sends your note to the agent and carries on, with the budget again." else "; merging is up to you. Revise sends your note to the builder for another round.${review_hint}"),
				]),
				why,
				H.div([H.class("actions")], [
					if ready act("approve", [H.class("primary")], "Accept") else act("approve", [H.class("warnbtn")].concat(needs_reason), "Accept anyway"),
					act("revise", needs_reason, "Revise"),
					H.when(!reviewed and !ready and !Pipeline.trying(it), act("review", [], "Run final review")),
					act("reject", [H.class("danger")], "Reject"),
				]),
			])
		}
	}

	## What the baseline run says about the checks, for the spec review.
	baseline_says : Files -> H.Html
	baseline_says = |files| {
		say = |problem, bold, rest| H.div([H.classes(["baseline", if problem "problem" else ""])], [H.b([], [H.text(bold)]), H.text(rest)])
		if files.baseline == "" {
			H.none
		} else {
			passed = baseline_passed(files.baseline)
			if files.tests_only {
				if passed {
					say(False, "The tests pass on today's code, as they should", " for test-only work: they pin what the code does now.")
				} else {
					say(True, "The tests fail on today's code.", " For test-only work they must pass: either they are wrong, or they found a bug.")
				}
			} else if passed {
				say(True, "The checks already pass before the build,", " so they may not test anything new.")
			} else {
				say(False, "The checks fail before the build, as they should.", " Check that the failures are the new tests'.")
			}
		}
	}

	# ---- a chase -------------------------------------------------------------

	## A chase's progress: the number, a chart of every measurement, and
	## the attempts, newest first.
	chase_box : Pipeline.Item, Models -> H.Html
	chase_box = |it, models|
		if !Pipeline.chasing(it) {
			H.none
		} else {
			c = it.chase
			standing =
				match Chases.summary(it) {
					Ok(sum) =>
						H.p([H.class("chase-sum")], [
							H.b([], [H.text("${sum.best} ${sum.unit}")]),
							H.span([H.class(if sum.kept > 0 "gain up" else "gain")], [H.text(" ${sum.gain}")]),
							H.text(" on ${sum.baseline} · ${sum.kept.to_str()} kept of ${sum.attempts.to_str()} attempts · spent ${sum.spent}"),
						])
					Err(NoBaseline) => H.p([H.class("hint")], [H.text("Measuring the baseline first: the benchmark on the base commit, before any change.")])
				}
			rows = {
				var $newest_first = []
				for line in Chases.lines(it).drop_first(1) {
					$newest_first = [line].concat($newest_first)
				}
				$newest_first
			}
			stop =
				match Pipeline.stoppable(it) {
					Ok({}) => H.button([H.class("danger small"), H.title("End the chase after this attempt; you then keep what improved, chase on, or abandon it"), D.on_click(D.post(["act", "halt", it.id]))], [H.text("Stop chasing")])
					Err(_) if Pipeline.stop_asked(it) and !Pipeline.waiting(it) and !Pipeline.done(it) => H.span([H.class("hint")], [H.text("Stopping…")])
					Err(_) => H.none
				}
			H.section([H.class("chase")], [
				H.div([H.class("chase-head")], [H.h2([], [H.text("Benchmark chase")]), stop]),
				H.p([H.class("mono bench")], [H.text("$ ${c.bench}"), H.when(c.metric != "", H.span([H.class("hint")], [H.text("  following ${c.metric}")]))]),
				standing,
				H.raw(chart(it)),
				steer_form(it),
				H.when(!rows.is_empty(), H.ul([H.class("attempts")], rows.map(|line| {
					kind = if line.contains(" kept ") "kept" else if line.contains(" no gain ") "no-gain" else "undone"
					H.li([H.class(kind)], [H.text(line)])
				}))),
				H.when(!c.lock.is_empty(), H.p([H.class("hint")], [H.text("Locked: ${Str.join_with(c.lock, ", ")}")])),
				H.when(!Pipeline.done(it), tune_form(it, models)),
			])
		}

	# ---- a goal --------------------------------------------------------------

	## The checklist's editor: a new box for each version of the list, so
	## one changed elsewhere shows as it is now.
	list_signal : Pipeline.Item -> D.Signal
	list_signal = |it| D.signal("list${it.id}v${it.lists.len().to_str()}")

	## Blank lines between the items, which saving ignores: long ones wrap.
	list_text : Pipeline.Item -> Str
	list_text = |it| Str.join_with(Pipeline.checklist(it), "\n\n")

	list_editor : Pipeline.Item, D.Signal -> H.Html
	list_editor = |it, list| {
		# Tall enough for every item, wrapped: none may hide below the fold.
		rows = Pipeline.checklist(it).fold(1, |n, line| n + line.count_utf8_bytes() // 90 + 2)
		H.textarea([H.id("edit-${list.name}"), H.class("checklist"), D.bind(list), H.rows(rows), H.placeholder("One item a line")], [])
	}

	## A goal's progress: each checklist item with the judge's finding, the
	## notes to the worker, and the attempts, newest first.
	goal_box : Pipeline.Item, Files, Models -> H.Html
	goal_box = |it, files, models|
		if !Pipeline.pursuing(it) {
			H.none
		} else {
			list = Pipeline.checklist(it)
			at_list = Pipeline.waiting(it) and Pipeline.reviewing(it) == OnList
			item_row = |wanted| {
				(kind, sign, why) =
					match Pipeline.mark(it, wanted) {
						Ok(m) if m.met => ("met", "✓", m.why)
						Ok(m) => ("unmet", "✗", m.why)
						Err(_) => ("unjudged", "·", "not judged yet")
					}
				H.li([H.class(kind)], [H.span([H.class("sign"), H.title(if kind == "met" "met" else if kind == "unmet" "not met" else "not judged yet")], [H.text(sign)]), H.div([], [H.text(wanted), H.p([H.class("hint")], [H.text(why)])])])
			}
			rows = {
				var $newest_first = []
				for line in Chases.goal_lines(it) {
					$newest_first = [line].concat($newest_first)
				}
				$newest_first
			}
			stop =
				match Pipeline.stoppable(it) {
					Ok({}) => H.button([H.class("danger small"), H.title("Stop now; you then keep the work so far, carry on, or abandon it"), D.on_click(D.post(["act", "halt", it.id]))], [H.text("Stop")])
					Err(_) if Pipeline.stop_asked(it) and !Pipeline.waiting(it) and !Pipeline.done(it) => H.span([H.class("hint")], [H.text("Stopping…")])
					Err(_) => H.none
				}
			edit = list_signal(it)
			H.section([H.class("chase goal")], [
				H.div([H.class("chase-head")], [H.h2([], [H.text("Goal")]), stop]),
				H.p([H.class("chase-sum")], [H.text(if list.is_empty() "Writing the checklist first, for you to approve." else Chases.goal_summary(it))]),
				H.when(!list.is_empty() and !at_list, H.ul([H.class("items-met")], list.map(item_row))),
				H.when(files.notes != "" and !at_list and it.round > 0, H.div([H.class("md judge-notes")], [H.raw(files.notes)])),
				H.when(!list.is_empty() and !at_list, steer_form(it)),
				H.when(!rows.is_empty(), H.ul([H.class("attempts")], rows.map(|line| {
					kind = if line.contains(" kept, not judged") "no-gain" else if line.contains(" ${Pipeline.nothing_new}") "no-gain" else if line.contains(" kept") "kept" else "undone"
					H.li([H.class(kind)], [H.text(line)])
				}))),
				H.when(!list.is_empty() and !at_list and !Pipeline.done(it), H.details([H.class("tune"), D.preserve("open"), D.init(edit, JsonValue.quote(list_text(it)))], [
					H.summary([], [H.text("Change the checklist")]),
					list_editor(it, edit),
					H.div([H.class("actions")], [
						H.span([H.class("hint")], [H.text("One item a line. It applies from the next attempt; a reworded item is judged again.")]),
						H.button([H.class("primary"), D.on_click(D.post(["act", "list", it.id, "save", Pipeline.version(it).to_str(), edit.name])), D.disabled_when(D.blank(edit))], [H.text("Save")]),
					]),
				])),
				H.when(!Pipeline.done(it), tune_form(it, models)),
			])
		}

	## Notes to the chase's agents: the ones given, and a box for another,
	## which can end the attempt under way so the next starts with it.
	steer_form : Pipeline.Item -> H.Html
	steer_form = |it| {
		next = Pipeline.next_attempt(it).to_str()
		# A new box after each note that was taken; one refused keeps its text.
		n = it.steers.len().to_str()
		note = D.signal("steernote${it.id}n${n}")
		whom = D.signal("steerfor${it.id}")
		which = D.signal("steerat${it.id}")
		given = it.steers.map(|s| H.li([], [H.b([], [H.text(Chases.steer_for(s))]), H.text(" ${s.note} "), H.span([H.class("meta")], [H.text("given in round ${s.given.to_str()}")])]))
		send = |when| D.post(["act", "steer", it.id, when, n])
		if Pipeline.done(it) and given.is_empty() {
			H.none
		} else {
			H.section([H.class("steer"), D.init_text(note), D.init(whom, "'every'"), D.init_text(which)], [
				H.h3([], [H.text("Steering")]),
				H.when(!given.is_empty(), H.ul([H.class("steers")], given)),
				H.when(!Pipeline.done(it), H.many([
					H.textarea([H.id("steer-${it.id}-${n}"), D.bind(note), H.placeholder("A note for the ${if Pipeline.pursuing(it) "worker" else "chaser"}: where to look, what to leave alone, what to try next.")], []),
					H.div([H.class("actions")], [
						H.label([H.class("hint")], [
							H.text("For "),
							H.select([D.bind(whom)], [
								H.option([H.value("every")], [H.text("every attempt")]),
								H.option([H.value("next")], [H.text("the next attempt (#${next})")]),
								H.option([H.value("at")], [H.text("a later attempt")]),
							]),
							H.input([D.bind(which), H.attr("data-show", "${D.ref(whom)} == 'at'"), H.placeholder("number"), H.class("attempt")]),
						]),
						H.span([H.class("spacer")], []),
						H.when(Pipeline.attempt_under_way(it) and !Pipeline.cut_asked(it), H.button([H.title("Drop attempt ${it.round.to_str()} now, unjudged; attempt ${next} starts with the note"), D.on_click(send("now")), D.disabled_when(D.blank(note))], [H.text("End attempt #${it.round.to_str()} now and use it")])),
						H.button([H.class("primary"), D.on_click(send("later")), D.disabled_when(D.blank(note))], [H.text("Add note")]),
					]),
					H.p([H.class("hint")], [H.text(if Pipeline.cut_asked(it) "Ending attempt #${it.round.to_str()}…" else "Attempt #${next} is the first to read a new note; every attempt after it sees every note.")]),
				])),
			])
		}
	}

	## The chase's settings, to change while it runs (`Site` journals the
	## change; it applies from the next attempt).
	tune_form : Pipeline.Item, Models -> H.Html
	tune_form = |it, models| {
		set = Chases.tunable(it.chase)
		goal = Pipeline.pursuing(it)
		sig = |name| D.signal("tune${name}${it.id}")
		field = |label, name, value, hint|
			H.label([H.class("field")], [H.span([H.class("name")], [H.text(label)]), H.input([D.bind(sig(name)), H.value(value), H.placeholder(if value == "" "none" else value)]), H.span([H.class("hint")], [H.text(hint)])])
		inits = [("budget", set.budget), ("tokens", set.tokens), ("runs", set.runs), ("gain", set.min_gain), ("provider", model_choice(models, set.model).provider), ("modelid", model_id(model_choice(models, set.model))), ("model", model_choice(models, set.model).value), ("judgeprovider", model_choice(models, set.judge).provider), ("judgeid", model_id(model_choice(models, set.judge))), ("judge", model_choice(models, set.judge).value)].map(|(name, value)| D.init(sig(name), JsonValue.quote(value)))
		H.details([H.class("tune"), D.preserve("open")].concat(inits), [
			H.summary([], [H.text("Change the settings")]),
			H.div([H.class("fields")], [
				field("budget", "budget", set.budget, if goal "USD for the worker and the judge together" else "USD for the whole chase"),
				field("token cap", "tokens", set.tokens, "empty for none"),
				H.when(!goal, field("runs", "runs", set.runs, "the median of this many")),
				H.when(!goal, field("smallest gain", "gain", set.min_gain, "percent")),
				H.label([H.class("field")], [
					H.span([H.class("name")], [H.text(if goal "worker's model" else "model")]),
					model_picker(models, set.model, { provider: sig("provider"), id: sig("modelid"), model: sig("model") }, if goal worker_profile else profile_model),
					H.span([H.class("hint")], [H.text(model_hint(models))]),
				]),
				H.when(goal, H.label([H.class("field")], [
					H.span([H.class("name")], [H.text("judge's model")]),
					model_picker(models, set.judge, { provider: sig("judgeprovider"), id: sig("judgeid"), model: sig("judge") }, judge_profile),
					H.span([H.class("hint")], [H.text(model_hint(models))]),
				])),
			]),
			model_lists(models),
			H.div([H.class("actions")], [
				H.span([H.class("hint")], [H.text("They apply from the next attempt; what is spent so far still counts, whichever model spent it.")]),
				H.button([H.class("primary"), D.on_click(D.post(["act", "tune", it.id]))], [H.text("Save")]),
			]),
		])
	}

	## The measurements as an SVG: each attempt's number (kept ones filled),
	## and the best so far as a step line.
	chart : Pipeline.Item -> Str
	chart = |it| {
		points = it.measures.keep_oks(|m| F64.from_str(m.value).map_ok(|v| { x: m.round.to_f64(), v, kept: m.status == "kept" or m.status == "baseline", base: m.status == "baseline" }))
		if points.len() < 2 {
			""
		} else {
			# Drawn at its own size, scaled as a whole: nothing stretches.
			w = 880.0
			h = 210.0
			top = 26.0
			bottom = 22.0
			right = 16.0
			left = 64.0
			# The scale fits the attempts, not the baseline: a first big win
			# would flatten every later, smaller one. A baseline beyond it
			# shows at the top edge.
			attempts = points.keep_if(|p| !p.base)
			fitted = if attempts.is_empty() points else attempts
			var $lo = 0.0
			var $hi = 0.0
			var $first = True
			for p in fitted {
				if $first or p.v < $lo {
					$lo = p.v
				}
				if $first or p.v > $hi {
					$hi = p.v
				}
				$first = False
			}
			margin = if $hi - $lo > 0.0 ($hi - $lo) * 0.1 else (if $hi > 0.0 $hi * 0.01 else 1.0)
			lo = $lo - margin
			hi = $hi + margin
			span = hi - lo
			last = it.round.to_f64()
			xmax = if last > 0.0 last else 1.0
			px = |x| left + (x / xmax) * (w - left - right)
			py = |v| {
				y = top + (1.0 - (v - lo) / span) * (h - top - bottom)
				if y < top - 12.0 top - 12.0 else if y > h - bottom y else y
			}
			num = |f| Bench.fixed(if f < 0.0 0.0 else f, 1)
			var $best_path = ""
			var $dots = ""
			var $ticks = ""
			for p in points {
				if p.kept {
					$best_path = if $best_path == "" "M${num(px(p.x))},${num(py(p.v))}" else "${$best_path} H${num(px(p.x))} V${num(py(p.v))}"
				}
				class = if p.base "base" else if p.kept "kept" else "tried"
				$dots = "${$dots}<circle class=\"${class}\" cx=\"${num(px(p.x))}\" cy=\"${num(py(p.v))}\" r=\"4.5\"><title>${if p.base "baseline" else "#${num(p.x)}"}: ${Bench.show(p.v)}</title></circle>"
				$ticks = "${$ticks}<text class=\"x\" x=\"${num(px(p.x))}\" y=\"${num(h - 6.0)}\" text-anchor=\"middle\">${if p.base "base" else "#${Bench.fixed(p.x, 0)}"}</text>"
			}
			$best_path = "${$best_path} H${num(px(last))}"
			baseline =
				match points.find_first(|p| p.base) {
					Ok(b) if b.v > hi or b.v < lo => "<text x=\"${num(left)}\" y=\"10\">baseline ${Bench.show(b.v)}, off the scale</text>"
					_ => ""
				}
			grid = [hi - margin, lo + margin].map(|v| "<line class=\"grid\" x1=\"${num(left)}\" x2=\"${num(w - right)}\" y1=\"${num(py(v))}\" y2=\"${num(py(v))}\"/><text x=\"${num(left - 6.0)}\" y=\"${num(py(v) + 3.5)}\" text-anchor=\"end\">${Bench.show(v)}</text>")
			"<svg class=\"chase-chart\" viewBox=\"0 0 ${num(w)} ${num(h)}\" role=\"img\" aria-label=\"benchmark by attempt\">${Str.join_with(grid, "")}${baseline}<path class=\"best\" d=\"${$best_path}\"/>${$dots}${$ticks}</svg>"
		}
	}

	## Whether a checks run's output ends in a zero exit.
	baseline_passed : Str -> Bool
	baseline_passed = |output| output.trim().ends_with("[exit 0]")

	checks_box : Str, Str, Bool, Bool, Str -> H.Html
	checks_box = |kind, label, passed, tampered, output| {
		result = if passed "pass" else "fail"
		H.details([H.class("checks ${result}"), D.preserve("open")], [
			H.summary([], [
				H.text("${kind} "),
				H.b([], [H.text(label)]),
				H.text(": ${result}"),
				H.when(tampered, H.many([H.text(" · "), H.span([H.class("warn")], [H.text("the builder changed check files")])])),
			]),
			H.pre([], [H.text(output)]),
		])
	}

	verdict_box : Str, Said -> H.Html
	verdict_box = |who, said|
		match said {
			Nothing => H.none
			Written(md) => H.section([H.class("verdict")], [H.h2([], [H.text(who)]), H.div([H.class("md")], [H.raw(md)])])
			Judged(j) => {
				v = if j.pass "pass" else "fail"
				defective = if j.checks_defective " · checks defective" else ""
				finding = |f|
					H.li([], [
						H.span([H.class("sev sev-${f.severity}")], [H.text(f.severity)]),
						H.text(" "),
						H.when(f.criterion != "", H.many([H.b([], [H.text("#${f.criterion}")]), H.text(" ")])),
						H.when(f.file != "", H.many([H.code([], [H.text(f.file)]), H.text(" ")])),
						H.text(f.detail),
					])
				H.section([H.class("verdict v-${v}")], [
					H.h2([], [H.text("${who}: ${v}${defective}")]),
					H.p([], [H.text(j.summary)]),
					H.when(!j.findings.is_empty(), H.ul([], j.findings.map(finding))),
				])
			}
		}

	runs : Pipeline.Item, Doing -> H.Html
	runs = |it, doing| {
		cell = |text| H.td([], [H.text(text)])
		# Runs journaled before usage was kept have none to show.
		unknown = H.span([H.class("meta")], [H.text("?")])
		rows = it.runs.map(|r| {
			# A chaser someone stopped did not fail.
			ended = !r.ok and it.measures.any(|m| m.round == r.round and (m.status == "ended early" or m.status == "stopped"))
			outcome = if r.ok "ok" else if ended "ended" else "error"
			sp = r.spent
			cells =
				if sp.turns > 0 {
					[
						H.td([H.class("mono")], [H.text(sp.model)]),
						cell(sp.turns.to_str()),
						cell(tokens(sp.tokens)),
						H.td([], [if sp.cost_micros > 0 H.text(dollars(sp.cost_micros)) else unknown]),
						cell(duration(sp.ms)),
					]
				} else {
					List.repeat(H.td([], [unknown]), 5)
				}
			H.tr([], [cell(r.role), cell(r.round.to_str())].concat(cells).append(H.td([H.class("o-${outcome}")], [H.text(outcome)])))
		})
		so_far = doing.spent
		used = |text| cell(if so_far.turns > 0 text else "")
		current = H.when(doing.id == it.id, H.tr([H.class("current")], [
			H.td([], [running_now(doing)]),
			cell(it.round.to_str()),
			H.td([H.class("mono")], [H.text(so_far.model)]),
			used(so_far.turns.to_str()),
			used(tokens(so_far.tokens)),
			used(if so_far.cost_micros > 0 dollars(so_far.cost_micros) else "?"),
			ticking(doing.since_ms),
			H.td([H.class("o-running")], [H.text("running")]),
		]))
		if rows.is_empty() and doing.id != it.id {
			H.none
		} else {
			heads = ["agent", "round", "model", "turns", "tokens", "cost", "time", "outcome"].map(|h| H.th([], [H.text(h)]))
			H.section([H.class("runs")], [H.h2([], [H.text("Runs")]), H.table([], [H.tr([], heads)].concat(rows).append(current))])
		}
	}

	## A cell with the time since `since_ms`, kept current by the page
	## itself. The server never changes it, so patches leave it alone.
	ticking : U64 -> H.Html
	ticking = |since_ms|
		if since_ms == 0 {
			H.td([], [])
		} else {
			since = since_ms.to_str()
			H.td([
				H.id("since-${since}"),
				H.flag("data-ignore-morph"),
				H.attr("data-on-interval__duration.1s.leading", "el.textContent = (s => s < 60 ? s + 's' : s < 3600 ? Math.floor(s / 60) + 'm' + String(s % 60).padStart(2, '0') + 's' : Math.floor(s / 3600) + 'h' + String(Math.floor(s % 3600 / 60)).padStart(2, '0') + 'm')(Math.max(0, Math.floor((Date.now() - ${since}) / 1000)))"),
			], [])
		}

	## The item with what its agent has used so far counted as a run, for
	## totals that keep up with it.
	with_run_so_far : Pipeline.Item, Doing -> Pipeline.Item
	with_run_so_far = |it, doing|
		if doing.id == it.id and doing.spent.turns > 0 {
			{ ..it, runs: it.runs.append({ role: doing.agent, round: it.round, ok: True, spent: doing.spent }) }
		} else {
			it
		}

	## The item's runs in all: tokens and cost, for its header.
	totals : Pipeline.Item -> H.Html
	totals = |it| {
		var $toks = 0
		var $cost = 0
		for r in it.runs {
			$toks = $toks + r.spent.tokens
			$cost = $cost + r.spent.cost_micros
		}
		H.when($toks > 0, H.p([H.class("sub")], [H.text("${tokens($toks)} tokens · ${dollars($cost)}")]))
	}

	## Tokens the way legion shows them: 950, 48.2k, 1.3M.
	tokens : U64 -> Str
	tokens = |n|
		if n < 1000 {
			n.to_str()
		} else if n < 1_000_000 {
			"${(n // 1000).to_str()}.${((n % 1000) // 100).to_str()}k"
		} else {
			"${(n // 1_000_000).to_str()}.${((n % 1_000_000) // 100_000).to_str()}M"
		}

	## Millionths of a dollar, to a hundredth of a cent: $0.0613.
	dollars : U64 -> Str
	dollars = |micros| {
		units = (micros + 50) // 100
		frac = (units % 10000).to_str()
		zeros = Str.repeat("0", 4 - frac.count_utf8_bytes())
		whole = (units // 10000).to_str()
		Str.concat("$", "${whole}.${zeros}${frac}")
	}

	## Milliseconds as legion shows a run's time: 850ms, 42s, 3m07s, 1h02m.
	duration : U64 -> Str
	duration = |ms| {
		s = ms // 1000
		two = |n| if n < 10 "0${n.to_str()}" else n.to_str()
		if ms < 1000 {
			"${ms.to_str()}ms"
		} else if s < 60 {
			"${s.to_str()}s"
		} else if s < 3600 {
			"${(s // 60).to_str()}m${two(s % 60)}s"
		} else {
			"${(s // 3600).to_str()}h${two((s % 3600) // 60)}m"
		}
	}

	decisions : Pipeline.Item -> H.Html
	decisions = |it| {
		decision = |d|
			H.li([], [
				H.b([], [H.text(checkpoint_name(d.checkpoint))]),
				H.text(" ${choice_name(d.choice)}${if d.reason == "" "" else ": ${d.reason}"} "),
				H.span([H.class("meta")], [H.text("round ${d.round.to_str()}")]),
			])
		H.when(!it.decisions.is_empty(), H.section([H.class("decisions")], [H.h2([], [H.text("Decisions")]), H.ul([], it.decisions.map(decision))]))
	}

	activity : Pipeline.Item -> H.Html
	activity = |it| {
		move = |t|
			H.li([], [
				H.span([H.class("meta")], [H.text("r${t.round.to_str()}")]),
				H.text(" ${node_title(it, t.from)} "),
				H.b([], [H.text(t.trigger)]),
				H.text(" → ${node_title(it, t.to)}${if t.note == "" "" else ": ${clip(t.note, 300)}"}"),
			])
		lis = if it.transitions.is_empty() [H.li([H.class("meta")], [H.text("Nothing yet.")])] else it.transitions.map(move)
		H.section([H.class("activity")], [H.h2([], [H.text("Activity")]), H.ol([H.id("activity")], lis)])
	}

	# ---- agent profiles ("/profiles") --------------------------------------

	## The signals of profile `i`'s form, by field.
	profile_signal : U64, Str -> D.Signal
	profile_signal = |i, field| D.signal("prof${i.to_str()}${field}")

	## The models malachi can run (`Agent.models!`).
	Models : List({ provider : Str, id : Str })

	## A profile's model as the pickers show it: its provider, and the model
	## as "provider/id". A bare id is looked up in malachi's list; one not
	## there is under "other".
	model_choice : Models, Str -> { provider : Str, value : Str }
	model_choice = |models, model|
		if model == "" {
			{ provider: "", value: "" }
		} else {
			match Str.split_first(model, "/") {
				Ok({ before, after: _ }) => { provider: before, value: model }
				Err(_) =>
					match models.find_first(|m| m.id == model) {
						Ok(m) => { provider: m.provider, value: "${m.provider}/${m.id}" }
						Err(_) => { provider: "other", value: model }
					}
			}
		}

	## The model's id under its provider, as the model box shows it.
	model_id : { provider : Str, value : Str } -> Str
	model_id = |c| if c.provider == "other" c.value else c.value.drop_prefix("${c.provider}/")

	## Each provider's models, once per page, for the model boxes to offer
	## (`models-<provider>`).
	model_lists : Models -> H.Html
	model_lists = |models|
		H.Many(providers_of(models).map(|pr| H.datalist([H.id("models-${pr}")], models.keep_if(|m| m.provider == pr).map(|m| H.option([H.value(m.id)], [])))))

	providers_of : Models -> List(Str)
	providers_of = |models| models.fold([], |acc, m| if acc.contains(m.provider) acc else acc.append(m.provider))

	## A provider, then a box for one of its models that offers the
	## provider's list as you type (`model_lists`). Together they set `model`
	## to "provider/id"; `inherit` (no provider) leaves it empty, and a new
	## provider empties the box. Without malachi's list, a text box.
	model_picker : Models, Str, { provider : D.Signal, id : D.Signal, model : D.Signal }, Str -> H.Html
	model_picker = |models, current, sigs, inherit|
		if models.is_empty() {
			H.input([D.bind(sigs.model), H.placeholder(inherit), H.class("mono")])
		} else {
			chosen = model_choice(models, current)
			known = providers_of(models)
			providers = if chosen.provider == "" or known.contains(chosen.provider) known else known.append(chosen.provider)
			pr = D.ref(sigs.provider)
			id = D.ref(sigs.id)
			combine = "${D.ref(sigs.model)} = ${pr} == '' ? '' : ${pr} == 'other' ? ${id}.trim() : ${pr} + '/' + ${id}.trim()"
			H.span([H.class("model-pick"), H.attr("data-effect", combine)], [
				H.select([D.bind(sigs.provider), D.on("change", "${id} = ''")], [H.option([H.value("")], [H.text(inherit)])].concat(providers.map(|p| H.option([H.value(p)], [H.text(p)])))),
				H.input([D.bind(sigs.id), D.attr_from("list", "'models-' + ${pr}"), H.attr("data-show", "${pr} != ''"), H.placeholder("type to filter"), H.attr("autocomplete", "off"), H.class("mono")]),
			])
		}

	## The agent profiles, each a form, with the workflow steps that use it.
	## `profiles` is what `profiles.json` holds, or why it could not be read;
	## `models` what malachi can run (empty: not known yet), `fallback`
	## legion's `--model` ("": malachi's default).
	profiles_page : Legion.Model, Try(List(Profiles.Profile), Str), { models : Models, fallback : Str }, Doing -> Str
	profiles_page = |model, profiles, { models, fallback }, doing| {
		intro = H.p([H.class("in")], [
			H.text("A profile is the model an agent runs on and its harness settings. A workflow's steps name the profile their agents use ("),
			H.a([H.href("/workflows")], [H.text("workflows")]),
			H.text("); where a step names none, each of legion's agents uses the profile named after it, set up as legion sets them up, and any other role uses "),
			H.b([], [H.text("default")]),
			H.text(". What a profile leaves empty, default gives; what default leaves empty keeps legion's defaults: its --model, the role's thinking level, a 30-minute timeout, malachi's limits. Kept in "),
			H.code([], [H.text(".legion/profiles.json")]),
			H.text("."),
		])
		body =
			match profiles {
				Ok(ps) => {
					flows = Legion.workflows(model)
					d = ps.find_first(|p| p.name == "default") ?? Profiles.blank("default")
					cards = ps.map_with_index(|p, i| profile_card(flows, models, placeholders(d, fallback), p, i))
					name = D.signal("newprofile")
					add = H.section([H.class("profile add"), D.init_text(name)], [
						H.h3([], [H.text("New profile")]),
						H.p([H.class("hint")], [H.text("It starts empty: everything from default.")]),
						H.div([H.class("actions")], [
							H.input([D.bind(name), H.placeholder("name, such as deep or cheap"), H.class("mono")]),
							H.button([H.class("primary"), D.on_click(D.post(["act", "profile", "new", name.name])), D.disabled_when(D.blank(name))], [H.text("Add")]),
						]),
					])
					H.div([H.class("profiles")], cards.append(add))
				}
				Err(why) => H.div([H.class("problem")], [H.b([], [H.text("profiles.json cannot be used: ")]), H.text(why), H.text(". Fix the file; until then, steps fail rather than guess.")])
			}
		frame(model, None, "", doing, H.div([H.id("profiles")], [H.h2([], [H.text("Agent Profiles")]), intro, body, model_lists(models)]))
	}

	## What each empty field of a profile stands for: for default, legion's
	## own settings; for the rest, "default: " and what default gives.
	Placeholders : { model : Str, thinking : Str, timeout : Str, turns : Str, tools : Str, cost : Str }

	placeholders : Profiles.Profile, Str -> { top : Placeholders, rest : Placeholders }
	placeholders = |d, fallback| {
		legion = {
			model: if fallback != "" "--model: ${fallback}" else "malachi's default model",
			thinking: "per role",
			timeout: "1800",
			turns: "malachi's limit",
			tools: "malachi's limit",
			cost: "none",
		}
		given = |value, otherwise| "default: ${if value != "" value else otherwise}"
		count = |n, otherwise| given(if n == 0 "" else n.to_str(), otherwise)
		{
			top: legion,
			rest: {
				model: given(d.model, if fallback != "" fallback else legion.model),
				thinking: given(d.thinking, legion.thinking),
				timeout: count(d.timeout_s, legion.timeout),
				turns: count(d.max_turns, legion.turns),
				tools: count(d.max_tool_calls, legion.tools),
				cost: given(if d.max_cost > 0.0 Profiles.cost_text(d.max_cost) else "", legion.cost),
			},
		}
	}

	profile_card : List(Workflow.Def), Models, { top : Placeholders, rest : Placeholders }, Profiles.Profile, U64 -> H.Html
	profile_card = |flows, models, holders, p, i| {
		sig = |field| profile_signal(i, field)
		text = |field, value| D.init(sig(field), JsonValue.quote(value))
		number = |n| if n == 0 "" else n.to_str()
		field = |label, control, hint| H.label([H.class("field")], [H.span([H.class("name")], [H.text(label)]), control, H.span([H.class("hint")], [H.text(hint)])])
		ph = if p.name == "default" holders.top else holders.rest
		input = |name, placeholder| H.input([D.bind(sig(name)), H.placeholder(placeholder)])
		used = Profiles.used_in(flows, p.name)
		uses =
			if used.is_empty() {
				H.p([H.class("hint")], [H.text("No workflow step uses it.")])
			} else {
				H.ul([H.class("used")], used.map(|u| H.li([], [H.a([H.href("/workflows/${u.workflow}")], [H.span([H.class("mono")], [H.text(u.workflow)]), H.text(" · ${u.title}")])])))
			}
		in_use = !used.is_empty()
		delete =
			if Profiles.is_builtin(p.name) or in_use {
				H.none
			} else {
				H.button([H.class("danger"), D.on_click("confirm('Delete the profile ${p.name}?') && ${D.post(["act", "profile", "delete", p.name])}")], [H.text("Delete")])
			}
		H.section([
			H.class("profile"),
			H.id("profile-${p.name}"),
			text("note", p.note),
			text("provider", model_choice(models, p.model).provider),
			text("modelid", model_id(model_choice(models, p.model))),
			text("model", model_choice(models, p.model).value),
			text("thinking", p.thinking),
			text("timeout", number(p.timeout_s)),
			text("turns", number(p.max_turns)),
			text("tools", number(p.max_tool_calls)),
			text("cost", if p.max_cost > 0.0 Profiles.cost_text(p.max_cost) else ""),
			D.init(sig("network"), if p.network "true" else "false"),
		], [
			H.h3([], [H.text(p.name)]),
			H.div([H.class("fields")], [
				field("what it is for", H.input([D.bind(sig("note")), H.placeholder("a line for whoever picks it")]), ""),
				field("model", model_picker(models, p.model, { provider: sig("provider"), id: sig("modelid"), model: sig("model") }, ph.model), if models.is_empty() "provider/model as malachi names it, such as opencode-go/claude-haiku-5-5" else ""),
				field("thinking", H.select([D.bind(sig("thinking"))], Profiles.thinking_levels.map(|l| H.option([H.value(l)], [H.text(if l != "" l else ph.thinking)]))), ""),
				field("timeout", input("timeout", ph.timeout), "seconds per run"),
				field("turns", input("turns", ph.turns), "model calls per run"),
				field("tool calls", input("tools", ph.tools), "per run"),
				field("cost cap", input("cost", ph.cost), "USD per run"),
				H.label([H.class("field check")], [H.input([H.type("checkbox"), D.bind(sig("network"))]), H.span([H.class("name")], [H.text("network")]), H.span([H.class("hint")], [H.text("let its commands reach the network")])]),
			]),
			H.div([H.class("used-in")], [H.h4([], [H.text("Used in")]), uses]),
			H.div([H.class("actions")], [H.button([H.class("primary"), D.on_click(D.post(["act", "profile", "save", p.name, i.to_str()]))], [H.text("Save")]), delete]),
		])
	}

	# ---- workflows ("/workflows", "/workflows/<name>") -----------------------

	## The workflows, each with what it is for and how much it is used.
	workflows_page : Legion.Model, Doing -> Str
	workflows_page = |model, doing| {
		card_for = |def| {
			using = model.items.count_if(|it| it.flow.name == def.name)
			steps = def.nodes.count_if(|n| Workflow.working(n.kind))
			H.article([H.class("card")], [
				H.a([H.class("cover"), H.href("/workflows/${def.name}"), H.attr("aria-label", "Open ${def.name}")], []),
				H.header([], [H.h3([], [H.text(def.name)])]),
				H.p([], [H.text(def.label)]),
				H.footer([], [
					H.span([H.class("meta")], [H.text(if def.version == 0 "built in" else "version ${def.version.to_str()}")]),
					H.span([H.class("meta")], [H.text("${steps.to_str()} steps")]),
					H.span([H.class("meta")], [H.text("${using.to_str()} item${if using == 1 "" else "s"}")]),
				]),
			])
		}
		body = H.div([H.id("workflows"), H.class("overview")], [
			H.h2([], [H.text("Workflows")]),
			H.p([H.class("in")], [
				H.text("A workflow is the steps a work order goes through and where each outcome leads. Each step's agents run on a "),
				H.a([H.href("/profiles")], [H.text("profile")]),
				H.text(". An item keeps the version it started with."),
			]),
			H.div([H.class("cards")], Legion.workflows(model).map(card_for)),
		])
		frame(model, None, "", doing, body)
	}

	## The signal for the profile of a node (`role` "") or of one role at it.
	step_signal : U64, U64 -> D.Signal
	step_signal = |node, role| D.signal("wf${node.to_str()}r${role.to_str()}")

	## A workflow: its steps, with a profile picker for each and for each
	## agent at a step that runs more than one; its moves; its DOT.
	## The workflow as DOT to draw: each agent step shows the profile it
	## uses when that is not `default`, and any role's own.
	graphviz : Workflow.Def -> Str
	graphviz = |def| Workflow.graphviz(def, profile_note)

	profile_note : Workflow.Node -> Str
	profile_note = |n|
		if Workflow.working(n.kind) {
			shared = Workflow.attr(n.attrs, "profile")
			own = Profiles.roles_at(n).keep_if(|role| Workflow.attr(n.attrs, "${role}_profile") != "").map(|role| "${role}: ${Workflow.attr(n.attrs, "${role}_profile")}")
			Str.join_with((if shared == "" or shared == "default" [] else [shared]).concat(own), "\n")
		} else {
			""
		}

	## A workflow's page: its graph (drawn by Graphviz in the browser,
	## `viewer/assets/graph.js`), its DOT folded, the steps with a profile
	## picker for each agent, and its moves. A new version is a new graph
	## element (its id), so page updates keep the drawing until it changes.
	workflow_page : Legion.Model, Workflow.Def, Try(List(Profiles.Profile), Str), Doing -> Str
	workflow_page = |model, def, profiles, doing| {
		names = (profiles ?? []).map(|p| p.name)
		picker = |signal, current, fallback| {
			known = if current == "" or names.contains(current) [] else [H.option([H.value(current)], [H.text("${current} (missing)")])]
			H.select([D.bind(signal)], [H.option([H.value("")], [H.text(fallback)])].concat(known).concat(names.map(|n| H.option([H.value(n)], [H.text(n)]))))
		}
		var $inits = []
		var $rows = []
		for (n, i) in def.nodes.map_with_index(|n, i| (n, i)) {
			kind = H.td([H.class("mono")], [H.text(Workflow.kind_name(n.kind))])
			if Workflow.working(n.kind) {
				shared = Workflow.attr(n.attrs, "profile")
				signal = step_signal(i, 0)
				$inits = $inits.append(D.init(signal, JsonValue.quote(shared)))
				$rows = $rows.append(H.tr([], [H.td([], [H.b([], [H.text(Workflow.title(n))])]), kind, H.td([], [H.text(Str.join_with(Profiles.roles_at(n), ", "))]), H.td([], [picker(signal, shared, Str.join_with(Profiles.roles_at(n).map(|r| Profiles.role_default(r)), ", "))])]))
				roles = Profiles.roles_at(n)
				if roles.len() > 1 {
					for (role, j) in roles.map_with_index(|r, j| (r, j + 1)) {
						own = Workflow.attr(n.attrs, "${role}_profile")
						rs = step_signal(i, j)
						$inits = $inits.append(D.init(rs, JsonValue.quote(own)))
						$rows = $rows.append(H.tr([H.class("sub")], [H.td([], [H.text("↳ the ${role}")]), H.td([], []), H.td([], []), H.td([], [picker(rs, own, "the step's")])]))
					}
				}
			} else {
				what = if n.kind == Checkpoint "you decide" else "ends ${Workflow.result(n)}"
				$rows = $rows.append(H.tr([H.class("human")], [H.td([], [H.text(Workflow.title(n))]), kind, H.td([], [H.text(what)]), H.td([], [])]))
			}
		}
		moves = def.edges.map(|e| {
			conditions = [
				if e.max_rounds > 0 "while round < ${e.max_rounds.to_str()}" else "",
				if e.max_visits > 0 "at most ${e.max_visits.to_str()}×${if e.since == "" "" else " since ${e.since}"}" else "",
				if e.not_asked "unless you asked" else "",
				if e.new_round "new round" else "",
			].keep_if(|c| c != "")
			H.tr([], [H.td([], [H.text(node_title_in(def, e.from))]), H.td([], [H.b([], [H.text(e.outcome)])]), H.td([], [H.text(node_title_in(def, e.to))]), H.td([H.class("meta")], [H.text(Str.join_with(conditions, " · "))])])
		})
		version = if def.version == 0 "built in" else "version ${def.version.to_str()}"
		problem =
			match profiles {
				Ok(_) => H.none
				Err(why) => H.div([H.class("problem")], [H.text("profiles.json cannot be used: ${why}")])
			}
		body = H.div([H.id("workflow")], [
			H.div([H.class("head")], [H.h1([], [H.text(def.name)]), H.p([H.class("sub")], [H.text("${def.label} · ${version}")])]),
			problem,
			H.section([H.class("graph gv"), H.id("gv-${def.name}-${def.version.to_str()}"), H.attr("data-graphviz", graphviz(def))].concat(D.ignore), []),
			folded("spec", False, H.text("DOT"), [H.pre([], [H.text(def.dot)])]),
			H.section([H.class("steps")].concat($inits), [
				H.h2([], [H.text("Steps")]),
				H.table([], [H.tr([], ["step", "kind", "agents", "profile"].map(|h| H.th([], [H.text(h)])))].concat($rows)),
				H.div([H.class("actions")], [
					H.span([H.class("hint")], [H.text("Saving makes a new version; items already started keep theirs. "), H.a([H.href("/profiles")], [H.text("Edit agent profiles")])]),
					H.button([H.class("primary"), D.on_click(D.post(["act", "workflow", def.name, def.version.to_str()]))], [H.text("Save")]),
				]),
			]),
			H.section([H.class("moves")], [
				H.h2([], [H.text("Moves")]),
				H.table([], [H.tr([], ["from", "on", "to", "when"].map(|h| H.th([], [H.text(h)])))].concat(moves)),
				H.p([H.class("hint")], [H.text("Of an outcome's moves, the first allowed is taken; with none, the step fails. Any step can fail, then be retried or abandoned.")]),
			]),
		])
		frame(model, None, "", doing, body)
	}

	node_title_in : Workflow.Def, Str -> Str
	node_title_in = |def, name|
		match Workflow.node(def, name) {
			Ok(n) => Workflow.title(n)
			Err(_) => name
		}

	# ---- the frame ---------------------------------------------------------

	## The page: the sidebar (the project switcher and the work orders, of
	## the current project or all), and `body` beside it, rendered.
	frame : Legion.Model, [Some(Project), None], Str, Doing, H.Html -> Str
	frame = |model, current, active, doing, body| {
		all = projects(model)
		here =
			match current {
				Some(p) => p.n
				None => 0
			}
		summary =
			match current {
				Some(p) => [H.b([], [H.text(p.name)]), H.span([H.class("mono repo"), H.title(p.repo)], [H.text(p.repo)])]
				None => [H.b([], [H.text("All projects")]), H.span([H.class("repo")], [H.text("${all.len().to_str()} project${if all.len() == 1 "" else "s"}")])]
			}
		link = |url, attrs, active_now, label| H.li(attrs, [H.a([H.href(url)].concat(H.attrs_when(active_now, [H.class("active")])), [H.text(label)])])
		switch = H.section([H.class("current")], [
			H.h2([], [H.text("Project")]),
			H.details([H.class("switch")], [
				H.summary([], summary),
				H.ul([], [link("/", [], here == 0, "All projects")]
					.concat(all.map(|p| H.li([], [H.a([H.href("/projects/${p.n.to_str()}"), H.title(p.repo)].concat(H.attrs_when(p.n == here, [H.class("active")])), [H.text(p.name)])])))
					.append(link("/new", [H.class("add")], False, "+ New project"))),
			]),
		])
		(heading, shown) =
			match current {
				Some(p) => ("Work orders", p.items)
				None => ("All work orders", model.items)
			}
		H.main([H.id("page"), H.class("legion")], [
			H.aside([], [
				brand,
				switch,
				H.nav([H.class("side-nav")], [
					H.a([H.href("/workflows")], [H.text("Workflows")]),
					H.a([H.href("/profiles")], [H.text("Agent Profiles")]),
				]),
				now(doing),
				H.h2([H.class("list-head")], [H.text(heading)]),
				items(shown, active, doing, current == None),
			]),
			H.section([H.class("main")], [body]),
		]).render()
	}

	brand : H.Html
	brand = H.a([H.href("/"), H.class("brand")], [
		H.raw("<svg class='icon' viewBox='0 0 24 24' aria-hidden='true'><rect width='24' height='24' rx='6' fill='currentColor'/><g fill='var(--panel)'><rect x='4.5' y='4.5' width='4' height='4' rx='1' opacity='.5'/><rect x='10' y='4.5' width='4' height='4' rx='1' opacity='.5'/><rect x='15.5' y='4.5' width='4' height='4' rx='1' opacity='.5'/><rect x='4.5' y='10' width='4' height='4' rx='1' opacity='.75'/><rect x='10' y='10' width='4' height='4' rx='1' opacity='.75'/><rect x='15.5' y='10' width='4' height='4' rx='1' opacity='.75'/><rect x='4.5' y='15.5' width='4' height='4' rx='1'/><rect x='10' y='15.5' width='4' height='4' rx='1'/><rect x='15.5' y='15.5' width='4' height='4' rx='1'/></g></svg>"),
		H.span([], [H.text("legion")]),
	])

	now : Doing -> H.Html
	now = |doing|
		H.p([H.class("hint now")], [
			if doing.id == "" H.text("Idle.") else H.a([H.href("/items/${doing.id}")], [H.span([H.class("running")], [H.text("#${doing.id}: ${doing.what}")])]),
		])

	## The work orders, newest first.
	items : List(Pipeline.Item), Str, Doing, Bool -> H.Html
	items = |shown, active, doing, with_project| {
		entry = |it| {
			proj = if with_project "${base_name(it.repo)} · " else ""
			meta = if doing.id == it.id running_now(doing) else H.text("${proj}#${it.id}${if it.round > 0 " · round ${it.round.to_str()}" else ""}")
			H.li(H.attrs_when(it.id == active, [H.class("active")]), [
				H.a([H.href("/items/${it.id}")], [pills(it), H.span([H.class("title")], [H.text(title_of(it.request))]), H.span([H.class("meta")], [meta])]),
			])
		}
		var $newest = []
		for it in shown {
			$newest = [entry(it)].concat($newest)
		}
		H.ul([H.id("items"), H.class("items")], if shown.is_empty() [H.li([H.class("none")], [H.text("No items yet.")])] else $newest)
	}

	# ---- pieces ------------------------------------------------------------

	## A moment, in the reader's time zone (their browser's), as UTC until
	## the page's script runs.
	local_time : U64 -> H.Html
	local_time = |ms| {
		day_s = (ms // 1000) % 86400
		two = |n| if n < 10 "0${n.to_str()}" else n.to_str()
		utc = "${two(day_s // 3600)}:${two((day_s % 3600) // 60)} UTC"
		H.time([H.attr("data-text", "new Date(${ms.to_str()}).toLocaleString([], { weekday: 'short', hour: '2-digit', minute: '2-digit' })")], [H.text(utc)])
	}

	pills : Pipeline.Item -> H.Html
	pills = |it|
		H.span([H.class("pills")], [
			state_pill(it, Workflow.title(Pipeline.here(it))),
			H.when(Pipeline.failed(it), H.many([H.text(" "), if Pipeline.paused(it) H.span([H.class("state s-paused")], [H.text("paused")]) else H.span([H.class("state s-failed")], [H.text("failed")])])),
		])

	state_pill : Pipeline.Item, Str -> H.Html
	state_pill = |it, label| H.span([H.class("state s-${state_class(it)}")], [H.text(label)])

	state_class : Pipeline.Item -> Str
	state_class = |it|
		if Pipeline.paused(it) {
			"paused"
		} else if Pipeline.failed(it) {
			"failed"
		} else {
			match Pipeline.kind(it) {
				Specify => "new"
				WriteChecks => "new"
				Build => "building"
				Verify => "verifying"
				Judge => "reviewing"
				Chase => "building"
				ListGoal => "new"
				Pursue => "building"
				Checkpoint => if Pipeline.reviewing(it) == OnResult "result_review" else "spec_review"
				End => if Pipeline.accepted(it) "accepted" else "rejected"
			}
		}

	## A node's name for people, by its name in the item's workflow.
	node_title : Pipeline.Item, Str -> Str
	node_title = |it, name|
		match Workflow.node(it.flow, name) {
			Ok(n) => Workflow.title(n)
			Err(_) => name
		}

	committing : Legion.Model, Pipeline.Item -> Bool
	committing = |model, it| model.commits.any(|c| c.id == it.id)

	## One line on where the item stands (legion's state-help).
	state_help : Legion.Model, Pipeline.Item -> Str
	state_help = |model, it|
		if committing(model, it) {
			"Accepted; committing."
		} else if Pipeline.paused(it) {
			"Paused by a usage limit; legion retries the step on its own when it resets."
		} else if Pipeline.failed(it) {
			"This step failed; retry it or abandon the item."
		} else {
			match Pipeline.kind(it) {
				Checkpoint => "Waiting for you to review the ${review_of(it)}."
				Specify => "Writing the spec."
				WriteChecks => "Writing and trying the checks."
				Build => "Building."
				Verify => "Verifying."
				Judge => "${Workflow.title(Pipeline.here(it))}."
				Chase => if it.round == 0 "Measuring the baseline." else "Chasing the benchmark: attempt ${it.round.to_str()}."
				ListGoal => "Writing the goal's checklist."
				Pursue => "Pursuing the goal: attempt ${it.round.to_str()}."
				End => if Pipeline.accepted(it) "Accepted and committed." else "Rejected."
			}
		}

	step_name : Pipeline.Item -> Str
	step_name = |it|
		match Pipeline.kind(it) {
			Specify => "Writing the spec"
			WriteChecks => "Writing the checks"
			Build => "Building"
			Verify => "Verifying"
			Judge => "The ${Workflow.title(Pipeline.here(it))}"
			Chase => "Chasing the benchmark"
			ListGoal => "Writing the checklist"
			Pursue => "Pursuing the goal"
			_ => Workflow.title(Pipeline.here(it))
		}

	checkpoint_name : Pipeline.Checkpoint -> Str
	checkpoint_name = |c|
		match c {
			OnSpec => "spec"
			OnList => "checklist"
			OnResult => "result"
			OnFailure => "failure"
		}

	choice_name : Pipeline.Choice -> Str
	choice_name = |c|
		match c {
			Approve => "approve"
			Revise => "revise"
			Reject => "reject"
			Review => "final review"
		}

	## A request's first line, cut to 80 characters (legion's title).
	title_of : Str -> Str
	title_of = |request| {
		first =
			match Str.split_first(request.trim(), "\n") {
				Ok({ before, after: _ }) => before.trim()
				Err(_) => request.trim()
			}
		clip(first, 80)
	}

	## A diff with its added, removed and hunk lines marked.
	diff_html : Str -> H.Html
	diff_html = |diff| {
		max = 1500
		lines = Str.split_on(diff, "\n")
		shown = lines.take_first(max).map(|line| {
			class =
				if line.starts_with("diff --git") {
					"file"
				} else if line.starts_with("+++") or line.starts_with("---") or line.starts_with("index ") {
					"meta"
				} else if line.starts_with("@@") {
					"hunk"
				} else if line.starts_with("+") {
					"add"
				} else if line.starts_with("-") {
					"del"
				} else {
					""
				}
			if class == "" H.text(line) else H.span([H.class(class)], [H.text(line)])
		})
		var $out = []
		for line in shown {
			$out = if $out.is_empty() [line] else $out.concat([H.text("\n"), line])
		}
		cut = if lines.len() > max H.many([H.text("\n"), H.span([H.class("meta")], [H.text("… ${(lines.len() - max).to_str()} more lines")])]) else H.none
		H.pre([], $out.append(cut))
	}

	clip : Str, U64 -> Str
	clip = |s, n|
		if s.count_utf8_bytes() <= n {
			s
		} else {
			"${Str.from_utf8(s.to_utf8().take_first(n - 1)) ?? ""}…"
		}

	short : Str -> Str
	short = |sha| Str.from_utf8(sha.to_utf8().take_first(10)) ?? sha
}

expect Pages.diff_html("+a\n-<b>\n c").render() == "<pre><span class=\"add\">+a</span>\n<span class=\"del\">-&lt;b&gt;</span>\n c</pre>"
expect Pages.title_of("  Add a flag\n\nmore words ") == "Add a flag"
expect Pages.overview(Legion.empty, { ..Pages.idle, id: "", what: "", agent: "" }).contains("No items yet")
expect {
	model = Legion.replay("created\t1\t/r/one\tx\ncreated\t2\t/r/two\ty\ncreated\t3\t/r/one\tz\n").model
	ps = Pages.projects(model)
	ps.map(|p| (p.n, p.name, p.items.len())) == [(1, "one", 2), (2, "two", 1)]
}
expect {
	model = Legion.replay("created\t1\t/r\tx\nfired\t1\tspec_ready\t\nfired\t1\tchecks_ready\t\n").model
	page = Pages.overview(model, { ..Pages.idle, id: "", what: "", agent: "" })
	page.contains("<span class=\"state s-spec_review\">spec</span> x") and page.contains("<b>1</b> waiting on you") and Pages.title(model) == "(1) legion"
}
expect {
	model = Legion.replay("created\t1\t/r\tx\nfired\t1\tspec_ready\t\nfired\t1\tchecks_ready\t\n").model
	match model.items.first() {
		Ok(it) => {
			page = Pages.item(model, it, Pages.no_files, [], { ..Pages.idle, id: "", what: "", agent: "" })
			page.contains("Approve the spec?") and page.contains("@post('/act/decide/1/approve/2/reason1at0specreview')")
		}
		Err(_) => False
	}
}
expect {
	model = Legion.replay("created\t1\t/r\tAdd <b>x</b>\n").model
	match Pages.projects(model).first() {
		Ok(p) => {
			page = Pages.project(model, p, [], [], { ..Pages.idle, id: "", what: "", agent: "" })
			page.contains("Add &lt;b&gt;x&lt;/b&gt;") and page.contains("data-signals:newrequest2__ifmissing") and page.contains("@post('/act/newin/1/newrequest2')")
		}
		Err(_) => False
	}
}
expect Pages.tokens(950) == "950" and Pages.tokens(48_230) == "48.2k" and Pages.tokens(1_340_000) == "1.3M"
expect Pages.dollars(61_250) == Str.concat("$", "0.0613") and Pages.dollars(1_500_000) == Str.concat("$", "1.5000") and Pages.dollars(0) == Str.concat("$", "0.0000")
expect Pages.duration(850) == "850ms" and Pages.duration(42_100) == "42s" and Pages.duration(187_000) == "3m07s" and Pages.duration(3_725_000) == "1h02m"

# The drawing names a step's profile only when it is not `default`, and each role's own.
expect {
	dot = Pages.graphviz(Workflow.set_attr(Workflow.set_attr(Workflow.build, "spec", "scout_profile", "cheap"), "build", "profile", "deep"))
	dot.contains("  spec [label=<<b>spec</b><br/><font point-size=\"10\">scout: cheap</font>>, class=step];")
	and dot.contains("  build [label=<<b>build</b><br/><font point-size=\"10\">deep</font>>, class=step];")
	and dot.contains("  verify [label=<<b>verify</b>>, class=step];")
}

# While an agent works, its item's page links to it live and can stop it; between agents it cannot.
expect {
	model = Legion.replay("created\t1\t/r\tx\n").model
	match Legion.find(model, "1") {
		Ok(it) => {
			working = Pages.item(model, it, Pages.no_files, [], { ..Pages.idle, id: "1", what: "spec: the scout is working", agent: "scout" })
			between = Pages.item(model, it, Pages.no_files, [], { ..Pages.idle, id: "1", what: "spec", agent: "" })
			working.contains("href=\"/agents?back=/items/1\"")
			and working.contains("@post('/act/stop/1')")
			and !between.contains("/act/stop/")
			and !working.contains("href=\"/agents\">Agents")
		}
		Err(_) => False
	}
}

# A profile's model splits into provider and "provider/id"; a bare id is
# found in malachi's list, or put under "other".
expect {
	models = [{ provider: "opencode-go", id: "claude-haiku-5-5" }, { provider: "opencode-go", id: "grok-4.7" }, { provider: "openrouter", id: "x/y" }]
	Pages.model_choice(models, "") == { provider: "", value: "" }
	and Pages.model_choice(models, "openrouter/x/y") == { provider: "openrouter", value: "openrouter/x/y" }
	and Pages.model_choice(models, "claude-haiku-5-5") == { provider: "opencode-go", value: "opencode-go/claude-haiku-5-5" }
	and Pages.model_choice(models, "mystery") == { provider: "other", value: "mystery" }
}

# The picker: a provider select, a model box offering that provider's list
# as you type, the two combined into "provider/id"; the lists once per page.
expect {
	models = [{ provider: "opencode-go", id: "claude-haiku-5-5" }, { provider: "openrouter", id: "anthropic/claude-sonnet-5-5" }]
	sigs = { provider: D.signal("pp"), id: D.signal("pi"), model: D.signal("pm") }
	html = H.render(Pages.model_picker(models, "elsewhere/m", sigs, "default: x/y"))
	lists = H.render(Pages.model_lists(models))
	html.contains("<option value=\"openrouter\">openrouter</option>")
	and html.contains("<option value=\"elsewhere\">elsewhere</option>")
	and html.contains("data-attr:list=\"'models-' + $pp\"")
	and html.contains("data-effect=\"$pm = $pp == '' ? '' : $pp == 'other' ? $pi.trim() : $pp + '/' + $pi.trim()\"")
	and html.contains("data-on:change=\"$pi = ''\"")
	and lists.contains("<datalist id=\"models-openrouter\"><option value=\"anthropic/claude-sonnet-5-5\"></option></datalist>")
	and Pages.model_id({ provider: "openrouter", value: "openrouter/anthropic/claude-sonnet-5-5" }) == "anthropic/claude-sonnet-5-5"
	and Pages.model_id({ provider: "other", value: "mystery" }) == "mystery"
	and H.render(Pages.model_picker([], "", sigs, "default: x/y")).contains("<input")
}

# Empty fields say what they stand for: default's own values, else legion's.
expect {
	d = { ..Profiles.blank("default"), thinking: "high", max_turns: 40 }
	h = Pages.placeholders(d, "opencode-go/claude-haiku-5-5")
	bare = Pages.placeholders(Profiles.blank("default"), "")
	h.top.model == "--model: opencode-go/claude-haiku-5-5"
	and h.rest.model == "default: opencode-go/claude-haiku-5-5"
	and h.rest.thinking == "default: high"
	and h.rest.turns == "default: 40"
	and h.rest.timeout == "default: 1800"
	and h.rest.cost == "default: none"
	and bare.rest.model == "default: malachi's default model"
	and bare.rest.thinking == "default: per role"
}

# A paused step says when it retries (in the reader's time zone, UTC until
# the page's script runs), and can be retried now or abandoned.
expect {
	paused = { ..Pipeline.new("1", "Fix it", Workflow.build), error: "HTTP 429: usage limit reached (resets in 1h)", retry_at: 1_797_210_000_000 }
	html = H.render(Pages.local_time(paused.retry_at))
	Pipeline.paused(paused)
	and html.contains("01:00 UTC")
	and html.contains("new Date(1797210000000)")
	and Pages.waiting_label(paused) == "paused"
}

expect Pages.left_out([]) == "" and Pages.left_out(["Justfile", "benches/"]) == " It starts from the last commit, without your uncommitted changes: Justfile, benches/."
expect Pages.some(["a", "b", "c", "d", "e", "f", "g", "h"]) == "a, b, c, d, e, f and 2 more"
