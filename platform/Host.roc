## Internal hosted-effect boundary used by the platform wrappers.
##
## Applications should import `Agent`, `Stdout` and `Stderr` instead.
Host := [].{
## Run a program to completion. With `sandbox`, it runs under malachi's
	## sandbox (`malachi -exec`): it writes only in `cwd` and a private temp
	## directory, reads home only under `readable` (and malachi's readable
	## roots), and has no network unless `network`.
	cmd_run! : { program : Str, args : List(Str), cwd : Str, timeout_s : U64, sandbox : Bool, readable : List(Str), network : Bool } => [Exited({ code : I32, stdout : Str, stderr : Str }), TimedOut, Failed(Str)]

	## Start a program as `cmd_run!` would and return its id at once.
	cmd_start! : { program : Str, args : List(Str), cwd : Str, timeout_s : U64, sandbox : Bool, readable : List(Str), network : Bool } => U64

	## Wait up to `timeout_ms` for a started program: how it ended, or
	## `Running`. Once it has ended its id is forgotten.
	cmd_wait! : U64, U64 => [Exited({ code : I32, stdout : Str, stderr : Str }), TimedOut, Failed(Str), Running]

	## Interrupt a started program, and all it started when sandboxed; its
	## wait then says `Failed("cancelled")`.
	cmd_cancel! : U64 => {}
	clock_now_ms! : {} => U64
	clock_sleep_ms! : U64 => {}
		file_read! : Str => [Read(Str), Missing, Failed(Str)]
	file_write! : Str, Str, Bool => Try({}, Str)
	file_append_at! : Str, U64, Str => [Appended(U64), Moved(U64), Failed(Str)]
	stdout_line! : Str => Try({}, [StdoutErr(Str)])
	stderr_line! : Str => Try({}, [StderrErr(Str)])

	## Start an agent (today: `malachi -mode rpc` as a child process) and
	## return its id. Empty `model` and `thinking` leave malachi's defaults;
	## empty `role` keeps the coding assistant's opening, and empty `tools`
	## offers every built-in tool.
	agent_spawn! : { malachi : Str, cwd : Str, model : Str, thinking : Str, network : Bool, session : Bool, max_turns : U64, max_tool_calls : U64, max_cost : F64, timeout_s : U64, role : Str, tools : List(Str), no_mcp : Bool, plan_mode : Bool } => Try(U64, Str)

	## Start a run with this message. Fails if a run is in progress or the
	## agent refused the prompt; doesn't wait for the run. A non-empty
	## `answer` (JSON: `{"schema": ..., "tool"?, "description"?}`) asks the
	## run for its result as data (malachi 0.24+).
	agent_prompt! : U64, Str, Str => Try({}, Str)

	## The answer the agent's latest run gave, as JSON, or why there is none.
	agent_answer! : U64 => Try(Str, Str)
	agent_usage! : U64 => Try({ model : Str, turns : U64, tokens : U64, cost : F64, ms : U64 }, Str)

	## Wait up to `timeout_ms` milliseconds (0: no limit) for the agent's
	## current run to settle, with its final reply text or why it failed.
	agent_wait! : U64, U64 => [Settled(Str), Failed(Str), TimedOut]

	## The first of these agents whose run has settled, waiting up to
	## `timeout_ms` (0: no limit).
	agent_wait_any! : List(U64), U64 => [Finished({ agent : U64, failed : Bool, text : Str }), TimedOut]

	## The next event from any of these agents, waiting up to `timeout_ms`
	## (0: no limit). Events from other agents stay queued.
	agent_next_event! : List(U64), U64 => [Event({ agent : U64, kind : Str, name : Str, detail : Str, is_error : Bool }), TimedOut]

	## Redirect the agent's run in progress: the message goes in before its
	## next model call. Fails if it isn't running.
	agent_steer! : U64, Str => Try({}, Str)

	## Stop the agent's run in progress; the run fails with "aborted".
	agent_abort! : U64 => Try({}, Str)

	## The models malachi (this program) can run, as provider and model id;
	## empty until the host has asked it (in the background), or if that
	## failed.
	agent_models! : Str => List({ provider : Str, id : Str })

	## Stop the agent's process. Waiting on it afterwards fails.
	agent_close! : U64 => {}

	## Serve the run's viewer on this address ("127.0.0.1:7777"; port 0 picks
	## one) and return its URL.
	viewer_serve! : Str => Try(Str, Str)

	## Serve a finished run's trace (a trace.jsonl or its run directory),
	## read-only, on this address and return its URL.
	viewer_replay! : Str, Str => Try(Str, Str)

	## Publish a page beside the viewer at `path` ("/" takes the viewer's
	## place, which moves to "/agents"): its title and its body, HTML whose
	## outermost element has an id. Open copies update when the body changes.
	viewer_publish! : Str, Str, Str => {}

	## What people did on published pages since the last call: the path
	## after `/act/` their button posted to, and the page's signals as JSON.
	viewer_actions! : {} => List({ action : Str, signals : Str })

	## A short message on every open published page.
	viewer_toast! : Str, Bool => {}

	## Send one browser tab (its `tab` signal) to a published page.
	viewer_go! : Str, Str => {}

	## Markdown as HTML (raw HTML in it shown as text).
	viewer_markdown! : Str => Str

	## Mark the orchestration finished and wait for Ctrl-C, keeping the viewer up.
	viewer_hold! : {} => {}
}
