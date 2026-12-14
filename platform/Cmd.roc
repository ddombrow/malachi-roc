import Host

## Programs run to completion: git, test suites, anything with an exit code.
##
## ```roc
## out = Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "HEAD"]), cwd: repo })?
## ```
##
## `sandbox: True` runs it under malachi's sandbox, the one malachi's agents'
## commands get (`malachi -exec`, malachi 0.24+; `$MALACHI` or `malachi` on
## the PATH): it writes only in `cwd`, build caches and a private temp
## directory (`TMPDIR`), removed when it ends; it reads your home only under
## `readable` and malachi's readable roots; no network unless `network`.
## API keys are not passed to it. Use it for code an agent wrote.
Cmd := [].{

	Spec : { program : Str, args : List(Str), cwd : Str, timeout_s : U64, sandbox : Bool, readable : List(Str), network : Bool }

	Output : { code : I32, stdout : Str, stderr : Str }

	## `program` with `args` in the current directory, unsandboxed, with ten
	## minutes to finish.
	new : Str, List(Str) -> Spec
	new = |program, args| { program, args, cwd: ".", timeout_s: 600, sandbox: False, readable: [], network: False }

	## Run it and return how it exited, whatever the code.
	run! : Spec => Try(Output, [CmdFailed(Str), CmdTimedOut])
	run! = |spec|
		match Host.cmd_run!(spec) {
			Exited(out) => Ok(out)
			TimedOut => Err(CmdTimedOut)
			Failed(msg) => Err(CmdFailed(msg))
		}

	## Run it and return its standard output; a non-zero exit is an error
	## carrying the command and its standard error.
	exec! : Spec => Try(Str, [CmdFailed(Str), CmdTimedOut])
	exec! = |spec| {
		out = run!(spec)?
		if out.code == 0 {
			Ok(out.stdout)
		} else {
			Err(CmdFailed("${spec.program} ${Str.join_with(spec.args, " ")} exited ${out.code.to_str()}: ${out.stderr.trim()}"))
		}
	}
}
