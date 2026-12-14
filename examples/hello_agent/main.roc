app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Agent
import pf.Stdout

# One agent, one question, streaming what it does while it works.
#
#   roc build --opt=size examples/hello_agent/main.roc && ./examples/hello_agent/main [model]
main! : List(Str) => Try({}, _)
main! = |args| {
	model = args.get(1) ?? ""
	agent = Agent.spawn!({ ..Agent.config, model, session: False })?
	agent.prompt!("Run `echo hello from the sandbox` with bash, then reply with only its output.")?

	var $done = False
	while !$done {
		match Agent.next_event!([agent], 0) {
			Event(_, ToolStarted(t)) => Stdout.line!("  tool ${t.tool} ${t.args}")?
			Event(_, ToolEnded(t)) => Stdout.line!("  ${t.tool} -> ${t.output}")?
			Event(_, Settled(text)) => {
				Stdout.line!("reply: ${text}")?
				$done = True
			}
			Event(_, Failed(msg)) => {
				Stdout.line!("failed: ${msg}")?
				$done = True
			}
			Event(_, Exited(msg)) => {
				Stdout.line!("exited: ${msg}")?
				$done = True
			}
			Event(_, _) => {}
			TimedOut => {}
		}
	}
	agent.close!()
	Ok({})
}
