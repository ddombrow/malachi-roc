app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Stderr
import pf.Viewer

# Replay a finished run in the viewer.
#
#   tools/view/main runs/<run> [127.0.0.1:7777]
main! : List(Str) => Try({}, _)
main! = |args| {
	match args.get(1) {
		Ok(trace) => {
			addr = args.get(2) ?? "127.0.0.1:7777"
			url = Viewer.replay!(trace, addr)?
			Stderr.line!("replaying ${trace} at ${url} (Ctrl-C to stop)")?
			Viewer.hold!({})
			Ok({})
		}
		Err(_) => {
			Stderr.line!("usage: view <trace.jsonl or run directory> [address]")?
			Err(Exit(2))
		}
	}
}
