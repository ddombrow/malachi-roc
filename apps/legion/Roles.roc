import "roles/scout.md" as scout : Str
import "roles/spec.md" as spec : Str
import "roles/checker.md" as checker : Str
import "roles/builder.md" as builder : Str
import "roles/verifier.md" as verifier : Str
import "roles/reviewer.md" as reviewer : Str
import "roles/chaser.md" as chaser : Str
import "roles/drafter.md" as drafter : Str
import "roles/worker.md" as worker : Str
import "roles/judge.md" as judge : Str

## legion's role prompts (`roles/*.md`), built into the binary, so legion
## runs from anywhere with no files beside it. A `roles/<role>.md` in
## legion's home (`.legion/roles/builder.md`) replaces the built-in one,
## for trying a prompt without rebuilding.
Roles := [].{

	builtin : Str -> Try(Str, [NoRole])
	builtin = |role|
		match role {
			"scout" => Ok(scout)
			"spec" => Ok(spec)
			"checker" => Ok(checker)
			"builder" => Ok(builder)
			"verifier" => Ok(verifier)
			"reviewer" => Ok(reviewer)
			"chaser" => Ok(chaser)
			"drafter" => Ok(drafter)
			"worker" => Ok(worker)
			"judge" => Ok(judge)
			_ => Err(NoRole)
		}
}

# Every agent legion starts has its prompt built in.
expect ["scout", "spec", "checker", "builder", "verifier", "reviewer", "chaser", "drafter", "worker", "judge"].all(|r| Roles.builtin(r).map_ok(|t| t.trim() != "") ?? False)

expect Roles.builtin("pilot") == Err(NoRole)
