/*
Time's rules in queries, on PostgreSQL. A `timestamptz` is a moment, and its date, its clock time and its fields are only known in a zone. PostgreSQL
uses the session's `TimeZone` wherever a query doesn't name one, which is whatever the server or the connection says, so the same query can give
another date on another server. Each form that does is refused, with help that names the zone:

- a `timestamptz` cast to `date`, `timestamp`, `time` or `timetz`, as `due_at::date`, and `date(due_at)` and the like;
- `date_trunc` with no zone, other than to a second or less; `extract` and `date_part` other than `epoch`; `to_char`; `age`, of two moments or of
  one, which counts from today; `x at local`; and `make_timestamptz` with no zone;
- `current_date`, `current_time`, `localtime` and `localtimestamp`;
- a `date` or `timestamp` made a `timestamptz`, by a cast, a comparison, a function, a list of values or a write, which reads it in that zone, and
  a `timestamptz` written to a column of one of those;
- text with no offset read as a `timestamptz`, as `'2026-01-01'`, and `'today'` and the like as any of them;
- `at time zone` with a zone written in the query that isn't a place's name in the zone database: an offset or a POSIX rule, which count hours
  west, an abbreviation, which is one offset all year, or a name the database hasn't got, or has in other letters.

On SQLite, which has no zones, it's the `'localtime'` and `'utc'` modifiers of its date functions, which read the zone of the computer.

`sloppy lint` says when a `where` asks for a moment's date in one zone, as `(due_at at time zone 'Europe/Oslo')::date = ${day}`, which reads every
row though `due_at` has an index, with help that asks for the same rows as a range, from `PlainDate.startOfDay`.

Only a query of the program's is checked (`Analyzer.own`), not a view in its schema, as a migration that has run can't change. Nothing a query sends
is changed by any of this.
*/
package sql

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// Whether a query that depends on the session's time zone is an error or a lint. This is the one place that says.
TIME_RULES_ARE_ERRORS :: true

// The zone the help shows, where the query says none.
@(private = "file")
EXAMPLE_ZONE :: "Europe/Oslo"

@(private)
time_refused :: proc(a: ^Analyzer, location: int, message, help: string) {
	if TIME_RULES_ARE_ERRORS do fail(a, location, message, help)
	else do lint(a, location, message, help, "session-time-zone")
}

@(private = "file")
is_moment :: proc(a: ^Analyzer, type: string) -> bool {
	return type == "timestamptz" || type != "" && type != UNKNOWN && base_of(a.cat, type) == "timestamptz"
}

// A `date` or a `timestamp`, which has no zone, by its base type, or "".
@(private = "file")
zoneless :: proc(a: ^Analyzer, type: string) -> string {
	if type == "" || type == UNKNOWN do return ""
	switch base := base_of(a.cat, type); base {
	case "date", "timestamp": return base
	}
	return ""
}

// What a value is as the query writes it, for what's said of it: a column, a `${...}`, a literal or a call. "" for anything else.
@(private = "file")
shown :: proc(a: ^Analyzer, v: Val) -> string {
	switch {
	case v.source != nil: return written_col(a, v.source)
	case v.param != 0: return fmt.aprintf("${{$%d}}", v.param)
	case v.has_literal: return fmt.aprintf("'%s'", v.literal)
	}
	// A call, from its name to its closing bracket.
	text := a.text
	at := v.location
	if at < 0 || at >= len(text) do return ""
	end := at
	for end < len(text) && (text[end] == '_' || text[end] == '.' || text[end] >= 'a' && text[end] <= 'z' || text[end] >= 'A' && text[end] <= 'Z' || end > at && text[end] >= '0' && text[end] <= '9') do end += 1
	if end == at || end >= len(text) || text[end] != '(' do return ""
	depth := 0
	quoted := false
	for ; end < len(text); end += 1 {
		switch {
		case text[end] == '\'': quoted = !quoted
		case quoted:
		case text[end] == '(': depth += 1
		case text[end] == ')':
			depth -= 1
			if depth == 0 do return text[at:end + 1]
		}
	}
	return ""
}

// `x`, as `shown` has it, or the words for it where it can't be written.
@(private = "file")
named :: proc(a: ^Analyzer, v: Val, otherwise: string) -> string {
	if s := shown(a, v); s != "" do return fmt.aprintf("`%s`", s)
	return otherwise
}

// A column's own zone beside it, as `due_zone` for `due_at`, which a pair binding names so, for the help.
@(private = "file")
own_zone :: proc(a: ^Analyzer, v: Val) -> string {
	c := v.source
	if c == nil || c.rel == nil || !strings.has_suffix(c.name, "_at") do return ""
	zone := rel_col(c.rel, strings.concatenate({c.name[:len(c.name) - 3], "_zone"}, context.temp_allocator))
	if zone == nil do return ""
	return written_col(a, zone)
}

// What a moment is in a zone, as help writes it: `(due_at at time zone 'Europe/Oslo')::date`, or `due_at at time zone 'Europe/Oslo'` for a `timestamp`.
@(private = "file")
in_zone :: proc(written, zone, as: string) -> string {
	if as == "timestamp" do return fmt.aprintf("%s at time zone %s", written, zone)
	return fmt.aprintf("(%s at time zone %s)::%s", written, zone, as)
}

// A moment made a `date`, a `timestamp` or a time of day, by a cast or a function, which takes it in the session's zone. `subject` is what the message
// says it of, as "`due_at::date`".
@(private = "file")
moment_made :: proc(a: ^Analyzer, v: Val, target: string, subject: string, location: int) {
	as := target == "timetz" ? "time" : target
	what: string
	switch target {
	case "date": what = "its date"
	case "timestamp": what = "its clock time"
	case: what = "its time of day"
	}
	x := shown(a, v)
	if x == "" do x = "x"
	help := fmt.aprintf("Name the zone: `%s`", in_zone(x, fmt.tprintf("'%s'", EXAMPLE_ZONE), as))
	if zone := own_zone(a, v); zone != "" do help = fmt.aprintf("%s, or each row's own: `%s`", help, in_zone(x, zone, as))
	time_refused(a, location, fmt.aprintf("%s is %s in the session's time zone", subject, what), strings.concatenate({help, "."}))
}

// A `date` or `timestamp` read as a moment, which is in the session's zone.
@(private = "file")
zoneless_made_moment :: proc(a: ^Analyzer, v: Val, kind: string, how: string, location: int) {
	x := shown(a, v)
	if kind == "date" {
		if x == "" do x = "day"
		help := fmt.aprintf("Name the zone of its midnight: `%s::timestamp at time zone '%s'`, or pass the moment as `${{...}}`, from `PlainDate.startOfDay(zone).instant`. `%s::timestamp` is a time with no zone.", x, EXAMPLE_ZONE, x)
		time_refused(a, location, fmt.aprintf("%s is a `date`, %s as midnight in the session's time zone", named(a, v, "this"), how), help)
		return
	}
	help := fmt.aprintf("Name the zone it's in: `%s at time zone '%s'`.", x != "" ? x : "wall", EXAMPLE_ZONE)
	time_refused(a, location, fmt.aprintf("%s is a `timestamp`, %s in the session's time zone", named(a, v, "this"), how), help)
}

// A literal read as one of these, which can't depend on the session's zone either: one with no offset, as a moment, and `'today'` and the like.
@(private)
time_literal :: proc(a: ^Analyzer, v: Val, target: string) {
	if !a.own || !v.has_literal || a.cat.dialect != .Postgres do return
	base := base_of(a.cat, target)
	text := strings.to_lower(strings.trim_space(v.literal), context.temp_allocator)
	switch base {
	case "date", "timestamp", "time", "timetz", "timestamptz":
		switch text {
		case "today", "tomorrow", "yesterday", "now":
			if base == "timestamptz" && text == "now" do return
			help: string
			switch base {
			case "timestamptz": help = "Pass the moment as `${...}`, from `PlainDate.startOfDay(zone).instant`."
			case "timestamp": help = fmt.aprintf("Name the zone: `now() at time zone '%s'`, or pass it as `${{...}}`, computed in the program.", EXAMPLE_ZONE)
			case "date": help = fmt.aprintf("Name the zone: `(now() at time zone '%s')::date`, or pass it as `${{...}}`, computed in the program.", EXAMPLE_ZONE)
			case: help = fmt.aprintf("Name the zone: `(now() at time zone '%s')::time`, or pass it as `${{...}}`, computed in the program.", EXAMPLE_ZONE)
			}
			time_refused(a, v.location, fmt.aprintf("`'%s'` as a `%s` is %s in the session's time zone", v.literal, base, text == "now" && base == "date" ? "today" : text), help)
			return
		}
	}
	if base != "timestamptz" || says_where(text) do return
	date := text[:10]
	with_offset := len(text) == 10 ? fmt.tprintf("'%s 00:00+00'", date) : fmt.tprintf("'%s+00'", v.literal)
	written := len(text) == 10 ? fmt.tprintf("timestamp '%s 00:00'", date) : fmt.tprintf("timestamp '%s'", v.literal)
	time_refused(a, v.location, fmt.aprintf("`'%s'` has no offset, so as a `timestamptz` it's read in the session's time zone", v.literal), fmt.aprintf("Write its offset, as `%s`, or name its zone: `%s at time zone '%s'`.", with_offset, written, EXAMPLE_ZONE))
}

// Whether text read as a `timestamptz` says where it is: an offset, `Z`, a zone's name, or a word that isn't a clock reading. Only an ISO date, with or
// without a time after it, is known to say nothing, and anything else is let be.
@(private = "file")
says_where :: proc(text: string) -> bool {
	if len(text) < 10 do return true
	for i in 0 ..< 10 {
		digit := text[i] >= '0' && text[i] <= '9'
		if (i == 4 || i == 7) ? text[i] != '-' : !digit do return true
	}
	rest := text[10:]
	if len(rest) > 0 && (rest[0] == 't' || rest[0] == ' ') do rest = rest[1:]
	for ch in rest {
		switch ch {
		case '0' ..= '9', ':', '.', ' ':
		case:
			return true
		}
	}
	return false
}

// `x::date` and the like, and a `date` or `timestamp` cast to a moment.
@(private)
time_cast :: proc(a: ^Analyzer, v: Val, target: string, location: int) {
	if !a.own || a.cat.dialect != .Postgres do return
	if v.has_literal {
		time_literal(a, v, target)
		return
	}
	base := base_of(a.cat, target)
	if is_moment(a, v.type) {
		switch base {
		case "date", "timestamp", "time", "timetz":
			x := shown(a, v)
			subject := x != "" ? fmt.tprintf("`%s::%s`", x, base) : fmt.tprintf("a `timestamptz` cast to `%s`", base)
			if x != "" && location >= 0 && strings.has_prefix(strings.to_lower(a.text[location:min(location + 5, len(a.text))], context.temp_allocator), "cast(") do subject = fmt.tprintf("`cast(%s as %s)`", x, base)
			moment_made(a, v, base, subject, location)
		}
		return
	}
	if base != "timestamptz" do return
	if kind := zoneless(a, v.type); kind != "" do zoneless_made_moment(a, v, kind, "cast to a `timestamptz`", location)
}

// An operator between a moment and a `date` or `timestamp`, which reads that in the session's zone, or with a literal that does.
@(private)
time_operator :: proc(a: ^Analyzer, left, right: Val, args: []string, location: int) {
	if !a.own || a.cat.dialect != .Postgres || len(args) != 2 do return
	time_literal(a, left, args[0])
	time_literal(a, right, args[1])
	for v, i in ([]Val{left, right}) {
		kind := zoneless(a, v.type)
		if kind == "" do continue
		other := i == 0 ? right : left
		if is_moment(a, args[i]) || is_moment(a, other.type) {
			zoneless_made_moment(a, v, kind, fmt.tprintf("made a `timestamptz` beside %s", named(a, other, "a `timestamptz`")), v.location >= 0 ? v.location : location)
		}
	}
}

// What gives one of several values, as `coalesce`, `case` and `in` do, where they're moments.
@(private)
time_common :: proc(a: ^Analyzer, vals: []Val, type: string) {
	if !a.own || a.cat.dialect != .Postgres || !is_moment(a, type) do return
	for v in vals {
		time_literal(a, v, type)
		if kind := zoneless(a, v.type); kind != "" do zoneless_made_moment(a, v, kind, "made a `timestamptz` beside the others", v.location)
	}
}

// A value written to a column: a moment to a `date` or `timestamp`, or one of those, or a literal that says no offset, to a moment.
@(private)
time_written :: proc(a: ^Analyzer, v: Val, column: ^Column) {
	// SQLite's clock writes `2026-11-30 13:38:08`, which an `Instant` can't be read from.
	if a.cat.dialect == .SQLite && column.instant_text && v.param == 0 && v.location >= 0 && v.location < len(a.text) {
		said := strings.to_lower(a.text[v.location:min(len(a.text), v.location + len("current_timestamp"))], context.temp_allocator)
		if said == "current_timestamp" || strings.has_prefix(said, "datetime(") {
			fail(a, v.location, fmt.aprintf("SQLite writes this as `2026-11-30 13:38:08`, and `%s` is read as an `Instant`, kept as text like `2026-11-30T13:38:08.000000Z`", column.name), "Write the time that way: `strftime('%Y-%m-%dT%H:%M:%f000Z', 'now')`, or pass `${now}` from the program.")
		}
		return
	}
	if !a.own || a.cat.dialect != .Postgres || v.param != 0 do return
	time_literal(a, v, column.type)
	base := base_of(a.cat, column.type)
	if base == "timestamptz" {
		if kind := zoneless(a, v.type); kind != "" do zoneless_made_moment(a, v, kind, fmt.tprintf("written to `%s`, a `timestamptz`,", column.name), v.location)
		return
	}
	switch base {
	case "date", "timestamp", "time", "timetz":
		if is_moment(a, v.type) do moment_made(a, v, base, fmt.tprintf("%s, written to `%s`,", named(a, v, "a `timestamptz`"), column.name), v.location)
	}
}

// `current_date` and the clock's other values that have no zone.
@(private)
time_value_function :: proc(a: ^Analyzer, op: string, location: int) {
	if !a.own || a.cat.dialect != .Postgres do return
	now := fmt.tprintf("now() at time zone '%s'", EXAMPLE_ZONE)
	switch op {
	case "SVFOP_CURRENT_DATE":
		time_refused(a, location, "`current_date` is today in the session's time zone", fmt.aprintf("Name the zone: `(%s)::date`, or pass the date as `${{...}}`, computed in the program.", now))
	case "SVFOP_CURRENT_TIME", "SVFOP_CURRENT_TIME_N":
		time_refused(a, location, "`current_time` is the time of day in the session's time zone", fmt.aprintf("Name the zone: `(%s)::time`.", now))
	case "SVFOP_LOCALTIME", "SVFOP_LOCALTIME_N":
		time_refused(a, location, "`localtime` is the time of day in the session's time zone", fmt.aprintf("Name the zone: `(%s)::time`.", now))
	case "SVFOP_LOCALTIMESTAMP", "SVFOP_LOCALTIMESTAMP_N":
		time_refused(a, location, "`localtimestamp` is the clock time in the session's time zone", fmt.aprintf("Name the zone: `%s`.", now))
	}
}

// A call: its arguments made moments, and the functions of a moment that read it in the session's zone. `args` are the types it was chosen for.
@(private)
time_call :: proc(a: ^Analyzer, name: string, args: []string, vals: []Val, written: []json.Value, location: int) {
	if !a.own || a.cat.dialect != .Postgres do return
	moment := false
	for v, i in vals {
		if i >= len(args) do break
		if !is_moment(a, args[i]) do continue
		moment = true
		time_literal(a, v, args[i])
		if kind := zoneless(a, v.type); kind != "" {
			zoneless_made_moment(a, v, kind, fmt.tprintf("made a `timestamptz` for `%s`", name == "timezone" ? "at time zone" : name), v.location >= 0 ? v.location : location)
			return
		}
	}
	if name == "age" && len(vals) == 1 {
		time_age(a, args, vals, location)
		return
	}
	word :: proc(n: json.Value) -> string {
		kind, body := node(n)
		if kind == "TypeCast" do return word(field(body, "arg"))
		if kind != "A_Const" || !has(body, "sval") do return ""
		return strings.to_lower(text_of(field(body, "sval"), "sval"))
	}
	x := len(vals) > 0 ? shown(a, vals[len(vals) - 1]) : ""
	if x == "" do x = "x"
	zone := fmt.tprintf("'%s'", EXAMPLE_ZONE)
	switch name {
	case "timezone":
		// `x at local`, and a zone written in `at time zone`.
		if len(vals) == 1 && is_moment(a, args[0]) {
			time_refused(a, location, fmt.aprintf("`%s at local` is in the session's time zone", x), fmt.aprintf("Name the zone: `%s at time zone %s`.", x, zone))
		} else if len(vals) == 2 && len(written) == 2 && base_of(a.cat, args[0]) == "text" && vals[0].has_literal {
			zone_written(a, vals[0].literal, vals[0].location)
		}
	}
	if name == "make_timestamptz" && len(vals) == 6 {
		time_refused(a, location, "`make_timestamptz` with no zone reads the time in the session's time zone", fmt.aprintf("Name the zone, as its last argument: `make_timestamptz(..., %s)`.", zone))
		return
	}
	if !moment do return
	switch name {
	case "date", "timestamp", "time", "timetz":
		if len(vals) == 1 do moment_made(a, vals[0], name, fmt.tprintf("`%s(%s)`", name, x), location)
	case "date_trunc":
		if len(vals) != 2 || !is_moment(a, args[1]) do return
		unit := word(written[0])
		switch unit {
		case "microseconds", "milliseconds", "second", "seconds": return // the same in every zone, as every offset is whole seconds
		}
		shown_unit := unit != "" ? fmt.tprintf("'%s'", unit) : "..."
		time_refused(a, location, fmt.aprintf("`date_trunc(%s, %s)` truncates it in the session's time zone", shown_unit, x), fmt.aprintf("Name the zone: `date_trunc(%s, %s, %s)`.", shown_unit, x, zone))
	case "extract", "date_part":
		if len(vals) != 2 || !is_moment(a, args[1]) do return
		part := word(written[0])
		if part == "epoch" do return
		shown_part := part != "" ? part : "..."
		if name == "extract" {
			time_refused(a, location, fmt.aprintf("`extract(%s from %s)` reads it in the session's time zone", shown_part, x), fmt.aprintf("Name the zone: `extract(%s from %s at time zone %s)`. Only `epoch` is the same in every zone.", shown_part, x, zone))
		} else {
			time_refused(a, location, fmt.aprintf("`date_part('%s', %s)` reads it in the session's time zone", shown_part, x), fmt.aprintf("Name the zone: `date_part('%s', %s at time zone %s)`. Only `epoch` is the same in every zone.", shown_part, x, zone))
		}
	case "to_char":
		if len(vals) != 2 || !is_moment(a, args[0]) do return
		m := shown(a, vals[0])
		if m == "" do m = "x"
		time_refused(a, location, fmt.aprintf("`to_char(%s, ...)` writes it in the session's time zone", m), fmt.aprintf("Name the zone: `to_char(%s at time zone %s, ...)`.", m, zone))
	case "age":
		if len(vals) == 2 {
			l, r := shown(a, vals[0]), shown(a, vals[1])
			if l == "" do l = "x"
			if r == "" do r = "y"
			time_refused(a, location, "`age` of two moments counts its months and days in the session's time zone", fmt.aprintf("Name the zone: `age(%s at time zone %s, %s at time zone %s)`.", l, zone, r, zone))
		}
	}
}

// `age(x)`, which counts from midnight today, of a moment or a `timestamp`, as PostgreSQL works today out in the session's zone.
@(private = "file")
time_age :: proc(a: ^Analyzer, args: []string, vals: []Val, location: int) {
	if len(args) != 1 do return
	x := shown(a, vals[0])
	if x == "" do x = "x"
	today := fmt.tprintf("(now() at time zone '%s')::date", EXAMPLE_ZONE)
	of := is_moment(a, args[0]) ? fmt.tprintf("%s at time zone '%s'", x, EXAMPLE_ZONE) : x
	time_refused(a, location, fmt.aprintf("`age(%s)` counts from midnight today in the session's time zone", x), fmt.aprintf("Name the zone: `age(%s, %s)`.", today, of))
}

// SQLite's date functions with `'localtime'` or `'utc'`, which are the computer's zone.
@(private)
time_sqlite_call :: proc(a: ^Analyzer, name: string, written: []json.Value) {
	if !a.own || a.cat.dialect != .SQLite do return
	switch name {
	case "date", "tim_", "datetime", "julianday", "unixepoch", "strftime", "timediff":
	case:
		return
	}
	for arg in written {
		kind, body := node(arg)
		if kind != "A_Const" || !has(body, "sval") do continue
		modifier := text_of(field(body, "sval"), "sval")
		location := int(int_of(body, "location", -1))
		switch strings.to_lower(modifier, context.temp_allocator) {
		case "localtime":
			time_refused(a, location, fmt.aprintf("`'%s'` is the zone of the computer the program runs on", modifier), "Compute the date or time in a zone in the program, as `instant.toZonedDateTime(zone).toPlainDate()`, and pass it as `${...}`. SQLite has no other zone.")
		case "utc":
			time_refused(a, location, fmt.aprintf("`'%s'` reads the time as a clock in the zone of the computer the program runs on", modifier), "Leave it out, as an `Instant` is in UTC already. For a clock time in a zone, make the moment in the program with `toZonedDateTime(zone)`, and pass it as `${...}`.")
		}
	}
}

// A zone written in `at time zone`, which has to be a place's name in the zone database: an offset or a POSIX rule counts hours west, an abbreviation
// is one offset all year, and a name the database hasn't got is a typo, or another way of writing one that it has.
@(private)
zone_written :: proc(a: ^Analyzer, zone: string, location: int) {
	if zone == "" do return
	help_name :: proc(suggested: string) -> string {
		return fmt.aprintf("Name the zone, as `'%s'`, which follows its summer time.", suggested)
	}
	// `+05:00`, `5`, `UTC+5`, `Etc/GMT-3`: a fixed offset, with its sign as POSIX has it.
	if sign, hours, minutes, ok := posix_offset(zone); ok {
		east := sign == '-'
		actual := fmt.tprintf("UTC%s%02d:%02d", east ? "+" : "-", hours, minutes)
		written := fmt.tprintf("%s%02d:%02d", sign == '-' ? "-" : "+", hours, minutes)
		opposite := fmt.tprintf("%s%02d:%02d", sign == '-' ? "+" : "-", hours, minutes)
		why := strings.has_prefix(zone, "Etc/") ? "as IANA's names for offsets count hours west of UTC, as POSIX does" : "as POSIX counts hours west of UTC"
		time_refused(a, location, fmt.aprintf("`'%s'` is %s, %s", zone, actual, why), fmt.aprintf("Write `interval '%s'` for UTC%s, or `interval '%s'` for UTC%s, which count as ISO 8601 does. A zone's name, as `'%s'`, also follows its summer time.", written, written, opposite, opposite, EXAMPLE_ZONE))
		return
	}
	if zone == "posixrules" || zone == "Factory" || zone == "localtime" {
		time_refused(a, location, fmt.aprintf("`'%s'` isn't a place's zone", zone), help_name(EXAMPLE_ZONE))
		return
	}
	if place, abbreviation, rule := zone_for_abbreviation(zone); abbreviation {
		time_refused(a, location, fmt.aprintf("`'%s'` is an abbreviation, which PostgreSQL reads as one offset all year", zone), help_name(place != "" ? place : EXAMPLE_ZONE))
		return
	} else if rule {
		time_refused(a, location, fmt.aprintf("`'%s'` is a POSIX rule, not a place", zone), help_name(place))
		return
	}
	if zone_known(zone) do return
	if spelled := zone_spelled(zone); spelled != "" {
		time_refused(a, location, fmt.aprintf("`'%s'` is written `'%s'` in the zone database", zone, spelled), fmt.aprintf("Write `'%s'`, as `TimeZone` reads it.", spelled))
	} else {
		time_refused(a, location, fmt.aprintf("there's no time zone called `'%s'`", zone), fmt.aprintf("Name a zone in the IANA database, as `'%s'`.", EXAMPLE_ZONE))
	}
}

// An offset or a POSIX zone with no rule for summer time: `+05:00`, `-3`, `UTC+5`, `GMT-0530`, `Etc/GMT+5`. Its sign is `+` where none is written.
@(private = "file")
posix_offset :: proc(zone: string) -> (sign: u8, hours, minutes: int, ok: bool) {
	rest := strings.trim_prefix(zone, "Etc/")
	letters := 0
	for letters < len(rest) && (rest[letters] >= 'A' && rest[letters] <= 'Z' || rest[letters] >= 'a' && rest[letters] <= 'z') do letters += 1
	if letters > 0 && letters < 3 do return
	rest = rest[letters:]
	sign = '+'
	if len(rest) > 0 && (rest[0] == '+' || rest[0] == '-') {
		sign = rest[0]
		rest = rest[1:]
	} else if letters > 0 {
		return // `UTC`, and a POSIX rule as `EST5EDT`, which isn't one offset
	}
	digits :: proc(s: string) -> (int, bool) {
		if len(s) == 0 || len(s) > 2 do return 0, false
		n := 0
		for ch in s {
			if ch < '0' || ch > '9' do return 0, false
			n = n * 10 + int(ch - '0')
		}
		return n, true
	}
	h, m := rest, ""
	if colon := strings.index_byte(rest, ':'); colon >= 0 {
		h, m = rest[:colon], rest[colon + 1:]
	} else if len(rest) == 4 {
		h, m = rest[:2], rest[2:]
	}
	hours, ok = digits(h)
	if !ok do return
	if m != "" {
		minutes, ok = digits(m)
		if !ok || len(m) != 2 do return 0, 0, 0, false
	}
	if hours > 24 || minutes > 59 do return 0, 0, 0, false
	return sign, hours, minutes, true
}

// An abbreviation PostgreSQL reads as one offset before it looks for a zone, as `EST` and `CET`, or one of tzdata's POSIX rules, as `EST5EDT`, with the
// place most meant by it, or "" where that isn't clear. All-capital names that aren't these, as `NZ` and `GB`, are zones of their own.
@(private = "file")
zone_for_abbreviation :: proc(zone: string) -> (place: string, abbreviation, rule: bool) {
	switch zone {
	case "EST", "EDT": return "America/New_York", true, false
	case "CST", "CDT": return "America/Chicago", true, false
	case "MST", "MDT": return "America/Denver", true, false
	case "PST", "PDT": return "America/Los_Angeles", true, false
	case "AKST", "AKDT": return "America/Anchorage", true, false
	case "HST": return "Pacific/Honolulu", true, false
	case "WET", "WEST": return "Europe/Lisbon", true, false
	case "BST": return "Europe/London", true, false
	case "CET", "CEST", "MET", "MEST": return "Europe/Berlin", true, false
	case "EET", "EEST": return "Europe/Athens", true, false
	case "MSK": return "Europe/Moscow", true, false
	case "JST": return "Asia/Tokyo", true, false
	case "KST": return "Asia/Seoul", true, false
	case "AEST", "AEDT": return "Australia/Sydney", true, false
	case "NZST", "NZDT": return "Pacific/Auckland", true, false
	case "IST", "AST", "ADT", "NST", "NDT", "SAST", "WAT", "CAT", "EAT", "SGT", "HKT", "PHT", "WIB": return "", true, false
	case "EST5EDT": return "America/New_York", false, true
	case "CST6CDT": return "America/Chicago", false, true
	case "MST7MDT": return "America/Denver", false, true
	case "PST8PDT": return "America/Los_Angeles", false, true
	}
	return "", false, false
}

// `import std/time`'s list of zones' names, in which each one's place, from 1, is its key, as lib/time_zones.slop says. The compiler reads it for
// `time_zone`'s rows, `sloppy_is_zone` and the names a query writes, so the compiler built for WebAssembly, which has no zone database, knows them.
TIME_ZONES_SLOP :: #load("../lib/time_zones.slop", string)

@(private = "file")
zones_listed: []string

@(private = "file")
zone_keys: map[string]int

// The names, by key less one: each line of `ZONE_NAMES`, a multi-line string.
listed_zones :: proc() -> []string {
	if zones_listed != nil do return zones_listed
	// Kept for the compiler's life, past whatever arena this is asked in, on the heap or WASM's own, as WASI has no heap allocator. The names are
	// slices of the list's text, which is built in.
	out := make([dynamic]string, runtime.default_allocator())
	keys := make(map[string]int, 1024, runtime.default_allocator())
	text := TIME_ZONES_SLOP
	inside := false
	for line in strings.split_lines_iterator(&text) {
		trimmed := strings.trim_space(line)
		if !inside {
			inside = trimmed == "let ZONE_NAMES = \"\"\""
			continue
		}
		if trimmed == "\"\"\"" do break
		append(&out, trimmed)
		keys[trimmed] = len(out)
	}
	zones_listed, zone_keys = out[:], keys
	return zones_listed
}

// A zone's key in the list, or 0 for a name it hasn't got.
zone_key :: proc(name: string) -> int {
	listed_zones()
	return zone_keys[name] or_else 0
}

// Whether a name is a zone's: one the list has, or one the zone database the build runs with has, which can be newer than the list. That's
// `TZDIR`, or else /usr/share/zoneinfo, whose files start with `TZif`, as the time library reads them. The compiler built for WebAssembly has
// only the list, so it and the native one differ only on a name that's newer than both.
zone_known :: proc(name: string) -> bool {
	if zone_key(name) > 0 do return true
	when ODIN_OS == .WASI {
		return false
	} else {
		dir := zone_directory()
		if dir == "" || strings.contains(name, "..") || strings.has_prefix(name, "/") || strings.contains_rune(name, 0) do return false
		data, err := os.read_entire_file(strings.concatenate({dir, "/", name}, context.temp_allocator), context.temp_allocator)
		return err == nil && len(data) >= 4 && string(data[:4]) == "TZif"
	}
}

@(private = "file")
zone_directory :: proc() -> string {
	when ODIN_OS == .WASI {
		return ""
	} else {
		dir := os.get_env("TZDIR", context.temp_allocator)
		if dir == "" do dir = "/usr/share/zoneinfo"
		return os.is_dir(dir) ? dir : ""
	}
}

// The name the list has for one written in other letters, as `Europe/Oslo` for `europe/oslo`, or else the zone database, or "". Only looked for
// once a name is missing.
@(private = "file")
zone_spelled :: proc(name: string) -> string {
	for listed in listed_zones() do if strings.equal_fold(listed, name) do return listed
	when ODIN_OS == .WASI {
		return ""
	} else {
		dir := zone_directory()
		if dir == "" do return ""
		found := dir
		for part in strings.split(name, "/", context.temp_allocator) {
			entries, err := os.read_all_directory_by_path(found, context.temp_allocator)
			if err != nil do return ""
			next := ""
			for e in entries do if strings.equal_fold(e.name, part) do next = e.fullpath
			if next == "" do return ""
			found = next
		}
		spelled := strings.trim_prefix(strings.trim_prefix(found, dir), "/")
		if spelled == name || !zone_known(spelled) do return ""
		return strings.clone(spelled)
	}
}

// A `where`'s or an `on`'s comparisons of a moment's date in one zone with a value, as `(due_at at time zone 'Europe/Oslo')::date = ${day}`, which
// works the date out for every row where the column has an index that a range of it would use. The help is that range.
@(private)
time_where :: proc(a: ^Analyzer, n: json.Value) {
	if !a.own || a.cat.dialect != .Postgres do return
	kind, body := node(n)
	if kind == "BoolExpr" {
		if text_of(body, "boolop") == "AND_EXPR" {
			for arg in as_list(field(body, "args")) do time_where(a, arg)
		}
		return
	}
	if kind != "A_Expr" do return
	op := oper_name(field(body, "name"))
	left, right := field(body, "lexpr"), field(body, "rexpr")
	switch text_of(body, "kind") {
	case "AEXPR_OP":
		c, zone, at, ok := date_in_zone(a, left)
		if !ok {
			c, zone, at, ok = date_in_zone(a, right)
			if !ok do return
			left, right = right, left
			switch op {
			case "<": op = ">"
			case ">": op = "<"
			case "<=": op = ">="
			case ">=": op = "<="
			}
		}
		value := one_value(right)
		if value == "" do return
		// From the start of a date, or of the day after it, up to the start of one, or of the day after it.
		switch op {
		case "=": date_lint(a, c, zone, Day_Bound{value, false}, Day_Bound{value, true}, at)
		case ">=": date_lint(a, c, zone, Day_Bound{value, false}, nil, at)
		case ">": date_lint(a, c, zone, Day_Bound{value, true}, nil, at)
		case "<=": date_lint(a, c, zone, nil, Day_Bound{value, true}, at)
		case "<": date_lint(a, c, zone, nil, Day_Bound{value, false}, at)
		}
	case "AEXPR_BETWEEN":
		c, zone, at, ok := date_in_zone(a, left)
		items := as_list(right)
		if !ok || len(items) != 2 do return
		from, to := one_value(items[0]), one_value(items[1])
		if from == "" || to == "" do return
		date_lint(a, c, zone, Day_Bound{from, false}, Day_Bound{to, true}, at)
	}
}

// Where a range of moments starts or ends: at the start of a date, as `one_value` has it, or of the day after it.
@(private = "file")
Day_Bound :: struct {
	value: string,
	next:  bool,
}

// `(c at time zone 'Europe/Oslo')::date` or `date(c at time zone ...)`, of a table's `timestamptz` column, in a zone written in the query or given as
// `${...}`, as the help can make a `TimeZone` of either. Not a zone of each row's own.
@(private = "file")
date_in_zone :: proc(a: ^Analyzer, n: json.Value) -> (c: ^Scope_Col, zone: string, at: int, ok: bool) {
	kind, body := node(n)
	inner: json.Value
	switch kind {
	case "TypeCast":
		target, _ := type_name(field(body, "typeName"))
		if target != "date" do return
		inner = field(body, "arg")
	case "FuncCall":
		_, name := last_name(field(body, "funcname"))
		args := as_list(field(body, "args"))
		if name != "date" || len(args) != 1 do return
		inner = args[0]
	case:
		return
	}
	call_kind, call := node(inner)
	if call_kind != "FuncCall" do return
	if _, name := last_name(field(call, "funcname")); name != "timezone" do return
	args := as_list(field(call, "args"))
	if len(args) != 2 do return
	zone = one_value(args[0])
	if zone == "" || !strings.has_prefix(zone, "'") && !strings.has_prefix(zone, "$") do return
	c = local_col(a, args[1])
	if c == nil || c.rel == nil || c.rel.relation == nil || c.origin == "" || !is_moment(a, c.type) do return
	return c, zone, location_of(args[1]), true
}

// The lint, once a comparison's range is known. Only where an index starts with the column, which the range would use, and none is on an expression of
// it, which may be this one's.
@(private = "file")
date_lint :: proc(a: ^Analyzer, c: ^Scope_Col, zone: string, from, to: Maybe(Day_Bound), at: int) {
	r := c.rel.relation
	column := column_of(c.origin)
	if r.kind != 'r' || !index_starts_with(r, column) do return
	for name in r.expression_indexed do if name == column do return
	written := written_col(a, c)
	// What the program has for each date: the `${...}` it gave, which lowering writes back, or a name for one written in the query.
	parts := make([dynamic]string, context.temp_allocator)
	givens := make([dynamic]string, context.temp_allocator)
	moment :: proc(b: Day_Bound, givens: ^[dynamic]string, named: string) -> string {
		day := b.value
		if !strings.has_prefix(day, "$") {
			given := fmt.tprintf("`%s` the `PlainDate` %s", named, strings.trim(day, "'"))
			if !slice.contains(givens[:], given) do append(givens, given)
			day = named
		}
		if b.next do return fmt.tprintf("${{%s.add(days: 1).startOfDay(zone).instant}}", day)
		return fmt.tprintf("${{%s.startOfDay(zone).instant}}", day)
	}
	f, has_from := from.?
	t, has_to := to.?
	both := has_from && has_to && f.value != t.value
	if has_from do append(&parts, fmt.tprintf("%s >= %s", written, moment(f, &givens, both ? "first" : "day")))
	if has_to do append(&parts, fmt.tprintf("%s < %s", written, moment(t, &givens, both ? "last" : "day")))
	append(&givens, strings.has_prefix(zone, "$") ? fmt.tprintf("`zone` the `TimeZone` that `${{%s}}` names", zone) : fmt.tprintf("`zone` the `TimeZone` for `%s`", strings.trim(zone, "'")))
	with := strings.join(givens[:len(givens) - 1], ", ", context.temp_allocator)
	with = with == "" ? givens[len(givens) - 1] : fmt.tprintf("%s and %s", with, givens[len(givens) - 1])
	lint(a, at, fmt.aprintf("this computes the date of `%s` on every row, so its index can't be used", written), fmt.aprintf("Ask for a range of `%s`, which its index can find: `%s`, with %s. On a day the clocks change it finds the same rows too, if the program and the server have the same tzdata.", written, strings.join(parts[:], " and "), with), "date-without-range")
}

// The columns an index's first expression reads, as `((due_at at time zone 'Europe/Oslo')::date)` reads `due_at`.
columns_read :: proc(n: json.Value, into: ^[dynamic]string) {
	#partial switch v in n {
	case json.Object:
		if ref, ok := v["ColumnRef"]; ok {
			if names := names_of(field(ref, "fields")); len(names) > 0 do append(into, names[len(names) - 1])
			return
		}
		for _, inner in v do columns_read(inner, into)
	case json.Array:
		for inner in v do columns_read(inner, into)
	}
}
