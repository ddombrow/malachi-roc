app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Agent
import pf.Stdout

# A run with a budget: one tool call and three turns, on a task that wants
# more. The run stops at the limit and the model answers with what it has.
#
#   just run budget [model]
main! : List(Str) => Try({}, _)
main! = |args| {
	model = args.get(1) ?? ""
	agent = Agent.spawn!({ ..Agent.config, model, session: False, max_tool_calls: 1, max_turns: 3, timeout_s: 120 })?
	agent.prompt!("Run `date`, then `uname -a`, then `ls`, each as a separate bash call, and summarise the three outputs.")?

	var $done = False
	while !$done {
		match Agent.next_event!([agent], 0) {
			Event(_, ToolStarted(t)) => Stdout.line!("  tool ${t.tool} ${t.args}")?
			Event(_, ToolEnded(t)) => Stdout.line!("  ${t.tool} -> ${t.output}")?
			Event(_, LimitReached(msg)) => Stdout.line!("limit: ${msg}")?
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
