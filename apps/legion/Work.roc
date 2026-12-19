import pf.Agent
import pf.Clock
import pf.Cmd
import pf.File
import pf.JsonValue
import Bench
import Pages
import Pipeline
import Profiles
import Roles
import Site
import Workflow

## legion's effects on disk, in git and through agents: an item's
## directories, its worktree and scratch checkouts, its checks, and agent
## runs. Everything fails as `WorkFailed(message)`, which the driver records
## as the step failing.
##
## An item lives in `<home>/items/<id>/`:
##
## - `wt/`: its git worktree, on branch `legion/<id>`, where the builder
##   works: a link to the worktree itself, which is under `ctx.trees`
##   (`~/.cache/legion/worktrees/<home>/<id>-wt`), outside any repository
##   (items from before have it here). legion's files for agents go in `wt/.legion/` (the spec, the
##   brief, diffs, check output) and the checks' script in `wt/.checks/`;
##   neither is ever committed.
## - `spec/`: legion's own copies of SPEC.md, brief.md and checks.md.
## - `checks/`: the approved checks: `files/<path>` and `check.sh`.
## - `logs/`: every agent's reply, and the checks' output.
## - scratch checkouts of the base commit for the scout, spec agent and
##   check writer, removed after their step.
##
## Agents can write anything in the trees they work in, so legion's own
## file operations there run sandboxed (`malachi -exec`: a link an agent left
## cannot point a write elsewhere), and its git commands run without hooks.
Work := [].{

	## `roles`: where prompts that replace the built-in ones live.
	## `serving`: legion's pages are up, so waits keep them live (`Site.tick!`);
	## `doing`: the item and step in progress, for them.
	## What steps run with. `model` is legion's `--model`, for profiles that
	## name none; `profiles` and `node` (the step's) choose each agent's.
	## `gate`: the item's project's quality gate ("" for none). `trees`: where
	## worktrees and scratch checkouts go (`trees_for!`), outside every
	## repository: tools that look up through parent directories (cargo's
	## workspaces, go.work) must not find the one legion's home is in.
	Ctx : {
		home : Str,
		trees : Str,
		model : Str,
		gate : Str,
		roles : Str,
		agent_timeout_s : U64,
		checks_timeout_s : U64,
		serving : Bool,
		doing : Pages.Doing,
		profiles : List(Profiles.Profile),
		node : Workflow.Node,
		## A model for this step's agents whatever their profile says (a
		## chase's own); "" for none.
		chosen_model : Str,
	}

	dir : Ctx, Pipeline.Item -> Str
	dir = |ctx, it| "${ctx.home}/items/${it.id}"

	wt : Ctx, Pipeline.Item -> Str
	wt = |ctx, it| "${dir(ctx, it)}/wt"

	spec_dir : Ctx, Pipeline.Item -> Str
	spec_dir = |ctx, it| "${dir(ctx, it)}/spec"

	checks_dir : Ctx, Pipeline.Item -> Str
	checks_dir = |ctx, it| "${dir(ctx, it)}/checks"

	logs_dir : Ctx, Pipeline.Item -> Str
	logs_dir = |ctx, it| "${dir(ctx, it)}/logs"

	branch : Pipeline.Item -> Str
	branch = |it| "legion/${it.id}"

	# ---- commands and files ----------------------------------------------

	run! : Cmd.Spec => Try(Cmd.Output, [WorkFailed(Str)])
	run! = |spec|
		match Cmd.run!(spec) {
			Ok(out) => Ok(out)
			Err(CmdFailed(msg)) => Err(WorkFailed(msg))
			Err(CmdTimedOut) => Err(WorkFailed("${spec.program} timed out after ${spec.timeout_s.to_str()}s"))
		}

	## `run!` for a command that takes a while: the pages stay live, saying
	## `what` runs, and a steering note that ends the attempt interrupts it
	## (it then fails with `cut_note`).
	run_watched! : Ctx, Str, Cmd.Spec => Try(Cmd.Output, [WorkFailed(Str)])
	run_watched! = |ctx, what, spec| {
		doing = { ..ctx.doing, what: "${ctx.doing.what}: ${what}", since_ms: if ctx.doing.since_ms > 0 ctx.doing.since_ms else Clock.now_ms!({}) }
		if ctx.serving Site.tick!(ctx.home, ctx.model, doing) else {}
		job = Cmd.start!(spec)
		var $cut = False
		var $result = Err(WorkFailed("not started"))
		var $waiting = True
		while $waiting {
			match job.wait_for!(1000) {
				Err(Running) => {
					if ctx.serving Site.glance!(ctx.home, ctx.model, doing) else {}
					if !$cut and Site.cut!(ctx.home, ctx.doing.id) {
						$cut = True
						job.cancel!()
					}
				}
				Ok(out) => {
					$result = Ok(out)
					$waiting = False
				}
				Err(CmdFailed(msg)) => {
					$result = Err(WorkFailed(if $cut cut_note else msg))
					$waiting = False
				}
				Err(CmdTimedOut) => {
					$result = Err(WorkFailed("${spec.program} timed out after ${spec.timeout_s.to_str()}s"))
					$waiting = False
				}
			}
		}
		$result
	}

	exec! : Cmd.Spec => Try(Str, [WorkFailed(Str)])
	exec! = |spec|
		match Cmd.exec!(spec) {
			Ok(out) => Ok(out)
			Err(CmdFailed(msg)) => Err(WorkFailed(msg))
			Err(CmdTimedOut) => Err(WorkFailed("${spec.program} timed out after ${spec.timeout_s.to_str()}s"))
		}

	## git in `cwd`, never running hooks or an fsmonitor an agent planted.
	git! : Str, List(Str) => Try(Str, [WorkFailed(Str)])
	git! = |cwd, args| exec!({ ..Cmd.new("git", ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false"].concat(args)), cwd })

	## A bash script, sandboxed: it may write only in `cwd`, and read the
	## `readable` directories besides malachi's defaults.
	script! : Str, List(Str), Str, List(Str) => Try(Str, [WorkFailed(Str)])
	script! = |cwd, readable, body, args| {
		out = run!({ ..Cmd.new("bash", ["-c", body, "legion"].concat(args)), cwd, sandbox: True, readable })?
		if out.code == 0 {
			Ok(out.stdout)
		} else {
			Err(WorkFailed("a file operation of legion's in ${cwd} failed: ${out.stderr.trim()}"))
		}
	}

	sh! : List(Str) => Try({}, [WorkFailed(Str)])
	sh! = |argv|
		match argv {
			[program, .. as args] => exec!(Cmd.new(program, args)).map_ok(|_| {})
			[] => Ok({})
		}

	read! : Str => Try(Str, [WorkFailed(Str)])
	read! = |path|
		match File.read!(path) {
			Ok(text) => Ok(text)
			Err(Missing) => Err(WorkFailed("there is no ${path}"))
			Err(FileErr(msg)) => Err(WorkFailed(msg))
		}

	## The file's text, or "" when there is none.
	read_or_empty! : Str => Str
	read_or_empty! = |path| File.read!(path) ?? ""

	exists! : Str => Bool
	exists! = |path|
		match Cmd.run!(Cmd.new("test", ["-e", path])) {
			Ok(out) => out.code == 0
			Err(_) => False
		}

	## Write into legion's own directories (never into a tree an agent wrote).
	write! : Str, Str => Try({}, [WorkFailed(Str)])
	write! = |path, text|
		match File.write!(path, text) {
			Ok({}) => Ok({})
			Err(FileErr(msg)) => Err(WorkFailed(msg))
		}

	## Copy one of legion's files into a tree an agent works in, replacing
	## whatever is at `dest`, sandboxed to that tree.
	place! : Str, Str, Str => Try({}, [WorkFailed(Str)])
	place! = |tree, src, dest| {
		body =
			\\set -eu
			\\rm -rf -- "$2"
			\\mkdir -p -- "$(dirname -- "$2")"
			\\cp -- "$1" "$2"
		_ = script!(tree, [parent(src)], body, [src, dest])?
		Ok({})
	}

	# ---- worktrees -------------------------------------------------------

	## Where worktrees go for legion's home `home`: `$LEGION_WORKTREES`, else
	## `~/.cache/legion/worktrees`, in a directory named after the home (so
	## two homes' item ids never meet).
	trees_for! : Str => Str
	trees_for! = |home| {
		script = "if [ -n \"$LEGION_WORKTREES\" ]; then echo \"$LEGION_WORKTREES\"; else echo \"$HOME/.cache/legion/worktrees\"; fi"
		root = (exec!(Cmd.new("bash", ["-c", script])) ?? "").trim()
		key = home.drop_prefix("/").replace_each("/", "-")
		if root == "" "" else "${root}/${key}"
	}

	## Where a tree of the item's really is: under `ctx.trees`, or in its
	## directory for a context with none.
	tree_path : Ctx, Pipeline.Item, Str -> Str
	tree_path = |ctx, it, name|
		if ctx.trees == "" "${dir(ctx, it)}/${name}" else "${ctx.trees}/${it.id}-${name}"

	## The item's worktree, made on first use from the repository's HEAD;
	## its base commit goes in the journal. It is made under `ctx.trees`,
	## and `wt` (where legion's code and older items' worktrees are) links
	## to it.
	ensure_worktree! : Ctx, Pipeline.Item => Try({ base : Str, made : Bool }, [WorkFailed(Str)])
	ensure_worktree! = |ctx, it| {
		path = wt(ctx, it)
		if exists!("${path}/.git") {
			base = if it.base != "" it.base else git!(path, ["rev-parse", "HEAD"])?.trim()
			Ok({ base, made: it.base == "" })
		} else {
			base = git!(it.repo, ["rev-parse", "HEAD"])?.trim()
			sh!(["mkdir", "-p", dir(ctx, it), spec_dir(ctx, it), logs_dir(ctx, it)])?
			real = tree_path(ctx, it, "wt")
			if real != path {
				# A link left by a worktree that went (a failed preflight).
				_ = sh!(["rm", "-f", path])
				drop!(it, real)
				sh!(["mkdir", "-p", ctx.trees])?
			}
			_ = git!(it.repo, ["worktree", "add", "-q", "-b", branch(it), real, base])?
			if real != path sh!(["ln", "-s", real, path])? else {}
			Ok({ base, made: True })
		}
	}

	## Undo `ensure_worktree!`: the worktree, its link and its branch.
	unmake_worktree! : Ctx, Pipeline.Item => {}
	unmake_worktree! = |ctx, it| {
		real = tree_path(ctx, it, "wt")
		drop!(it, real)
		_ = sh!(["rm", "-f", wt(ctx, it)])
		_ = git!(it.repo, ["branch", "-D", branch(it)])
		{}
	}

	## Put the worktree back to its commit: tracked files restored and
	## untracked ones removed (ignored ones, such as build caches, stay).
	clean! : Ctx, Pipeline.Item => Try({}, [WorkFailed(Str)])
	clean! = |ctx, it| {
		git_link_ok!(ctx, it)?
		_ = git!(wt(ctx, it), ["checkout", "--", "."])?
		_ = git!(wt(ctx, it), ["clean", "-fdq"])?
		Ok({})
	}

	## A scratch checkout of the base commit, for an agent whose changes to
	## the code are thrown away.
	scratch! : Ctx, Pipeline.Item, Str => Try(Str, [WorkFailed(Str)])
	scratch! = |ctx, it, name| {
		path = tree_path(ctx, it, name)
		sh!(["mkdir", "-p", if ctx.trees == "" dir(ctx, it) else ctx.trees])?
		drop!(it, path)
		_ = git!(it.repo, ["worktree", "add", "-q", "--detach", path, it.base])?
		Ok(path)
	}

	drop! : Pipeline.Item, Str => {}
	drop! = |it, path| {
		_ = git!(it.repo, ["worktree", "remove", "--force", path])
		_ = git!(it.repo, ["worktree", "prune"])
		_ = sh!(["rm", "-rf", path])
		{}
	}

	## Refuse a worktree whose `.git` no longer points into the repository:
	## an agent could swap in a repository of its own, config and all, for
	## legion's git commands to obey.
	git_link_ok! : Ctx, Pipeline.Item => Try({}, [WorkFailed(Str)])
	git_link_ok! = |ctx, it| {
		link = read!("${wt(ctx, it)}/.git")?.trim()
		if link.starts_with("gitdir: ${it.repo}/.git/worktrees/") {
			Ok({})
		} else {
			Err(WorkFailed("the worktree's .git link was changed; refusing to run git in it"))
		}
	}

	## Stage the worktree's changes, never legion's `.checks/` and `.legion/`.
	stage! : Ctx, Pipeline.Item => Try({}, [WorkFailed(Str)])
	stage! = |ctx, it| {
		git_link_ok!(ctx, it)?
		_ = git!(wt(ctx, it), ["add", "-A", "--", ".", ":(exclude).checks", ":(exclude).legion"])?
		Ok({})
	}

	## Which of `paths` differ in the worktree from what is staged (changed,
	## deleted, or new).
	unstaged! : Ctx, Pipeline.Item, List(Str) => Try(List(Str), [WorkFailed(Str)])
	unstaged! = |ctx, it, paths|
		if paths.is_empty() {
			Ok([])
		} else {
			git_link_ok!(ctx, it)?
			out = git!(wt(ctx, it), ["ls-files", "--modified", "--others", "--"].concat(paths))?
			Ok(Str.split_on(out, "\n").keep_if(|f| f != ""))
		}

	## The worktree's changes since the base, new files included.
	diff! : Ctx, Pipeline.Item => Try(Str, [WorkFailed(Str)])
	diff! = |ctx, it| {
		stage!(ctx, it)?
		git!(wt(ctx, it), ["diff", "--cached", it.base])
	}

	commit! : Ctx, Pipeline.Item, Str => Try({}, [WorkFailed(Str)])
	commit! = |ctx, it, message| {
		stage!(ctx, it)?
		_ = git!(wt(ctx, it), ["commit", "-q", "--allow-empty", "-m", message])?
		Ok({})
	}

	## Put legion's copies of the spec and the brief in `tree/.legion/`.
	share_spec! : Ctx, Pipeline.Item, Str => Try({}, [WorkFailed(Str)])
	share_spec! = |ctx, it, tree| {
		for name in ["SPEC.md", "brief.md", "checks.md"] {
			src = "${spec_dir(ctx, it)}/${name}"
			if exists!(src) {
				place!(tree, src, ".legion/${name}")?
			}
		}
		Ok({})
	}

	# ---- checks ----------------------------------------------------------

	## The approved test files, relative to the repository root.
	check_files! : Ctx, Pipeline.Item => Try(List(Str), [WorkFailed(Str)])
	check_files! = |ctx, it| {
		files = "${checks_dir(ctx, it)}/files"
		if exists!(files) {
			out = exec!(Cmd.new("find", [files, "-type", "f", "-printf", "%P\\n"]))?
			Ok(Str.split_on(out, "\n").keep_if(|f| f != ""))
		} else {
			Ok([])
		}
	}

	## Put the approved checks into `tree`, and return what was there and
	## different beforehand: the test files changed (or, with `missing`,
	## gone) and a replaced `.checks/check.sh`. That is tampering, when the
	## tree is the builder's.
	install_checks! : Ctx, Pipeline.Item, Str, Bool => Try(List(Str), [WorkFailed(Str)])
	install_checks! = |ctx, it, tree, missing| {
		files = check_files!(ctx, it)?
		body =
			\\set -eu
			\\src="$1"; missing="$2"; shift 2
			\\for f in "$@"; do
			\\  if [ -e "$f" ] || [ -L "$f" ]; then
			\\    if [ -L "$f" ] || ! cmp -s -- "$src/files/$f" "$f"; then echo "$f"; fi
			\\  elif [ "$missing" = 1 ]; then echo "$f"; fi
			\\  rm -rf -- "$f"
			\\  mkdir -p -- "$(dirname -- "$f")"
			\\  cp -- "$src/files/$f" "$f"
			\\done
			\\if [ -f "$src/check.sh" ]; then
			\\  if [ -e .checks ] && { [ -L .checks ] || [ ! -d .checks ]; }; then rm -rf -- .checks; echo .checks; fi
			\\  s=.checks/check.sh
			\\  if [ -e "$s" ] || [ -L "$s" ]; then
			\\    if [ -L "$s" ] || ! cmp -s -- "$src/check.sh" "$s"; then echo "$s"; fi
			\\  fi
			\\  rm -rf -- "$s"; mkdir -p .checks; cp -- "$src/check.sh" "$s"; chmod +x "$s"
			\\fi
		out = script!(tree, [checks_dir(ctx, it)], body, [checks_dir(ctx, it), if missing "1" else "0"].concat(files))?
		Ok(Str.split_on(out, "\n").keep_if(|f| f != ""))
	}

	## Make the files the check writer left in `checkout` the item's checks,
	## replacing the ones before; problems are files legion refused.
	collect_checks! : Ctx, Pipeline.Item, Str, List(Str) => Try(List(Str), [WorkFailed(Str)])
	collect_checks! = |ctx, it, checkout, paths| {
		dest = checks_dir(ctx, it)
		old = check_files!(ctx, it)?
		sh!(["rm", "-rf", dest])?
		sh!(["mkdir", "-p", "${dest}/files"])?
		# Run in the checks directory, the only place it may write, reading
		# the checkout: a link there cannot point a write elsewhere.
		body =
			\\set -eu
			\\root="$(cd -- "$1" && pwd -P)"; shift
			\\for f in "$@"; do
			\\  real="$(realpath -e -- "$root/$f" 2>/dev/null || true)"
			\\  case "$real" in "$root"/*) ;; *) echo "- $f is not a file in the checkout; legion ignored it."; continue;; esac
			\\  if [ -L "$root/$f" ] || [ ! -f "$root/$f" ]; then echo "- $f is not a regular file; legion ignored it."; continue; fi
			\\  if [ "$f" = .checks/check.sh ]; then out="check.sh"; else out="files/$f"; fi
			\\  mkdir -p -- "$(dirname -- "$out")"
			\\  cp -- "$root/$f" "$out"
			\\done
		out = script!(dest, [checkout], body, [checkout].concat(paths))?
		refused = Str.split_on(out, "\n").keep_if(|l| l != "")
		# The builder's worktree gets the new checks now, so the next round
		# does not count old copies there as tampering.
		tree = wt(ctx, it)
		if exists!("${tree}/.git") {
			new = check_files!(ctx, it)?
			gone = old.keep_if(|f| !new.contains(f))
			if !gone.is_empty() {
				_ = script!(tree, [], "rm -f -- \"$@\"", gone)?
				{}
			}
			_ = install_checks!(ctx, it, tree, False)?
			{}
		}
		Ok(refused)
	}

	## Run the checks in `tree` (sandboxed: it may write only there and in a
	## private temp directory, with no network), after restoring the approved
	## ones. Returns whether they
	## passed, their output, and the tampering the restore undid.
	run_checks! : Ctx, Pipeline.Item, Str, Bool => Try({ passed : Bool, output : Str, tampered : List(Str) }, [WorkFailed(Str)])
	run_checks! = |ctx, it, tree, missing| {
		tampered = install_checks!(ctx, it, tree, missing)?
		out = run_watched!(ctx, "the checks are running", { ..Cmd.new("bash", [".checks/check.sh"]), cwd: tree, sandbox: True, timeout_s: ctx.checks_timeout_s })?
		Ok({ passed: out.code == 0, output: "${out.stdout}${out.stderr}\n[exit ${out.code.to_str()}]\n", tampered })
	}

	## Run the project's quality gate in `tree`, sandboxed like the checks.
	run_gate! : Ctx, Str => Try({ passed : Bool, output : Str }, [WorkFailed(Str)])
	run_gate! = |ctx, tree| {
		out = run_watched!(ctx, "the quality gate is running", { ..Cmd.new("bash", ["-c", ctx.gate]), cwd: tree, sandbox: True, timeout_s: ctx.checks_timeout_s })?
		Ok({ passed: out.code == 0, output: "$ ${ctx.gate}\n${out.stdout}${out.stderr}\n[exit ${out.code.to_str()}]\n" })
	}

	# ---- chasing a benchmark ---------------------------------------------

	## Run the chase's benchmark in `tree` (sandboxed like the checks) as
	## many times as it says, and take the median of the number it follows.
	## The output of every run is returned, for the logs.
	run_bench! : Ctx, Str, Pipeline.Chase => Try({ output : Str, value : Try({ value : F64, unit : Str }, [NoResult(Str)]) }, [WorkFailed(Str)])
	run_bench! = |ctx, tree, chase| {
		sel = Bench.selector(chase.metric)
		var $output = ""
		var $values = []
		var $unit = ""
		var $failure = ""
		var $n = 0
		while $n < (if chase.runs == 0 1 else chase.runs) and $failure == "" {
			$n = $n + 1
			out = run_watched!(ctx, "benchmark run ${$n.to_str()} of ${chase.runs.to_str()}", { ..Cmd.new("bash", ["-c", chase.bench]), cwd: tree, sandbox: True, timeout_s: ctx.checks_timeout_s })?
			$output = "${$output}$ ${chase.bench}   (run ${$n.to_str()})\n${out.stdout}${out.stderr}\n[exit ${out.code.to_str()}]\n\n"
			if out.code != 0 {
				$failure = "the benchmark failed (exit ${out.code.to_str()})"
			} else {
				match Bench.pick(Bench.parse("${out.stdout}\n${out.stderr}"), sel) {
					Ok(p) => {
						$values = $values.append(p.value)
						$unit = p.unit
					}
					Err(NoResult(why)) => { $failure = why }
				}
			}
		}
		value =
			if $failure != "" {
				Err(NoResult($failure))
			} else {
				match Bench.median($values) {
					Ok(v) => Ok({ value: v, unit: $unit })
					Err(Empty) => Err(NoResult("the benchmark gave no number"))
				}
			}
		Ok({ output: $output, value })
	}

	## The locked paths (git pathspecs) the worktree has changed since its
	## last commit: changed, deleted or new.
	locked_changes! : Ctx, Pipeline.Item, List(Str) => Try(List(Str), [WorkFailed(Str)])
	locked_changes! = |ctx, it, lock|
		if lock.is_empty() {
			Ok([])
		} else {
			git_link_ok!(ctx, it)?
			out = git!(wt(ctx, it), ["status", "--porcelain", "--untracked-files=all", "--"].concat(lock))?
			Ok(Str.split_on(out, "\n").keep_if(|l| l.count_utf8_bytes() > 3).map(|l| Str.from_utf8(l.to_utf8().drop_first(3)) ?? l))
		}

	## Whether the worktree has changes since its last commit (legion's own
	## files aside).
	changed! : Ctx, Pipeline.Item => Try(Bool, [WorkFailed(Str)])
	changed! = |ctx, it| {
		git_link_ok!(ctx, it)?
		out = git!(wt(ctx, it), ["status", "--porcelain", "--untracked-files=all", "--", ".", ":(exclude).checks", ":(exclude).legion"])?
		Ok(out.trim() != "")
	}

	## Undo everything since the worktree's last commit (ignored files, such
	## as build caches, stay).
	undo! : Ctx, Pipeline.Item => Try({}, [WorkFailed(Str)])
	undo! = |ctx, it| {
		git_link_ok!(ctx, it)?
		_ = git!(wt(ctx, it), ["reset", "-q", "--hard", "HEAD"])?
		_ = git!(wt(ctx, it), ["clean", "-fdq", "--", ".", ":(exclude).legion"])?
		Ok({})
	}

	## Drop the worktree's last commit (an attempt not kept) and everything
	## since.
	drop_commit! : Ctx, Pipeline.Item => Try({}, [WorkFailed(Str)])
	drop_commit! = |ctx, it| {
		git_link_ok!(ctx, it)?
		_ = git!(wt(ctx, it), ["reset", "-q", "--hard", "HEAD~1"])?
		_ = git!(wt(ctx, it), ["clean", "-fdq", "--", ".", ":(exclude).legion"])?
		Ok({})
	}

	## How many commits the worktree has on the base.
	ahead! : Ctx, Pipeline.Item => Try(U64, [WorkFailed(Str)])
	ahead! = |ctx, it| {
		git_link_ok!(ctx, it)?
		Ok(U64.from_str(git!(wt(ctx, it), ["rev-list", "--count", "${it.base}..HEAD"])?.trim()) ?? 0)
	}

	## What the worktree's last commit changed.
	last_diff! : Ctx, Pipeline.Item => Try(Str, [WorkFailed(Str)])
	last_diff! = |ctx, it| {
		git_link_ok!(ctx, it)?
		git!(wt(ctx, it), ["diff", "HEAD~1", "HEAD"])
	}

	## Drop any commit beyond the `kept` ones on the base: an attempt that
	## legion committed but never finished measuring (it stopped midway).
	## Whether it dropped any.
	settle! : Ctx, Pipeline.Item, U64 => Try(Bool, [WorkFailed(Str)])
	settle! = |ctx, it, kept| {
		git_link_ok!(ctx, it)?
		tree = wt(ctx, it)
		count = U64.from_str(git!(tree, ["rev-list", "--count", "${it.base}..HEAD"])?.trim()) ?? kept
		if count > kept {
			_ = git!(tree, ["reset", "-q", "--hard", "HEAD~${(count - kept).to_str()}"])?
			_ = git!(tree, ["clean", "-fdq", "--", ".", ":(exclude).legion"])?
			Ok(True)
		} else {
			_ = git!(tree, ["reset", "-q", "--hard", "HEAD"])?
			_ = git!(tree, ["clean", "-fdq", "--", ".", ":(exclude).legion"])?
			Ok(False)
		}
	}

	# ---- agents ----------------------------------------------------------

	## What each role's agent may do; legion's registry. Every agent gets
	## only these built-in tools and no MCP servers.
	Setup : { tools : List(Str), thinking : Str, plan_mode : Bool }

	setup : Str -> Setup
	setup = |role|
		match role {
			# Read-only: its brief is its final reply, which legion saves.
			"scout" => { tools: ["read", "grep", "glob"], thinking: "low", plan_mode: False }
			# No bash: it reads the code and writes the spec; the check writer
			# turns the spec into tests and runs them.
			"spec" => { tools: ["read", "grep", "glob", "write", "edit"], thinking: "medium", plan_mode: False }
			# bash, sandboxed, in a clean checkout of the base commit: it runs
			# what it writes. legion keeps only the new files it leaves there.
			"checker" => { tools: ["read", "grep", "glob", "bash", "edit", "write"], thinking: "medium", plan_mode: False }
			"builder" => { tools: ["read", "grep", "glob", "bash", "edit", "write", "jobs"], thinking: "medium", plan_mode: False }
			# Judges the work it must not change: plan mode makes the worktree
			# read-only, while its commands can still build and test.
			"verifier" => { tools: ["read", "grep", "glob", "bash"], thinking: "medium", plan_mode: True }
			# Read-only, and handed the request, spec and diff in its prompt.
			"reviewer" => { tools: ["read", "grep", "glob"], thinking: "medium", plan_mode: False }
			# Works like the builder: it edits, and runs the benchmark to try ideas.
			"chaser" => { tools: ["read", "grep", "glob", "bash", "edit", "write", "jobs"], thinking: "medium", plan_mode: False }
			# A goal's agents. The checklist writer and the judge must not change
			# the work, as the verifier; the worker is a builder.
			"drafter" => { tools: ["read", "grep", "glob", "bash"], thinking: "medium", plan_mode: True }
			"worker" => { tools: ["read", "grep", "glob", "bash", "edit", "write", "jobs"], thinking: "medium", plan_mode: False }
			"judge" => { tools: ["read", "grep", "glob", "bash"], thinking: "medium", plan_mode: True }
			_ => { tools: [], thinking: "", plan_mode: False }
		}

	## The role's agent, in `cwd`: its prompt (`Roles`, or roles/<role>.md
	## in legion's home in its place) opens the
	## system prompt, with the role's tools, on the profile the step's node
	## gives the role.
	## Start a role's agent in `cwd`; with it, the model it was given.
	start! : Ctx, Str, Str => Try({ agent : Agent, model : Str }, [WorkFailed(Str)])
	start! = |ctx, role, cwd| {
		text = prompt!(ctx, role)?
		profile =
			match Profiles.for_role(ctx.profiles, ctx.node, role) {
				Ok(p) => p
				Err(NoProfile(name)) => return Err(WorkFailed("the ${role} at ${ctx.node.name} uses profile ${name}, which is not in profiles.json"))
			}
		cfg = configure(ctx, role, profile, { ..Agent.config, cwd, session: False, role: without_comment(text), no_mcp: True })
		match Agent.spawn!(cfg) {
			Ok(agent) => Ok({ agent, model: cfg.model })
			Err(SpawnFailed(msg)) => Err(WorkFailed("starting the ${role}: ${msg}"))
		}
	}

	## The role's prompt: legion's home's `roles/<role>.md` if there is one,
	## else the one built in.
	prompt! : Ctx, Str => Try(Str, [WorkFailed(Str)])
	prompt! = |ctx, role| {
		path = "${ctx.roles}/${role}.md"
		match File.read!(path) {
			Ok(text) => Ok(text)
			Err(FileErr(msg)) => Err(WorkFailed(msg))
			Err(Missing) =>
				match Roles.builtin(role) {
					Ok(text) => Ok(text)
					Err(NoRole) => Err(WorkFailed("legion has no prompt for the ${role}; write one at ${path}"))
				}
		}
	}

	## An agent's settings: the role's tools and workspace, and the profile's
	## model and harness settings, with legion's defaults where it has none.
	configure : Ctx, Str, Profiles.Profile, Agent.Config -> Agent.Config
	configure = |ctx, role, p, cfg| {
		s = setup(role)
		{
			..cfg,
			tools: s.tools,
			plan_mode: s.plan_mode,
			model: if ctx.chosen_model != "" ctx.chosen_model else if p.model != "" p.model else ctx.model,
			thinking: if p.thinking != "" p.thinking else s.thinking,
			timeout_s: if p.timeout_s > 0 p.timeout_s else ctx.agent_timeout_s,
			max_turns: p.max_turns,
			max_tool_calls: p.max_tool_calls,
			max_cost: p.max_cost,
			network: p.network,
		}
	}

	## What an agent's run spent, for the journal.
	spent! : Agent => Pipeline.Spent
	spent! = |agent| {
		u = agent.usage!()
		{ model: u.model, turns: u.turns, tokens: u.tokens, cost_micros: (u.cost * 1_000_000.0 + 0.5).to_u64_wrap(), ms: u.ms }
	}

	ask! : Ctx, Str, Str, Str => Try({ reply : Str, spent : Pipeline.Spent }, [WorkFailed(Str)])
	ask! = |ctx, role, cwd, task| {
		got = try_ask!(ctx, role, cwd, task)?
		match got.reply {
			Ok(reply) => Ok({ reply, spent: got.spent })
			Err(why) => Err(WorkFailed("the ${role}: ${why}"))
		}
	}

	## `ask!`, with what the run spent even when it failed or was stopped
	## (`stopped_note`, `cut_note`).
	try_ask! : Ctx, Str, Str, Str => Try({ reply : Try(Str, Str), spent : Pipeline.Spent }, [WorkFailed(Str)])
	try_ask! = |ctx, role, cwd, task| {
		{ agent, model } = start!(ctx, role, cwd)?
		reply =
			match agent.prompt!(task) {
				Ok({}) =>
					match wait!(ctx, role, agent, model) {
						Ok(text) => Ok(text)
						Err(PromptFailed(msg)) => Err(msg)
						Err(RunFailed(msg)) => Err(msg)
					}
				Err(PromptFailed(msg)) => Err(msg)
			}
		spent = spent!(agent)
		agent.close!()
		Ok({ reply, spent })
	}

	## Run a role's agent in `cwd` on `task`, asking for an answer that fits
	## `spec`; the answer, or why there is none, comes with its reply.
	ask_for! : Ctx, Str, Str, Str, Agent.AnswerSpec => Try({ reply : Str, answer : Try(JsonValue, [NoAnswer(Str)]), spent : Pipeline.Spent }, [WorkFailed(Str)])
	ask_for! = |ctx, role, cwd, task, spec| {
		got = try_ask_for!(ctx, role, cwd, task, spec)?
		match got.reply {
			Ok(reply) => Ok({ reply, answer: got.answer, spent: got.spent })
			Err(why) => Err(WorkFailed("the ${role}: ${why}"))
		}
	}

	## `ask_for!`, with what the run spent even when it failed or was
	## stopped, as `try_ask!`.
	try_ask_for! : Ctx, Str, Str, Str, Agent.AnswerSpec => Try({ reply : Try(Str, Str), answer : Try(JsonValue, [NoAnswer(Str)]), spent : Pipeline.Spent }, [WorkFailed(Str)])
	try_ask_for! = |ctx, role, cwd, task, spec| {
		{ agent, model } = start!(ctx, role, cwd)?
		reply =
			match agent.prompt_for!(task, spec) {
				Ok({}) =>
					match wait!(ctx, role, agent, model) {
						Ok(text) => Ok(text)
						Err(PromptFailed(msg)) => Err(msg)
						Err(RunFailed(msg)) => Err(msg)
					}
				Err(PromptFailed(msg)) => Err(msg)
			}
		answer = if reply.is_ok() agent.answer!() else Err(NoAnswer("its run failed"))
		spent = spent!(agent)
		agent.close!()
		Ok({ reply, answer, spent })
	}

	## Wait for the agent's run, keeping legion's pages live meanwhile when
	## they are up.
	wait! : Ctx, Str, Agent, Str => Try(Str, [PromptFailed(Str), RunFailed(Str)])
	wait! = |ctx, role, agent, model| {
		since_ms = if ctx.doing.since_ms > 0 ctx.doing.since_ms else Clock.now_ms!({})
		# Its model's id, as a finished run shows it, until a reply names it.
		given = (Str.split_first(model, "/").map_ok(|m| m.after)) ?? model
		var $stopped = ""
		var $result = Err(RunFailed("not started"))
		var $waiting = True
		while $waiting {
			spent = spent!(agent)
			doing = {
				..ctx.doing,
				what: "${ctx.doing.what}: the ${role} is working",
				agent: role,
				spent: { ..spent, model: if spent.model == "" given else spent.model },
				since_ms,
			}
			stop = ctx.serving and Site.watch!(ctx.home, ctx.model, doing)
			if $stopped == "" {
				$stopped = if stop stopped_note else if Site.cut!(ctx.home, ctx.doing.id) cut_note else ""
				if $stopped != "" {
					_ = agent.abort!()
					{}
				}
			}
			match agent.wait_for!(1000) {
				# A stopped agent's run ends like any other, with what it said
				# so far: it is still a stopped run.
				Ok(text) => {
					$result = if $stopped != "" Err(RunFailed($stopped)) else Ok(text)
					$waiting = False
				}
				Err(RunFailed(msg)) => {
					$result = Err(RunFailed(if $stopped != "" $stopped else msg))
					$waiting = False
				}
				Err(TimedOut) => {}
			}
		}
		$result
	}

	## Why an agent's run failed when someone stopped it from its page.
	stopped_note : Str
	stopped_note = "stopped from its page"

	## Why an agent or a command ended when a steering note ended the
	## attempt.
	cut_note : Str
	cut_note = "ended early by a steering note"

	## A role file's text without the provenance comment that opens it.
	without_comment : Str -> Str
	without_comment = |text|
		if text.starts_with("<!--") {
			match Str.split_first(text, "-->") {
				Ok({ before: _, after }) => after.trim()
				Err(_) => text
			}
		} else {
			text.trim()
		}

	## The directory a path is in.
	parent : Str -> Str
	parent = |path| {
		parts = Str.split_on(path, "/")
		if parts.len() <= 1 "." else Str.join_with(parts.drop_last(1), "/")
	}
}
