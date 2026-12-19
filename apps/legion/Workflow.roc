## A workflow: the steps an item goes through and the moves between them,
## as a graph. Written in a strict subset of Graphviz's DOT language, so a
## workflow can be read, diffed, edited by hand and drawn by anything that
## draws DOT:
##
##     digraph build {
##       spec   [kind=specify];
##       checks [kind=write_checks];
##       spec -> checks [label=ready];
##       checks -> checks [label=invalid, max_visits=2, since=spec];
##       ...
##     }
##
## A node is a step: its `kind` is one of legion's step kinds (what it runs
## and the outcomes it can report), and its other attributes say how
## (`profile`, `role`, `review`, `result`, `baseline`, `label`). An edge says
## where an outcome leads (`label`), and when it may be taken:
##
## - `max_rounds=N`: only while the item's round is below N.
## - `max_visits=N`: only while the edge's target has been entered fewer
##   than N times since the item last entered the node `since` names (since
##   it was created when there is none, or it never did). Creating an item
##   enters its first node.
## - `not_asked=true`: only when a human did not ask for this step.
## - `new_round=true`: taking it starts a new round.
##
## Of the edges an outcome has, the first that may be taken is. Failing,
## retrying and rejecting a failed step need no edges: every working step
## has them. Other DOT (styling, `node [...]` defaults) is allowed and
## ignored; anything outside the subset is refused with its line.
Workflow := [].{

	Kind : [Specify, WriteChecks, Build, Verify, Judge, Chase, ListGoal, Pursue, Checkpoint, End]

	Attr : { key : Str, value : Str }

	Node : { name : Str, kind : Kind, attrs : List(Attr) }

	Edge : {
		from : Str,
		to : Str,
		outcome : Str,
		max_rounds : U64,
		max_visits : U64,
		since : Str,
		not_asked : Bool,
		new_round : Bool,
		## All of the edge's attributes as written, these included.
		attrs : List(Attr),
	}

	## A workflow as legion uses it: its name, the version the journal gave
	## it (0 for a built-in one never redefined), what it says it is for, its
	## steps (the first is where items start) and moves, and the DOT it was
	## read from.
	Def : { name : Str, version : U64, label : Str, graph : List(Attr), nodes : List(Node), edges : List(Edge), dot : Str }

	# ---- step kinds ---------------------------------------------------------

	kinds : List(Kind)
	kinds = [Specify, WriteChecks, Build, Verify, Judge, Chase, ListGoal, Pursue, Checkpoint, End]

	kind_name : Kind -> Str
	kind_name = |k|
		match k {
			Specify => "specify"
			WriteChecks => "write_checks"
			Build => "build"
			Verify => "verify"
			Judge => "judge"
			Chase => "chase"
			ListGoal => "checklist"
			Pursue => "pursue"
			Checkpoint => "checkpoint"
			End => "end"
		}

	## What a step of each kind can report; a checkpoint's are the choices a
	## human can make there.
	outcomes : Kind -> List(Str)
	outcomes = |k|
		match k {
			Specify => ["ready", "invalid"]
			WriteChecks => ["ready", "invalid"]
			Build => ["built"]
			Verify => ["passed", "failed", "checks_defective"]
			Judge => ["passed", "failed"]
			# One attempt at a benchmark (the first round: its baseline), or the
			# budget is spent.
			Chase => ["continue", "done"]
			# The goal's checklist, drafted.
			ListGoal => ["ready"]
			# One attempt at a goal, judged; or it is met, stuck, or out of
			# budget.
			Pursue => ["continue", "done"]
			Checkpoint => ["approve", "revise", "reject", "review"]
			End => []
		}

	## Whether legion does work at a step of this kind (so it can fail).
	working : Kind -> Bool
	working = |k| k != Checkpoint and k != End

	# ---- reading a workflow -------------------------------------------------

	node : Def, Str -> Try(Node, [NotFound])
	node = |def, name| def.nodes.find_first(|n| n.name == name)

	## An attribute's value, or "".
	attr : List(Attr), Str -> Str
	attr = |attrs, key|
		match attrs.find_first(|a| a.key == key) {
			Ok(a) => a.value
			Err(_) => ""
		}

	## The node's name for people: its `label`, or its name.
	title : Node -> Str
	title = |n| {
		label = attr(n.attrs, "label")
		if label != "" label else n.name.replace_each("_", " ")
	}

	## An end node's result: "accepted" or "rejected".
	result : Node -> Str
	result = |n| attr(n.attrs, "result")

	start : Def -> Str
	start = |def|
		match def.nodes.first() {
			Ok(n) => n.name
			Err(_) => ""
		}

	## The end a failed item that is rejected goes to.
	rejected : Def -> Str
	rejected = |def|
		match def.nodes.find_first(|n| n.kind == End and result(n) == "rejected") {
			Ok(n) => n.name
			Err(_) => ""
		}

	# ---- parsing ------------------------------------------------------------

	Token : [Id(Str), Arrow, Open, Close, OpenAttrs, CloseAttrs, Equals, Comma, Semi, Eof]

	Lexed : { token : Token, line : U64 }

	## Read a workflow from DOT, and check it.
	parse : Str -> Try(Def, [BadWorkflow(Str)])
	parse = |text| {
		toks = lex(text)?
		fail = |k, msg| Err(BadWorkflow("line ${line_at(toks, k).to_str()}: ${msg}"))
		var $i = 0
		match tok(toks, 0) {
			Id("digraph") => {}
			_ => return fail(0, "a workflow is a digraph: digraph NAME { ... }")
		}
		$i = 1
		name =
			match tok(toks, 1) {
				Id(s) => {
					$i = 2
					s
				}
				_ => ""
			}
		if tok(toks, $i) != Open {
			return fail($i, "expected {")
		}
		$i = $i + 1
		var $graph = []
		var $nodes = []
		var $edges = []
		var $closed = False
		while !$closed {
			match tok(toks, $i) {
				Close => {
					$closed = True
					$i = $i + 1
				}
				Semi => { $i = $i + 1 }
				Id(a) =>
					match tok(toks, $i + 1) {
						Arrow => {
							b =
								match tok(toks, $i + 2) {
									Id(s) => s
									_ => return fail($i + 2, "an edge needs a node to go to")
								}
							got = attr_lists(toks, $i + 3)?
							if tok(toks, got.next) == Arrow {
								return fail(got.next, "one edge per statement (a -> b, not a -> b -> c)")
							}
							$edges = $edges.append({ from: a, to: b, attrs: got.attrs, line: line_at(toks, $i) })
							$i = got.next
						}
						Equals =>
							match tok(toks, $i + 2) {
								Id(v) => {
									$graph = $graph.append({ key: a, value: v })
									$i = $i + 3
								}
								_ => return fail($i + 2, "expected a value after =")
							}
						_ => {
							got = attr_lists(toks, $i + 1)?
							if a == "graph" {
								$graph = $graph.concat(got.attrs)
							} else if a == "node" or a == "edge" {
								# Defaults for drawing; legion's attributes go on each
								# node and edge.
								{}
							} else {
								$nodes = $nodes.append({ name: a, attrs: got.attrs, line: line_at(toks, $i) })
							}
							$i = got.next
						}
					}
				Eof => return fail($i, "missing }")
				_ => return fail($i, "expected a node or an edge")
			}
		}
		if tok(toks, $i) != Eof {
			return fail($i, "nothing may follow the closing }")
		}
		made = make(name, $graph, $nodes, $edges)?
		check({ ..made, dot: text })
	}

	make : Str, List(Attr), List({ name : Str, attrs : List(Attr), line : U64 }), List({ from : Str, to : Str, attrs : List(Attr), line : U64 }) -> Try(Def, [BadWorkflow(Str)])
	make = |name, graph, raw_nodes, raw_edges| {
		var $nodes = []
		for n in raw_nodes {
			at = "line ${n.line.to_str()}: "
			if !is_name(n.name) {
				return Err(BadWorkflow("${at}a node's name is letters, digits and _ (${n.name})"))
			}
			if $nodes.any(|m| m.name == n.name) {
				return Err(BadWorkflow("${at}node ${n.name} is declared twice"))
			}
			kind =
				match kinds.find_first(|k| kind_name(k) == attr(n.attrs, "kind")) {
					Ok(k) => k
					Err(_) => return Err(BadWorkflow("${at}node ${n.name} needs a kind: one of ${Str.join_with(kinds.map(kind_name), ", ")}"))
				}
			$nodes = $nodes.append({ name: n.name, kind, attrs: n.attrs })
		}
		var $edges = []
		for e in raw_edges {
			at = "line ${e.line.to_str()}: "
			num = |key|
				match attr(e.attrs, key) {
					"" => Ok(0)
					v =>
						match U64.from_str(v) {
							Ok(x) => Ok(x)
							Err(_) => Err(BadWorkflow("${at}${key} is a whole number, not ${v}"))
						}
				}
			flag = |key|
				match attr(e.attrs, key) {
					"" => Ok(False)
					"false" => Ok(False)
					"true" => Ok(True)
					v => Err(BadWorkflow("${at}${key} is true or false, not ${v}"))
				}
			$edges = $edges.append({
				from: e.from,
				to: e.to,
				outcome: attr(e.attrs, "label"),
				max_rounds: num("max_rounds")?,
				max_visits: num("max_visits")?,
				since: attr(e.attrs, "since"),
				not_asked: flag("not_asked")?,
				new_round: flag("new_round")?,
				attrs: e.attrs,
			})
		}
		Ok({ name, version: 0, label: attr(graph, "label"), graph, nodes: $nodes, edges: $edges, dot: "" })
	}

	## Every problem with a workflow legion would run, or the workflow.
	check : Def -> Try(Def, [BadWorkflow(Str)])
	check = |def| {
		var $problems = []
		if !is_name(def.name) {
			$problems = $problems.append("the workflow needs a name: digraph NAME { ... }")
		}
		match def.nodes.first() {
			Ok(n) if working(n.kind) => {}
			Ok(n) => { $problems = $problems.append("items start at the first node, so it must be a working step, not ${n.name}") }
			Err(_) => { $problems = $problems.append("a workflow needs steps") }
		}
		names = def.nodes.map(|n| n.name)
		for e in def.edges {
			where_ = "${e.from} -> ${e.to}"
			match (node(def, e.from), names.contains(e.to)) {
				(Ok(from), True) => {
					if e.outcome == "" {
						$problems = $problems.append("${where_} needs a label: the outcome it is for")
					} else if !outcomes(from.kind).contains(e.outcome) {
						$problems = $problems.append("${where_}: a ${kind_name(from.kind)} step has no outcome ${e.outcome} (it has ${Str.join_with(outcomes(from.kind), ", ")})")
					}
					if e.since != "" and !names.contains(e.since) {
						$problems = $problems.append("${where_}: since=${e.since} is not a node")
					}
				}
				(Err(_), _) => { $problems = $problems.append("${where_}: there is no node ${e.from}") }
				(_, False) => { $problems = $problems.append("${where_}: there is no node ${e.to}") }
			}
		}
		for n in def.nodes {
			from_here = def.edges.keep_if(|e| e.from == n.name)
			match n.kind {
				End => {
					if result(n) != "accepted" and result(n) != "rejected" {
						$problems = $problems.append("end node ${n.name} needs result=accepted or result=rejected")
					}
					if !from_here.is_empty() {
						$problems = $problems.append("nothing leaves end node ${n.name}")
					}
				}
				Checkpoint => {
					if from_here.is_empty() {
						$problems = $problems.append("checkpoint ${n.name} offers no choices")
					}
					review = attr(n.attrs, "review")
					if review != "" and review != "spec" and review != "checklist" and review != "result" {
						$problems = $problems.append("checkpoint ${n.name}: review is spec, checklist or result, not ${review}")
					}
				}
				_ =>
					for o in outcomes(n.kind) {
						if !from_here.any(|e| e.outcome == o) {
							$problems = $problems.append("${n.name} has no edge for its outcome ${o}")
						}
					}
			}
		}
		if !def.nodes.any(|n| n.kind == End and result(n) == "accepted") {
			$problems = $problems.append("a workflow needs an end node with result=accepted")
		}
		if rejected(def) == "" {
			$problems = $problems.append("a workflow needs an end node with result=rejected (where a failed item goes when a human gives up)")
		}
		# Only a human accepts work: legion commits it then.
		for e in def.edges {
			match (node(def, e.from), node(def, e.to)) {
				(Ok(from), Ok(to)) if to.kind == End and result(to) == "accepted" =>
					if from.kind != Checkpoint or e.outcome != "approve" {
						$problems = $problems.append("${e.from} -> ${e.to}: only a checkpoint's approve may accept work")
					}
				_ => {}
			}
		}
		# Every step can be reached, and every step can reach an end.
		reached = reach(def, [start(def)], |name| def.edges.keep_if(|e| e.from == name).map(|e| e.to))
		ends = def.nodes.keep_if(|n| n.kind == End).map(|n| n.name)
		finishing = reach(def, ends, |name| def.edges.keep_if(|e| e.to == name).map(|e| e.from))
		for n in def.nodes {
			if !reached.contains(n.name) {
				$problems = $problems.append("no path from ${start(def)} reaches ${n.name}")
			} else if !finishing.contains(n.name) {
				$problems = $problems.append("no path from ${n.name} reaches an end")
			}
		}
		if $problems.is_empty() Ok(def) else Err(BadWorkflow(Str.join_with($problems, "; ")))
	}

	## Every node reachable from `from` by `next`.
	reach : Def, List(Str), (Str -> List(Str)) -> List(Str)
	reach = |def, from, next| {
		var $seen = from.keep_if(|name| node(def, name).is_ok())
		var $todo = $seen
		while !$todo.is_empty() {
			var $more = []
			for name in $todo {
				for m in next(name) {
					if !$seen.contains(m) and !$more.contains(m) {
						$more = $more.append(m)
					}
				}
			}
			$seen = $seen.concat($more)
			$todo = $more
		}
		$seen
	}

	is_name : Str -> Bool
	is_name = |s| s != "" and s.to_utf8().all(|b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_')

	# ---- writing a workflow ---------------------------------------------------

	## Set a node's attribute ("" removes it), and write the DOT again.
	set_attr : Def, Str, Str, Str -> Def
	set_attr = |def, name, key, value| {
		change = |attrs| {
			rest = attrs.keep_if(|a| a.key != key)
			if value == "" rest else if attrs.any(|a| a.key == key) attrs.map(|a| if a.key == key { key, value } else a) else rest.append({ key, value })
		}
		nodes = def.nodes.map(|n| if n.name == name { ..n, attrs: change(n.attrs) } else n)
		changed = { ..def, nodes }
		{ ..changed, dot: to_dot(changed) }
	}

	## The workflow as DOT, laid out like the built-in ones. Comments and
	## the layout of the DOT it was read from are not kept.
	to_dot : Def -> Str
	to_dot = |def| {
		widest = def.nodes.map(|n| n.name.count_utf8_bytes()).fold(0, |m, w| if w > m w else m)
		pad = |s, w| Str.concat(s, Str.repeat(" ", w - s.count_utf8_bytes()))
		list = |attrs| if attrs.is_empty() "" else " [${Str.join_with(attrs.map(|a| "${a.key}=${dot_value(a.value)}"), ", ")}]"
		graph = def.graph.map(|a| "  ${a.key}=${dot_value(a.value)};\n")
		node_lines = def.nodes.map(|n| {
			kind = { key: "kind", value: kind_name(n.kind) }
			"  ${pad(n.name, widest)}${list([kind].concat(n.attrs.keep_if(|a| a.key != "kind")))};\n"
		})
		var $edge_lines = []
		var $last = ""
		for e in def.edges {
			if e.from != $last and $last != "" {
				$edge_lines = $edge_lines.append("\n")
			}
			$last = e.from
			$edge_lines = $edge_lines.append("  ${e.from} -> ${e.to}${list(e.attrs)};\n")
		}
		parts = [
			"digraph ${def.name} {\n",
			Str.join_with(graph, ""),
			if graph.is_empty() "" else "\n",
			Str.join_with(node_lines, ""),
			"\n",
			Str.join_with($edge_lines, ""),
			"}\n",
		]
		Str.join_with(parts, "")
	}

	## A value as DOT writes it: bare when it is a word, else quoted.
	## The workflow as DOT to be drawn by Graphviz (in the browser), not
	## read back: each step a rounded box with its title and, smaller,
	## `note` of it under it; each move labelled with its outcome and its
	## limits. Nodes and moves have a `class` for the page's CSS: `step`,
	## `checkpoint`, `accepted` or `rejected`; `move`, and `limited` for
	## moves with limits.
	graphviz : Def, (Node -> Str) -> Str
	graphviz = |def, note| {
		html = |t| t.replace_each("&", "&amp;").replace_each("<", "&lt;").replace_each(">", "&gt;")
		node_lines = def.nodes.map(|n| {
			under = note(n).split_on("\n").keep_if(|l| l != "").map(|l| "<br/><font point-size=\"10\">${html(l)}</font>")
			label = "<<b>${html(title(n))}</b>${Str.join_with(under, "")}>"
			class =
				match n.kind {
					Checkpoint => "checkpoint"
					End => result(n)
					_ => "step"
				}
			"  ${n.name} [label=${label}, class=${class}];\n"
		})
		edge_lines = def.edges.map(|e| {
			limits = [
				if e.max_rounds > 0 "round < ${e.max_rounds.to_str()}" else "",
				if e.max_visits > 0 "≤ ${e.max_visits.to_str()}×" else "",
				if e.not_asked "not asked" else "",
			].keep_if(|c| c != "")
			label = if limits.is_empty() e.outcome else "${e.outcome} (${Str.join_with(limits, ", ")})"
			class = if limits.is_empty() "move" else "move limited"
			"  ${e.from} -> ${e.to} [label=${dot_value(" ${label} ")}, class=${dot_value(class)}];\n"
		})
		head =
			\\  graph [bgcolor=transparent, fontname="system-ui", nodesep=0.35, ranksep=0.4, pad=0.15];
			\\  node [shape=box, style="rounded,filled", fontname="system-ui", fontsize=12, margin="0.14,0.05", height=0.3, penwidth=1.5];
			\\  edge [fontname="system-ui", fontsize=10, arrowsize=0.6];
			\\
		Str.join_with(["digraph ${def.name} {\n", head, Str.join_with(node_lines, ""), Str.join_with(edge_lines, ""), "}\n"], "")
	}

	dot_value : Str -> Str
	dot_value = |v|
		if v != "" and v.to_utf8().all(word_byte) {
			v
		} else {
			"\"${v.replace_each("\\", "\\\\").replace_each("\"", "\\\"").replace_each("\n", "\\n")}\""
		}

	# ---- the DOT subset's tokens ---------------------------------------------

	tok : List(Lexed), U64 -> Token
	tok = |toks, k|
		match toks.get(k) {
			Ok(t) => t.token
			Err(_) => Eof
		}

	line_at : List(Lexed), U64 -> U64
	line_at = |toks, k|
		match toks.get(k) {
			Ok(t) => t.line
			Err(_) =>
				match toks.last() {
					Ok(t) => t.line
					Err(_) => 1
				}
		}

	## Attribute lists from `start` on: `[a=b, c="d"][e=f]`.
	attr_lists : List(Lexed), U64 -> Try({ attrs : List(Attr), next : U64 }, [BadWorkflow(Str)])
	attr_lists = |toks, start_at| {
		var $i = start_at
		var $out = []
		while tok(toks, $i) == OpenAttrs {
			$i = $i + 1
			var $inside = True
			while $inside {
				match tok(toks, $i) {
					CloseAttrs => {
						$inside = False
						$i = $i + 1
					}
					Comma => { $i = $i + 1 }
					Semi => { $i = $i + 1 }
					Id(k) =>
						match (tok(toks, $i + 1), tok(toks, $i + 2)) {
							(Equals, Id(v)) => {
								$out = $out.append({ key: k, value: v })
								$i = $i + 3
							}
							_ => return Err(BadWorkflow("line ${line_at(toks, $i).to_str()}: expected ${k}=value"))
						}
					_ => return Err(BadWorkflow("line ${line_at(toks, $i).to_str()}: expected an attribute or ]"))
				}
			}
		}
		Ok({ attrs: $out, next: $i })
	}

	lex : Str -> Try(List(Lexed), [BadWorkflow(Str)])
	lex = |text| {
		bytes = text.to_utf8()
		n = bytes.len()
		at = |k| bytes.get(k) ?? 0
		var $out = []
		var $i = 0
		var $line = 1
		while $i < n {
			b = at($i)
			if b == '\n' {
				$line = $line + 1
				$i = $i + 1
			} else if b == ' ' or b == '\t' or b == '\r' {
				$i = $i + 1
			} else if b == '#' or (b == '/' and at($i + 1) == '/') {
				while $i < n and at($i) != '\n' {
					$i = $i + 1
				}
			} else if b == '/' and at($i + 1) == '*' {
				$i = $i + 2
				while $i < n and !(at($i) == '*' and at($i + 1) == '/') {
					if at($i) == '\n' {
						$line = $line + 1
					}
					$i = $i + 1
				}
				$i = $i + 2
			} else if b == '-' and at($i + 1) == '>' {
				$out = $out.append({ token: Arrow, line: $line })
				$i = $i + 2
			} else if b == '"' {
				first_line = $line
				var $s = []
				var $closed = False
				$i = $i + 1
				while $i < n and !$closed {
					c = at($i)
					if c == '\\' {
						d = at($i + 1)
						$s = $s.append(if d == 'n' '\n' else d)
						$i = $i + 2
					} else if c == '"' {
						$closed = True
						$i = $i + 1
					} else {
						if c == '\n' {
							$line = $line + 1
						}
						$s = $s.append(c)
						$i = $i + 1
					}
				}
				if !$closed {
					return Err(BadWorkflow("line ${first_line.to_str()}: a quoted string is not closed"))
				}
				$out = $out.append({ token: Id(Str.from_utf8($s) ?? ""), line: first_line })
			} else if word_byte(b) {
				var $s = []
				while $i < n and word_byte(at($i)) {
					$s = $s.append(at($i))
					$i = $i + 1
				}
				$out = $out.append({ token: Id(Str.from_utf8($s) ?? ""), line: $line })
			} else {
				token =
					if b == '{' {
						Open
					} else if b == '}' {
						Close
					} else if b == '[' {
						OpenAttrs
					} else if b == ']' {
						CloseAttrs
					} else if b == '=' {
						Equals
					} else if b == ',' {
						Comma
					} else if b == ';' {
						Semi
					} else {
						return Err(BadWorkflow("line ${$line.to_str()}: unexpected ${Str.from_utf8([b]) ?? "byte"}; quote values with other characters"))
					}
				$out = $out.append({ token, line: $line })
				$i = $i + 1
			}
		}
		Ok($out)
	}

	word_byte : U8 -> Bool
	word_byte = |b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_' or b == '.'

	# ---- built-in workflows -------------------------------------------------

	## legion's pipeline: a spec and its checks, which a human approves; then
	## build rounds until the checks and the verifier pass, a final review,
	## and the human again.
	build : Def
	build = builtin(build_dot)

	build_dot : Str
	build_dot =
		\\digraph build {
		\\  label="Spec, checks, build rounds, verify, final review";
		\\
		\\  spec          [kind=specify];
		\\  checks        [kind=write_checks];
		\\  spec_review   [kind=checkpoint, review=spec, label="spec review"];
		\\  build         [kind=build];
		\\  verify        [kind=verify];
		\\  review        [kind=judge, role=reviewer, label="final review"];
		\\  result_review [kind=checkpoint, review=result, label="result review"];
		\\  accepted      [kind=end, result=accepted];
		\\  rejected      [kind=end, result=rejected];
		\\
		\\  spec -> checks [label=ready];
		\\  spec -> spec   [label=invalid, max_visits=2, since=spec_review];
		\\
		\\  checks -> spec_review [label=ready];
		\\  checks -> checks      [label=invalid, max_visits=2, since=spec];
		\\  checks -> spec_review [label=invalid];
		\\
		\\  spec_review -> build    [label=approve, new_round=true];
		\\  spec_review -> spec     [label=revise];
		\\  spec_review -> rejected [label=reject];
		\\
		\\  build -> verify [label=built];
		\\
		\\  verify -> review        [label=passed];
		\\  verify -> build         [label=failed, max_rounds=3, new_round=true];
		\\  verify -> result_review [label=failed];
		\\  verify -> checks        [label=checks_defective, max_visits=2, since=spec];
		\\  verify -> result_review [label=checks_defective];
		\\
		\\  review -> result_review [label=passed];
		\\  review -> build         [label=failed, max_rounds=3, not_asked=true, new_round=true];
		\\  review -> result_review [label=failed];
		\\
		\\  result_review -> accepted [label=approve];
		\\  result_review -> build    [label=revise, new_round=true];
		\\  result_review -> rejected [label=reject];
		\\  result_review -> review   [label=review];
		\\}

	## Chasing a benchmark (`Bench`): a baseline, then attempt after attempt,
	## each kept only if the gate passes, the benchmark's files are untouched
	## and the number improves, until the budget is spent; then the human.
	chase : Def
	chase = builtin(chase_dot)

	chase_dot : Str
	chase_dot =
		\\digraph chase {
		\\  label="Chase a benchmark: try, measure, keep or undo, until the budget is spent";
		\\
		\\  chase         [kind=chase];
		\\  result_review [kind=checkpoint, review=result, label="result review"];
		\\  accepted      [kind=end, result=accepted];
		\\  rejected      [kind=end, result=rejected];
		\\
		\\  chase -> chase         [label=continue, new_round=true];
		\\  chase -> result_review [label=done];
		\\
		\\  result_review -> accepted [label=approve];
		\\  result_review -> chase    [label=revise, new_round=true];
		\\  result_review -> rejected [label=reject];
		\\}

	## Pursuing a goal no benchmark measures: a checklist a human approves,
	## then attempt after attempt, each judged against it by an agent that
	## had no part in the work, until every item is met.
	goal : Def
	goal = builtin(goal_dot)

	goal_dot : Str
	goal_dot =
		\\digraph goal {
		\\  label="Pursue a goal: attempt, judge against the checklist, until it is met";
		\\
		\\  checklist        [kind=checklist, profile=judge];
		\\  checklist_review [kind=checkpoint, review=checklist, label="checklist review"];
		\\  pursue           [kind=pursue];
		\\  result_review    [kind=checkpoint, review=result, label="result review"];
		\\  accepted         [kind=end, result=accepted];
		\\  rejected         [kind=end, result=rejected];
		\\
		\\  checklist -> checklist_review [label=ready];
		\\
		\\  checklist_review -> pursue    [label=approve, new_round=true];
		\\  checklist_review -> checklist [label=revise];
		\\  checklist_review -> rejected  [label=reject];
		\\
		\\  pursue -> pursue        [label=continue, new_round=true];
		\\  pursue -> result_review [label=done];
		\\
		\\  result_review -> accepted [label=approve];
		\\  result_review -> pursue   [label=revise, new_round=true];
		\\  result_review -> rejected [label=reject];
		\\}

	## The built-in workflows, by name.
	builtins : List(Def)
	builtins = [build, chase, goal]

	builtin : Str -> Def
	builtin = |dot|
		match parse(dot) {
			Ok(def) => def
			# The tests below keep the built-in workflows valid.
			Err(_) => { name: "broken", version: 0, label: "", graph: [], nodes: [], edges: [], dot }
		}
}

expect Workflow.parse(Workflow.build_dot).is_ok()
expect Workflow.parse(Workflow.chase_dot).is_ok() and Workflow.check(Workflow.chase).is_ok() and Workflow.chase.name == "chase"
expect Workflow.parse(Workflow.goal_dot).is_ok() and Workflow.goal.name == "goal"
expect Workflow.build.name == "build" and Workflow.start(Workflow.build) == "spec" and Workflow.build.edges.len() == 21

# Attributes are read, quoted or not.
expect {
	got = Workflow.parse(Workflow.build_dot).map_ok(|d| d.edges.keep_if(|e| e.from == "checks" and e.to == "checks"))
	got == Ok([{ from: "checks", to: "checks", outcome: "invalid", max_rounds: 0, max_visits: 2, since: "spec", not_asked: False, new_round: False, attrs: [{ key: "label", value: "invalid" }, { key: "max_visits", value: "2" }, { key: "since", value: "spec" }] }])
}

# Problems are found and said.
expect {
	dot =
		\\digraph w {
		\\  a [kind=build];
		\\  b [kind=checkpoint];
		\\  done [kind=end, result=accepted];
		\\  a -> done [label=built];
		\\  b -> done [label=approve];
		\\}
	match Workflow.parse(dot) {
		Err(BadWorkflow(msg)) =>
			msg.contains("a -> done: only a checkpoint's approve may accept work")
			and msg.contains("needs an end node with result=rejected")
			and msg.contains("no path from a reaches b")
		Ok(_) => False
	}
}
expect Workflow.parse("digraph w {\n a [kind=nope];\n}") == Err(BadWorkflow("line 2: node a needs a kind: one of specify, write_checks, build, verify, judge, chase, checklist, pursue, checkpoint, end"))
expect Workflow.parse("digraph w {\n a -> b -> c;\n}") == Err(BadWorkflow("line 2: one edge per statement (a -> b, not a -> b -> c)"))
expect Workflow.parse("digraph w {\n a [kind=\"specify\nx];\n}") == Err(BadWorkflow("line 2: a quoted string is not closed"))

# DOT written out reads back as the same workflow.
expect {
	same = |a, b| a.name == b.name and a.label == b.label and a.nodes == b.nodes and a.edges == b.edges
	match Workflow.parse(Workflow.to_dot(Workflow.build)) {
		Ok(back) => same(back, Workflow.build)
		Err(_) => False
	}
}

# Setting a node's attribute changes it, and only it.
expect {
	set = Workflow.set_attr(Workflow.build, "build", "profile", "deep \"one\"")
	cleared = Workflow.set_attr(set, "build", "profile", "")
	match Workflow.parse(set.dot) {
		Ok(back) =>
			match Workflow.node(back, "build") {
				Ok(n) => Workflow.attr(n.attrs, "profile") == "deep \"one\"" and cleared.nodes == Workflow.build.nodes and set.dot.contains("profile=\"deep \\\"one\\\"\"")
				Err(_) => False
			}
		Err(_) => False
	}
}

# The drawing is DOT of its own, with every step and move, classed.
expect {
	dot = Workflow.graphviz(Workflow.build, |n| if n.name == "build" "deep & <wide>" else "")
	dot.contains("  build [label=<<b>build</b><br/><font point-size=\"10\">deep &amp; &lt;wide&gt;</font>>, class=step];")
	and dot.contains("  spec_review [label=<<b>spec review</b>>, class=checkpoint];")
	and dot.contains("  accepted [label=<<b>accepted</b>>, class=accepted];")
	and dot.contains("  verify -> build [label=\" failed (round < 3) \", class=\"move limited\"];")
	and Str.split_on(dot, " -> ").len() == 22
}
