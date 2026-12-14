import Host

## Wall-clock time.
Clock := [].{

	## Milliseconds since the Unix epoch.
	now_ms! : {} => U64
	now_ms! = |{}| Host.clock_now_ms!({})

	## Do nothing for this many milliseconds.
	sleep_ms! : U64 => {}
	sleep_ms! = |ms| Host.clock_sleep_ms!(ms)
}
