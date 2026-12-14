import pf.Cmd
import pf.File
import pf.JsonValue

## A repository's own quality gate: the command its CI would run (its
## tests, vet, lint). legion runs it first, on the base commit before any
## agent starts (a repository that fails it gets no work order: every round
## would fail it), then on each round's work beside the acceptance checks.
## Work does not pass while the gate fails.
##
## A project's gate is detected when its first work order starts, as
## malachi-legion detects it: a `ci`, `check` or `test` recipe in its
## justfile, else such a target in its Makefile, else the language's own
## (`go vet` and `go test`, `cargo test`, `npm test`). "" is no gate.
## The gate runs sandboxed with no network, so it must work from what is on
## disk.
Gate := [].{

	## What detection looks at: the justfile's text (any of justfile,
	## Justfile, .justfile), the Makefile's, whether there is a go.mod or a
	## Cargo.toml, and package.json's text ("" for each missing file).
	Found : { justfile : Str, makefile : Str, go : Bool, cargo : Bool, package_json : Str }

	## The gate to suggest, and why.
	suggest : Found -> { cmd : Str, why : Str }
	suggest = |f|
		match recipe(f.justfile) {
			Ok(r) => { cmd: "just ${r}", why: "the justfile's ${r} recipe" }
			Err(NoRecipe) =>
				match recipe(f.makefile) {
					Ok(r) => { cmd: "make ${r}", why: "the Makefile's ${r} target" }
					Err(NoRecipe) =>
						if f.go {
							{ cmd: "go vet ./... && go test ./...", why: "go.mod, with no just or make target" }
						} else if f.cargo {
							{ cmd: "cargo test --offline", why: "Cargo.toml, with no just or make target" }
						} else if npm_test(f.package_json) {
							{ cmd: "npm test", why: "package.json's test script, with no just or make target" }
						} else {
							{ cmd: "", why: "nothing found: work is judged by its checks alone" }
						}
				}
		}

	## The gate to suggest for the repository at `top`, from its files.
	detect! : Str => { cmd : Str, why : Str }
	detect! = |top| {
		text! = |name| File.read!("${top}/${name}") ?? ""
		has! = |name|
			match Cmd.run!(Cmd.new("test", ["-e", "${top}/${name}"])) {
				Ok(out) => out.code == 0
				Err(_) => False
			}
		var $justfile = ""
		for name in ["justfile", "Justfile", ".justfile"] {
			if $justfile == "" {
				$justfile = text!(name)
			}
		}
		suggest({ justfile: $justfile, makefile: text!("Makefile"), go: has!("go.mod"), cargo: has!("Cargo.toml"), package_json: text!("package.json") })
	}

	## The first of ci, check, test that a justfile or Makefile defines: a
	## line `name:` or `name args:` (`@name` in a justfile), not `name :=`.
	recipe : Str -> Try(Str, [NoRecipe])
	recipe = |text| {
		lines = Str.split_on(text, "\n").map(|l| l.drop_prefix("@"))
		match ["ci", "check", "test"].find_first(|name| lines.any(|l| defines(l, name))) {
			Ok(name) => Ok(name)
			Err(_) => Err(NoRecipe)
		}
	}

	defines : Str, Str -> Bool
	defines = |line, name|
		if !line.starts_with(name) {
			False
		} else {
			rest = line.drop_prefix(name)
			if rest.starts_with(":") {
				!rest.starts_with(":=")
			} else if rest.starts_with(" ") or rest.starts_with("\t") {
				match Str.split_first(rest, ":") {
					Ok(parts) => !parts.before.contains("=") and !parts.after.starts_with("=")
					Err(_) => False
				}
			} else {
				False
			}
		}

	npm_test : Str -> Bool
	npm_test = |text|
		match JsonValue.parse(text) {
			Ok(pkg) => {
				t = pkg.field("scripts").text_of("test")
				t != "" and !t.contains("no test specified")
			}
			Err(_) => False
		}
}

nothing : Gate.Found
nothing = { justfile: "", makefile: "", go: False, cargo: False, package_json: "" }

expect Gate.recipe("build:\n\tcargo build\n\ntest: build\n\tcargo test\n") == Ok("test")
expect Gate.recipe("test *args: build\n  cargo test {{args}}\nci:\n  just test\n") == Ok("ci")
expect Gate.recipe("@check:\n  go vet ./...\n") == Ok("check")
# Variables and other recipes that start with the name do not count.
expect Gate.recipe("test := \"x\"\ntests:\n  go test\ntest_all:\n  go test\n") == Err(NoRecipe)
expect Gate.recipe("") == Err(NoRecipe)
expect Gate.suggest({ ..nothing, justfile: "test:\n  x\n", go: True }).cmd == "just test"
expect Gate.suggest({ ..nothing, makefile: "check: lint\n\tgo test ./...\n", go: True }).cmd == "make check"
expect Gate.suggest({ ..nothing, go: True }).cmd == "go vet ./... && go test ./..."
expect Gate.suggest({ ..nothing, cargo: True }).cmd == "cargo test --offline"
expect Gate.suggest({ ..nothing, package_json: "{\"scripts\": {\"test\": \"vitest run\"}}" }).cmd == "npm test"
expect Gate.suggest({ ..nothing, package_json: "{\"scripts\": {\"test\": \"echo \\\"Error: no test specified\\\" && exit 1\"}}" }).cmd == ""
expect Gate.suggest(nothing).cmd == ""
