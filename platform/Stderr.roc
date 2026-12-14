import Host

Stderr := [].{

	## Write the given string to standard error, followed by a newline.
	line! : Str => Try({}, [StderrErr(Str)])
	line! = |message|
		match Host.stderr_line!(message) {
			Ok({}) => Ok({})
			Err(StderrErr(err)) => Err(StderrErr(err))
		}
}
