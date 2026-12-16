## Benchmark results read from the output of the tools that print them:
## `go test -bench`, `cargo bench` (libtest's `bench:` lines and
## criterion's `time:` lines) and `hyperfine`. Times are in nanoseconds
## (unit "ns" for criterion and hyperfine, as Go and libtest print theirs:
## "ns/op", "ns/iter"); other units are kept as the tool prints them.
##
## A chase follows one number: the results a selector picks (a name to
## look for, a unit), and their geometric mean when it picks more than one,
## as benchstat summarises benchmarks. Units say which way is better: rates
## (`/s`) up, everything else (time, bytes, allocations) down.
Bench := [].{

	Result : { name : Str, unit : Str, value : F64 }

	parse : Str -> List(Result)
	parse = |output| {
		lines = Str.split_on(output, "\n")
		var $out = []
		var $previous = ""
		for raw in lines {
			line = raw.trim()
			if line.starts_with("Benchmark") and !line.starts_with("Benchmark ") {
				$out = $out.concat(go_line(line))
			} else if line.starts_with("test ") and line.contains(" bench:") {
				$out = $out.concat(libtest_line(line))
			} else if line.contains("time:") and line.contains("[") {
				before = (Str.split_first(line, "time:").map_ok(|p| p.before.trim())) ?? ""
				name = if before != "" before else $previous
				$out = $out.concat(criterion_line(name, line))
			} else if line.starts_with("Time (") {
				$out = $out.concat(hyperfine_line($previous, line))
			}
			if line.starts_with("Benchmark ") {
				# hyperfine: "Benchmark 1: <command>"
				$previous = (Str.split_first(line, ": ").map_ok(|p| p.after.trim())) ?? line
			} else if line != "" and !line.starts_with("Time (") and !line.starts_with("Range") {
				$previous = line
			}
		}
		$out
	}

	## `BenchmarkParse-8   1000000   1234 ns/op   512 B/op   3 allocs/op`
	go_line : Str -> List(Result)
	go_line = |line|
		match words(line) {
			[name, _iterations, .. as pairs] => {
				var $out = []
				var $i = 0
				while $i + 1 < pairs.len() {
					match (pairs.get($i), pairs.get($i + 1)) {
						(Ok(v), Ok(unit)) =>
							match number(v) {
								Ok(value) => { $out = $out.append({ name, unit, value }) }
								Err(_) => {}
							}
						_ => {}
					}
					$i = $i + 2
				}
				$out
			}
			_ => []
		}

	## `test parse_small ... bench:       1,234 ns/iter (+/- 56)`
	libtest_line : Str -> List(Result)
	libtest_line = |line|
		match words(line) {
			["test", name, .. as rest] =>
				match rest.drop_first(2) {
					[v, unit, ..] =>
						match number(v) {
							Ok(value) => [{ name, unit, value }]
							Err(_) => []
						}
					_ => []
				}
			_ => []
		}

	## `fib 20   time:   [26.029 µs 26.251 µs 26.505 µs]`: the middle
	## estimate.
	criterion_line : Str, Str -> List(Result)
	criterion_line = |name, line|
		match Str.split_first(line, "[") {
			Ok(p) =>
				match words(p.after.replace_each("]", "")) {
					[_, _, v, unit, ..] => time(name, v, unit)
					_ => []
				}
			Err(_) => []
		}

	## `Time (mean ± σ):     102.3 ms ±   0.5 ms`, under `Benchmark 1: cmd`.
	hyperfine_line : Str, Str -> List(Result)
	hyperfine_line = |name, line|
		match Str.split_first(line, "):") {
			Ok(p) =>
				match words(p.after) {
					[v, unit, ..] => time(name, v, unit)
					_ => []
				}
			Err(_) => []
		}

	time : Str, Str, Str -> List(Result)
	time = |name, v, unit|
		match (number(v), ns_per(unit)) {
			(Ok(value), Ok(scale)) => [{ name, unit: "ns", value: value * scale }]
			_ => []
		}

	ns_per : Str -> Try(F64, [NotATime])
	ns_per = |unit|
		match unit {
			"ps" => Ok(0.001)
			"ns" => Ok(1.0)
			"µs" | "us" | "μs" => Ok(1000.0)
			"ms" => Ok(1_000_000.0)
			"s" => Ok(1_000_000_000.0)
			_ => Err(NotATime)
		}

	words : Str -> List(Str)
	words = |s| Str.split_on(s.replace_each("\t", " "), " ").keep_if(|w| w != "")

	number : Str -> Try(F64, [NotANumber])
	number = |s|
		match F64.from_str(s.replace_each(",", "")) {
			Ok(n) => Ok(n)
			Err(_) => Err(NotANumber)
		}

	## The files a benchmark command's tool keeps its benchmarks in, as git
	## pathspecs, locked against change by default: Go's test files, cargo's
	## `benches/`.
	default_lock : Str -> List(Str)
	default_lock = |bench|
		if bench.contains("go test") {
			[":(glob)**/*_test.go"]
		} else if bench.contains("cargo bench") {
			["benches"]
		} else {
			[]
		}

	## A gain for people: "+4.2%", "-0.8%".
	percent : F64 -> Str
	percent = |g| if g < 0.0 "-${fixed(0.0 - g, 1)}%" else "+${fixed(g, 1)}%"

	## Whether a bigger number is better in this unit.
	higher_better : Str -> Bool
	higher_better = |unit| unit.ends_with("/s")

	## What a chase follows: results whose name contains `name` ("" for
	## any) in `unit` ("" for the first result's).
	Selector : { name : Str, unit : Str }

	## "BenchmarkParse ns/op", "ns/op", "BenchmarkParse" or "": a word with a
	## `/`, or one of the time units, is the unit.
	selector : Str -> Selector
	selector = |text| {
		var $name = ""
		var $unit = ""
		for w in words(text) {
			if w.contains("/") or ns_per(w).is_ok() {
				$unit = w
			} else {
				$name = w
			}
		}
		{ name: $name, unit: $unit }
	}

	## The number a selector picks from results: one result's value, or the
	## geometric mean of several. Also the unit, and how many it took.
	pick : List(Result), Selector -> Try({ value : F64, unit : Str, count : U64 }, [NoResult(Str)])
	pick = |results, sel| {
		named = results.keep_if(|r| sel.name == "" or r.name.contains(sel.name))
		unit =
			if sel.unit != "" {
				sel.unit
			} else {
				match named.first() {
					Ok(r) => r.unit
					Err(_) => ""
				}
			}
		chosen = named.keep_if(|r| r.unit == unit and r.value > 0.0)
		n = chosen.len()
		if n == 0 {
			what = if results.is_empty() "no benchmark results legion can read (go test -bench, cargo bench, hyperfine)" else "no result matching ${if sel.name == "" "" else "${sel.name} "}${unit}"
			Err(NoResult(what))
		} else {
			var $product = 1.0
			for r in chosen {
				$product = $product * r.value
			}
			value = if n == 1 $product else $product.pow(1.0 / n.to_f64())
			Ok({ value, unit, count: n })
		}
	}

	## The middle value (the lower middle of an even count).
	median : List(F64) -> Try(F64, [Empty])
	median = |xs| {
		sorted = xs.sort_with(|a, b| if a < b Before else if a > b After else Same)
		match sorted.get((sorted.len() - 1) // 2) {
			Ok(v) => Ok(v)
			Err(_) => Err(Empty)
		}
	}

	## How much better `now` is than `best`, in percent (negative: worse).
	gain : F64, F64, Str -> F64
	gain = |best, now, unit|
		if best == 0.0 {
			0.0
		} else if higher_better(unit) {
			(now - best) / best * 100.0
		} else {
			(best - now) / best * 100.0
		}

	## A number for people: whole from 100 up, else to 2 places, under 1 to 4.
	show : F64 -> Str
	show = |v| {
		places = if v >= 100.0 0 else if v >= 1.0 2 else 4
		fixed(v, places)
	}

	## `v` (not negative) to `places` decimal places, trailing zeros dropped.
	fixed : F64, U64 -> Str
	fixed = |v, places| {
		var $scale = 1
		var $n = 0
		while $n < places {
			$scale = $scale * 10
			$n = $n + 1
		}
		units = (v * $scale.to_f64() + 0.5).to_u64_wrap()
		whole = (units // $scale).to_str()
		if places == 0 {
			whole
		} else {
			frac = (units % $scale).to_str()
			var $digits = Str.concat(Str.repeat("0", places - frac.count_utf8_bytes()), frac)
			while $digits.ends_with("0") {
				$digits = $digits.drop_suffix("0")
			}
			if $digits == "" whole else "${whole}.${$digits}"
		}
	}
}

go_out =
	\\goos: linux
	\\BenchmarkParse-8      	  500000	      2400 ns/op	     512 B/op	       3 allocs/op
	\\BenchmarkFormat-8     	 1000000	      1200 ns/op	      64 B/op	       1 allocs/op
	\\PASS
	\\ok  	example.com/p	2.1s

expect Bench.parse(go_out).len() == 6
expect Bench.pick(Bench.parse(go_out), Bench.selector("BenchmarkParse ns/op")) == Ok({ value: 2400.0, unit: "ns/op", count: 1 })
expect {
	three : F64
	three = 3.0
	Bench.pick(Bench.parse(go_out), Bench.selector("allocs/op")) == Ok({ value: three.pow(0.5), unit: "allocs/op", count: 2 })
}
# No selector: the first result's unit, every benchmark's geometric mean.
expect
	match Bench.pick(Bench.parse(go_out), Bench.selector("")) {
		Ok(p) => p.unit == "ns/op" and p.count == 2 and p.value > 1697.0 and p.value < 1698.0
		Err(_) => False
	}

expect Bench.parse("test tests::parse ... bench:       1,234 ns/iter (+/- 56)\n") == [{ name: "tests::parse", unit: "ns/iter", value: 1234.0 }]

criterion_out =
	\\fib 20                  time:   [26.029 µs 26.251 µs 26.505 µs]
	\\                        change: [-1.2% +0.3% +1.9%] (p = 0.71 > 0.05)
	\\a_rather_long_benchmark_name
	\\                        time:   [1.5000 ms 1.5100 ms 1.5200 ms]

expect Bench.parse(criterion_out) == [{ name: "fib 20", unit: "ns", value: 26251.0 }, { name: "a_rather_long_benchmark_name", unit: "ns", value: 1510000.0 }]

hyperfine_out =
	\\Benchmark 1: ./parse big.json
	\\  Time (mean ± σ):     102.3 ms ±   0.5 ms    [User: 90.1 ms, System: 11.0 ms]
	\\  Range (min … max):   101.5 ms … 103.2 ms    28 runs

expect Bench.parse(hyperfine_out) == [{ name: "./parse big.json", unit: "ns", value: 102_300_000.0 }]
expect Bench.pick([], Bench.selector("")) == Err(NoResult("no benchmark results legion can read (go test -bench, cargo bench, hyperfine)"))
expect Bench.median([3.0, 1.0, 2.0]) == Ok(2.0) and Bench.median([4.0, 1.0]) == Ok(1.0)
expect Bench.gain(100.0, 90.0, "ns/op") == 10.0 and Bench.gain(100.0, 110.0, "MB/s") == 10.0
expect Bench.show(2400.4) == "2400" and Bench.show(1.23456) == "1.23" and Bench.show(0.5) == "0.5" and Bench.show(12.0) == "12"
expect Bench.percent(4.21) == "+4.2%" and Bench.percent(-0.75) == "-0.8%"
expect Bench.default_lock("go test -bench=. -run=^$ ./...") == [":(glob)**/*_test.go"]
