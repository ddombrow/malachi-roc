## JSON values: what an agent's structured answer comes back as.
##
## ```roc
## v = JsonValue.parse(reply)?
## verdict = v.field("verdict").text() ?? "fail"
## findings = v.field("findings").items()
## ```
##
## Numbers are kept as their text (`Num("1.5")`), which is all an answer
## usually needs. Reading a field that is missing, or of another kind, gives
## `Null`, so lookups chain; `text`, `flag` and `items` say when they cannot.
JsonValue := [Null, Bool(Bool), Num(Str), String(Str), Array(List(JsonValue)), Object(List({ key : Str, value : JsonValue }))].{

	## Read a JSON document.
	parse : Str -> Try(JsonValue, [BadJson(Str)])
	parse = |doc| {
		bytes = doc.to_utf8()
		r = value(bytes, skip_ws(bytes, 0))?
		end = skip_ws(bytes, r.at)
		if end == bytes.len() {
			Ok(r.value)
		} else {
			Err(BadJson("unexpected text at byte ${end.to_str()}"))
		}
	}

	## An object's field, or `Null`.
	field : JsonValue, Str -> JsonValue
	field = |j, name|
		match j {
			Object(fields) =>
				match fields.find_first(|f| f.key == name) {
					Ok(f) => f.value
					Err(_) => Null
				}
			_ => Null
		}

	## A string's text.
	text : JsonValue -> Try(Str, [NotText])
	text = |j|
		match j {
			String(s) => Ok(s)
			_ => Err(NotText)
		}

	## A boolean.
	flag : JsonValue -> Try(Bool, [NotFlag])
	flag = |j|
		match j {
			Bool(b) => Ok(b)
			_ => Err(NotFlag)
		}

	## An array's items; anything else has none.
	items : JsonValue -> List(JsonValue)
	items = |j|
		match j {
			Array(xs) => xs
			_ => []
		}

	## A field's text, or "" (missing, or not a string).
	text_of : JsonValue, Str -> Str
	text_of = |j, name| field(j, name).text() ?? ""

	## The value as JSON text.
	encode : JsonValue -> Str
	encode = |j|
		match j {
			Null => "null"
			Bool(b) => if b "true" else "false"
			Num(n) => n
			String(s) => quote(s)
			Array(xs) => "[${Str.join_with(xs.map(encode), ",")}]"
			Object(fields) => "{${Str.join_with(fields.map(|f| "${quote(f.key)}:${encode(f.value)}"), ",")}}"
		}

	## `s` as a JSON string.
	quote : Str -> Str
	quote = |s| {
		escaped = s.replace_each("\\", "\\\\").replace_each("\"", "\\\"").replace_each("\n", "\\n").replace_each("\t", "\\t").replace_each("\r", "\\r")
		"\"${escaped}\""
	}

	# ---- the parser --------------------------------------------------------

	byte : List(U8), U64 -> U8
	byte = |bytes, i| bytes.get(i) ?? 0

	skip_ws : List(U8), U64 -> U64
	skip_ws = |bytes, start| {
		var $i = start
		while is_ws(byte(bytes, $i)) {
			$i = $i + 1
		}
		$i
	}

	is_ws : U8 -> Bool
	is_ws = |b| b == 32 or b == 9 or b == 10 or b == 13

	value : List(U8), U64 -> Try({ value : JsonValue, at : U64 }, [BadJson(Str)])
	value = |bytes, i|
		match byte(bytes, i) {
			34 => {
				r = string(bytes, i + 1)?
				Ok({ value: String(r.text), at: r.at })
			}
			123 => object(bytes, skip_ws(bytes, i + 1), [])
			91 => array(bytes, skip_ws(bytes, i + 1), [])
			116 => literal(bytes, i, "true", Bool(True))
			102 => literal(bytes, i, "false", Bool(False))
			110 => literal(bytes, i, "null", Null)
			_ => number(bytes, i)
		}

	literal : List(U8), U64, Str, JsonValue -> Try({ value : JsonValue, at : U64 }, [BadJson(Str)])
	literal = |bytes, i, word, v| {
		w = word.to_utf8()
		if bytes.sublist({ start: i, len: w.len() }) == w {
			Ok({ value: v, at: i + w.len() })
		} else {
			Err(BadJson("unexpected text at byte ${i.to_str()}"))
		}
	}

	number : List(U8), U64 -> Try({ value : JsonValue, at : U64 }, [BadJson(Str)])
	number = |bytes, i| {
		var $j = i
		while is_num(byte(bytes, $j)) {
			$j = $j + 1
		}
		if $j == i {
			Err(BadJson("unexpected text at byte ${i.to_str()}"))
		} else {
			Ok({ value: Num(Str.from_utf8(bytes.sublist({ start: i, len: $j - i })) ?? "0"), at: $j })
		}
	}

	is_num : U8 -> Bool
	is_num = |b| (b >= 48 and b <= 57) or b == 45 or b == 43 or b == 46 or b == 101 or b == 69

	array : List(U8), U64, List(JsonValue) -> Try({ value : JsonValue, at : U64 }, [BadJson(Str)])
	array = |bytes, i, acc|
		if byte(bytes, i) == 93 and acc.is_empty() {
			Ok({ value: Array(acc), at: i + 1 })
		} else {
			r = value(bytes, i)?
			next = skip_ws(bytes, r.at)
			match byte(bytes, next) {
				44 => array(bytes, skip_ws(bytes, next + 1), acc.append(r.value))
				93 => Ok({ value: Array(acc.append(r.value)), at: next + 1 })
				_ => Err(BadJson("expected , or ] at byte ${next.to_str()}"))
			}
		}

	object : List(U8), U64, List({ key : Str, value : JsonValue }) -> Try({ value : JsonValue, at : U64 }, [BadJson(Str)])
	object = |bytes, i, acc|
		if byte(bytes, i) == 125 and acc.is_empty() {
			Ok({ value: Object(acc), at: i + 1 })
		} else if byte(bytes, i) != 34 {
			Err(BadJson("expected a key at byte ${i.to_str()}"))
		} else {
			k = string(bytes, i + 1)?
			colon = skip_ws(bytes, k.at)
			if byte(bytes, colon) != 58 {
				Err(BadJson("expected : at byte ${colon.to_str()}"))
			} else {
				r = value(bytes, skip_ws(bytes, colon + 1))?
				fields = acc.append({ key: k.text, value: r.value })
				next = skip_ws(bytes, r.at)
				match byte(bytes, next) {
					44 => object(bytes, skip_ws(bytes, next + 1), fields)
					125 => Ok({ value: Object(fields), at: next + 1 })
					_ => Err(BadJson("expected , or } at byte ${next.to_str()}"))
				}
			}
		}

	## A string's contents from just after its opening quote.
	string : List(U8), U64 -> Try({ text : Str, at : U64 }, [BadJson(Str)])
	string = |bytes, start| {
		var $out = []
		var $i = start
		var $done = False
		while !$done {
			b = byte(bytes, $i)
			if $i >= bytes.len() {
				return Err(BadJson("unterminated string"))
			} else if b == 34 {
				$done = True
				$i = $i + 1
			} else if b == 92 {
				e = byte(bytes, $i + 1)
				if e == 117 {
					hi = hex4(bytes, $i + 2)?
					if hi >= 0xD800 and hi < 0xDC00 and byte(bytes, $i + 6) == 92 and byte(bytes, $i + 7) == 117 {
						lo = hex4(bytes, $i + 8)?
						$out = $out.concat(utf8(0x10000 + ((hi - 0xD800) * 0x400) + (lo - 0xDC00)))
						$i = $i + 12
					} else {
						$out = $out.concat(utf8(hi))
						$i = $i + 6
					}
				} else {
					c =
						match e {
							110 => 10
							116 => 9
							114 => 13
							98 => 8
							102 => 12
							_ => e
						}
					$out = $out.append(c)
					$i = $i + 2
				}
			} else {
				$out = $out.append(b)
				$i = $i + 1
			}
		}
		match Str.from_utf8($out) {
			Ok(s) => Ok({ text: s, at: $i })
			Err(_) => Err(BadJson("a string is not valid UTF-8"))
		}
	}

	hex4 : List(U8), U64 -> Try(U32, [BadJson(Str)])
	hex4 = |bytes, i| {
		var $n = 0
		for k in [0, 1, 2, 3] {
			b = byte(bytes, i + k)
			d =
				if b >= 48 and b <= 57 {
					b - 48
				} else if b >= 97 and b <= 102 {
					b - 87
				} else if b >= 65 and b <= 70 {
					b - 55
				} else {
					return Err(BadJson("bad \\u escape at byte ${i.to_str()}"))
				}
			$n = $n * 16 + d.to_u32()
		}
		Ok($n)
	}

	utf8 : U32 -> List(U8)
	utf8 = |cp|
		if cp < 0x80 {
			[cp.to_u8_wrap()]
		} else if cp < 0x800 {
			[(0xC0 + cp // 64).to_u8_wrap(), (0x80 + cp % 64).to_u8_wrap()]
		} else if cp < 0x10000 {
			[(0xE0 + cp // 4096).to_u8_wrap(), (0x80 + (cp // 64) % 64).to_u8_wrap(), (0x80 + cp % 64).to_u8_wrap()]
		} else {
			[(0xF0 + cp // 262144).to_u8_wrap(), (0x80 + (cp // 4096) % 64).to_u8_wrap(), (0x80 + (cp // 64) % 64).to_u8_wrap(), (0x80 + cp % 64).to_u8_wrap()]
		}
}

expect JsonValue.parse("{\"verdict\": \"pass\", \"n\": -1.5e3, \"ok\": true, \"x\": null}").map_ok(|j| j.text_of("verdict")) == Ok("pass")
expect JsonValue.parse("{\"ok\": true}").map_ok(|j| j.field("ok").flag() ?? False) == Ok(True)
expect JsonValue.parse("[1, [2, 3], {}]").map_ok(|j| j.items().len()) == Ok(3)
expect JsonValue.parse("{\"s\": \"a\\\"b\\\\c\\nd\\u00e9\\ud83d\\ude00\"}").map_ok(|j| j.text_of("s")) == Ok("a\"b\\c\nd\u(e9)\u(1F600)")
expect JsonValue.parse("  {\"a\": [ ] }  ").map_ok(|j| j.field("a").items().len()) == Ok(0)
expect JsonValue.parse("{\"a\": 1,}").is_err()
expect JsonValue.parse("{\"a\" 1}").is_err()
expect JsonValue.parse("\"open").is_err()
expect JsonValue.parse("{} x").is_err()
expect JsonValue.parse("{\"a\": {\"b\": [\"c\"]}}").map_ok(|j| j.field("a").field("b").items().map(|x| x.text() ?? "")) == Ok(["c"])
expect JsonValue.parse("{}").map_ok(|j| j.field("missing").field("deeper").text_of("x")) == Ok("")
expect JsonValue.parse("{\"a\": [1, true, null, \"x\\ny\"], \"b\": {}}").map_ok(|j| j.encode()) == Ok("{\"a\":[1,true,null,\"x\\ny\"],\"b\":{}}")
