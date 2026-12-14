import Html

## Datastar's attributes, for `Html`. A signal is a value: make it once
## with `signal` and hand that to everything that uses it (the attribute that
## starts it, the input bound to it, the expressions that read it, the URL
## that names it), so the names cannot drift apart.
##
## ```roc
## reason = Datastar.signal("reason${id}")
## Html.section([Datastar.init_text(reason)], [
##     Html.textarea([Datastar.bind(reason)], []),
##     Html.button([
##         Datastar.on_click(Datastar.post(["act", "decide", id, "revise", reason.name])),
##         Datastar.disabled_when(Datastar.blank(reason)),
##     ], [Html.text("Revise")]),
## ])
## ```
Datastar := [].{

	## A signal: its name, lower-case letters and digits (HTML lower-cases
	## attribute names, and Datastar reads signal names from them).
	Signal : { name : Str }

	signal : Str -> Signal
	signal = |name| {
		bytes = name.to_utf8().keep_oks(|b| if b >= 'A' and b <= 'Z' Ok(b + 32) else if (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') Ok(b) else Err(Skip))
		{ name: Str.from_utf8(bytes) ?? "" }
	}

	## The signal in an expression: `$name`.
	ref : Signal -> Str
	ref = |s| Str.concat("$", s.name)

	## An expression: whether a text signal is empty or only spaces.
	blank : Signal -> Str
	blank = |s| "!${ref(s)}.trim()"

	## Start a signal at a JavaScript value, unless it already has one (a page
	## patched again keeps what was typed).
	init : Signal, Str -> Html.Attr
	init = |s, value| Attr("data-signals:${s.name}__ifmissing", value)

	## Start a text signal empty.
	init_text : Signal -> Html.Attr
	init_text = |s| init(s, "''")

	## Bind an input's value to the signal.
	bind : Signal -> Html.Attr
	bind = |s| Flag("data-bind:${s.name}")

	## Run an expression on an event.
	on : Str, Str -> Html.Attr
	on = |event, expr| Attr("data-on:${event}", expr)

	on_click : Str -> Html.Attr
	on_click = |expr| on("click", expr)

	## Set an attribute from an expression.
	attr_from : Str, Str -> Html.Attr
	attr_from = |name, expr| Attr("data-attr:${name}", expr)

	disabled_when : Str -> Html.Attr
	disabled_when = |expr| attr_from("disabled", expr)

	## Keep an attribute as the browser has it when the element is patched
	## (`open`, for a `details` the reader opened).
	preserve : Str -> Html.Attr
	preserve = |name| Attr("data-preserve-attr", name)

	## Leave the element and what is in it to the browser: patches do not
	## touch it (for widgets that scripts draw).
	ignore : List(Html.Attr)
	ignore = [Flag("data-ignore"), Flag("data-ignore-morph")]

	## An expression that posts the page's signals to a path, given as its
	## segments; each is URL-encoded.
	post : List(Str) -> Str
	post = |segments| "@post('/${Str.join_with(segments.map(encode), "/")}')"

	encode : Str -> Str
	encode = |s| {
		hex = |n| if n < 10 n + '0' else n - 10 + 'A'
		var $out = []
		for b in s.to_utf8() {
			if (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '-' or b == '_' or b == '.' {
				$out = $out.append(b)
			} else {
				$out = $out.concat(['%', hex(b // 16), hex(b % 16)])
			}
		}
		Str.from_utf8($out) ?? ""
	}
}

expect Datastar.signal("reason-1 at_X") == { name: "reason1atx" }
expect Datastar.post(["act", "decide", "1", "it's"]) == "@post('/act/decide/1/it%27s')"
expect {
	s = Datastar.signal("note")
	Html.textarea([Datastar.init_text(s), Datastar.bind(s), Datastar.disabled_when(Datastar.blank(s))], []).render()
	== "<textarea data-signals:note__ifmissing=\"''\" data-bind:note data-attr:disabled=\"!$note.trim()\"></textarea>"
}
