import Html as H
import Datastar as D

## The viewer's UI: a run's events folded into agent cards, and the HTML for
## them. Everything here is pure: the host feeds events in and sends the
## patches that come out to the browser (as Datastar element patches over
## server-sent events). The host only does transport, plus turning replies'
## Markdown into HTML (an event's `html`).
Ui := [].{

	## One thing that happened in the run, as the trace records it. `agent` 0
	## is the run itself.
	Event : { t_ms : U64, agent : U64, kind : Str, name : Str, detail : Str, html : Str, is_error : Bool, tokens : U64, cost : F64 }

	## A change to the page: replace the element with the same id as `html`'s
	## outermost element (`mode` "outer"), or add `html` at the end of the
	## element `selector` picks (`mode` "append").
	Patch : { selector : Str, mode : Str, html : Str }

	Status : [Idle, Working, Done, Failed, Exited, Closed]

	Output : [NoOutput, Pending, Output(Str, Bool)]

	Entry : { t_ms : U64, class : Str, label : Str, body : Str, html : Str, output : Output }

	AgentView : {
		id : U64,
		model : Str,
		cwd : Str,
		status : Status,
		tokens : U64,
		cost : F64,
		tools : U64,
		entries : List(Entry),
		open_tool : [OpenTool(U64), NoOpenTool],
	}

	State : { title : Str, trace : Str, start_ms : U64, last_ms : U64, ended : Bool, live : Bool, agents : List(AgentView) }

	Change : [Run, NewAgent(U64), Head(U64), Controls(U64), NewEntry(U64, U64), EntryChanged(U64, U64)]

	## A run with nothing in it yet. `live` is False for a replay, which has
	## no controls.
	init : Bool -> State
	init = |live| { title: "malachi-roc", trace: "", start_ms: 0, last_ms: 0, ended: False, live, agents: [] }

	## Take in events without rendering anything.
	fold : State, List(Event) -> State
	fold = |state, events|
		events.fold(
			state,
			|s, e| {
				(next, _) = step(s, e)
				next
			},
		)

	## Take in one event, and say how the page changes.
	apply : State, Event -> (State, List(Patch))
	apply = |state, e| {
		(next, changes) = step(state, e)
		(next, changes.join_map(|c| patch(next, c)))
	}

	## Patches that draw the whole run, for a page that just connected.
	whole : State -> List(Patch)
	whole = |s| [outer(render_run(s)), outer(render_agents(s))]

	## The page's head: the document up to `<body>`, which holds what Roc
	## renders.
	doc_head : Str -> Str
	doc_head = |title| "<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width, initial-scale=1'><title>${H.text("${title} · malachi-roc").render()}</title><link rel='stylesheet' href='/style.css'><script type='module' src='/datastar.js'></script></head>"

	## The whole page.
	page : State -> Str
	page = |s| {
		body = H.element("body", [H.attr("data-init", "@get('/feed', {openWhenHidden: true})")], [render_run(s), render_agents(s), H.div([H.id("toast")], [])])
		"${doc_head(s.title)}${body.render()}</html>"
	}

	## A message that shows for a few seconds at the bottom of the page.
	toast : Str, Bool -> Str
	toast = |message, is_error| {
		H.div([H.id("toast"), H.class(if is_error "show err" else "show")], [H.text(message)]).render()
	}

	# ---- Folding events ---------------------------------------------------

	step : State, Event -> (State, List(Change))
	step = |state0, e| {
		start_ms = if state0.start_ms == 0 { e.t_ms } else { state0.start_ms }
		state = { ..state0, start_ms, last_ms: U64.max(state0.last_ms, e.t_ms) }
		if e.agent == 0 {
			next = match e.kind {
				"run_start" => { ..state, title: e.name, trace: e.detail, start_ms: e.t_ms }
				"run_end" => { ..state, ended: True }
				_ => state
			}
			(next, [Run])
		} else {
			id = e.agent
			(agent, added) = match state.agents.find_first(|a| a.id == id) {
				Ok(a) => (a, [])
				Err(NotFound) => (new_agent(id), [NewAgent(id)])
			}
			(updated, entry_changes) = update_agent(agent, e)
			agents =
				if added.is_empty() {
					state.agents.map(|a| if a.id == id { updated } else { a })
				} else {
					state.agents.append(updated)
				}
			controls = if status_label(updated.status) != status_label(agent.status) { [Controls(id)] } else { [] }
			({ ..state, agents }, List.join([[Run], added, entry_changes, [Head(id)], controls]))
		}
	}

	new_agent : U64 -> AgentView
	new_agent = |id| { id, model: "", cwd: "", status: Idle, tokens: 0, cost: 0.0, tools: 0, entries: [], open_tool: NoOpenTool }

	update_agent : AgentView, Event -> (AgentView, List(Change))
	update_agent = |a, e| {
		id = e.agent
		entry = |class, label, body| { t_ms: e.t_ms, class, label, body, html: "", output: NoOutput }
		add = |agent, new_entry| {
			next = { ..agent, entries: agent.entries.append(new_entry) }
			(next, [NewEntry(id, next.entries.len() - 1)])
		}
		match e.kind {
			"spawned" => ({ ..a, cwd: e.name, model: e.detail }, [])
			"prompted" => add({ ..a, status: Working }, entry("prompt", "prompt", e.detail))
			"steered" => add(a, entry("prompt", "steer", e.detail))
			"aborted" => add(a, entry("error", "abort", "asked to stop"))
			"limit" => add(a, entry("error", "limit", e.detail))
			"answer" => add(a, entry(if e.is_error "error" else "reply", "answer", e.detail))
			"run_start" => ({ ..a, status: Working }, [])
			"tool_start" => {
				call = entry("tool", e.name, e.detail)
				(next, changes) = add({ ..a, tools: a.tools + 1 }, { ..call, output: Pending })
				({ ..next, open_tool: OpenTool(next.entries.len() - 1) }, changes)
			}
			"tool_end" =>
				match a.open_tool {
					OpenTool(i) => {
						entries = a.entries.update(i, |en| { ..en, output: Output(e.detail, e.is_error) }) ?? a.entries
						({ ..a, entries, open_tool: NoOpenTool }, [EntryChanged(id, i)])
					}
					NoOpenTool => add(a, entry(if e.is_error { "error" } else { "tool" }, e.name, e.detail))
				}
			"reply" => {
				reply = entry("reply", "reply", e.detail)
				add(a, { ..reply, html: e.html })
			}
			"usage" => {
				model = if e.name.is_empty() { a.model } else { e.name }
				({ ..a, tokens: a.tokens + e.tokens, cost: a.cost + e.cost, model }, [])
			}
			"settled" => ({ ..a, status: Done }, [])
			"failed" => add({ ..a, status: Failed }, entry("error", "failed", e.detail))
			"exited" =>
				match a.status {
					Closed => (a, [])
					_ => ({ ..a, status: Exited }, [])
				}
			# Closing an agent that finished keeps its outcome on show.
			"closed" =>
				match a.status {
					Idle | Working => ({ ..a, status: Closed }, [])
					_ => (a, [])
				}
			_ => (a, [])
		}
	}

	# ---- Patches ----------------------------------------------------------

	outer : H.Html -> Patch
	outer = |html| { selector: "", mode: "outer", html: html.render() }

	append : Str, H.Html -> Patch
	append = |selector, html| { selector, mode: "append", html: html.render() }

	patch : State, Change -> List(Patch)
	patch = |s, change| {
		with_agent = |id, f|
			match s.agents.find_first(|a| a.id == id) {
				Ok(a) => [f(a)]
				Err(NotFound) => []
			}
		match change {
			Run => [outer(render_run(s))]
			# The first card replaces the "No agents yet" note; later ones are
			# appended, so text typed into other cards' inputs survives.
			NewAgent(id) =>
				if s.agents.len() == 1 {
					[outer(render_agents(s))]
				} else {
					with_agent(id, |a| append("#agents", render_card(s, a)))
				}
			Head(id) => with_agent(id, |a| outer(render_head(a)))
			Controls(id) => with_agent(id, |a| outer(render_controls(s, a)))
			NewEntry(id, i) =>
				with_agent(id, |a| append("#agent-${id.to_str()}-log", render_entry_at(s, a, i)))
			EntryChanged(id, i) => with_agent(id, |a| outer(render_entry_at(s, a, i)))
		}
	}

	# ---- HTML -------------------------------------------------------------

	render_run : State -> H.Html
	render_run = |s| {
		state = if !s.live "replay" else if s.ended "finished" else "live"
		cost = s.agents.fold(0.0, |n, a| n + a.cost)
		stat = |value, what| H.span([], [H.b([], [H.text(value)]), H.text(what)])
		H.header([H.id("run")], [
			H.div([H.class("run-title")], [H.h1([], [H.text(s.title)]), H.span([H.class("pill run-${state}")], [H.text(state)])]),
			H.div([H.class("run-stats")], [
				stat(s.agents.len().to_str(), " agents"),
				stat(s.agents.count_if(|a| status_label(a.status) == "working").to_str(), " working"),
				stat(thousands(s.agents.fold(0, |n, a| n + a.tokens)), " tokens"),
				H.when(cost > 0.0, stat(dollars(cost), "")),
				stat(seconds(s.last_ms - s.start_ms), ""),
			]),
			H.when(!s.trace.is_empty(), H.div([H.class("trace")], [H.text(s.trace)])),
		])
	}

	render_agents : State -> H.Html
	render_agents = |s|
		H.main([H.id("agents")], if s.agents.is_empty() [H.p([H.class("empty")], [H.text("No agents yet.")])] else s.agents.map(|a| render_card(s, a)))

	render_card : State, AgentView -> H.Html
	render_card = |s, a| {
		id = a.id.to_str()
		H.section([H.class("card"), H.id("agent-${id}")], [
			render_head(a),
			H.ol([H.class("log"), H.id("agent-${id}-log")], a.entries.map_with_index(|e, i| render_entry(s, a, e, i))),
			render_controls(s, a),
		])
	}

	render_head : AgentView -> H.Html
	render_head = |a| {
		id = a.id.to_str()
		status = status_label(a.status)
		H.div([H.class("head"), H.id("agent-${id}-head")], [
			H.div([H.class("who")], [H.span([H.class("name")], [H.text("agent ${id}")]), H.span([H.class("pill st-${status}")], [H.text(status)])]),
			H.div([H.class("meta")], [
				H.span([H.title(a.cwd)], [H.text(if a.model.is_empty() "default model" else a.model)]),
				H.span([], [H.text("${a.tools.to_str()} tools")]),
				H.span([], [H.text("${thousands(a.tokens)} tok")]),
				H.when(a.cost > 0.0, H.span([], [H.text(dollars(a.cost))])),
			]),
		])
	}

	## Steering and aborting a working agent. The host reads the steer
	## signal by its name, `steer<id>`.
	render_controls : State, AgentView -> H.Html
	render_controls = |s, a| {
		id = a.id.to_str()
		ctl = H.id("agent-${id}-ctl")
		if s.live and a.status == Working {
			message = D.signal("steer${id}")
			steer = "${D.ref(message)}.trim() && ${D.post(["agents", id, "steer"])}"
			H.div([H.class("ctl"), ctl, D.init_text(message)], [
				H.input([D.bind(message), H.placeholder("Steer agent ${id}…"), D.on("keydown", "evt.key === 'Enter' && ${steer}")]),
				H.button([D.on_click(steer)], [H.text("Steer")]),
				H.button([H.class("danger"), D.on_click(D.post(["agents", id, "abort"]))], [H.text("Abort")]),
			])
		} else {
			H.div([H.class("ctl"), ctl], [])
		}
	}

	render_entry_at : State, AgentView, U64 -> H.Html
	render_entry_at = |s, a, i|
		match a.entries.get(i) {
			Ok(e) => render_entry(s, a, e, i)
			Err(OutOfBounds) => H.none
		}

	render_entry : State, AgentView, Entry, U64 -> H.Html
	render_entry = |s, a, e, i| {
		content =
			if e.class == "tool" {
				output =
					match e.output {
						Output(out, is_error) =>
							H.when(!out.is_empty(), H.details(H.attrs_when(is_error, [H.class("err")]), [H.summary([], [H.text("output")]), H.pre([], [H.text(out)])]))
						Pending => H.div([H.class("pending")], [H.text("running…")])
						NoOutput => H.none
					}
				H.many([H.code([H.class("args")], [H.text(e.body)]), output])
			} else if !e.html.is_empty() {
				# Markdown the host rendered.
				H.div([H.class("body md")], [H.raw(e.html)])
			} else {
				H.div([H.class("body")], [H.text(e.body)])
			}
		H.li([H.class("entry ${e.class}"), H.id("entry-${a.id.to_str()}-${i.to_str()}")], [
			H.div([H.class("line")], [H.span([H.class("label")], [H.text(e.label)]), H.span([H.class("at")], [H.text(seconds(e.t_ms - s.start_ms))])]),
			content,
		])
	}

	# ---- Formatting -------------------------------------------------------

	status_label : Status -> Str
	status_label = |status|
		match status {
			Idle => "idle"
			Working => "working"
			Done => "done"
			Failed => "failed"
			Exited => "exited"
			Closed => "closed"
		}

	## 1234 ms as "1.2s"; a minute or more as "2m05s".
	seconds : U64 -> Str
	seconds = |ms|
		if ms < 60_000 {
			"${(ms // 1000).to_str()}.${((ms % 1000) // 100).to_str()}s"
		} else {
			"${(ms // 60_000).to_str()}m${pad((ms // 1000) % 60, 2)}s"
		}

	## 1234567 as "1,234,567".
	thousands : U64 -> Str
	thousands = |n|
		if n < 1000 {
			n.to_str()
		} else {
			"${thousands(n // 1000)},${pad(n % 1000, 3)}"
		}

	## 0.01234 as "$0.0123".
	dollars : F64 -> Str
	dollars = |amount| {
		units = (amount * 10000.0 + 0.5).to_u64_wrap()
		Str.concat("$", "${(units // 10000).to_str()}.${pad(units % 10000, 4)}")
	}

	## A number with zeros in front, to `width` digits.
	pad : U64, U64 -> Str
	pad = |n, width| {
		digits = n.to_str()
		var $text = digits
		var $limit = 10
		var $w = 1
		while $w < width {
			if n < $limit {
				$text = Str.concat("0", $text)
			}
			$limit = $limit * 10
			$w = $w + 1
		}
		$text
	}
}

expect Ui.thousands(0) == "0"
expect Ui.thousands(1234567) == "1,234,567"
expect Ui.thousands(1000) == "1,000"
expect Ui.seconds(1234) == "1.2s"
expect Ui.seconds(125_000) == "2m05s"
expect Ui.dollars(0.01234) == "$0.0123"
expect Ui.toast("<b>no</b>", True) == "<div id=\"toast\" class=\"show err\">&lt;b&gt;no&lt;/b&gt;</div>"
# An agent's output and model are text, not markup; its reply's Markdown is HTML.
expect {
	ev = |kind, name, detail, html| { t_ms: 1000, agent: 1, kind, name, detail, html, is_error: False, tokens: 0, cost: 0.0 }
	s = Ui.fold(Ui.init(True), [ev("spawned", "/w", "<m>", ""), ev("prompted", "", "do <x>", ""), ev("reply", "", "", "<p>hi</p>")])
	page = Ui.page(s)
	page.contains("do &lt;x&gt;") and page.contains("&lt;m&gt;") and page.contains("<div class=\"body md\"><p>hi</p></div>") and page.contains("data-bind:steer1")
}
