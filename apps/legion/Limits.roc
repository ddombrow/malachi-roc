## Usage and rate limits in a failed step, and how long to wait them out.
##
## malachi sorts a failed model call into kinds (`rate_limit`, `quota`, ...)
## but its RPC passes on only the message, so legion reads the message, as
## malachi does when a provider gives no status: a limit is a 429 or says it
## is ("rate limit", "usage limit", "too many requests"), and how long it
## lasts is what it says ("resets in 3h 53m", "retry in 30s"). An exhausted
## balance (a 402, "insufficient balance", "billing") does not pass with
## time, so it stays a failure unless the message says when it resets.
Limits := [].{

	## How many seconds to wait before retrying a step that failed with
	## `error`: until the limit resets, and a little after (a tenth, at most
	## a minute, for clocks and rounding); a limit that does not say when
	## waits `default_wait_s`. `NotALimit` for any other failure.
	wait_s : Str -> Try(U64, [NotALimit])
	wait_s = |error| {
		text = error.with_ascii_lowercased()
		if !mentions(text, limit_phrases) {
			Err(NotALimit)
		} else {
			match reset_in(text) {
				Ok(s) => Ok(s + (if s // 10 > 60 60 else s // 10))
				Err(NoTime) => if mentions(text, quota_phrases) Err(NotALimit) else Ok(default_wait_s)
			}
		}
	}

	## How long a limit waits when it does not say: malachi has already
	## retried it for a while.
	default_wait_s : U64
	default_wait_s = 15 * 60

	## A wait for people: "3h 53m", "2m 5s", "40s".
	describe : U64 -> Str
	describe = |s| {
		parts = [(s // 86400, "d"), ((s % 86400) // 3600, "h"), ((s % 3600) // 60, "m"), (s % 60, "s")]
		shown = parts.keep_if(|(n, _)| n > 0).map(|(n, unit)| "${n.to_str()}${unit}").take_first(2)
		if shown.is_empty() "0s" else Str.join_with(shown, " ")
	}

	limit_phrases : List(Str)
	limit_phrases = ["http 429", "status 429", "429 too many", "rate limit", "rate_limit", "ratelimit", "too many requests", "usage limit", "resource_exhausted", "resource exhausted"]

	quota_phrases : List(Str)
	quota_phrases = ["http 402", "quota", "billing", "insufficient_balance", "insufficient balance", "credit"]

	mentions : Str, List(Str) -> Bool
	mentions = |text, phrases| phrases.any(|p| text.contains(p))

	## The wait the message gives, after the first phrase that introduces one.
	reset_in : Str -> Try(U64, [NoTime])
	reset_in = |text|
		["resets in ", "reset in ", "retry in ", "try again in ", "retry after ", "retry-after: ", "retry-after "]
		.keep_oks(|marker| Str.split_first(text, marker).map_ok(|parts| parts.after))
		.keep_oks(duration_s)
		.first()
		.map_err(|_| NoTime)

	## A duration at the start of `text`: "3h 53m", "1h30m", "2 days, 4 hours",
	## "30.5s", or a bare number of seconds. It ends at the first word that
	## is not a unit.
	duration_s : Str -> Try(U64, [NoTime])
	duration_s = |text| {
		var $total = 0
		var $pending = 0
		var $have_number = False
		var $found = False
		for token in tokens(text) {
			if !$have_number {
				match U64.from_str(Str.split_first(token, ".").map_ok(|p| p.before) ?? token) {
					Ok(n) => {
						$pending = n
						$have_number = True
					}
					Err(_) => break
				}
			} else {
				match unit_s(token) {
					Ok(u) => {
						$total = $total + $pending * u
						$found = True
						$have_number = False
					}
					Err(_) => break
				}
			}
		}
		if $found {
			Ok($total)
		} else if $have_number {
			# A number with no unit is seconds ("retry-after: 120"), only alone.
			Ok($pending)
		} else {
			Err(NoTime)
		}
	}

	unit_s : Str -> Try(U64, [NotAUnit])
	unit_s = |word|
		match word {
			"d" | "day" | "days" => Ok(86400)
			"h" | "hr" | "hrs" | "hour" | "hours" => Ok(3600)
			"m" | "min" | "mins" | "minute" | "minutes" => Ok(60)
			"s" | "sec" | "secs" | "second" | "seconds" => Ok(1)
			_ => Err(NotAUnit)
		}

	## Numbers and words, apart: "3h53m, then" is 3, h, 53, m, then. A
	## number keeps its decimals ("30.5").
	tokens : Str -> List(Str)
	tokens = |text| {
		var $out = []
		var $last = ' '
		for b in text.to_utf8() {
			class = if (b >= '0' and b <= '9') or b == '.' '0' else if b >= 'a' and b <= 'z' 'a' else ' '
			if class != $last {
				$out = $out.append(' ')
			}
			if class != ' ' {
				$out = $out.append(b)
			}
			$last = class
		}
		Str.split_on(Str.from_utf8($out) ?? "", " ").keep_if(|t| t != "")
	}
}

# OpenCode Go's weekly limit, as a real work order hit it.
expect {
	error = "the checker: HTTP 429: OpenCode Go usage limit reached (weekly, resets in 3h 53m). To keep going now, an owner or admin can turn on Use balance at https://opencode.ai/console/x/go (it switches back to your Go allowance when the limit resets)."
	Limits.wait_s(error) == Ok(3 * 3600 + 53 * 60 + 60)
}

# A short wait gets a tenth more; a bare 429 the default.
expect Limits.wait_s("HTTP 429: rate limit exceeded, retry in 30s") == Ok(33)
expect Limits.wait_s("HTTP 429 Too Many Requests") == Ok(Limits.default_wait_s)
expect Limits.wait_s("RESOURCE_EXHAUSTED: quota exceeded. Please retry in 41.5s.") == Ok(45)
expect Limits.wait_s("Usage limit reached; try again in 2 days, 4 hours") == Ok(2 * 86400 + 4 * 3600 + 60)
expect Limits.wait_s("rate limited; retry-after: 120") == Ok(132)
expect Limits.wait_s("usage limit: resets in 1h30m") == Ok(5400 + 60)

# Not limits: a balance that time does not refill, and other failures.
expect Limits.wait_s("HTTP 402: insufficient balance") == Err(NotALimit)
expect Limits.wait_s("HTTP 429: You exceeded your current quota, please check your plan and billing details") == Err(NotALimit)
expect Limits.wait_s("the builder: the agent stopped mid-run: malachi's output ended") == Err(NotALimit)
expect Limits.wait_s("HTTP 500: internal error, retry in 5s") == Err(NotALimit)
expect Limits.wait_s("took 4291ms") == Err(NotALimit)

expect Limits.describe(3 * 3600 + 53 * 60 + 12) == "3h 53m" and Limits.describe(40) == "40s" and Limits.describe(0) == "0s"
