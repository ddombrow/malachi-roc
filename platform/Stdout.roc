import Host

Stdout := [].{

	## Write the given string to standard output, followed by a newline.
	line! : Str => Try({}, [StdoutErr(Str)])
	line! = |message|
		match Host.stdout_line!(message) {
			Ok({}) => Ok({})
			Err(StdoutErr(err)) => Err(StdoutErr(err))
		}
}
