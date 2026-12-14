import Host

## Files on the machine the program runs on.
File := [].{

	## The whole file as text. `Missing` when there is no such file.
	read! : Str => Try(Str, [Missing, FileErr(Str)])
	read! = |path|
		match Host.file_read!(path) {
			Read(text) => Ok(text)
			Missing => Err(Missing)
			Failed(msg) => Err(FileErr(msg))
		}

	## Replace the file's contents, creating it and its directories.
	write! : Str, Str => Try({}, [FileErr(Str)])
	write! = |path, text|
		match Host.file_write!(path, text, False) {
			Ok({}) => Ok({})
			Err(msg) => Err(FileErr(msg))
		}

	## Add to the end of the file, creating it and its directories. The
	## write is flushed to disk before this returns, so a journal kept this
	## way survives a crash.
	append! : Str, Str => Try({}, [FileErr(Str)])
	append! = |path, text|
		match Host.file_write!(path, text, True) {
			Ok({}) => Ok({})
			Err(msg) => Err(FileErr(msg))
		}

	## Append `text` only if the file is still `at` bytes long (a missing
	## file is 0 bytes long), returning its new length; `Moved` with its
	## length when something else wrote to it first. The check and the
	## append happen under an exclusive lock on the file, and the write is
	## flushed to disk before this returns, so several processes can keep one
	## journal this way: each reads, decides, and appends at the length it
	## read, reading again when it moved.
	append_at! : Str, U64, Str => Try(U64, [Moved(U64), FileErr(Str)])
	append_at! = |path, at, text|
		match Host.file_append_at!(path, at, text) {
			Appended(len) => Ok(len)
			Moved(len) => Err(Moved(len))
			Failed(msg) => Err(FileErr(msg))
		}
}
