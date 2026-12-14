app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Agent
import pf.Stdout

# Several agents at once, reported in the order they finish.
#
#   roc build --opt=size examples/fan_out/main.roc && ./examples/fan_out/main [model]
main! : List(Str) => Try({}, _)
main! = |args| {
	model = args.get(1) ?? ""
	cfg = { ..Agent.config, model, session: False }
	questions = [
		"In one sentence: what is this directory for? Look around before answering.",
		"How many .roc files are under platform/? Reply with just the number.",
		"Which Rust crates does Cargo.toml depend on? One line, comma separated.",
	]

	var $pending = []
	for question in questions {
		agent = Agent.spawn!(cfg)?
		agent.prompt!(question)?
		$pending = $pending.append(agent)
	}

	while !$pending.is_empty() {
		match Agent.wait_any!($pending, 0) {
			Finished(agent, result) => {
				n = agent.id().to_str()
				match result {
					Ok(text) => Stdout.line!("[agent ${n}] ${text}")?
					Err(RunFailed(msg)) => Stdout.line!("[agent ${n}] failed: ${msg}")?
				}
				agent.close!()
				$pending = $pending.keep_if(|a| a.id() != agent.id())
			}
			TimedOut => {}
		}
	}
	Ok({})
}
