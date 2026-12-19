import pf.JsonValue
import Workflow

## Agent profiles: which model an agent runs on, and with what harness
## settings (thinking, budgets, network). They are configuration, in
## `.legion/profiles.json`, not history: changing one changes the agents
## legion starts from then on. What a run actually used is in the journal
## (each run's model and spend).
##
## A workflow's node names its profile (`profile=NAME`), or one per role
## (`scout_profile=NAME` overrides it for the scout); a role at a node that
## names none uses the profile named after it (legion's agents: `scout`,
## `spec`, `checker`, `builder`, `verifier`, `reviewer`), and any other role
## uses `default`. What a profile leaves empty, `default` gives. What a role
## may do (its tools, a read-only workspace)
## stays with the role: a profile cannot make the verifier write.
Profiles := [].{

	## Empty text and zero mean "the default": the `default` profile's, and
	## where that is empty too, legion's `--model` (then malachi's), the
	## role's thinking level, a 30-minute timeout, malachi's limits, no cost
	## cap. `network` is each profile's own.
	Profile : {
		name : Str,
		note : Str,
		model : Str,
		thinking : Str,
		timeout_s : U64,
		max_turns : U64,
		max_tool_calls : U64,
		max_cost : F64,
		network : Bool,
	}

	blank : Str -> Profile
	blank = |name| { name, note: "", model: "", thinking: "", timeout_s: 0, max_turns: 0, max_tool_calls: 0, max_cost: 0.0, network: False }

	## What there is when the file has none, and what a file always gets:
	## `default`, which changes nothing, and legion's agents with legion's
	## thinking levels and cost caps. Their models are empty (`default`'s).
	builtin : List(Profile)
	builtin = [{ ..blank("default"), note: "What every other profile leaves empty, and the profile of roles with none of their own." }].concat(agents)

	agents : List(Profile)
	agents = [
		{ ..blank("scout"), note: "Explores the repository and briefs the spec agent.", thinking: "low", max_cost: 0.5 },
		{ ..blank("spec"), note: "Turns the request into SPEC.md with testable acceptance criteria.", thinking: "medium", max_cost: 1.5 },
		{ ..blank("checker"), note: "Turns the acceptance criteria into failing tests.", thinking: "medium", max_cost: 0.75 },
		{ ..blank("builder"), note: "Implements the spec until the checks pass.", thinking: "medium", max_cost: 1.0 },
		{ ..blank("verifier"), note: "Judges the builder's diff against the spec with fresh eyes.", thinking: "medium", max_cost: 0.5 },
		{ ..blank("reviewer"), note: "A last look: does the work meet the original request?", thinking: "medium", max_cost: 0.4 },
		{ ..blank("judge"), note: "Writes a goal's checklist and judges each attempt at it. Best on another provider's model than the worker's.", thinking: "medium" },
	]

	## A model as malachi names it: "provider/model" (a model may have
	## slashes of its own: "openrouter/x/y").
	is_model_ref : Str -> Bool
	is_model_ref = |s|
		match Str.split_first(s.trim(), "/") {
			Ok({ before, after }) => before != "" and after != "" and !before.contains(" ")
			Err(_) => False
		}

	## Built in: kept, though they can be changed.
	is_builtin : Str -> Bool
	is_builtin = |name| builtin.any(|p| p.name == name)

	thinking_levels : List(Str)
	thinking_levels = ["", "off", "low", "medium", "high"]

	# ---- choosing -------------------------------------------------------------

	## The name of the profile a role's agent at a node uses.
	name_for : Workflow.Node, Str -> Str
	name_for = |node, role| {
		own = Workflow.attr(node.attrs, "${role}_profile")
		shared = Workflow.attr(node.attrs, "profile")
		if own != "" own else if shared != "" shared else role_default(role)
	}

	## The profile a role uses where its step names none.
	role_default : Str -> Str
	role_default = |role| if agents.any(|p| p.name == role) role else "default"

	## The profile a role's agent at a node uses, with what it leaves empty
	## filled from `default`.
	for_role : List(Profile), Workflow.Node, Str -> Try(Profile, [NoProfile(Str)])
	for_role = |profiles, node, role| {
		find = |name|
			match profiles.find_first(|p| p.name == name) {
				Ok(p) => Ok(p)
				Err(_) => builtin.find_first(|p| p.name == name).map_err(|_| NoProfile(name))
			}
		p = find(name_for(node, role))?
		d = find("default") ?? blank("default")
		Ok(inherit(p, d))
	}

	## `p`, with its empty fields from `d`.
	inherit : Profile, Profile -> Profile
	inherit = |p, d| {
		..p,
		model: if p.model != "" p.model else d.model,
		thinking: if p.thinking != "" p.thinking else d.thinking,
		timeout_s: if p.timeout_s > 0 p.timeout_s else d.timeout_s,
		max_turns: if p.max_turns > 0 p.max_turns else d.max_turns,
		max_tool_calls: if p.max_tool_calls > 0 p.max_tool_calls else d.max_tool_calls,
		max_cost: if p.max_cost > 0.0 p.max_cost else d.max_cost,
	}

	## The agents a step of this kind starts, by role.
	roles_at : Workflow.Node -> List(Str)
	roles_at = |n|
		match n.kind {
			Specify => ["scout", "spec"]
			WriteChecks => ["checker"]
			Build => ["builder"]
			Verify => ["verifier"]
			Chase => ["chaser"]
			ListGoal => ["drafter"]
			Pursue => ["worker", "judge"]
			Judge => {
				role = Workflow.attr(n.attrs, "role")
				[if role == "" "reviewer" else role]
			}
			_ => []
		}

	## Every step of every workflow where an agent runs on a profile, as
	## (workflow, node title). (`default` also fills in for all the others.)
	used_in : List(Workflow.Def), Str -> List({ workflow : Str, node : Str, title : Str })
	used_in = |defs, name| {
		var $out = []
		for def in defs {
			for n in def.nodes {
				if Workflow.working(n.kind) and roles_at(n).any(|role| name_for(n, role) == name) {
					$out = $out.append({ workflow: def.name, node: n.name, title: Workflow.title(n) })
				}
			}
		}
		$out
	}

	# ---- checking -------------------------------------------------------------

	is_name : Str -> Bool
	is_name = |s| s != "" and s.count_utf8_bytes() <= 40 and s.to_utf8().all(|b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_' or b == '-')

	## A profile fit to save, or what is wrong with it.
	check : Profile -> Try(Profile, [BadProfile(Str)])
	check = |p|
		if !is_name(p.name) {
			Err(BadProfile("a profile's name is letters, digits, - and _ (at most 40)"))
		} else if !thinking_levels.contains(p.thinking) {
			Err(BadProfile("thinking is off, low, medium or high (or empty, for the role's)"))
		} else if p.model.trim().ends_with("/") {
			Err(BadProfile("pick a model from ${p.model.trim().drop_suffix("/")}, or no provider"))
		} else if p.max_cost < 0.0 {
			Err(BadProfile("the cost cap cannot be negative"))
		} else {
			Ok({ ..p, model: p.model.trim(), note: p.note.trim() })
		}

	## Save a profile: replace the one with its name, or add it.
	put : List(Profile), Profile -> List(Profile)
	put = |profiles, p|
		if profiles.any(|q| q.name == p.name) {
			profiles.map(|q| if q.name == p.name p else q)
		} else {
			profiles.append(p)
		}

	# ---- the file -------------------------------------------------------------

	## Read `profiles.json`. Missing built-in profiles are added: `default`
	## first, legion's agents last.
	decode : Str -> Try(List(Profile), [BadProfiles(Str)])
	decode = |text| {
		doc =
			match JsonValue.parse(text) {
				Ok(v) => v
				Err(BadJson(why)) => return Err(BadProfiles("profiles.json is not JSON: ${why}"))
			}
		var $out = []
		for j in doc.field("profiles").items() {
			num = |key| {
				t = number_text(j.field(key))
				if t == "" Ok(0) else U64.from_str(t).map_err(|_| BadProfiles("${key} is a whole number"))
			}
			cost = {
				t = number_text(j.field("max_cost"))
				if t == "" Ok(0.0) else F64.from_str(t).map_err(|_| BadProfiles("max_cost is a number"))
			}
			p = {
				name: j.text_of("name"),
				note: j.text_of("note"),
				model: j.text_of("model"),
				thinking: j.text_of("thinking"),
				timeout_s: num("timeout_s")?,
				max_turns: num("max_turns")?,
				max_tool_calls: num("max_tool_calls")?,
				max_cost: cost?,
				network: j.field("network").flag() ?? False,
			}
			match check(p) {
				Ok(ok) =>
					if $out.any(|q| q.name == ok.name) {
						return Err(BadProfiles("profile ${ok.name} is there twice"))
					} else {
						$out = $out.append(ok)
					}
				Err(BadProfile(why)) => return Err(BadProfiles("profile ${p.name}: ${why}"))
			}
		}
		missing = |names| builtin.keep_if(|b| names.contains(b.name) and !$out.any(|p| p.name == b.name))
		Ok(missing(["default"]).concat($out).concat(missing(agents.map(|p| p.name))))
	}

	number_text : JsonValue -> Str
	number_text = |j|
		match j {
			Num(t) => t
			String(t) => t.trim()
			_ => ""
		}

	encode : List(Profile) -> Str
	encode = |profiles| {
		one = |p| {
			fields = [
				("name", JsonValue.quote(p.name)),
				("note", JsonValue.quote(p.note)),
				("model", JsonValue.quote(p.model)),
				("thinking", JsonValue.quote(p.thinking)),
				("timeout_s", p.timeout_s.to_str()),
				("max_turns", p.max_turns.to_str()),
				("max_tool_calls", p.max_tool_calls.to_str()),
				("max_cost", cost_text(p.max_cost)),
				("network", if p.network "true" else "false"),
			]
			"    {${Str.join_with(fields.map(|(k, v)| "${JsonValue.quote(k)}: ${v}"), ", ")}}"
		}
		"{\n  \"profiles\": [\n${Str.join_with(profiles.map(one), ",\n")}\n  ]\n}\n"
	}

	## A cost as a JSON number, to the hundredth of a cent: 0.5, 2, 0.0125.
	cost_text : F64 -> Str
	cost_text = |x| {
		units = (x * 10000.0 + 0.5).to_u64_wrap()
		frac = (units % 10000).to_str()
		digits = Str.concat(Str.repeat("0", 4 - frac.count_utf8_bytes()), frac)
		var $trimmed = digits
		while $trimmed.ends_with("0") {
			$trimmed = $trimmed.drop_suffix("0")
		}
		whole = (units // 10000).to_str()
		if $trimmed == "" whole else "${whole}.${$trimmed}"
	}
}

expect Profiles.cost_text(0.5) == "0.5" and Profiles.cost_text(2.0) == "2" and Profiles.cost_text(0.0125) == "0.0125" and Profiles.cost_text(0.0) == "0"

# What is saved reads back the same.
expect {
	ps = [{ ..Profiles.blank("default"), model: "claude-haiku-5-5" }, { ..Profiles.blank("deep"), note: "for \"hard\" work", thinking: "high", timeout_s: 3600, max_cost: 1.25, network: True }].concat(Profiles.agents)
	Profiles.decode(Profiles.encode(ps)) == Ok(ps)
}

# A file gets the built-in profiles it lacks; bad values are refused.
expect Profiles.decode("{\"profiles\": []}").map_ok(|ps| ps.map(|p| p.name)) == Ok(["default", "scout", "spec", "checker", "builder", "verifier", "reviewer", "judge"])
expect Profiles.decode("{\"profiles\": [{\"name\": \"deep\"}, {\"name\": \"builder\", \"max_cost\": 3}]}").map_ok(|ps| ps.map(|p| p.name)) == Ok(["default", "deep", "builder", "scout", "spec", "checker", "verifier", "reviewer", "judge"])
expect Profiles.decode("{\"profiles\": [{\"name\": \"x\", \"thinking\": \"lots\"}]}").is_err()
expect Profiles.decode("{\"profiles\": [{\"name\": \"x\"}, {\"name\": \"x\"}]}").is_err()

# A role's own profile wins over the node's, which wins over the role's
# profile, then `default`.
expect {
	node = { name: "spec", kind: Specify, attrs: [{ key: "profile", value: "deep" }, { key: "scout_profile", value: "cheap" }] }
	plain = { name: "build", kind: Build, attrs: [] }
	judge = { name: "sec", kind: Judge, attrs: [{ key: "role", value: "security" }] }
	Profiles.name_for(node, "scout") == "cheap" and Profiles.name_for(node, "spec") == "deep" and Profiles.name_for(plain, "builder") == "builder"
	and Profiles.name_for(judge, "security") == "default"
	and Profiles.for_role([], plain, "builder").map_ok(|p| p.max_cost) == Ok(1.0) and Profiles.for_role([], node, "spec") == Err(NoProfile("deep"))
}

# What a profile leaves empty comes from `default`.
expect {
	ps = [{ ..Profiles.blank("default"), model: "claude-haiku-5-5", max_turns: 40 }, { ..Profiles.blank("builder"), thinking: "high", max_turns: 90 }]
	plain = { name: "build", kind: Build, attrs: [] }
	Profiles.for_role(ps, plain, "builder").map_ok(|p| (p.model, p.thinking, p.max_turns)) == Ok(("claude-haiku-5-5", "high", 90))
}
expect {
	def = Workflow.build
	Profiles.used_in([def], "builder").len() == 1 and Profiles.used_in([def], "spec").len() == 1 and Profiles.used_in([def], "default").is_empty() and Profiles.used_in([def], "deep").is_empty()
}

expect Profiles.is_model_ref("opencode-go/claude-haiku-5-5") and Profiles.is_model_ref("openrouter/x/y") and !Profiles.is_model_ref("claude-haiku-5-5") and !Profiles.is_model_ref("/x") and !Profiles.is_model_ref("x/")
