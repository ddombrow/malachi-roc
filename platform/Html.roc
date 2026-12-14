## HTML as a tree, rendered to text once at the end. Text and attribute
## values are escaped when they are rendered, so a page cannot forget to:
## anything that is already HTML (Markdown the host rendered, an SVG) goes
## in through `raw`, which is the one place to look when checking a page for
## injection.
##
## ```roc
## Html.section([Html.class("verdict")], [
##     Html.h2([], [Html.text("Verifier: ${v}")]),
##     Html.p([], [Html.text(summary)]),   # escaped
##     Html.raw(markdown_html),            # trusted
## ]).render()
## ```
##
## Elements are functions named for their tag, taking attributes and
## children; `none` is nothing, for optional parts, and `many` groups nodes
## without a wrapper. Datastar's attributes are in `Datastar`.
Html := [Element(Str, List(Attr), List(Html)), Text(Str), Raw(Str), Many(List(Html))].{

	## An attribute: a name and a value (escaped when rendered), or a name
	## alone (`open`, `disabled`, `data-bind:x`).
	Attr : [Attr(Str, Str), Flag(Str)]

	# ---- nodes --------------------------------------------------------------

	## Text, escaped.
	text : Str -> Html
	text = |s| Text(s)

	## HTML that is trusted as it is: not escaped.
	raw : Str -> Html
	raw = |s| Raw(s)

	## Nothing.
	none : Html
	none = Many([])

	## Nodes side by side, without a wrapper.
	many : List(Html) -> Html
	many = |nodes| Many(nodes)

	## `node` when `cond` holds, else nothing. Roc builds `node` either way,
	## so use `if` when building it could fail (`n - 3` with `n < 3`).
	when : Bool, Html -> Html
	when = |cond, node| if cond node else none

	## Any element, by its tag.
	element : Str, List(Attr), List(Html) -> Html
	element = |tag, attrs, children| Element(tag, attrs, children)

	a : List(Attr), List(Html) -> Html
	a = |attrs, children| Element("a", attrs, children)

	article : List(Attr), List(Html) -> Html
	article = |attrs, children| Element("article", attrs, children)

	aside : List(Attr), List(Html) -> Html
	aside = |attrs, children| Element("aside", attrs, children)

	b : List(Attr), List(Html) -> Html
	b = |attrs, children| Element("b", attrs, children)

	button : List(Attr), List(Html) -> Html
	button = |attrs, children| Element("button", attrs, children)

	code : List(Attr), List(Html) -> Html
	code = |attrs, children| Element("code", attrs, children)

	details : List(Attr), List(Html) -> Html
	details = |attrs, children| Element("details", attrs, children)

	div : List(Attr), List(Html) -> Html
	div = |attrs, children| Element("div", attrs, children)

	footer : List(Attr), List(Html) -> Html
	footer = |attrs, children| Element("footer", attrs, children)

	h1 : List(Attr), List(Html) -> Html
	h1 = |attrs, children| Element("h1", attrs, children)

	h2 : List(Attr), List(Html) -> Html
	h2 = |attrs, children| Element("h2", attrs, children)

	datalist : List(Attr), List(Html) -> Html
	datalist = |attrs, children| Element("datalist", attrs, children)
	time : List(Attr), List(Html) -> Html
	time = |attrs, children| Element("time", attrs, children)

	h3 : List(Attr), List(Html) -> Html
	h3 = |attrs, children| Element("h3", attrs, children)

	h4 : List(Attr), List(Html) -> Html
	h4 = |attrs, children| Element("h4", attrs, children)

	header : List(Attr), List(Html) -> Html
	header = |attrs, children| Element("header", attrs, children)

	input : List(Attr) -> Html
	input = |attrs| Element("input", attrs, [])

	label : List(Attr), List(Html) -> Html
	label = |attrs, children| Element("label", attrs, children)

	li : List(Attr), List(Html) -> Html
	li = |attrs, children| Element("li", attrs, children)

	main : List(Attr), List(Html) -> Html
	main = |attrs, children| Element("main", attrs, children)

	nav : List(Attr), List(Html) -> Html
	nav = |attrs, children| Element("nav", attrs, children)

	ol : List(Attr), List(Html) -> Html
	ol = |attrs, children| Element("ol", attrs, children)

	option : List(Attr), List(Html) -> Html
	option = |attrs, children| Element("option", attrs, children)

	p : List(Attr), List(Html) -> Html
	p = |attrs, children| Element("p", attrs, children)

	pre : List(Attr), List(Html) -> Html
	pre = |attrs, children| Element("pre", attrs, children)

	section : List(Attr), List(Html) -> Html
	section = |attrs, children| Element("section", attrs, children)

	select : List(Attr), List(Html) -> Html
	select = |attrs, children| Element("select", attrs, children)

	span : List(Attr), List(Html) -> Html
	span = |attrs, children| Element("span", attrs, children)

	summary : List(Attr), List(Html) -> Html
	summary = |attrs, children| Element("summary", attrs, children)

	table : List(Attr), List(Html) -> Html
	table = |attrs, children| Element("table", attrs, children)

	td : List(Attr), List(Html) -> Html
	td = |attrs, children| Element("td", attrs, children)

	textarea : List(Attr), List(Html) -> Html
	textarea = |attrs, children| Element("textarea", attrs, children)

	th : List(Attr), List(Html) -> Html
	th = |attrs, children| Element("th", attrs, children)

	tr : List(Attr), List(Html) -> Html
	tr = |attrs, children| Element("tr", attrs, children)

	ul : List(Attr), List(Html) -> Html
	ul = |attrs, children| Element("ul", attrs, children)

	# ---- attributes ---------------------------------------------------------

	attr : Str, Str -> Attr
	attr = |name, v| Attr(name, v)

	flag : Str -> Attr
	flag = |name| Flag(name)

	class : Str -> Attr
	class = |v| Attr("class", v)

	## Classes, leaving out the empty ones: `classes(["card", if busy "busy" else ""])`.
	classes : List(Str) -> Attr
	classes = |names| Attr("class", Str.join_with(names.keep_if(|n| n != ""), " "))

	id : Str -> Attr
	id = |v| Attr("id", v)

	href : Str -> Attr
	href = |v| Attr("href", v)

	title : Str -> Attr
	title = |v| Attr("title", v)

	placeholder : Str -> Attr
	placeholder = |v| Attr("placeholder", v)

	value : Str -> Attr
	value = |v| Attr("value", v)

	type : Str -> Attr
	type = |v| Attr("type", v)

	rows : U64 -> Attr
	rows = |n| Attr("rows", n.to_str())

	## Attributes that apply only when `cond` holds.
	attrs_when : Bool, List(Attr) -> List(Attr)
	attrs_when = |cond, attrs| if cond attrs else []

	# ---- rendering ----------------------------------------------------------

	## The HTML text.
	render : Html -> Str
	render = |node| render_into("", node)

	render_into : Str, Html -> Str
	render_into = |out, node|
		match node {
			Text(s) => Str.concat(out, escape_text(s))
			Raw(s) => Str.concat(out, s)
			Many(nodes) => {
				var $out = out
				for n in nodes {
					$out = render_into($out, n)
				}
				$out
			}
			Element(tag, attrs, children) => {
				var $out = Str.concat(out, "<${tag}")
				for at in attrs {
					$out =
						match at {
							Attr(name, v) => Str.concat($out, " ${name}=\"${escape_attr(v)}\"")
							Flag(name) => Str.concat($out, " ${name}")
						}
				}
				$out = Str.concat($out, ">")
				if void(tag) {
					$out
				} else {
					for n in children {
						$out = render_into($out, n)
					}
					Str.concat($out, "</${tag}>")
				}
			}
		}

	## Elements that have no content or end tag.
	void : Str -> Bool
	void = |tag| ["input", "br", "hr", "img", "meta", "link"].contains(tag)

	escape_text : Str -> Str
	escape_text = |s|
		if s.contains("&") or s.contains("<") or s.contains(">") {
			s.replace_each("&", "&amp;").replace_each("<", "&lt;").replace_each(">", "&gt;")
		} else {
			s
		}

	## Attribute values go in double quotes, so `'` stays as it is: Datastar
	## expressions read as written in the page's source.
	escape_attr : Str -> Str
	escape_attr = |s|
		if s.contains("&") or s.contains("<") or s.contains(">") or s.contains("\"") {
			escape_text(s).replace_each("\"", "&quot;")
		} else {
			s
		}
}

expect Html.p([Html.class("x")], [Html.text("a < b & \"c\"")]).render() == "<p class=\"x\">a &lt; b &amp; \"c\"</p>"
expect Html.a([Html.href("/x?a=1&b=\"2\"")], [Html.raw("<b>ok</b>")]).render() == "<a href=\"/x?a=1&amp;b=&quot;2&quot;\"><b>ok</b></a>"
expect Html.many([Html.input([Html.flag("disabled")]), Html.none, Html.when(False, Html.text("no")), Html.text("yes")]).render() == "<input disabled>yes"
expect Html.classes(["card", "", "busy"]) == Attr("class", "card busy")
