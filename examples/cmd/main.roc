app [main!] { roc: "0.1.0", pf: platform "../../platform/main.roc" }

import pf.Clock
import pf.Cmd
import pf.Stdout

# Commands, plain and sandboxed.
#
#   just run cmd
main! : List(Str) => Try({}, _)
main! = |_| {
	head = Cmd.exec!(Cmd.new("git", ["rev-parse", "--short", "HEAD"]))
	Stdout.line!("git: ${Str.inspect(head)}")?

	start = Clock.now_ms!({})
	boxed = { ..Cmd.new("bash", ["-c", "echo inside > out.txt; echo TMPDIR=$TMPDIR; touch $HOME/escaped 2>&1; curl -sS -m 2 https://example.com 2>&1 | head -c 60; exit 3"]), cwd: "examples/cmd", sandbox: True }
	match Cmd.run!(boxed) {
		Ok(out) => Stdout.line!("sandboxed: exit ${out.code.to_str()}\n${out.stdout}${out.stderr}")?
		Err(e) => Stdout.line!("sandboxed: ${Str.inspect(e)}")?
	}
	slow = Cmd.run!({ ..Cmd.new("sleep", ["5"]), timeout_s: 1 })
	Stdout.line!("timeout: ${Str.inspect(slow)} after ${(Clock.now_ms!({}) - start).to_str()}ms")?
	boxed_slow = Cmd.run!({ ..Cmd.new("sleep", ["5"]), sandbox: True, timeout_s: 1 })
	Stdout.line!("sandboxed timeout: ${Str.inspect(boxed_slow)}")?
	missing = Cmd.run!({ ..Cmd.new("no-such-program", []), sandbox: True })
	Stdout.line!("sandboxed, no such program: ${Str.inspect(missing)}")?
	Ok({})
}
