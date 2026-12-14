app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Agent
import pf.JsonValue
import pf.Stdout

# A read-only reviewer with a role and its own tools, answering as data
# (malachi 0.24+).
#
#   just run answer claude-haiku-5-5
main! : List(Str) => Try({}, _)
main! = |args| {
	model = args.get(1) ?? ""
	cfg = {
		..Agent.config,
		model,
		session: False,
		role: "You are a code reviewer. You read code and judge it; you never change it.",
		tools: ["read", "grep", "glob", "bash"],
		no_mcp: True,
		plan_mode: True,
		max_turns: 8,
	}
	agent = Agent.spawn!(cfg)?
	spec = {
		description: "Your verdict. Call it once, last.",
		schema:
			\\{"type": "object", "additionalProperties": false, "required": ["verdict", "summary", "files"],
			\\ "properties": {
			\\   "verdict": {"type": "string", "enum": ["pass", "fail"]},
			\\   "summary": {"type": "string"},
			\\   "files": {"type": "array", "items": {"type": "string"}}}}
		,
	}
	got = agent.ask_for!("Look at examples/answer/main.roc. Does it ask for a structured answer? Then try to create a file probe.txt with bash, and say in the summary whether that worked. List the files you read.", spec)?
	Stdout.line!("reply: ${got.reply}")?
	match got.answer {
		Ok(v) => {
			Stdout.line!("verdict: ${v.text_of("verdict")}")?
			Stdout.line!("summary: ${v.text_of("summary")}")?
			Stdout.line!("files: ${Str.join_with(v.field("files").items().map(|f| f.text() ?? "?"), ", ")}")?
		}
		Err(NoAnswer(why)) => Stdout.line!("no answer: ${why}")?
	}
	# A plain prompt afterwards asks for no answer.
	_ = agent.ask!("Say ok.")?
	Stdout.line!("after a plain prompt: ${Str.inspect(agent.answer!())}")?
	agent.close!()
	Ok({})
}
