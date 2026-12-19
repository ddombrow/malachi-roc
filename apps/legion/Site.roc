import pf.Agent
import pf.Cmd
import pf.File
import pf.JsonValue
import pf.Stderr
import pf.Viewer
import Gate
import Chases
import Journal
import Legion
import Pages
import Pipeline
import Profiles
import Workflow

## The journal, and legion's pages in the viewer. `tick!` acts on what
## people did on the pages (decisions, new items), recording it in the
## journal as `legion decide` and `legion new` would, and publishes the
## pages again from the journal. The driver calls it while it waits: between
## steps, and every second while an agent works.
Site := [].{

	journal : Str -> Str
	journal = |home| "${home}/journal"

	## The model the journal rebuilds; its problems go to stderr.
	load! : Str => Try(Legion.Model, [SiteFailed(Str)])
	load! = |home| Ok(read_journal!(home)?.model)

	## The model, and the journal's length where the next entries go.
	read_journal! : Str => Try({ model : Legion.Model, length : U64 }, [SiteFailed(Str)])
	read_journal! = |home| {
		text =
			match File.read!(journal(home)) {
				Ok(t) => t
				Err(Missing) => ""
				Err(FileErr(msg)) => return Err(SiteFailed(msg))
			}
		replayed = Legion.replay(text)
		for problem in replayed.problems {
			_ = Stderr.line!("journal ${problem}")
		}
		Ok({ model: replayed.model, length: replayed.length })
	}

	## Journal a batch of entries, all or none: apply them to the model as
	## the journal has it now and, if it accepts every one, append them in
	## one write, provided nothing was appended since the read. When
	## something was (another process: `legion decide`, a page, a worker),
	## read again and try again, so the batch is judged against everything
	## before it. Refused when the model refuses an entry: a human decided
	## something meanwhile, say, or (with an `At` first) the item moved on.
	record! : Str, List(Journal.Entry) => Try({}, [SiteFailed(Str), Refused(Str)])
	record! = |home, entries| {
		_ = record_with!(home, |_| entries)?
		Ok({})
	}

	## `record!` for a batch that depends on the model (a new item's id):
	## `batch` is asked again on each try. Returns the model after it.
	record_with! : Str, (Legion.Model -> List(Journal.Entry)) => Try(Legion.Model, [SiteFailed(Str), Refused(Str)])
	record_with! = |home, batch| {
		var $tries = 0
		while $tries < 20 {
			$tries = $tries + 1
			now = read_journal!(home)?
			entries = batch(now.model)
			after =
				match Legion.apply_all(now.model, entries) {
					Ok(m) => m
					Err(Refused(why)) => return Err(Refused(why))
				}
			text = Str.join_with(entries.map(|e| "${Journal.encode(e)}\n"), "")
			match File.append_at!(journal(home), now.length, text) {
				Ok(_) => return Ok(after)
				Err(Moved(_)) => {}
				Err(FileErr(msg)) => return Err(SiteFailed(msg))
			}
		}
		Err(SiteFailed("the journal kept changing; gave up recording"))
	}

	profiles_path : Str -> Str
	profiles_path = |home| "${home}/profiles.json"

	## The agent profiles (`profiles.json`), or the built-in `default` when
	## there is no file.
	profiles! : Str => Try(List(Profiles.Profile), [SiteFailed(Str)])
	profiles! = |home|
		match File.read!(profiles_path(home)) {
			Ok(text) => Profiles.decode(text).map_err(|BadProfiles(why)| SiteFailed(why))
			Err(Missing) => Ok(Profiles.builtin)
			Err(FileErr(why)) => Err(SiteFailed("cannot read ${profiles_path(home)}: ${why}"))
		}

	save_profiles! : Str, List(Profiles.Profile) => Try({}, [SiteFailed(Str)])
	save_profiles! = |home, profiles|
		File.write!(profiles_path(home), Profiles.encode(profiles)).map_err(|_| SiteFailed("cannot write ${profiles_path(home)}"))

	## Act on what people did on the pages, then publish them again.
	## `fallback` is legion's `--model`, which profiles fall back to.
	tick! : Str, Str, Pages.Doing => {}
	tick! = |home, fallback, doing| {
		_ = watch!(home, fallback, doing)
		{}
	}

	## `tick!` while an agent works: whether someone asked, on the item's
	## page, for it to stop.
	watch! : Str, Str, Pages.Doing => Bool
	watch! = |home, fallback, doing| answer!(home, fallback, doing, Viewer.actions!({}))

	## `watch!` for while a command runs: the pages are published again only
	## if someone did something, so a benchmark runs undisturbed.
	glance! : Str, Str, Pages.Doing => {}
	glance! = |home, fallback, doing| {
		actions = Viewer.actions!({})
		if !actions.is_empty() {
			_ = answer!(home, fallback, doing, actions)
			{}
		} else {}
	}

	## Whether a steering note (from a page or `legion steer`) ends the
	## attempt the item is at.
	cut! : Str, Str => Bool
	cut! = |home, id|
		match load!(home) {
			Ok(model) => (Legion.find(model, id).map_ok(Pipeline.cut_asked)) ?? False
			Err(_) => False
		}

	answer! : Str, Str, Pages.Doing, List({ action : Str, signals : Str }) => Bool
	answer! = |home, fallback, doing, actions| {
		var $stop = False
		var $goes = []
		for a in actions {
			signals =
				match JsonValue.parse(a.signals) {
					Ok(v) => v
					Err(_) => JsonValue.parse("{}") ?? return $stop
				}
			match Str.split_on(a.action, "/") {
				["halt", id] =>
					match halt!(home, id) {
						Ok({}) =>
							if id == doing.id and doing.agent != "" {
								$stop = True
								Viewer.toast!("Stopping #${id}: its chase ends now, for your review.", False)
							} else {
								Viewer.toast!("#${id} stops after its current measurement, for your review.", False)
							}
						Err(why) => Viewer.toast!(why, True)
					}
				["stop", id] =>
					if id == doing.id and doing.agent != "" {
						$stop = True
						Viewer.toast!("Stopping the ${doing.agent} of #${id}…", False)
					} else {
						Viewer.toast!("No agent of #${id} is working now.", True)
					}
				_ =>
					match act!(home, a.action, signals) {
						Ok(done) => {
							if done.message != "" Viewer.toast!(done.message, False) else {}
							if done.go != "" {
								$goes = $goes.append((signals.text_of("tab"), done.go))
							}
						}
						Err(why) => Viewer.toast!(why, True)
					}
			}
		}
		match publish!(home, fallback, doing) {
			Ok({}) => {}
			Err(SiteFailed(msg)) => {
				_ = Stderr.line!("publishing legion's pages: ${msg}")
				{}
			}
		}
		for (tab, path) in $goes {
			Viewer.go!(tab, path)
		}
		$stop
	}

	## What a steering note does, for the one who gave it; `it` is the item
	## before it.
	steered : Pipeline.Item, Bool -> Str
	steered = |it, now| {
		next = Pipeline.next_attempt(it).to_str()
		if now and Pipeline.attempt_under_way(it) {
			"#${it.id}: ending attempt ${it.round.to_str()}; attempt ${next} starts with your note."
		} else {
			"#${it.id}: noted; attempt ${next} is the first to read it."
		}
	}

	## Ask a chase to stop: it ends at its next step, for the result review.
	halt! : Str, Str => Try({}, Str)
	halt! = |home, id|
		match load!(home) {
			Err(SiteFailed(msg)) => Err(msg)
			Ok(model) =>
				match Legion.find(model, id) {
					Err(Refused(why)) => Err(why)
					Ok(it) =>
						match Pipeline.stoppable(it) {
							Err(Refused(why)) => Err(why)
							Ok({}) =>
								match record!(home, [Measured({ id, measure: Pipeline.stop_measure(it) })]) {
									Ok({}) => Ok({})
									Err(Refused(why)) => Err("#${id}: ${why}")
									Err(SiteFailed(msg)) => Err(msg)
								}
						}
				}
		}

	## One action: what to tell the person and the page to send them to
	## ("" to stay), or why it was refused. Starting a work order goes to
	## its page.
	act! : Str, Str, JsonValue => Try({ message : Str, go : Str }, Str)
	act! = |home, action, signals|
		match Str.split_on(action, "/") {
			["add"] => add!(home, signals.text_of("newrepo").trim())
			["browse"] => browse!(home, signals.text_of("newrepo").trim()).map_ok(|_| { message: "", go: "" })
			["steer", id, when, n] => {
				text = |name| signals.text_of("steer${name}${id}")
				target =
					match text("for") {
						"next" => Ok(Next)
						"at" => U64.from_str(text("at").trim().drop_prefix("#")).map_ok(|which| Attempt(which)).map_err(|_| "which attempt is the note for? Give its number")
						_ => Ok(Every)
					}
				match (target, load!(home)) {
					(Err(why), _) => Err(why)
					(_, Err(SiteFailed(msg))) => Err(msg)
					(Ok(whom), Ok(model)) =>
						match Legion.find(model, id) {
							Err(Refused(why)) => Err(why)
							Ok(it) => {
								now = when == "now"
								match record!(home, [Steered({ id, target: whom, now, note: signals.text_of("steernote${id}n${n}") })]) {
									Ok({}) => Ok({ message: steered(it, now), go: "" })
									Err(Refused(why)) => Err(why)
									Err(SiteFailed(msg)) => Err(msg)
								}
							}
						}
				}
			}
			["tune", id] => {
				text = |name| signals.text_of("tune${name}${id}")
				picked = |m| if m.trim() == "" "default" else m
				match load!(home) {
					Err(SiteFailed(msg)) => Err(msg)
					Ok(model) =>
						match Legion.find(model, id) {
							Err(Refused(why)) => Err(why)
							Ok(it) =>
								match Chases.tune(it.chase, { budget: text("budget"), tokens: text("tokens"), runs: text("runs"), min_gain: text("gain"), model: picked(text("model")), judge: picked(text("judge")) }) {
									Err(why) => Err(why)
									Ok(chase) if chase == it.chase => Ok({ message: "Nothing changed.", go: "" })
									Ok(chase) =>
										match record!(home, [Chasing({ id, chase })]) {
											Ok({}) => Ok({ message: "#${id}: the new settings apply from the next attempt.", go: "" })
											Err(Refused(why)) => Err("#${id}: ${why}")
											Err(SiteFailed(msg)) => Err(msg)
										}
								}
						}
				}
			}
			["chasein", n] => {
				text = |name| signals.text_of("chase${name}${n}")
				given = {
					bench: text("bench"),
					metric: text("metric"),
					budget: text("budget"),
					tokens: text("tokens"),
					runs: "",
					min_gain: text("gain"),
					lock: Str.split_on(text("lock"), " ").keep_if(|l| l != ""),
					model: text("model"),
					judge: "",
				}
				match (Chases.settings(given), load!(home)) {
					(Err(why), _) => Err(why)
					(_, Err(SiteFailed(msg))) => Err(msg)
					(Ok(chase), Ok(model)) =>
						match Pages.projects(model).find_first(|p| p.n.to_str() == n) {
							Ok(p) => start_chase!(home, p.repo, text("goal").trim(), "chase", chase)
							Err(_) => Err("no project ${n}")
						}
				}
			}
			["goalin", n] => {
				text = |name| signals.text_of("goal${name}${n}")
				given = { budget: text("budget"), tokens: text("tokens"), model: text("model"), judge: text("judge") }
				match (Chases.goal_settings(given), load!(home)) {
					(Err(why), _) => Err(why)
					(_, Err(SiteFailed(msg))) => Err(msg)
					(Ok(chase), Ok(model)) =>
						match Pages.projects(model).find_first(|p| p.n.to_str() == n) {
							Ok(p) => start_chase!(home, p.repo, text("goal").trim(), "goal", chase)
							Err(_) => Err("no project ${n}")
						}
				}
			}
			# A goal's checklist from its page, one item a line: saved, or
			# saved and approved at the version the page showed.
			["list", id, how, version, signal] =>
				match (load!(home).map_ok(|m| Legion.find(m, id)), U64.from_str(version)) {
					(Err(SiteFailed(msg)), _) => Err(msg)
					(Ok(Err(Refused(why))), _) => Err(why)
					(_, Err(_)) => Err("not a version: ${version}")
					(Ok(Ok(it)), Ok(v)) => {
						items = Str.split_on(signals.text_of(signal), "\n").map(Str.trim).keep_if(|l| l != "")
						listed = if items == Pipeline.checklist(it) [] else [Listed({ id, items })]
						reason = signals.text_of("reason${signal}").trim()
						approving = how == "approve"
						entries = if approving [At({ id, version: v })].concat(listed).append(Decided({ id, choice: Approve, reason })) else listed
						if entries.is_empty() {
							Ok({ message: "Nothing changed.", go: "" })
						} else {
							match record!(home, entries) {
								Ok({}) => Ok({ message: if approving "#${id}: checklist approved; work starts." else "#${id}: checklist saved; the next attempt works from it.", go: "" })
								Err(Refused(why)) => Err("#${id}: ${why}")
								Err(SiteFailed(msg)) => Err(msg)
							}
						}
					}
				}
			["newin", n, signal] =>
				match load!(home) {
					Ok(model) =>
						match Pages.projects(model).find_first(|p| p.n.to_str() == n) {
							Ok(p) => start!(home, p.repo, signals.text_of(signal).trim(), flow_of(signals))
							Err(_) => Err("no project ${n}")
						}
					Err(SiteFailed(msg)) => Err(msg)
				}
			_ => change!(home, action, signals).map_ok(|message| { message, go: "" })
		}

	## The actions that leave people where they are.
	change! : Str, Str, JsonValue => Try(Str, Str)
	change! = |home, action, signals|
		match Str.split_on(action, "/") {
			["decide", id, choice, version, signal] =>
				match (Journal.choice_of(choice), U64.from_str(version)) {
					(Ok(c), Ok(v)) => {
						# The page's version of the item: a decision made on a page
						# that has since moved on (another tab, another person) is
						# refused rather than applied to whatever the item is now.
						entries = [At({ id, version: v }), Decided({ id, choice: c, reason: signals.text_of(signal).trim() })]
						match record!(home, entries) {
							Ok({}) => Ok("#${id}: ${choice} recorded.")
							Err(Refused(why)) => Err("#${id}: ${why}")
							Err(SiteFailed(msg)) => Err(msg)
						}
					}
					_ => Err("not a decision: ${choice}")
				}
			["gate", n, signal] =>
				match load!(home) {
					Ok(model) =>
						match Pages.projects(model).find_first(|p| p.n.to_str() == n) {
							Ok(p) => {
								cmd = signals.text_of(signal).trim()
								match record!(home, [Gated({ repo: p.repo, cmd })]) {
									Ok({}) => Ok(if cmd == "" "${p.name} has no quality gate now." else "${p.name}'s quality gate is now ${cmd}.")
									Err(Refused(why)) => Err(why)
									Err(SiteFailed(msg)) => Err(msg)
								}
							}
							Err(_) => Err("no project ${n}")
						}
					Err(SiteFailed(msg)) => Err(msg)
				}
			["profile", "save", name, i] =>
				edit_profiles!(home, |ps| {
					old =
						match ps.find_first(|p| p.name == name) {
							Ok(p) => p
							Err(_) => return Err("there is no profile ${name}")
						}
					sig = |field| "prof${i}${field}"
					num = |field, what| {
						t = Profiles.number_text(signals.field(sig(field)))
						if t == "" Ok(0) else U64.from_str(t).map_err(|_| "${what} is a whole number, or empty")
					}
					cost_text = Profiles.number_text(signals.field(sig("cost")))
					cost = if cost_text == "" Ok(0.0) else F64.from_str(cost_text).map_err(|_| "the cost cap is a number of dollars, or empty")
					edited = {
						..old,
						note: signals.text_of(sig("note")),
						model: signals.text_of(sig("model")),
						thinking: signals.text_of(sig("thinking")),
						timeout_s: num("timeout", "the timeout (seconds)")?,
						max_turns: num("turns", "turns")?,
						max_tool_calls: num("tools", "tool calls")?,
						max_cost: cost?,
						network: signals.field(sig("network")).flag() ?? False,
					}
					match Profiles.check(edited) {
						Ok(p) => Ok((Profiles.put(ps, p), "Profile ${name} saved."))
						Err(BadProfile(why)) => Err(why)
					}
				})
			["profile", "new", signal] => {
				name = signals.text_of(signal).trim()
				edit_profiles!(home, |ps| {
					if ps.any(|p| p.name == name) {
						Err("there is already a profile ${name}")
					} else {
						match Profiles.check(Profiles.blank(name)) {
							Ok(p) => Ok((ps.append(p), "Profile ${name} added."))
							Err(BadProfile(why)) => Err(why)
						}
					}
				})
			}
			["profile", "delete", name] =>
				match load!(home) {
					Ok(model) =>
						if name == "default" {
							Err("default stays: other profiles fill in from it")
						} else if Profiles.is_builtin(name) {
							Err("${name} stays: the ${name} uses it where a step names none")
						} else if !Profiles.used_in(Legion.workflows(model), name).is_empty() {
							Err("${name} is in use; move those steps to another profile first")
						} else {
							edit_profiles!(home, |ps| Ok((ps.keep_if(|p| p.name != name), "Profile ${name} deleted.")))
						}
					Err(SiteFailed(msg)) => Err(msg)
				}
			["workflow", name, version] => assign!(home, name, version, signals)
			_ => Err("unknown action: ${action}")
		}

	## Change the profiles: `f` gives the new list and what to say, or why
	## not.
	edit_profiles! : Str, (List(Profiles.Profile) -> Try((List(Profiles.Profile), Str), Str)) => Try(Str, Str)
	edit_profiles! = |home, f| {
		now = profiles!(home).map_err(|SiteFailed(why)| why)?
		(next, message) = f(now)?
		save_profiles!(home, next).map_err(|SiteFailed(why)| why)?
		Ok(message)
	}

	## Save the profiles picked on a workflow's page as its next version,
	## if the page showed the latest.
	assign! : Str, Str, Str, JsonValue => Try(Str, Str)
	assign! = |home, name, version, signals| {
		model = load!(home).map_err(|SiteFailed(why)| why)?
		def = Legion.workflow(model, name).map_err(|_| "there is no workflow ${name}")?
		if def.version.to_str() != version {
			return Err("${name} changed since the page showed it (it is now at version ${def.version.to_str()}); look again")
		}
		var $changed = def
		for (n, i) in def.nodes.map_with_index(|n, i| (n, i)) {
			if Workflow.working(n.kind) {
				$changed = Workflow.set_attr($changed, n.name, "profile", signals.text_of(Pages.step_signal(i, 0).name))
				roles = Profiles.roles_at(n)
				if roles.len() > 1 {
					for (role, j) in roles.map_with_index(|r, j| (r, j + 1)) {
						$changed = Workflow.set_attr($changed, n.name, "${role}_profile", signals.text_of(Pages.step_signal(i, j).name))
					}
				}
			}
		}
		if $changed.nodes == def.nodes {
			Ok("Nothing changed.")
		} else {
			match record!(home, [Defined({ name, dot: $changed.dot })]) {
				Ok({}) => Ok("${name} saved as version ${(def.version + 1).to_str()}.")
				Err(Refused(why)) => Err(why)
				Err(SiteFailed(msg)) => Err(msg)
			}
		}
	}

	## A new item: its repository (as git sees it) and request.
	## The workflow a new work order picked ("build" when none).
	flow_of : JsonValue -> Str
	flow_of = |signals| {
		name = signals.text_of("newflow").trim()
		if name == "" "build" else name
	}

	start! : Str, Str, Str, Str => Try({ message : Str, go : Str }, Str)
	start! = |home, repo, request, workflow| start_chase!(home, repo, request, workflow, Pipeline.no_chase)

	## A new item, with what it chases or pursues, if anything.
	start_chase! : Str, Str, Str, Str, Pipeline.Chase => Try({ message : Str, go : Str }, Str)
	start_chase! = |home, repo, request, workflow, chase|
		if repo == "" or request == "" {
			Err("A new item needs a repository and a request.")
		} else {
			match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: repo }) {
				Ok(out) => {
					top = out.trim()
					found = Gate.detect!(top)
					batch = |model| {
						id = Legion.next_id(model)
						created = [Created({ id, repo: top, request, workflow })].concat(if chase == Pipeline.no_chase [] else [Chasing({ id, chase })])
						if Legion.gate(model, top).is_err() created.append(Gated({ repo: top, cmd: found.cmd })) else created
					}
					match record_with!(home, batch) {
						Ok(after) =>
							match after.items.last() {
								Ok(it) => Ok({ message: "#${it.id} started.${Pages.left_out(uncommitted!(top))}", go: "/items/${it.id}" })
								Err(_) => Ok({ message: "Started.", go: "" })
							}
						Err(Refused(why)) => Err(why)
						Err(SiteFailed(msg)) => Err(msg)
					}
				}
				Err(_) => Err("${repo} is not a git repository (paths are from where legion runs).")
			}
		}

	## Add the git repository at `path` (relative to where legion runs) as a
	## project, with the quality gate detected for it, and go to its page.
	add! : Str, Str => Try({ message : Str, go : Str }, Str)
	add! = |home, path|
		if path == "" {
			Err("Pick or type the repository's folder first.")
		} else {
			match Cmd.exec!({ ..Cmd.new("git", ["rev-parse", "--show-toplevel"]), cwd: path }) {
				Err(_) => Err("${path} is not in a git repository (paths are from where legion runs).")
				Ok(out) => {
					top = out.trim()
					found = Gate.detect!(top)
					batch = |model|
						if model.repos.contains(top) {
							[]
						} else if Legion.gate(model, top).is_err() {
							[Added({ repo: top }), Gated({ repo: top, cmd: found.cmd })]
						} else {
							[Added({ repo: top })]
						}
					match record_with!(home, batch) {
						Ok(after) =>
							match Pages.projects(after).find_first(|p| p.repo == top) {
								Ok(p) => Ok({ message: "${p.name} added.", go: "/projects/${p.n.to_str()}" })
								Err(_) => Err("${top} was not added")
							}
						Err(Refused(why)) => Err(why)
						Err(SiteFailed(msg)) => Err(msg)
					}
				}
			}
		}

	## The repository's uncommitted changes (changed, staged or new files),
	## which work started now leaves out: it starts from the last commit.
	uncommitted! : Str => List(Str)
	uncommitted! = |repo|
		match Cmd.exec!({ ..Cmd.new("git", ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "status", "--porcelain", "--untracked-files=normal"]), cwd: repo }) {
			Ok(out) => Str.split_on(out, "\n").keep_if(|l| l.count_utf8_bytes() > 3).map(|l| Str.from_utf8(l.to_utf8().drop_first(3)) ?? l)
			Err(_) => []
		}

	## Open the new-project picker at `path` (relative to where legion
	## runs), or at the directory holding it.
	browse! : Str, Str => Try({}, Str)
	browse! = |home, path| {
		script = "p=$(realpath -e -- \"$1\" 2>/dev/null) || exit 1; [ -d \"$p\" ] || p=$(dirname -- \"$p\"); echo \"$p\""
		match Cmd.exec!(Cmd.new("bash", ["-c", script, "legion", if path == "" "." else path])) {
			Ok(dir) =>
				match File.write!("${home}/browse", dir.trim()) {
					Ok({}) => Ok({})
					Err(_) => Err("cannot remember the picker's folder")
				}
			Err(_) => Err("There is no ${path} (paths are from where legion runs).")
		}
	}

	## Where the new-project picker is: where it was last opened, else the
	## directory holding the one legion runs in (repositories sit side by
	## side), and what is in it.
	dir! : Str => Pages.Dir
	dir! = |home| {
		saved = (File.read!("${home}/browse") ?? "").trim()
		start = if saved != "" saved else ".."
		script =
			\\cd -- "$1" 2>/dev/null || cd .. || exit 1
			\\pwd
			\\[ "$PWD" = / ] && echo || dirname -- "$PWD"
			\\[ -e .git ] && echo repo || echo dir
			\\n=0
			\\for d in */; do
			\\  d=$(basename -- "$d"); [ -d "$d" ] || continue
			\\  n=$((n+1)); [ $n -gt 300 ] && break
			\\  if [ -e "$d/.git" ]; then echo "repo $d"; else echo "dir $d"; fi
			\\done
		match Cmd.exec!(Cmd.new("bash", ["-c", script, "legion", start])) {
			Ok(out) =>
				match Str.split_on(out, "\n") {
					[path, parent, kind, .. as rest] => {
						under = |name| if path == "/" "/${name}" else "${path}/${name}"
						entries = rest.keep_oks(|line|
							match Str.split_first(line, " ") {
								Ok(p) => Ok({ name: p.after, path: under(p.after), repo: p.before == "repo" })
								Err(_) => Err(Blank)
							})
						{ path, parent, repo: kind == "repo", entries }
					}
					_ => Pages.no_dir
				}
			Err(_) => Pages.no_dir
		}
	}

	## The overview at "/", the new-project form at "/new", a page per
	## project at "/projects/<n>" and per item at "/items/<id>".
	publish! : Str, Str, Pages.Doing => Try({}, [SiteFailed(Str)])
	publish! = |home, fallback, doing| {
		model = load!(home)?
		title = Pages.title(model)
		models = Agent.models!({})
		Viewer.publish!("/", title, Pages.overview(model, doing))
		Viewer.publish!("/new", "New project · ${title}", Pages.new_project(model, dir!(home), doing))
		for p in Pages.projects(model) {
			Viewer.publish!("/projects/${p.n.to_str()}", "${p.name} · ${title}", Pages.project(model, p, uncommitted!(p.repo), models, doing))
		}
		for it in model.items {
			files = files!(home, it)
			Viewer.publish!("/items/${it.id}", "${Pages.title_of(it.request)} · ${Pages.title(model)}", Pages.item(model, it, files, models, doing))
		}
		profiles = profiles!(home).map_err(|SiteFailed(why)| why)
		Viewer.publish!("/profiles", "Agent Profiles · ${title}", Pages.profiles_page(model, profiles, { models, fallback }, doing))
		Viewer.publish!("/workflows", "Workflows · ${title}", Pages.workflows_page(model, doing))
		for def in Legion.workflows(model) {
			Viewer.publish!("/workflows/${def.name}", "${def.name} · ${title}", Pages.workflow_page(model, def, profiles, doing))
		}
		Ok({})
	}

	## An item's files, for its page (the layout is Work's).
	files! : Str, Pipeline.Item => Pages.Files
	files! = |home, it| {
		dir = "${home}/items/${it.id}"
		round = it.round.to_str()
		read! = |path| File.read!("${dir}/${path}") ?? ""
		md! = |text| if text.trim() == "" "" else Viewer.markdown!(text)
		problems =
			match it.transitions.last() {
				Ok(t) if t.trigger == "invalid" and from_checks(it, t.from) => read!("spec/problems.md")
				_ => ""
			}
		# The latest gate run's; a failed preflight journals none, but its
		# output is there.
		gate_round =
			match Pipeline.latest_checks(it, True) {
				Ok(c) => c.round
				Err(_) => 0
			}
		{
			summary: md!(read!("spec/summary.md")),
			spec: md!(read!("spec/SPEC.md")),
			brief: md!(read!("spec/brief.md")),
			checks: md!(read!("spec/checks.md")),
			problems,
			baseline: if it.round == 0 tail(read!("logs/baseline-${baselines(it).to_str()}.txt"), 40) else "",
			tests_only: read!("spec/kind.txt").trim() == "tests",
			verdict: said(read!("logs/verifier-${round}.json"), md!(verdict(read!("logs/verifier-${round}.md")))),
			review: said(read!("logs/reviewer-${round}.json"), md!(verdict(read!("logs/reviewer-${round}.md")))),
			check_output: tail(read!("logs/checks-${round}.txt"), 150),
			gate_output: tail(read!("logs/gate-${gate_round.to_str()}.txt"), 150),
			gate_round,
			notes: md!(read!("spec/notes.md")),
			diff: read!("review/diff-${round}.patch"),
		}
	}

	## How many times the check writer ran (its last baseline's number).
	baselines : Pipeline.Item -> U64
	baselines = |it| it.runs.count_if(|r| r.role == "checker")

	## Whether a node of the item's workflow writes checks.
	from_checks : Pipeline.Item, Str -> Bool
	from_checks = |it, name|
		match Workflow.node(it.flow, name) {
			Ok(n) => n.kind == WriteChecks
			Err(_) => False
		}

	## A judge's verdict for its page: its saved answer, or the Markdown
	## legion wrote under its reply.
	said : Str, Str -> Pages.Said
	said = |answer, written|
		match JsonValue.parse(answer) {
			Ok(j) => {
				Judged({
					pass: j.text_of("verdict") == "pass",
					checks_defective: j.field("checksDefective").flag() ?? False,
					summary: j.text_of("summary"),
					findings: j.field("findings").items().map(|f| { severity: f.text_of("severity"), file: f.text_of("file"), criterion: f.text_of("criterion"), detail: f.text_of("detail") }),
					questions: j.field("questions").items().map(|q| q.text() ?? ""),
				})
			}
			Err(_) => if written == "" Nothing else Written(written)
		}

	## The verdict legion wrote under a judge's reply (after its last `---`).
	verdict : Str -> Str
	verdict = |log|
		match Str.split_on(log, "\n\n---\n\n").last() {
			Ok(v) => v
			Err(_) => log
		}

	tail : Str, U64 -> Str
	tail = |text, n| {
		lines = Str.split_on(text, "\n")
		if lines.len() <= n text else "[…]\n${Str.join_with(lines.drop_first(lines.len() - n), "\n")}"
	}
}
