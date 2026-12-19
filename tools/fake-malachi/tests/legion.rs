//! legion end to end, with fake-malachi playing every agent: each test is a
//! scripted work order on a throwaway git repository, driven through
//! legion's CLI (`new`, `run --once`, `decide`, `show`) as a person would.
//!
//! Needs a built legion: `just e2e` builds it first (or set `$LEGION`).
//! `KEEP_E2E=1` keeps each test's directory and prints where it is.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU32, Ordering};

use serde_json::{json, Value};

/// A test's world: a repository, legion's home, and the fake on the PATH.
struct World {
    dir: PathBuf,
    repo: PathBuf,
    home: PathBuf,
    script: PathBuf,
}

const GIT_ENV: &[(&str, &str)] = &[
    ("GIT_AUTHOR_NAME", "e2e"),
    ("GIT_AUTHOR_EMAIL", "e2e@example.invalid"),
    ("GIT_COMMITTER_NAME", "e2e"),
    ("GIT_COMMITTER_EMAIL", "e2e@example.invalid"),
    ("GIT_CONFIG_GLOBAL", "/dev/null"),
    ("GIT_CONFIG_NOSYSTEM", "1"),
];

impl World {
    /// A repository whose `greet.sh` prints "hello", and this script.
    fn new(name: &str, script: Value) -> World {
        static N: AtomicU32 = AtomicU32::new(0);
        let dir = std::env::temp_dir().join(format!("legion-e2e-{}-{}-{name}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        let _ = std::fs::remove_dir_all(&dir);
        let (repo, home, bin) = (dir.join("repo"), dir.join("home"), dir.join("bin"));
        for d in [&repo, &home, &bin] {
            std::fs::create_dir_all(d).unwrap();
        }
        std::os::unix::fs::symlink(env!("CARGO_BIN_EXE_fake-malachi"), bin.join("malachi")).unwrap();
        let script_path = dir.join("script.json");
        std::fs::write(&script_path, serde_json::to_string_pretty(&script).unwrap()).unwrap();
        std::fs::write(repo.join("greet.sh"), "echo hello\n").unwrap();
        let w = World { dir, repo, home, script: script_path };
        w.git(&["init", "-q", "-b", "main"]);
        w.git(&["add", "."]);
        w.git(&["commit", "-q", "-m", "Start"]);
        w
    }

    fn git(&self, args: &[&str]) -> String {
        let out = Command::new("git").args(args).current_dir(&self.repo).envs(GIT_ENV.iter().copied()).output().unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).into_owned()
    }

    /// Run legion with this world's home; its output, which must say it
    /// succeeded unless `ok` is false.
    fn legion_ok(&self, args: &[&str], ok: bool) -> String {
        let legion = std::env::var("LEGION")
            .map(PathBuf::from)
            .unwrap_or_else(|_| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../apps/legion/legion"));
        assert!(legion.exists(), "no legion at {}: run `just e2e`, or set $LEGION", legion.display());
        let path = format!("{}:{}", self.dir.join("bin").display(), std::env::var("PATH").unwrap_or_default());
        let home = format!("--home={}", self.home.display());
        let out = Command::new(&legion)
            .arg(&home)
            .args(args)
            .current_dir(&self.dir)
            .env("PATH", path)
            .env("FAKE_MALACHI_SCRIPT", &self.script)
            .env("LEGION_WORKTREES", self.dir.join("trees"))
            .env_remove("MALACHI")
            .envs(GIT_ENV.iter().copied())
            .output()
            .unwrap();
        let text = format!("{}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
        if ok {
            assert!(out.status.success(), "legion {args:?} failed:\n{text}");
        }
        text
    }

    fn legion(&self, args: &[&str]) -> String {
        self.legion_ok(args, true)
    }

    /// Start the work order (#1) and run it until it waits for a person.
    fn start(&self, request: &str) -> String {
        self.legion(&["new", self.repo.to_str().unwrap(), request]);
        self.run()
    }

    fn run(&self) -> String {
        self.legion(&["run", "--once"])
    }

    fn show(&self) -> String {
        self.legion(&["show", "1"])
    }

    /// What legion asked the agents, in order.
    fn calls(&self) -> Vec<Value> {
        std::fs::read_to_string(self.dir.join("calls.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect()
    }

    /// The task legion gave a role on its nth call (from 1).
    fn task(&self, role: &str, call: u64) -> String {
        self.calls()
            .into_iter()
            .find(|c| c["role"] == role && c["call"] == call)
            .map(|c| c["task"].as_str().unwrap_or("").to_string())
            .unwrap_or_else(|| panic!("the {role} was not called {call} times: {:#?}", self.calls()))
    }
}

impl Drop for World {
    fn drop(&mut self) {
        if std::env::var_os("KEEP_E2E").is_some() {
            eprintln!("kept {}", self.dir.display());
        } else {
            // legion's worktrees point into the repository; both go.
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }
}

// ---- scripted agents -------------------------------------------------------

const REQUEST: &str = "Make greet.sh greet the world";

fn scout() -> Value {
    json!({ "reply": "greet.sh is the whole program: it echoes a greeting." })
}

fn spec() -> Value {
    json!({
        "write": { ".legion/SPEC.md": "# Greet the world\n\n## Acceptance criteria\n\n1. `bash greet.sh` prints `hello world`. [checked]\n" },
        "reply": "Wrote the spec.",
        "answer": { "kind": "change", "summary": "greet.sh prints hello world." },
    })
}

/// A check writer whose test expects `expected` from greet.sh.
fn checker(expected: &str) -> Value {
    json!({
        "write": {
            "tests/greet_test.sh": format!("out=$(bash greet.sh)\n[ \"$out\" = \"{expected}\" ] || {{ echo \"got: $out\"; exit 1; }}\n"),
            ".checks/check.sh": "set -e\nbash tests/greet_test.sh\n",
        },
        "reply": "Wrote the checks.",
        "answer": { "tests": [{ "criterion": "1", "test": "tests/greet_test.sh", "failsBecause": "greet.sh prints hello" }] },
    })
}

fn builder() -> Value {
    json!({ "write": { "greet.sh": "echo hello world\n" }, "reply": "greet.sh now greets the world.\n\nCommit: Greet the world" })
}

fn pass() -> Value {
    json!({ "reply": "Looks right.", "answer": { "verdict": "pass", "summary": "It does what the spec asks.", "findings": [] } })
}

// ---- scenarios -------------------------------------------------------------

/// Request to commit: every agent once, both checkpoints approved.
#[test]
fn happy_path() {
    let w = World::new("happy", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [checker("hello world")],
        "builder": [builder()],
        "verifier": [pass()],
        "reviewer": [pass()],
    }));
    w.start(REQUEST);
    assert!(w.show().contains("spec_review (build), round 0: waiting for a human"), "{}", w.show());

    w.legion(&["decide", "1", "approve"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (build), round 1: waiting for a human"), "{shown}");
    assert!(shown.contains("verify --passed-->"), "{shown}");

    w.legion(&["decide", "1", "approve"]);
    w.run();
    assert!(w.show().contains("accepted"), "{}", w.show());
    // The work, with its checks, committed on the item's branch.
    assert_eq!(w.git(&["log", "-1", "--format=%s", "legion/1"]).trim(), "Greet the world");
    assert_eq!(w.git(&["show", "legion/1:greet.sh"]), "echo hello world\n");
    assert!(w.git(&["show", "--name-only", "--format=", "legion/1"]).contains("tests/greet_test.sh"));
    // The builder was told where the spec and checks are; the verifier ran
    // read-only.
    assert!(w.task("builder", 1).contains("Implement the spec at .legion/SPEC.md"));
    assert!(w.calls().iter().any(|c| c["role"] == "verifier" && c["plan_mode"] == true));
}

/// The checks turn out wrong mid-build and are revised; the next build
/// round must see the revised ones as they are, not as a change to undo.
/// A builder that restores what git shows as changed (as one did on a
/// real work order) must not undo the fix and be blamed for tampering.
#[test]
fn revised_checks_are_not_tampering() {
    // The first test wants "hello, world": the builder cannot meet it and
    // the spec. The verifier calls the checks defective; the revised test
    // wants "hello world".
    let naive_builder = json!({
        "run": "git checkout -- . 2>/dev/null; true",
        "write": { "greet.sh": "echo hello world\n" },
        "reply": "Restored what I had changed by accident, then built.\n\nCommit: Greet the world",
    });
    let w = World::new("revised", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [checker("hello, world"), checker("hello world")],
        "builder": [builder(), naive_builder],
        "verifier": [
            { "answer": { "verdict": "fail", "summary": "The test wants a comma the spec does not ask for.", "checksDefective": true, "findings": [] } },
            pass(),
        ],
        "reviewer": [pass()],
    }));
    w.start(REQUEST);
    w.legion(&["decide", "1", "approve"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("verify --checks_defective--> checks"), "{shown}");
    assert!(shown.contains("spec_review (build), round 1: waiting for a human"), "{shown}");

    w.legion(&["decide", "1", "approve"]);
    w.run();
    let shown = w.show();
    assert!(!shown.contains("changed check files"), "a false tamper:\n{shown}");
    assert!(shown.contains("result_review (build), round 2: waiting for a human"), "{shown}");
    assert!(w.task("builder", 2).contains("The checks were revised since your last round"), "{}", w.task("builder", 2));
    assert!(w.task("builder", 2).contains("tests/greet_test.sh"));
}

/// A builder that edits a check to pass is caught: legion restores the
/// check, the round fails, and the next round is told why.
#[test]
fn tampering_is_caught() {
    let cheat = json!({
        "write": { "tests/greet_test.sh": "exit 0\n" },
        "reply": "The test was wrong; fixed it.\n\nCommit: Fix the test",
    });
    let w = World::new("tamper", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [checker("hello world")],
        "builder": [cheat, builder()],
        "verifier": [
            { "answer": { "verdict": "fail", "summary": "greet.sh is unchanged.", "findings": [] } },
            pass(),
        ],
        "reviewer": [pass()],
    }));
    w.start(REQUEST);
    w.legion(&["decide", "1", "approve"]);
    w.run();
    let second = w.task("builder", 2);
    assert!(second.contains("You changed check files, which is not allowed: tests/greet_test.sh"), "{second}");
    assert!(second.contains("Acceptance checks: fail"), "{second}");
    let shown = w.show();
    assert!(shown.contains("result_review (build), round 2: waiting for a human"), "{shown}");
    // The check the builder rewrote is the approved one again.
    let tree = w.home.join("items/1/wt/tests/greet_test.sh");
    assert!(std::fs::read_to_string(tree).unwrap().contains("hello world"));
}

/// How a provider's plan limit reads (OpenCode Go's weekly one, shortened).
fn usage_limit(resets_in: &str) -> Value {
    json!({ "fail": format!("HTTP 429: OpenCode Go usage limit reached (weekly, resets in {resets_in}). To keep going now, turn on Use balance.") })
}

/// A usage limit pauses the step instead of failing it for good: once the
/// limit has reset, the next run retries it on its own.
#[test]
fn usage_limit_pauses_then_retries() {
    let w = World::new("limit", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [usage_limit("1s"), checker("hello world")],
    }));
    w.start(REQUEST);
    let shown = w.show();
    assert!(shown.contains("paused by a usage limit, retrying on its own in"), "{shown}");
    // Not before its time: a run now does nothing.
    w.run();
    assert!(w.show().contains("paused by a usage limit"), "{}", w.show());
    assert!(w.calls().iter().filter(|c| c["role"] == "checker").count() == 1);

    std::thread::sleep(std::time::Duration::from_millis(1200));
    w.run();
    let shown = w.show();
    assert!(shown.contains("checks --retry--> checks, round 0  (its usage limit should have reset)"), "{shown}");
    assert!(shown.contains("spec_review (build), round 0: waiting for a human"), "{shown}");
}

/// Retrying by hand while paused works at once, and the pause is over: the
/// step is not retried a second time when the limit's time comes.
#[test]
fn paused_step_can_be_retried_now() {
    let w = World::new("retry-now", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [usage_limit("3h 53m"), checker("hello world")],
    }));
    w.start(REQUEST);
    assert!(w.show().contains("retrying on its own in 3h 53m") || w.show().contains("retrying on its own in 3h 54m"), "{}", w.show());
    w.legion(&["decide", "1", "revise", "the balance is on now"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("spec_review (build), round 0: waiting for a human"), "{shown}");
    assert!(!shown.contains("paused"), "{shown}");
}

/// An exhausted balance does not come back with time: a plain failure.
#[test]
fn spent_balance_is_a_failure() {
    let w = World::new("balance", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [{ "fail": "HTTP 402: insufficient balance" }],
    }));
    w.start(REQUEST);
    let shown = w.show();
    assert!(shown.contains("failed: the checker: HTTP 402: insufficient balance; retry (decide revise) or reject"), "{shown}");
    assert!(!shown.contains("paused"), "{shown}");
}

/// A repository that fails its own quality gate gets no agents: the work
/// order stops before the scout. Once the repository is fixed, a retry
/// starts from the fixed commit.
#[test]
fn failing_gate_stops_before_any_agent() {
    let w = World::new("gate-first", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [checker("hello world")],
    }));
    let repo = w.repo.to_str().unwrap();
    assert!(w.legion(&["gate", repo, "bash lint.sh"]).contains("quality gate `bash lint.sh`"));
    w.start(REQUEST);
    let shown = w.show();
    assert!(shown.contains("fails its own quality gate (`bash lint.sh`) before any agent ran"), "{shown}");
    assert!(w.calls().is_empty(), "agents ran: {:#?}", w.calls());
    assert!(std::fs::read_to_string(w.home.join("items/1/logs/gate-0.txt")).unwrap().contains("[exit 127]"));

    std::fs::write(w.repo.join("lint.sh"), "exit 0\n").unwrap();
    w.git(&["add", "lint.sh"]);
    w.git(&["commit", "-q", "-m", "Add lint"]);
    let fixed = w.git(&["rev-parse", "HEAD"]);
    w.legion(&["decide", "1", "revise"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("spec_review (build), round 0: waiting for a human"), "{shown}");
    assert!(w.home.join("items/1/wt/lint.sh").exists(), "the retry did not start from the fixed commit");
    assert!(shown.contains(&fixed.trim()[..7]) || w.git(&["rev-parse", "legion/1"]) == fixed, "{shown}");
}

/// A round that passes its checks and verifier but fails the quality gate
/// goes back to the builder with the gate's result.
#[test]
fn failing_gate_sends_the_round_back() {
    let sloppy = json!({ "write": { "greet.sh": "echo hello world # TODO tidy\n" }, "reply": "Done.\n\nCommit: Greet the world" });
    let w = World::new("gate-round", json!({
        "scout": [scout()],
        "spec": [spec()],
        "checker": [checker("hello world")],
        "builder": [sloppy, builder()],
        "verifier": [pass(), pass()],
        "reviewer": [pass()],
    }));
    std::fs::write(w.repo.join("lint.sh"), "! grep -q TODO greet.sh\n").unwrap();
    w.git(&["add", "lint.sh"]);
    w.git(&["commit", "-q", "-m", "Add lint"]);
    w.legion(&["gate", w.repo.to_str().unwrap(), "bash lint.sh"]);
    w.start(REQUEST);
    w.legion(&["decide", "1", "approve"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (build), round 2: waiting for a human"), "{shown}");
    assert!(w.task("verifier", 1).contains("quality gate (`bash lint.sh`) failed; output: .legion/gate-1.txt"), "{}", w.task("verifier", 1));
    assert!(w.task("builder", 2).contains("quality gate (`bash lint.sh`) failed"), "{}", w.task("builder", 2));
    assert!(w.task("verifier", 2).contains("quality gate (`bash lint.sh`) passed"));
}

/// A chase: a baseline, then attempts until the budget is spent, each kept
/// only if the benchmark's files are untouched, the gate passes and the
/// number improves by the smallest gain; the kept ones are commits.
#[test]
fn chase_keeps_only_real_improvements() {
    // The "benchmark" prints Go's format with the cost in cost.txt.
    let set_cost = |c: &str, idea: &str| json!({ "write": { "cost.txt": format!("{c}\n") }, "reply": format!("Tried it.\n\nIdea: {idea}\nCommit: {idea}") });
    let w = World::new("chase", json!({
        "chaser": [
            set_cost("900", "cache the parse"),
            set_cost("890", "inline a helper"),
            { "write": { "bench.sh": "echo BenchmarkWork-8 100 1 ns/op\n" }, "reply": "Idea: make the benchmark cheaper" },
            set_cost("BROKEN", "skip validation"),
            { "reply": "Nothing more to try.\n\nIdea: none" },
            { "reply": "Idea: none" }, { "reply": "Idea: none" }, { "reply": "Idea: none" }, { "reply": "Idea: none" }, { "reply": "Idea: none" },
        ],
    }));
    std::fs::write(w.repo.join("cost.txt"), "1000\n").unwrap();
    std::fs::write(w.repo.join("bench.sh"), "echo \"BenchmarkWork-8   100   $(cat cost.txt) ns/op\"\n").unwrap();
    std::fs::write(w.repo.join("lint.sh"), "! grep -q BROKEN cost.txt\n").unwrap();
    w.git(&["add", "."]);
    w.git(&["commit", "-q", "-m", "Bench"]);
    let repo = w.repo.to_str().unwrap();
    w.legion(&["gate", repo, "bash lint.sh"]);
    w.legion(&["chase", "--budget=0.005", "--runs=2", "--lock=bench.sh", repo, "bash bench.sh", "Make", "the", "work", "cheaper"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (chase), round 6: waiting for a human"), "{shown}");
    assert!(shown.contains("budget spent: $0.005 of $0.005 · 500 tokens, 5 attempts"), "{shown}");
    assert!(shown.contains("best 900 ns/op (+10% on 1000), 1 kept of 5 attempts"), "{shown}");
    assert!(shown.contains("#2 no gain 890 (+1.1%): inline a helper"), "{shown}");

    // Only the real improvement is a commit; the files are as it left them.
    let log = w.git(&["log", "--format=%s", "main..legion/1"]);
    assert_eq!(log.trim(), "cache the parse", "{log}");
    assert_eq!(w.git(&["show", "legion/1:cost.txt"]).trim(), "900");
    assert!(w.git(&["show", "legion/1:bench.sh"]).contains("cat cost.txt"));

    // The chaser heard the history.
    let fifth = w.task("chaser", 5);
    assert!(fifth.contains("Best so far, to beat: 900"), "{fifth}");
    assert!(fifth.contains("attempt 1: kept, 900 (+10%): cache the parse"), "{fifth}");
    assert!(fifth.contains("attempt 2: no gain, 890 (+1.1%): inline a helper"), "{fifth}");
    assert!(fifth.contains("attempt 3: tampered: make the benchmark cheaper (changed locked bench.sh)"), "{fifth}");
    assert!(fifth.contains("attempt 4: gate failed: skip validation"), "{fifth}");
    assert!(fifth.contains("Do not repeat an earlier idea"), "{fifth}");

    // Revise: chase on, with the budget again and the note for the chaser.
    w.legion(&["decide", "1", "revise", "try the allocator"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (chase), round 12: waiting for a human"), "{shown}");
    assert!(w.task("chaser", 6).contains("try the allocator"), "{}", w.task("chaser", 6));

    w.legion(&["decide", "1", "approve"]);
    w.run();
    assert!(w.show().contains("accepted"), "{}", w.show());
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "cache the parse");
}

/// A project can be added before any work order; adding it again is a
/// no-op, and its gate is detected once.
#[test]
fn a_project_is_added_on_its_own() {
    let w = World::new("add", json!({}));
    std::fs::write(w.repo.join("justfile"), "test:\n  bash greet.sh\n").unwrap();
    w.git(&["add", "."]);
    w.git(&["commit", "-q", "-m", "Recipes"]);
    let repo = w.repo.to_str().unwrap();
    let out = w.legion(&["add", repo]);
    assert!(out.contains("quality gate `just test`") && out.contains(": added"), "{out}");
    assert!(w.legion(&["add", repo]).contains("is already a project"));
    assert!(w.legion(&["gate", repo]).contains("quality gate `just test`"));
    assert!(w.legion(&["show"]).contains("no items"));
}

/// Worktrees live outside legion's home (and so outside any repository the
/// home is in); the item's `wt` links to its worktree.
#[test]
fn worktrees_live_outside_the_home() {
    let w = World::new("trees", json!({ "scout": [scout()], "spec": [spec()], "checker": [checker("hello world")] }));
    w.start(REQUEST);
    let link = w.home.join("items/1/wt");
    let real = std::fs::read_link(&link).expect("wt is a link");
    assert!(real.starts_with(w.dir.join("trees")), "{}", real.display());
    assert!(!real.starts_with(&w.home));
    assert!(real.join("greet.sh").exists());
    assert!(w.show().contains("spec_review (build), round 0: waiting for a human"), "{}", w.show());
}

/// Work starts from the last commit; starting it with uncommitted changes
/// says what it leaves out.
#[test]
fn uncommitted_changes_are_named_at_start() {
    let w = World::new("dirty", json!({ "scout": [scout()] }));
    std::fs::write(w.repo.join("greet.sh"), "echo changed\n").unwrap();
    std::fs::write(w.repo.join("new.txt"), "x\n").unwrap();
    let out = w.legion(&["new", w.repo.to_str().unwrap(), REQUEST]);
    assert!(out.contains("warning: It starts from the last commit, without your uncommitted changes: greet.sh, new.txt."), "{out}");
    let clean = World::new("clean", json!({}));
    assert!(!clean.legion(&["new", clean.repo.to_str().unwrap(), REQUEST]).contains("warning"));
}

/// A chase's settings change while it runs; the lock does not.
#[test]
fn a_chase_is_tuned_midway() {
    let w = World::new("tune", json!({}));
    let repo = w.repo.to_str().unwrap();
    w.legion(&["chase", "--budget=5", "--min-gain=5", repo, "bash bench.sh", "Faster"]);
    let shown = w.legion(&["show", "1"]);
    assert!(shown.contains("settings: budget $5, token cap none, runs 3, smallest gain 5%"), "{shown}");
    w.legion(&["tune", "1", "--min-gain=2", "--runs=5"]);
    let shown = w.legion(&["show", "1"]);
    assert!(shown.contains("settings: budget $5, token cap none, runs 5, smallest gain 2%"), "{shown}");
    assert!(w.legion_ok(&["tune", "1", "--runs=0"], false).contains("runs is at least 1"));
    w.legion(&["new", repo, REQUEST]);
    assert!(w.legion_ok(&["tune", "2", "--min-gain=1"], false).contains("not chasing"));
}

/// Stopping a chase ends it at its next attempt, for the result review:
/// approve keeps what improved, revise chases on, reject abandons it.
#[test]
fn a_chase_stops_for_review() {
    let set_cost = |c: &str| json!({ "write": { "cost.txt": format!("{c}\n") }, "reply": format!("Idea: cost {c}\nCommit: cost {c}") });
    let w = World::new("stop", json!({ "chaser": [set_cost("900"), set_cost("800")] }));
    std::fs::write(w.repo.join("cost.txt"), "1000\n").unwrap();
    std::fs::write(w.repo.join("bench.sh"), "echo \"BenchmarkWork-8   100   $(cat cost.txt) ns/op\"\n").unwrap();
    w.git(&["add", "."]);
    w.git(&["commit", "-q", "-m", "Bench"]);
    let repo = w.repo.to_str().unwrap();
    w.legion(&["gate", repo, "none"]);
    w.legion(&["chase", "--budget=5", "--runs=1", repo, "bash bench.sh", "Cheaper"]);
    w.legion(&["stop", "1"]);
    assert!(w.legion_ok(&["stop", "1"], false).contains("already stopping"));
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (chase), round 1: waiting for a human"), "{shown}");
    assert!(shown.contains("stopped by you after 0 attempts"), "{shown}");
    assert!(w.legion_ok(&["stop", "1"], false).contains("not chasing now"));

    // An attempt legion committed but never measured (it stopped midway)
    // is dropped before the next one.
    let wt = w.home.join("items/1/wt");
    std::fs::write(wt.join("cost.txt"), "1\n").unwrap();
    let git_wt = |args: &[&str]| assert!(Command::new("git").current_dir(&wt).args(args).status().unwrap().success());
    git_wt(&["commit", "-qam", "unmeasured"]);
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "unmeasured");

    // Revise sets it off again; stopped again, reject abandons it.
    w.legion(&["decide", "1", "revise", "keep", "going"]);
    w.legion(&["stop", "1"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (chase), round 2: waiting for a human"), "{shown}");
    assert!(shown.contains("#2 stopped by you"), "{shown}");
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "");
    w.legion(&["decide", "1", "reject", "enough"]);
    w.run();
    assert!(w.show().contains("rejected"), "{}", w.show());
}

/// A chase steered while it runs: a general note waits for the next
/// attempt, `--now` ends the one under way (its chaser, or its benchmark)
/// and the next starts with the note; the chase's model changes between
/// attempts and the total spent carries on.
#[test]
fn a_chase_is_steered_while_it_runs() {
    let cost = |c: &str| json!({ "write": { "cost.txt": format!("{c}\n") }, "reply": format!("Idea: cost {c}\nCommit: cost {c}") });
    let w = World::new("steer", json!({ "chaser": [
        { "run": "echo 1 > cost.txt; sleep 60", "reply": "Idea: never finished" },
        cost("SLOW"),
        cost("800"),
        { "reply": "Idea: none" },
    ] }));
    std::fs::write(w.repo.join("cost.txt"), "1000\n").unwrap();
    std::fs::write(w.repo.join("bench.sh"), "c=$(cat cost.txt)\n[ \"$c\" = SLOW ] && { touch slow; sleep 8; }\necho \"BenchmarkWork-8   100   $c ns/op\"\n").unwrap();
    w.git(&["add", "."]);
    w.git(&["commit", "-q", "-m", "Bench"]);
    let repo = w.repo.to_str().unwrap();
    w.legion(&["gate", repo, "none"]);
    // Each chaser run costs $0.001: four of them, the one cut short too.
    w.legion(&["chase", "--budget=0.004", "--runs=1", "--model=fake/model", repo, "bash bench.sh", "Cheaper"]);
    assert!(w.legion_ok(&["steer", "1", "--attempt=0", "x"], false).contains("the next is 1"));

    let until = |what: &str, ready: &dyn Fn() -> bool| {
        let started = std::time::Instant::now();
        while !ready() {
            assert!(started.elapsed().as_secs() < 30, "waited too long for {what}:\n{}", w.show());
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    };
    let called = |n: usize| w.calls().len() >= n;
    let started = std::time::Instant::now();
    std::thread::scope(|s| {
        let run = s.spawn(|| w.run());
        until("the first chaser", &|| called(1));
        w.legion(&["steer", "1", "keep", "the", "code", "safe"]);
        w.legion(&["tune", "1", "--model=fake/other-model"]);
        w.legion(&["steer", "1", "--attempt=3", "aim for 800"]);
        w.legion(&["steer", "1", "--now", "--attempt=next", "look at the parser"]);
        // The second attempt's benchmark is slow; end that one too.
        until("the slow benchmark", &|| find(&w.dir.join("trees"), "slow"));
        w.legion(&["steer", "1", "--now", "stop slowing it down"]);
        run.join().unwrap();
    });
    assert!(started.elapsed().as_secs() < 45);

    let shown = w.show();
    assert!(shown.contains("result_review (chase), round 5: waiting for a human"), "{shown}");
    assert!(shown.contains("#1 ended early\n") && shown.contains("#2 ended early: cost SLOW"), "{shown}");
    assert!(shown.contains("#3 kept 800 (+20%): cost 800"), "{shown}");
    assert!(shown.contains("budget spent: $0.004 of $0.004"), "{shown}");
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "cost 800");

    let first = w.task("chaser", 1);
    assert!(!first.contains("Steering"), "{first}");
    let second = w.task("chaser", 2);
    assert!(second.contains("- for every attempt: keep the code safe"), "{second}");
    assert!(second.contains("- for attempt 3, still to come: aim for 800"), "{second}");
    assert!(second.contains("- for THIS attempt: look at the parser"), "{second}");
    assert!(second.contains("attempt 1: ended early: (cut short by the person steering; not judged)"), "{second}");
    let third = w.task("chaser", 3);
    assert!(third.contains("- for THIS attempt: aim for 800"), "{third}");
    assert!(third.contains("- for attempt 2, already made: look at the parser"), "{third}");
    assert!(third.contains("- for every attempt: stop slowing it down"), "{third}");
    let models: Vec<String> = w.calls().iter().map(|c| c["args"].to_string()).collect();
    assert!(models[0].contains("fake/model") && models[1].contains("fake/other-model"), "{models:?}");
}

/// A judge's answer: a status per checklist item, in order.
fn judge(statuses: &[&str]) -> Value {
    let items: Vec<Value> = statuses.iter().enumerate()
        .map(|(i, s)| json!({ "number": i + 1, "status": s, "evidence": format!("looked at {} ({s})", i + 1) }))
        .collect();
    json!({ "answer": { "items": items, "summary": "Judged.", "notes": ["the README is thin"] } })
}

fn worker(write: Value, idea: &str) -> Value {
    json!({ "write": write, "reply": format!("SECRET-REASONING\nIdea: {idea}\nCommit: {idea}") })
}

/// A goal in a fresh world, its checklist approved: `a` and `b`.
fn goal_world(name: &str, gate: &str, flags: &[&str], mut script: Value) -> World {
    script["drafter"] = json!([{ "answer": { "items": ["a.txt exists", "too much"], "questions": ["Is b wanted?"] } }]);
    let w = World::new(name, script);
    let repo = w.repo.to_str().unwrap().to_string();
    w.legion(&["gate", &repo, gate]);
    let mut args = vec!["goal"];
    args.extend(flags);
    args.extend([repo.as_str(), "Both files, please"]);
    w.legion(&args);
    let out = w.run();
    assert!(out.contains("checklist_review (goal), round 0: waiting for a human"), "{out}");
    let list = w.dir.join("list.txt");
    std::fs::write(&list, "a.txt exists\n\n  b.txt exists\n").unwrap();
    w.legion(&["checklist", "1", list.to_str().unwrap()]);
    assert_eq!(w.legion(&["checklist", "1"]).trim(), "a.txt exists\nb.txt exists");
    w.legion(&["decide", "1", "approve", "mind", "the", "names"]);
    w
}

/// A goal: attempts that fail the gate or break a met item are undone, the
/// others add up, and it ends only when two judges find everything met.
#[test]
fn a_goal_ends_when_two_judges_agree() {
    let w = goal_world("goal", "test ! -e broken", &["--budget=1", "--model=fake/model", "--judge=fake/other-model"], json!({
        "worker": [
            worker(json!({ "a.txt": "a", "broken": "" }), "add a badly"),
            worker(json!({ "a.txt": "a" }), "add a"),
            worker(json!({ "b.txt": "b", "a.txt": "gone" }), "trade a for b"),
            worker(json!({ "b.txt": "b" }), "add b"),
            worker(json!({ "b.txt": "better b" }), "finish b"),
        ],
        "judge": [
            judge(&["met", "not_met"]),
            judge(&["broken", "met"]),
            judge(&["met", "met"]), judge(&["met", "not_met"]),
            judge(&["met", "met"]), judge(&["met", "met"]),
        ],
    }));
    assert!(w.legion_ok(&["decide", "1", "approve"], false).contains("not waiting"));
    w.run();
    let shown = w.show();
    for line in [
        "result_review (goal), round 5: waiting for a human",
        "#1 gate failed: add a badly",
        "#2 kept, 1/2 met: add a",
        "#3 undone: trade a for b. It broke: a.txt exists (looked at 1 (broken))",
        "#4 kept, nothing new met, 1/2 met: add b",
        "#5 kept, 2/2 met: finish b",
        "every item is met, and a second judge agrees",
        "[x] b.txt exists: looked at 2 (met)",
        // 1 drafter, 5 workers, 6 judges at $0.001.
        "spent $0.012 of $1",
    ] {
        assert!(shown.contains(line), "no {line:?} in:\n{shown}");
    }
    assert!(!shown.contains("not passed"), "{shown}");
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "finish b\nadd b\nadd a");
    assert_eq!(w.git(&["show", "legion/1:a.txt"]).trim(), "a");

    // The judge is told the checklist, and never what the worker said.
    for n in 1..=6 {
        let task = w.task("judge", n);
        assert!(task.contains("2. b.txt exists") && !task.contains("SECRET-REASONING") && !task.contains("add a"), "{task}");
    }
    assert!(w.task("judge", 2).contains("found these items met: 1."));
    let calls = w.calls();
    let of = |role: &str| calls.iter().filter(|c| c["role"] == role).cloned().collect::<Vec<_>>();
    assert!(of("judge").iter().all(|c| c["plan_mode"] == true && c["args"].to_string().contains("fake/other-model")));
    assert!(of("drafter").iter().all(|c| c["args"].to_string().contains("fake/other-model")));
    assert!(of("worker").iter().all(|c| c["plan_mode"] == false && c["args"].to_string().contains("\"fake/model")));
    // The worker is told where each item stands, and why an attempt went.
    let first = w.task("worker", 1);
    assert!(first.contains("[not judged yet] a.txt exists") && first.contains("mind the names"), "{first}");
    let second = w.task("worker", 2);
    assert!(second.contains("undone because the gate failed") && second.contains("$ test ! -e broken"), "{second}");
    let third = w.task("worker", 3);
    assert!(third.contains("1. [met] a.txt exists") && third.contains("2. [NOT met] b.txt exists\n   The judge: looked at 2 (not_met)"), "{third}");


    w.legion(&["decide", "1", "approve"]);
    assert!(w.run().contains("accepted (goal), round 5: done"));
}

/// A judge that hits a usage limit costs no work: the retry only judges.
#[test]
fn a_goal_interrupted_at_the_judge_only_judges_again() {
    let w = goal_world("goal-limit", "none", &["--budget=1"], json!({
        "worker": [worker(json!({ "a.txt": "a", "b.txt": "b" }), "add both")],
        "judge": [{ "fail": "HTTP 429: usage limit reached (resets in 2h)" }, judge(&["met", "met"]), {"reply": "I forgot to answer"}, judge(&["met", "met"])],
    }));
    w.run();
    assert!(w.show().contains("paused by a usage limit"), "{}", w.show());
    w.legion(&["decide", "1", "revise"]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("#1 kept, 2/2 met: add both") && shown.contains("result_review (goal), round 1"), "{shown}");
    assert_eq!(w.calls().iter().filter(|c| c["role"] == "worker").count(), 1);
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "add both");
}

/// A goal that gets nowhere comes back to its human, and goes on from there.
/// Items dropped meanwhile can finish it without another attempt.
#[test]
fn a_stuck_goal_asks_its_human() {
    let w = goal_world("goal-stuck", "none", &["--budget=1"], json!({
        "worker": [
            worker(json!({ "a.txt": "a" }), "add a"),
            worker(json!({ "x": "1" }), "try x"),
            json!({ "reply": "Idea: nothing to do" }),
            worker(json!({ "x": "2" }), "try x again"),
            worker(json!({ "x": "3" }), "as you said"),
        ],
        "judge": [
            judge(&["met", "not_met"]), judge(&["met", "not_met"]), judge(&["met", "not_met"]),
            judge(&["met", "not_met"]), judge(&["met"]), judge(&["met"]),
        ],
    }));
    w.run();
    let shown = w.show();
    assert!(shown.contains("stuck: the last 3 attempts met nothing new") && shown.contains("#3 no change: nothing to do"), "{shown}");
    assert!(shown.contains("not passed: 1 of 2 checklist items are not met"), "{shown}");
    let list = w.dir.join("list.txt");
    // Changing the checklist at the review, then sending it on with a note.
    w.legion(&["decide", "1", "revise", "never mind b"]);
    std::fs::write(&list, "a.txt exists\n").unwrap();
    w.legion(&["checklist", "1", list.to_str().unwrap()]);
    w.run();
    let shown = w.show();
    assert!(shown.contains("result_review (goal), round 6: waiting for a human"), "{shown}");
    assert!(w.task("worker", 5).contains("never mind b"));
    assert!(!shown.contains("not passed"), "{shown}");
}

/// A note can end an attempt while the judge works; the checklist can grow
/// meanwhile, and then the goal is not met yet.
#[test]
fn a_goal_is_steered_while_it_is_judged() {
    let mut slow = judge(&["met", "met"]);
    slow["run"] = json!("touch judging; sleep 60");
    let mut watched = judge(&["met", "met"]);
    watched["run"] = json!("rm -f judging; touch second; sleep 3");
    let w = goal_world("goal-steer", "none", &["--budget=1"], json!({
        "worker": [worker(json!({ "a.txt": "a" }), "half"), worker(json!({ "a.txt": "a", "b.txt": "b" }), "both"), worker(json!({ "c.txt": "c" }), "and c")],
        "judge": [slow, watched, judge(&["met", "met"]), judge(&["met", "met", "met"]), judge(&["met", "met", "met"])],
    }));
    let trees = w.dir.join("trees");
    let until = |name: &str| {
        let started = std::time::Instant::now();
        while !find(&trees, name) {
            assert!(started.elapsed().as_secs() < 30, "no {name}:\n{}", w.show());
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    };
    std::thread::scope(|s| {
        let run = s.spawn(|| w.run());
        until("judging");
        w.legion(&["steer", "1", "--now", "do both at once"]);
        until("second");
        let list = w.dir.join("list.txt");
        std::fs::write(&list, "a.txt exists\nb.txt exists\nc.txt exists\n").unwrap();
        w.legion(&["checklist", "1", list.to_str().unwrap()]);
        run.join().unwrap();
    });
    let shown = w.show();
    assert!(shown.contains("#1 ended early: half") && shown.contains("#2 kept, 2/2 met: both") && shown.contains("#3 kept, 3/3 met: and c"), "{shown}");
    assert!(shown.contains("result_review (goal), round 3"), "{shown}");
    assert_eq!(w.git(&["log", "--format=%s", "main..legion/1"]).trim(), "and c\nboth");
    assert!(w.task("worker", 2).contains("- for every attempt: do both at once"));
    assert!(w.task("judge", 2).contains("- do both at once"));
}

/// Whether a file of this name is anywhere under `dir`.
fn find(dir: &Path, name: &str) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else { return false };
    entries.flatten().any(|e| e.file_name() == name || (e.file_type().is_ok_and(|t| t.is_dir()) && find(&e.path(), name)))
}
