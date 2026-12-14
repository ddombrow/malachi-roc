app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Agent
import pf.Stderr
import pf.Stdout
import pf.Viewer

# A small review team you can watch in the browser: three agents look at this
# repository from different angles at once, then the viewer stays up so you
# can read what each one did.
#
#   just run watch opencode-go/claude-haiku-5-5     # then open http://127.0.0.1:7777/
main! : List(Str) => Try({}, _)
main! = |args| {
	model = args.get(1) ?? ""
	url = Viewer.serve!("127.0.0.1:7777")?
	Stderr.line!("watching at ${url}")?

	cfg = { ..Agent.config, model, session: False }
	briefs = [
		"Read src/agents.rs and say in three bullet points how waiting for agents works. Be brief.",
		"Read platform/Agent.roc and list every public function with a one-line description.",
		"Look at the examples/ directory and suggest one new example program worth adding, in two sentences.",
	]

	var $pending = []
	for brief in briefs {
		agent = Agent.spawn!(cfg)?
		agent.prompt!(brief)?
		$pending = $pending.append(agent)
	}

	while !$pending.is_empty() {
		match Agent.wait_any!($pending, 0) {
			Finished(agent, result) => {
				n = agent.id().to_str()
				match result {
					Ok(_) => Stdout.line!("agent ${n} finished")?
					Err(RunFailed(msg)) => Stdout.line!("agent ${n} failed: ${msg}")?
				}
				$pending = $pending.keep_if(|a| a.id() != agent.id())
			}
			TimedOut => {}
		}
	}

	Stderr.line!("all done; the viewer stays up at ${url} until Ctrl-C")?
	Viewer.hold!({})
	Ok({})
}
