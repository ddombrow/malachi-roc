import Host

## A live view of the run in your browser: a card per agent with its
## prompts, tool calls, replies, tokens and cost, updated as they happen,
## and controls to steer or abort an agent mid-run.
##
## Every run is also written to `runs/<time>-<pid>/trace.jsonl` (set
## `MALACHI_ROC_RUNS` to put it elsewhere, `MALACHI_ROC_TRACE=off` to skip
## it); `Viewer.replay!` shows a finished one in the same viewer.
##
## The page itself is drawn by Roc code (`Ui.roc`); the host only serves it.
##
## ```roc
## url = Viewer.serve!("127.0.0.1:7777")?
## Stderr.line!("watch at ${url}")?
## ```
Viewer := [].{

	## Serve the viewer on this address and return its URL. Port 0 picks a
	## free one.
	serve! : Str => Try(Str, [ViewerFailed(Str)])
	serve! = |addr|
		match Host.viewer_serve!(addr) {
			Ok(url) => Ok(url)
			Err(msg) => Err(ViewerFailed(msg))
		}

	## Serve a finished run, read-only: a `trace.jsonl`, or the run directory
	## holding one. Follow with `hold!` to keep it up.
	replay! : Str, Str => Try(Str, [ViewerFailed(Str)])
	replay! = |trace, addr|
		match Host.viewer_replay!(trace, addr) {
			Ok(url) => Ok(url)
			Err(msg) => Err(ViewerFailed(msg))
		}

	## Publish a page of your own beside the agent viewer, at `path`. A page
	## at "/" becomes the viewer's front page, and the agent viewer moves to
	## "/agents". `body` is HTML whose outermost element has an id; an open
	## copy of the page is patched to the new body whenever it changes, so
	## publish as often as you like.
	##
	## Buttons act through Datastar: `data-on:click="@post('/act/approve/3')"`
	## sends the page's signals (`data-signals:reason__ifmissing="''"`,
	## `data-bind:reason`); `actions!` collects them.
	publish! : Str, Str, Str => {}
	publish! = |path, title, body| Host.viewer_publish!(path, title, body)

	## What people did on your pages since the last call, oldest first:
	## `action` is the path after `/act/` (`approve/3`), `signals` the page's
	## signals as JSON (read them with `JsonValue`).
	actions! : {} => List({ action : Str, signals : Str })
	actions! = |{}| Host.viewer_actions!({})

	## A message on every open page of yours, for a few seconds.
	toast! : Str, Bool => {}
	toast! = |message, is_error| Host.viewer_toast!(message, is_error)

	## Send the browser tab that posted an action to one of your pages:
	## `tab` is the action's `tab` signal (every published page has one),
	## `path` a page's path, such as "/items/3". Publish the page first.
	go! : Str, Str => {}
	go! = |tab, path| Host.viewer_go!(tab, path)

	## Markdown as HTML, for your pages. Raw HTML in it is shown as text.
	markdown! : Str => Str
	markdown! = |text| Host.viewer_markdown!(text)

	## Mark the run finished and keep the viewer up until Ctrl-C.
	hold! : {} => {}
	hold! = |{}| Host.viewer_hold!({})
}
