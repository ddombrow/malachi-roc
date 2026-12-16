## malachi-roc: orchestrate coding agents from Roc.
##
## An app provides `main!`, which receives the command-line arguments. Start
## agents with `Agent.spawn!`, give them work with `prompt!`, and collect
## results with `wait!`, `wait_any!` and `next_event!`. Agents run
## concurrently in the host; your Roc code runs on one thread and decides
## what happens next.
platform ""
	requires {
		main! : List(Str) => Try({}, [Exit(I32), ..])
	}
	exposes [Agent, Clock, Cmd, Datastar, File, Html, JsonValue, Stderr, Stdout, Viewer]
	packages { roc: "0.1.0" }
	provides {
		"roc_main": main_for_host!,
		"roc_ui_apply": ui_apply_for_host,
		"roc_ui_drop": ui_drop_for_host,
		"roc_ui_new": ui_new_for_host,
		"roc_ui_page": ui_page_for_host,
		"roc_ui_toast": ui_toast_for_host,
		"roc_ui_whole": ui_whole_for_host,
	}
	hosted {
		"roc_agent_abort": Host.agent_abort!,
		"roc_agent_answer": Host.agent_answer!,
		"roc_agent_usage": Host.agent_usage!,
		"roc_agent_close": Host.agent_close!,
		"roc_agent_models": Host.agent_models!,
		"roc_agent_next_event": Host.agent_next_event!,
		"roc_agent_prompt": Host.agent_prompt!,
		"roc_agent_spawn": Host.agent_spawn!,
		"roc_agent_steer": Host.agent_steer!,
		"roc_agent_wait": Host.agent_wait!,
		"roc_agent_wait_any": Host.agent_wait_any!,
		"roc_clock_now_ms": Host.clock_now_ms!,
		"roc_clock_sleep_ms": Host.clock_sleep_ms!,
		"roc_cmd_run": Host.cmd_run!,
		"roc_cmd_start": Host.cmd_start!,
		"roc_cmd_wait": Host.cmd_wait!,
		"roc_cmd_cancel": Host.cmd_cancel!,
		"roc_file_read": Host.file_read!,
		"roc_file_write": Host.file_write!,
		"roc_file_append_at": Host.file_append_at!,
		"roc_stderr_line": Host.stderr_line!,
		"roc_stdout_line": Host.stdout_line!,
		"roc_viewer_actions": Host.viewer_actions!,
		"roc_viewer_hold": Host.viewer_hold!,
		"roc_viewer_go": Host.viewer_go!,
		"roc_viewer_markdown": Host.viewer_markdown!,
		"roc_viewer_publish": Host.viewer_publish!,
		"roc_viewer_replay": Host.viewer_replay!,
		"roc_viewer_serve": Host.viewer_serve!,
		"roc_viewer_toast": Host.viewer_toast!,
	}
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", "libunwind.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64musl: { inputs: ["rcrt1.o", "libhost.a", "libunwind.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		x64mac: { inputs: ["libhost.a", app] },
		arm64mac: { inputs: ["libhost.a", app] },
	}

import Agent
import Stdout
import Stderr
import Viewer
import File
import Cmd
import Clock
import JsonValue
import Html
import Datastar
import Ui
import Host

main_for_host! : List(Str) => I32
main_for_host! = |args| {
	result = main!(args)
	match result {
		Ok({}) => 0
		Err(Exit(code)) => code
		Err(other) => {
			_ = Stderr.line!("ERROR: ${Str.inspect(other)}")
			1
		}
	}
}

# The viewer's UI (Ui.roc), for the host to call. The state lives in a Box the
# host holds between calls; each call that takes it hands back the new one.

ui_new_for_host : Bool, List(Ui.Event) -> Box(Ui.State)
ui_new_for_host = |live, events| Box.box(Ui.fold(Ui.init(live), events))

ui_apply_for_host : Box(Ui.State), Ui.Event -> { state : Box(Ui.State), patches : List(Ui.Patch) }
ui_apply_for_host = |boxed, event| {
	(state, patches) = Ui.apply(Box.unbox(boxed), event)
	{ state: Box.box(state), patches }
}

ui_whole_for_host : Box(Ui.State) -> { state : Box(Ui.State), patches : List(Ui.Patch) }
ui_whole_for_host = |boxed| {
	state = Box.unbox(boxed)
	{ state: Box.box(state), patches: Ui.whole(state) }
}

ui_page_for_host : Box(Ui.State) -> Str
ui_page_for_host = |boxed| Ui.page(Box.unbox(boxed))

ui_drop_for_host : Box(Ui.State) -> U8
ui_drop_for_host = |_boxed| 0

ui_toast_for_host : Str, Bool -> Str
ui_toast_for_host = |message, is_error| Ui.toast(message, is_error)
