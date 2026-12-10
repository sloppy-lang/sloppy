# Sloppy's grammar

What `src/parser.odin` accepts, as productions. The checker refuses more than this, and `sloppy reference` says what each thing means. Each section ends with a program using what it describes, and the tests compile those programs. Where a production disagrees with the parser, the parser is right.

Notation: `x?` is optional, `x*` is any number, `x+` is at least one, and `a | b` is either. `x,*` is a list separated by commas. `UPPER` is a name whose first letter after any leading `_` is uppercase, as `Shape` and `_Shape` are, and `lower` is any other name. A `//` in a production is a note.

Record fields, record literals, field patterns and list items can be separated by a comma or a line break. Parameters, arguments, type arguments and tuples need commas. Two match arms on one line need a comma between them, unless the first ends with a block's `}`. Two commas in a row are refused.

## Lexical

```text
comment   = '//' to the end of the line | '/*' ... '*/'      // block comments nest
NAME      = (letter | '_') (letter | digit | mark | '_')*    // letters, digits and combining marks of any script
INT       = digit (digit | '_')* | '0x' hex (hex | '_')*    // a `_` only between two digits
FLOAT     = digits '.' digits exponent? | digits exponent    // exponent = ('e' | 'E') ('+' | '-')? digits
STRING    = '"' (char | escape | '${' expr '}')* '"'         // on one line
          | '"""' newline lines newline indent '"""'         // the closing quotes' indentation comes off every line
RAW       = '`' anything but '`' '`'                         // on one line, and `${` is just text
          | '```' newline lines newline indent '```'
CHAR      = "'" (char | escape) "'"
escape    = '\n' | '\t' | '\r' | '\e' | '\0' | '\\' | '\"' | '\$' | '\x41' | '\u{1F600}'
SQL_BLOCK = '{' SQL '}'     // only straight after `.sql<T>`, a top-level `schema`, or `.sql` when it starts as SQL does.
                            // `${...}` in it is Sloppy, and a list of rows after `values` or as all of `in (...)`
```

`1..3` is a range and `1.5` a float, because a dot only continues a number when a digit follows it. `1.` and `.5` are refused, saying to write `1.0` and `0.5`. `0XFF`, `0b101` and `0o17` are refused, saying what to write in hex. A float too big to be one, as `1e999`, is refused as an `int` that doesn't fit is. `..=` is one token. `pair.0.1` is two numbers. `>>` is lexed as two `>`s so that `List<List<int>>` closes, and the parser joins them again when they touch. `>>=` and `>=` are one token each, so `List<List<int>>= []` is refused, saying to write `>> =`.

Braces after `.sql` with no type are a query only when what's in them starts as SQL does: with a word such as `select`, `insert`, `update`, `delete`, `with`, `create` or `begin`, or with `(`, `$` or `--`. Otherwise they're Sloppy, so a field called `sql` can go before a block: `if opts.sql { ... }`. Braces after `.sql` that start with something else, where a block can't go, are refused as a query that doesn't start as SQL does.

Outside strings and comments, a character that only looks like part of the syntax is one error that says what to type: a curly quote, a pair of them on a line, a Unicode minus or dash, `×`, `÷`, `≠`, `≤`, `≥`, `→`, `…`, and full-width brackets and punctuation. So is a character that can't be seen: a no-break or other unusual space, a zero-width one, or a byte order mark after the start of the file. Any other character that's neither a name's nor the syntax's is refused as such.

The reserved words are `fn type mutable opaque interface pub import let var if else match for in while return break continue defer try with is assert extern true false`. Everything else on this page that looks like a keyword is only special in one place. See [Contextual words](#contextual-words).

A line break ends a statement, and `;` puts two on one line.

Inside `( )` and `[ ]`, as in a call's arguments, a parameter's default, a list or an index, a line break never ends an expression: `(a` and `+ b)` on the next line is one sum. A `{` puts the rules below back, for a block, a record's literal or a `match`. Inside brackets, a line that starts with `(`, `[`, `<` or `{` still doesn't attach to what's above it, so a list of lists can go a line each without commas. In a list, a line starting with `-` after an item is refused.

Outside brackets, a line continues the one before it only if it starts with:

- `.` or `?.`, continuing a chain. A `.` followed by an uppercase name or a `{` doesn't: `.Done` and `.{ ... }` on a line of their own are values, as the last one of a block or the next item of a list, since fields and methods start lowercase. In a match arm's body, a line starting with `.` is instead the next arm if a `=>` comes before the line ends, outside any bracket. Looking for that `=>` follows a bracket opened on the line to where it closes, even on a later line, and goes on to a next line that starts with `|`, `if` or `=>`, so a pattern can take several lines.
- `&&`, `||` or `??`.
- `..` or `..=`.
- `else`, after a `let`'s value, as in `let n = text.toInt()` and `else { return 0 }` on the next line.
- `=` or `:` after a `let`'s name, or the type after its `:`.

A line also carries on after a `|` at its end in a type, after a `.` at its end before a name, and inside a `${...}` of a string, which can hold line breaks.

So `a\n+ 2` is refused, saying to put the `+` at the end of the line or the whole in brackets. A `-` starting a line is a value of its own, and so is a `(`, `[`, `<`, `{` or `with`. A trailing block on the line after its call is refused, saying to move its `{` up. A value on the line after a bare `return` is refused, and so is any statement after a `return`, `break` or `continue` in the same block.

In a program:

```slop
fn main() {
  let name = "Ada"
  let greeting = "hi ${name}, a \"quote\" and \u{1F600}"
  let pattern = `"${c}"` // raw: `${` is just text
  let letter = """
    Dear ${name},
      indented by two
    """
  let c = 'a'
  let big = 1_000_000 + 0xFF
  let ratio = 1.5e-3
  let größe = (big
    + 1) // inside brackets, a line break doesn't end it
  /* a block comment /* that nests */ */
  print("${greeting} ${pattern} ${letter} ${c} ${big} ${ratio} ${größe}")
}
```

## Declarations

```text
file       = decl*
decl       = 'test'? (import | type_decl | alias | interface | fn_decl | component | const | extern)   // a declaration only tests can use
           | test | fixture | link | schema | column

import     = 'import' path ('as' NAME)? ('.' '*' | '{' NAME,* '}')?
path       = NAME ('/' NAME)*                                      // `std/NAME`, or `std/NAME/NAME` and deeper for one under another's, is a standard library, and any other is from the project's source directory or a dependency
const      = 'pub'? 'let' NAME ('.' NAME)? (':' type)? '=' expr    // `let math.PI = ...` puts it on a name
test       = 'sim'? 'test' STRING ('(' 'timeout' ':' (STRING | 'Duration' '.' lower '(' INT ')') ')')? block      // and in its block, `skip` STRING, and first in it, `cases`
cases      = 'cases' '{' column ('|' column)* (NEWLINE expr ('|' expr)*)+ NEWLINE '}'   // a header, then a row for each case
column     = NAME (':' type)?
fixture    = 'pub'? 'fixture' NAME '(' ('lifetime' ':' '.' NAME)? ')' ':' type block   // with `provide` expr in it, and `use(NAME)` in a test or fixture gets it. The lifetime is `.Test`, or `.Run`

type_decl  = 'pub'? 'mutable'? 'opaque'? 'type' NAME type_params? ('(' (NAME ':')? type ')')? (':' type,+)? ('=' type_body)? rule?
           | 'pub'? 'type' NAME '(' (NAME ':' type),+ ')' (':' type,+)? '=' valued+   // a union of names, each with these values
type_body  = '{' field* '}'                                        // a record
           | ('view' | 'changes') type '{' derived* '..'? '}'      // a record made from another, with no rule of its own. `..`, last and only in `view`: read as itself
           | variant+                                              // a union
derived    = NAME (':' type)? ('=' NAME)?                          // a field or a method taking only `self`, by another name after `=`
           | NAME '{' derived* '}'                                 // only in `changes`: a change of a record inside it
           | STRING '=' NAME                                       // only in `view`: a key that can't be a name
valued     = '|' NAME '(' literal,+ ')'                            // `NotFound(404, "Not Found")`: a number, text, `true`, `false` or a `Char`
alias      = 'pub'? 'alias' NAME type_params? '=' type              // `alias` is only a word here
field      = 'pub'? 'var'? NAME ':' type ('=' expr)?     // `pub` only in an opaque type, `var` only in a mutable one
variant    = '|' NAME ('(' type,* ')' | '{' field* '}')?
rule       = 'where' expr ('else' (STRING | 'Invalid' '(' STRING ',' STRING ')'))?
type_params = '<' (NAME (':' type ('+' type)*)? ('=' type)?),* '>'   // bounds, as in `T: Ord + Shown`, and a default

interface  = 'pub'? 'mutable'? 'interface' NAME type_params? (':' type,+)? ('for' type,+)? '{' fn_decl* '}'   // `:` only `Marshal`; `for`: types that are one without saying so; a `fn_decl` with a block gives the method a default
fn_decl    = 'pub'? 'fn' (NAME '.' (NAME | keyword) | NAME) type_params? '(' params ')' (':' type)? block?   // a method, or an interface's, can be called what a keyword is
params     = ('self' ','?)? param,*
param      = 'comptime'? NAME (':' type)? ('=' expr)?    // the type can be left out where an interface gives it; `comptime` is only a word here
component  = 'pub'? 'component' NAME type_params? '(' params ')' (':' type)? block   // Gooey

extern     = 'extern' STRING 'checked'? '{' ('pub'? (c_fn | c_type | c_const))* '}'   // `checked`: the C compiler compares each line with the header
c_fn       = 'blocking'? 'fn' NAME '(' c_param,* ')' (':' type ('frees' NAME)?)?   // no body. `blocking` runs it on the pool of threads
c_param    = NAME ':' ('out' | 'inout' | 'pointer')? type ('frees' NAME)? ('=' 'lengthOf' NAME)?   // `out` and `lengthOf` parameters aren't passed, and an `out` comes back. `frees` is for an `out string`
c_type     = 'type' NAME ('=' STRING)? ('drops' NAME)?   // the string is what C calls it. `drops` names a function of the block's, or C's own, as `free`
           | 'type' NAME '=' 'struct' STRING? '{' c_field,* '..'? '}'   // a struct that's copied each way, and a record here. `..` keeps the rest of C's struct in it
           | 'type' NAME '=' 'int' STRING   // a whole number C has a name for, as `off_t`, and an `int` here
c_field    = NAME ':' type ('[' INT ']')?   // `m: f32[16]` is an array of numbers, a list here
           | NAME ':' 'pointer' type        // `ptr: pointer MutBytes` lends a buffer for the call. `Bytes` or `MutBytes`
           | NAME ':' type '=' 'lengthOf' NAME   // how long the buffer in that field is. C's field alone: the record doesn't have it
c_const    = 'const' NAME ':' type
link       = 'link' STRING
schema     = 'pub'? 'schema' UPPER? 'sqlite'? (SQL_BLOCK | STRING)    // SQL, outside any braces
column     = 'column' NAME ('.' NAME)+ ('in' NAME)? ':' NAME          // SQL: `column users.id: UserId`
```

- **Three kinds of type,** told apart by what follows the name: `= { ... }` is a record, a line starting with `|` is a union, and `(T)`, with no `=`, is a type of one value. `type UserId(int)` is made with `UserId(1)` and read with `id.value`, `let UserId(n) = id` or a pattern `UserId(n)`. On the wire it's what it holds. `type Age(years: int)` names what it holds, so `age.years` reads it instead of `.value`, and it's still made with `Age(41)`.
- **`alias`:** `alias Owner = UserId` is another name for the same type. `type X = T` with anything but a record or a union after `=` is refused, saying which to write: `type X(T)` for a type of its own, and `alias X = T` for another name.
- **`|` in a type:** `A | B` on one line is a union of types, as error sets are written, and a `|` at the end of a line carries it on to the next. A `|` that starts a line is the next variant of the union being declared.
- **`view` and `changes`** are only words here, before a type's name on the same line. A view lists fields and methods that take only `self`, and `UserCard.from(user)` makes one. A change has a `FieldChange<T>` for each field it lists.
- **`test` before a declaration,** on the same line, as in `test pub fn` or `test type`, leaves it out of a program: only `test` blocks and other `test` declarations can use it. `pub test` is refused, saying to write `test pub`.
- **`cases`:** the first thing in a test's block. The rest of the block runs once for each row, with the header's names for that row's cells. It's read as the `for` over a list of tuples it could be written as. A failed `assert` straight inside a test's `for` says what the loop was on and goes on to the next item, so here it says which row, and the next row runs. A row is one line, with as many cells as the header has columns (up to eight). A comment or a blank line can go between two rows. A `|` outside brackets ends a cell, so `a | b` as a cell is written `(a | b)`, while `||`, a closure and a `match` work as cells unchanged. A column with no type has the type a list of its cells would have. A column with a type has each cell checked against it.
- **`: Shape` after a type's name** is what makes it a `Shape`: having the methods isn't enough. On a type of one value, it also gives the type each of the interface's methods it doesn't write, made from what it holds.
- **A block after an interface's method** is its default: a type that says the interface and doesn't write the method has it, and one that writes it has its own. The default's `self` is whichever type took it, so it's seen only through the interface's methods, and every other name in the block is what it is in the interface's file. What else the block asks of `self`, as `json.encode(self)` does, is asked of each type that takes the default, where that type is declared. A method with no `self` can't have a default, a default can't have an `inline for` or a `match type`, and `pub`, `test` and `blocking` can't go before a method in an interface. A type that says two interfaces with a method of one name, either of which has a default, writes the method. A type the interface lists with `for` has a default only where it's used as the interface.
- **`: Marshal` after an interface's name,** as in `interface Sent: Marshal`, says that each of its types says `Marshal` too, and is an error at a type that says `Sent` and doesn't. A value held as `Sent` is then encoded as what it holds would be, and so is a `T: Sent`. `Marshal` is the only thing an interface can ask this way.
- **`for` in an interface,** as in `interface Shown for int, string`, lists types that are one without saying so, as a primitive or a library's type can't say it. It's only in the interface's own declaration, so only its package can list types. A generic type written without type arguments, as `List`, is listed with any, and `List<int>` only as that.
- **`where`:** the rule refuses a `mutable type`, a union, an alias, a view and a change. A generic record can have one. In a record's rule, `self` is the value being made. In a one-value type's rule, `self` is what it holds, as in `where self >= 0`, and `self.name` is the type's own `name` if it has one, and otherwise the `name` of what it holds. `else` after a rule says what a client is told, and must be plain text.

In a program:

```slop
import std/time { PlainDate }

type UserId(int) // a type of one value: `UserId(1)`, and `id.value` is the `int`
alias Owner = UserId // another name: the same type as `UserId`
opaque type Email(string) // only this package can make one, or read what it holds
type Port(int) where self >= 1 && self <= 65535 else "has to be a port"
type User: Named = { id: UserId, name: string, nickname: string? }
type NewUser = view User { name, nickname, .. } // read as itself, as `..` says

type Ask =
  | Schemas // nothing in it
  | Tables(string) // by position
  | Columns { schema: string, table: string } // by name

mutable type Tally = {
  var total: int,
}

interface Named {
  fn shown(self): string
  fn loud(self): string { return self.shown().upper() } // a default: a type that doesn't write `loud` has this one
}

interface Shouted for string { // `string` can't say it's one, so it's listed here
  fn upper(self): string
}
type Name(string): Shouted // gets `upper` from the `string` it holds

let LIMIT = 3
let Tally.START = 0 // a constant on a name

fn User.shown(self): string {
  return self.nickname ?? self.name
}

fn Tally.add(self, n: int) {
  self.total += n
}

fn describe(ask: Ask): string {
  return match ask {
    .Schemas => "schemas"
    .Tables(schema) => "tables in ${schema}"
    .Columns { schema, table } => "columns of ${schema}.${table}"
  }
}

test "a user is shown by nickname" {
  let user = User { id: UserId(1), name: "Ada", nickname: "ada" }
  assert user.shown() == "ada"
}

test "ports" {
  cases {
    number | fits  | name: string?
    8080   | true  | "http"
    0      | false | None
    70000  | false | None
  }
  assert Port(number).isOk() == fits
  assert (name ?? "").length <= 4
}

fn main() {
  let owner: Owner = UserId(2)
  let tally = Tally { total: Tally.START }
  tally.add(LIMIT)
  let day = PlainDate.parse("2026-11-07") ?? PlainDate.parse("2026-01-01").expect("a date")
  let UserId(n) = owner
  print("${owner.value} ${n} ${tally.total} ${describe(.Tables("public"))} ${Port(8080)} ${day}")
}
```

## Types

```text
type      = atom ('|' atom)*                     // all on one line
atom      = NAME ('.' NAME)* ('<' type,* '>')? opt
          | '(' type ')' opt
          | '(' type ',' type,+ ')' opt          // a tuple, of 2 to 8
          | 'mutable'? 'fn' '(' type,* ')' (':' type)?
opt       = '?'?                                 // one inside another is `Option<User?>`, and `User??` is refused
```

- **Function types have no parameter names,** so a function value can only be called with positional arguments.
- **An optional optional** is written `Option<T?>`. Errors, hover and `sloppy doc` write it that way too.
- **An optional function needs brackets:** a `?` after `fn(int)` doesn't parse, so write `(fn(int))?` or `Option<fn(int)>`. `fn(): int?` is a function that returns an optional.

In a program:

```slop
type NotFound = { what: string }
type Denied = { who: string }

fn find(name: string): Result<int?, NotFound | Denied> {
  if name == "" { return Err(NotFound { what: "a name" }) }
  if name == "root" { return Err(Denied { who: name }) }
  return Ok(None)
}

fn apply(f: fn(int): int, x: int): int {
  return f(x)
}

fn main() {
  let pair: (int, string) = (1, "one")
  let nested: Option<int?> = Some(None) // present, but empty
  let maybe: (fn(int): int)? = None
  let double = (n: int) => n * 2
  print("${pair[0]} ${pair[1]} ${debug(nested)} ${maybe == None} ${apply(double, 4)} ${find("x").isOk()}")
}
```

## Statements

```text
block     = '{' stmt* '}'
stmt      = let | assign | return | 'break' | 'continue' | while | for | inline_for | scope
          | 'defer' expr | 'assert' expr | expr
let       = ('let' | 'var') (NAME | pattern) (':' type)? '=' expr ('else' NAME? block)?
assign    = expr assign_op expr
assign_op = '=' | '+=' | '-=' | '*=' | '/=' | '%=' | '&=' | '|=' | '^=' | '<<=' | '>>='
return    = 'return' expr?                       // the value has to be on the same line, and nothing can follow in the block
while     = 'while' clause,+ block                // as an `if`'s: `expr` or 'let' pattern '=' expr
for       = 'for' (item | lower ',' item) 'in' expr block      // with two names, the first is the position
item      = lower | '(' pattern,+ ')'
inline_for = 'inline' 'for' (lower | lower ',' lower) 'in' expr block   // `fieldsOf<T>()`, `variantsOf<U>()`, `typeArgsOf<T>()`, or a value made of `comptime` parameters
scope     = 'scope' NAME block
```

- **`inline for`** is a copy of its block for each field of a record, or of a variant with named fields, checked as ordinary code for that field's type. It can only go in a function, and makes that function a template: checked as written, and again for each set of types it's called with. `f.name` is a string literal, and in `"${f.name}"` it's part of the text around it. `f.get(x)` is `x`'s field of that name. With two names, the first is an `int` literal: the field's position. `f` alone isn't a value, and `break` and `continue` can't leave the loop. Over `variantsOf<U>()` it's a copy for each variant of a union, or each member of `A | B`, and over a value it's a loop a build unrolls for a call that writes out the `comptime` parameters it's made of. Over `typeArgsOf<T>()` it's a copy for each of `T`'s type arguments, whose `a.Type` is the type. It takes a name, not a pattern. `fieldsOf`, `variantsOf` and `typeArgsOf` mean nothing anywhere else.
- **`inline for` where a value goes:** `T { inline for f in fieldsOf<T>() { f: value } }` makes a `T` a field at a time, and `(inline for f in fieldsOf<T>() { value })` keeps a value for each field. Its block is one value, after `f:` in a literal.

- **A name or a pattern after `let`:** `let` reads a pattern when what follows starts with `(` or `.`, or is an uppercase name followed by `(`, `{` or `.`. Anything else is a name. `var` only takes a name.
- **`else e { ... }`** names a `Result`'s error for the block, the way `scope s` names its handle. It only goes after a plain name, and an optional has no error to name. A value after `else`, as in `let n = opt else 0`, is refused, saying to write `opt ?? 0`. `let x: = 1` is refused, saying to take out the `:`.
- **Wrapping has no assigning form:** write `x = x +% 1`.
- **A `var` with no type written** is the narrowest type that covers what's assigned to it anywhere: `var best = 0` and a later `best = None` make it an `int?` from the start. Variants join to their union and `T` with `None` to `T?`, and nothing else does.
- **Statements that end at their brace:** `if`, `match` and a bare `{ ... }` do, so another statement can follow on the same line. `defer { ... }` is `defer` with a block expression.

In a program:

```slop
fn parseAge(text: string): Result<int> {
  let age = text.toInt() else { return Err(Error("`${text}` isn't a number")) }
  return Ok(age)
}

fn total(args: List<string>): Result<int> {
  var sum = 0
  let (first, rest) = (args.first() ?? "0", args.length - 1)
  let base = parseAge(first) else e {
    return Err(Error("the first one: ${e.message}"))
  }
  sum += base + rest
  for i, arg in args {
    if i == 0 { continue }
    sum += try parseAge(arg)
  }
  for n in 0..3 { sum += n } // 0, 1 and 2
  for n in 1..=2 { sum += n } // 1 and 2
  let queue: MutList<int> = MutList.empty()
  queue.push(1)
  while let n = queue.pop() {
    sum += n
  }
  defer print("done")
  assert sum >= 0
  return Ok(sum)
}

fn main() {
  let results: Channel<int> = Channel.bounded(4)
  scope s {
    for n in 1..4 { s.spawn(() => results.send(n * n)) }
  }
  results.close()
  var squares = 0
  while let n = results.recv() { squares += n }
  var largest = squares // an `int?`, since below it can be `None`
  if squares == 0 { largest = None }
  print("${total(["40", "1"]) ?? -1} ${squares} ${largest ?? 0}")
}
```

## Expressions

```text
expr      = binary
binary    = unary (binop unary | 'is' pattern | ('..' | '..=') binary)*      // see the table
unary     = ('-' | '!' | '~' | 'try') unary | postfix
postfix   = primary suffix*
suffix    = ('.' | '?.') (NAME | keyword)             // a field or a method
          | type_args? '(' args ')' trailing?        // see Calls
          | '{' record_field* '}'                    // a literal, only after UPPER, `x.UPPER` or `.`
          | 'with' '{' record_field* '}'
          | 'into' type '{' record_field* '..'? '}'   // `body into User { id: 7, .. }`: `into` and the type on the line of what's before it. `..` last
          | '?.'? '[' expr ']'                       // `xs[i]`, and `pair[0]` or `pair?.[0]` with the number written there. After a `?.`, `a?.xs[i]` is `None` for an empty `a`
          | '.sql' ('<' NAME '>')? SQL_BLOCK ('.stream' '(' ('fetch' ':' expr)? ')' | '.timeout' '(' expr ')')*   // SQL
primary   = INT | FLOAT | CHAR | STRING | RAW | 'true' | 'false' | NAME
          | lambda | '(' expr ')' | '(' expr ',' expr,* ')' | '[' expr,* ']'
          | '.' NAME | '.' '{' record_field* '}' | if | match | match_type | block | path
          | '(' 'inline' 'for' ... ')'                        // a value for each field: see Statements
path      = '@' (type_root | '.' (NAME | keyword)) step*         // nothing between `@` and what follows
type_root = NAME ('.' UPPER)? type_args?                  // `Order`, `Page<Job>`, `places.Page<Job>`
step      = '.' (NAME | keyword) | '[' expr ']'           // a field, or a list's item or a map's key
record_field = NAME ':' expr | NAME | expr '.' NAME   // `order.id` alone fills `id`
          | 'inline' 'for' ... '{' NAME ':' expr '}'   // every field, each from the same expression
if        = 'if' clause (',' clause)* block ('else' (if | block))?
clause    = expr | 'let' pattern '=' expr            // `if let a = x, let b = y, a < b { ... }`
match     = 'match' expr '{' (pattern ('if' expr)? '=>' arm ','?)* '}'
arm       = expr | expr assign_op expr | 'return' expr? | 'break' | 'continue'
match_type = 'match' 'type' type '{' (type_arm '=>' arm ','?)* '}'
type_arm  = type | 'has' NAME | 'record' | 'union' | '_'
```

- **`match type`** asks what a type is, and makes the function it's in a template, as `inline for` does. Its arms are tried in order, and the first that takes the type is what the function is for that type. What each arm takes:
  - a type: itself;
  - a generic type's name without arguments, as `List`: any instance of it;
  - an interface or a bound, as `Shown` or `Arithmetic`: what satisfies it;
  - `has NAME`: a type with a method of that name;
  - `record`: a record of the program's;
  - `union`: a whole union, declared or of types as `A | B`;
  - `_`: anything.

  Only that arm is checked for the instance, with the type it took in place of the one asked about. Without `_`, a type no arm takes is an error at the call that asked for it. Refused: a name before the type (as in `n: Arithmetic`), a guard, an arm after `_`, any other word, `has` with no name, and a value as the subject.

From loosest to tightest:

| Binds | Operators | Note |
|---|---|---|
| 1 | `..` `..=` `\|\|` | `0..n + 1` is `0..(n + 1)`. `..` stops before its end, and `..=` includes it |
| 2 | `&&` | |
| 3 | `==` `!=` `<` `>` `<=` `>=` `is` | Left to right, so `0 < a < 2` is `(0 < a) < 2`, which is a type error |
| 4 | `??` | Tighter than comparing, so `a ?? 0 == 0` is `(a ?? 0) == 0`, and looser than `+`, so `a ?? b + 1` is `a ?? (b + 1)` |
| 5 | `+` `-` `+%` `-%` `\|` `^` | Bitwise as in Go, so `a & 1 == 0` means what it looks like |
| 6 | `*` `/` `%` `*%` `&` `<<` `>>` | |
| prefix | `-` `!` `~` `try` | `try f().g()` is `try (f().g())`, as `try f().context("...")` needs, so a chain on what `try` gives is `(try f()).g()` |
| postfix | `.` `?.` a call `[i]` `with` a literal | `x + p with { a: 1 }` is `x + (p with { a: 1 })` |

- **`{` in a condition:** in an `if` or `while` condition, after `in` in a `for`, and in a `match` subject, a `{` starts the block. So a record literal, a trailing block and a field pattern all need brackets there: `if p == (P { a: 1 }) { ... }`, `if Button("Add") { ... }`. A `{` after an `is` pattern starts the block for the same reason. Where the braces are followed on their line by another `{`, as in `if p == P { a: 1 } { ... }`, they can't be the block, and that's refused, saying where the brackets go. So is `.{ ... }`, whose `{` can't be a block. In a condition inside another, as a `match` in an `if let`, the `{` after it is the outer one's block.
- **`=` in a condition:** `if x = 1 { ... }` is refused, saying to write `x == 1`.
- **Paths:** `@Order.lines[i].quantity`, or `@.lines[i].quantity` where what it goes to says where it starts. A path ends before a `.name(`, which calls a method on it, so `@.city.under(@.shipping)` is `under` on `@.city`. A step is never called: `@.lines(2)` is an error whose fix is `@.lines[2]`. After `@.`, the first name is always a step. `places.Address.city` after `@` is a package's type when `places` is a package, which the checker says, unless type arguments follow, as in `@places.Page<Job>.total`. `@(` isn't anything yet. `@` anywhere else, as before a declaration or a field, is refused as an annotation.
- **Braces as a value:** a bare `{ ... }` is a block expression, and it gives back its last value. `{ a: 1 }` and `{ "a": 1 }` are refused, and `.{ a: 1 }` is a record whose type comes from where it goes.
- **Tuples:** 2 to 8 values. `()` isn't a value, and an empty `Result` is `Ok()`.

In a program:

```slop
type Point = { x: int, y: int }
type Shape = | Dot | Circle(float) | Box { w: int, h: int }
type Pin = { x: int, y: int, label: string = "" }

fn main() {
  let p = Point { x: 1, y: 2 }
  let x = 5
  let moved = p with { x: 3 } // a copy, with one field changed
  let pin = p into Pin { y: p.y + 1, .. } // a `Pin` with `p`'s `x`, and `label`'s default
  let short = Point { x, y: p.y } // `x` alone is `x: x`
  let paths = Point { p.x, moved.y } // `p.x` alone fills `x`
  let nick: string? = None
  let shown = nick?.upper() ?? "anonymous"
  let size = if x > 3 { "big" } else if x > 1 { "medium" } else { "small" }
  let shape: Shape = .Circle(2.0)
  let round = shape is .Circle(_)
  let area = match shape {
    .Dot => 0.0
    .Circle(r) if r > 1.0 => 3.14 * r * r
    .Circle(_) => 1.0
    .Box { w, h } => float(w * h)
  }
  let doubled = {
    let k = x * 2
    k + 1 // a block gives back its last value
  }
  let wrapped: u8 = 250 +% u8(10) // `+%` wraps instead of panicking
  let flags = (x & 1) | (x << 2)
  let fallback = nick?.length ?? 0 == 0 // `(nick?.length ?? 0) == 0`
  if let n = nick, n.length > 3 { print(n) } // clauses, separated by commas
  print("${moved.x} ${pin.y} ${short.x} ${paths.y} ${shown} ${size} ${round} ${area} ${doubled} ${wrapped} ${flags} ${fallback}")
}
```

## Calls

```text
call      = callee type_args? '(' args ')' trailing?
args      = expr,* (NAME ':' expr),*                 // by position first, then by name
type_args = '<' (NAME '=' type | type),* '>'
trailing  = '{' ((lower (':' type)?),+ '=>')? stmt* '}'   // a closure, on the same line as the `)`
```

- **Filling parameters:** positional arguments fill parameters from the first. Named ones fill by name, and any parameter can be named. A positional argument after a named one is an error. Whatever's left needs a default. A default can't use another parameter.
- **A parameter with a default is only passed by name,** so `box("ok", 4)` is an error that says to write `box("ok", width: 4)`. So is a literal `true` or `false` for a parameter declared `bool`, as in `fetchMore(tab, all: true)`, unless it's the only parameter besides `self`, as in `w.setVisible(true)`, or its type is a type parameter, as in `xs.add(true)`. The error's fix names every positional argument after it too, as none can follow a named one. A trailing block fills its parameter whatever its default, and a variant such as `Some(x)` has no names to give.
- **The trailing block fills the last parameter that's a function** (a `fn`, a `mutable fn` or a name for one, such as Gooey's `View`), wherever it is. Positional arguments go past it. So `db.transaction(isolation: .Serializable) { ... }` gives the block to the work, and not to `lockTimeout`. A call with no such parameter can't take a block.
- **`return` and `try` can't go straight in a trailing block without `=>`,** as in `Stack(gap: 8) { ... }`. Pass it inside the brackets instead: `Stack(gap: 8, children: () => { ... })`. In a closure inside such a block they belong to that closure, and `f() { x => ... }` has its `=>`.
- **A function by name converts what it returns,** as a closure does: `.get("/", user)` works where a `fn(Request): Reply` is wanted and `user` returns a `Response`, as `r => user(r)` would. A function held in a variable doesn't.
- **A trailing block needs `()` before it:** `twice { ... }` is refused. A block with parameters on the line after the call is refused, saying to move its `{` up.
- **Telling type arguments from comparisons:** the parser tries reading the `<` as type arguments. That counts only if what's inside parses as types and the `>` is followed straight away by `(` on the same line. Otherwise it's all read again as comparisons.
  - A type parameter's default is for what the arguments don't say. With `fn pick<T = int>(x: T)`, `pick("a")` makes `T` a `string`, and one only in what a closure's parameters are, as `Body` is in `.post("/", req => ...)`, has its default, so the closure knows what `req` is. A parameter's type written in the closure says it, as what the closure returns does.
  - Type arguments go by name with `=`, and value arguments with `:`. `f<B: int>(x)`, with an uppercase name, is read as type arguments, and says to write `f<B = int>(x)`. `f(b = 1)` says to write `b: 1` when `b` is one of `f`'s parameters.
  - A function value takes its arguments by position, as its type has no parameter names.
  - Only a name or a method takes them: `x.f<T>(...)` works, and a type argument without a call doesn't parse.
  - `Page<U> { ... }` is a literal that says its type arguments, where nothing else would.
  - Two or more type arguments that are all lowercase names but the built-in types, as `b` and `c` in `f(a < b, c > (d))`, are refused, saying that's how it reads and to put each comparison in brackets.
- **A `(` on a new line** starts something new instead of calling, inside brackets too.

In a program:

```slop
fn box(label: string, width: int = 10, fill: Char = ' '): string {
  var out = label
  while out.length < width { out = "${out}${fill}" }
  return "[${out}]"
}

fn twice(f: fn(int): int): int {
  return f(f(1))
}

fn around(f: fn(int): int, label: string = "="): string {
  return "${label}${f(1)}"
}

fn pick<A = int, B = string>(a: A, b: B): string {
  return "${a} ${b}"
}

fn main() {
  let a = box("ok") // by position, the rest from defaults
  let b = box("ok", fill: '.') // a default only by name, skipping `width`
  let c = box(width: 4, label: "ok") // by name, in any order
  let d = twice() { n => n + 3 } // a trailing block fills the last parameter that's a function
  let e = pick<B = int>(1, 2) // a type argument by name, with `=`
  let f = around(label: "+") { n => n * 2 } // to `f`, not to `label`, which comes after it
  let xs = [3, 1, 2].filter(n => n > 1).map(n => "${n * 10}")
  print("${a} ${b} ${c} ${d} ${e} ${f} ${xs.join(", ")}")
}
```

## Closures

```text
lambda    = lower '=>' body
          | '(' (lower (':' type)?),* ')' (':' type)? '=>' body
body      = block | expr | expr assign_op expr               // `e => message = e.text`
```

- **A return type** goes after the brackets, as on a function: `(x: int): int => x`. Without one, it's worked out from where the closure goes, or from what it gives back.
- **A trailing block's parameters** can have types too: `f() { x: int => ... }`.
- **What comes back:** a block body gives back its last value, and `return x` in it works too. `x => return x` doesn't parse.

In a program:

```slop
fn main() {
  let inc: fn(int): int = n => n + 1 // one parameter needs no brackets, and its type can come from where it goes
  let add = (a: int, b: int) => a + b // two, or a type, need them
  let half = (n: int): float => float(n) / 2.0 // and so does a return type
  let now = () => 42 // and so does none
  let limit = 10
  let capped = [4, 12].map(n => { // reads `limit`, which a separate function would have to be passed
    if n > limit { return limit } // leaves the closure
    n // its last value is what it gives back
  })
  var count = 0
  let bump = () => { count += 1 } // captures a `var`, so it's a `mutable fn`
  bump()
  print("${inc(1)} ${add(2, 3)} ${half(3)} ${now()} ${capped[1]} ${count}")
}
```

## Patterns

```text
pattern   = atom ('|' atom)*
atom      = '_' | '_' ':' type | lower | lower ':' type          // `n: int` asks what a `T` turned out to be
          | INT | FLOAT | STRING | RAW | 'true' | 'false' | '-' (INT | FLOAT)
          | CHAR '..=' CHAR | int '..=' int                      // both ends included, and `int` is INT or '-' INT
          | '(' pattern ')' | '(' pattern ',' pattern,+ ')'
          | ctor
ctor      = ('.' NAME | UPPER ('.' NAME)* | lower '.' NAME ('.' NAME)*)
            ('(' pattern,* ')' | '{' (NAME (':' pattern)?)* '..'? '}')?
```

- **Names:** a lowercase name binds. An uppercase one is a constant if one by that name exists (a top-level `let`, a `let T.NAME` or a package's `pkg.NAME`), and then it compares with `==`. Otherwise it's a variant or a record. A name that could be either is refused. A lowercase name followed by `.` is a package's, as in `time.Weekday.Monday`.
- **Ranges:** `'a'..='z'` and `1..=5` include both ends. `..` is refused in a pattern and says to write `..=`.
- **Fields:** a field pattern names every field, or ends with `..` for the ones it leaves out: `.Refunded { cents, .. } =>`. `why: _` names one and drops it.
- **Variants:** one of the program's own is written `.Paid` or `Order.Paid`. A bare `Paid` is refused. `Some`, `None`, `Ok` and `Err` are the bare ones.
- **A type of one value:** `UserId(n)` takes it apart, and always matches, as a record's pattern does.
- **`is`** takes a pattern but can't bind, and `if let` is for that.
- **`if let x = v` with a plain name** needs `v` to be optional, and `x` is what's inside. For a `Result` it's `if let Ok(x) = v`. `let x = v else { ... }` takes either, and for a `Result`, `x` is what's in the `Ok`.

In a program:

```slop
type Kind = | Word | Number | Other
type Event = | Click { x: int, y: int } | Key(string) | Quit

let QUIT = "q"

fn kind(c: Char): Kind {
  return match c {
    'a'..='z' | 'A'..='Z' | '_' => .Word // both ends included
    '0'..='9' => .Number
    _ => .Other
  }
}

fn size(n: int): string {
  return match n {
    0 => "none"
    1..=9 => "a few"
    _ => "many"
  }
}

fn describe(e: Event, limit: int): string {
  return match e {
    .Click { x, y: 0 } => "on the top edge at ${x}" // a field can be matched against a value
    .Click { x, .. } if x > limit => "past the limit" // or only the ones wanted, with `..` for the rest, and a guard
    .Click { x: _, y } => "at height ${y}"
    .Key(QUIT) | .Quit => "leaving" // a constant compares with `==`
    .Key(name) => "pressed ${name}"
  }
}

fn main() {
  let found: Result<int?, string> = Ok(Some(3))
  if let Ok(Some(n)) = found { print("${n}") }
  let (a, b) = ('x', 2)
  print("${debug(kind(a))} ${b} ${size(b)} ${describe(.Click { x: 50, y: 4 }, 10)} ${describe(.Key("q"), 10)}")
}
```

## Names that are bound, and what `return` leaves

| Construct | What it binds, and how it's spelled | `return` and `try` in its braces leave |
|---|---|---|
| Closure | `x => ...`, `(a, b: int) => { ... }` | The closure |
| Trailing block | `f() { a, b => ... }` | The closure, which its `=>` says it is |
| Trailing block without `=>` | nothing: `Stack(gap: 8) { ... }` | Refused, as nothing says it's a closure: `Stack(gap: 8, children: () => { ... })` |
| A `StringTemplate` argument | nothing: `logger.debug("${x}")` | `try` is refused, and `return` leaves the closure it's rewritten into |
| `scope` | its handle, before the brace: `scope s { ... }` | The function |
| `let ... else` | the name, for what comes after: `let x = v else { ... }` | The function, and the block has to leave |
| `let ... else e` | the error, before the block, inside it | The function |
| `if let`, and each `let` clause | the pattern's names, inside the block | The function |
| `while let` | the pattern's names, each time round | The function |
| `for` | `x`, `i, x`, `(a, b)` or `i, (a, b)` | The function. `break` and `continue` are the loop's |
| `inline for` | `f` or `i, f`, put in place where they're used | The function. `break` and `continue` are refused |
| `match` arm | the pattern's names, before `=>`, and a guard can use them | The function. A bare `return` is the arm |
| `match type` arm | nothing: the type it took is what the subject means inside it | The function, as a `match` arm's |
| `let` with a pattern | `let (a, b) = v`, `let .Some(y) = v else { ... }` | Not a block |
| `defer` | nothing | Refused as the function's: `defer { return }` says `f` should return a value |

In a program:

```slop
// Where `return` goes depends on whose braces it's in.
fn twice(f: fn(int): int): int {
  return f(f(1))
}

fn firstBig(xs: List<int>): int? {
  for x in xs {
    if x > 10 { return x } // a loop's block: leaves `firstBig`
  }
  let checked = xs.filter(x => {
    if x < 0 { return false } // a closure: leaves only the closure
    return x > 5
  })
  let n = twice() { x =>
    if x > 100 { return x } // a trailing block is a closure too
    x * 3
  }
  let first = checked.first() else { return None } // `else`: leaves `firstBig`
  scope s {
    if first == n { return first } // `scope`: leaves `firstBig` too
    s.spawn(() => print("${first}"))
  }
  return n
}

fn main() {
  print("${firstBig([1, 6]) ?? 0} ${firstBig([20]) ?? 0}")
}
```

## Contextual words

These are ordinary names everywhere except here.

| Word | Where it means something |
|---|---|
| `component` | At the top level, followed by a name (Gooey) |
| `alias` | At the top level, or after a `pub` there, followed by a name |
| `test` | At the top level, followed by a string, or before a declaration on the same line |
| `sim` | At the top level, followed by `test` and a string |
| `link` | At the top level, followed by a string |
| `schema` | At the start of a line outside any braces, or after a `pub` there, followed by a block, a string, an uppercase name or `sqlite` (SQL) |
| `sqlite` | After `schema`, or after its name (SQL) |
| `column` | At the top level, followed by `table.column` (SQL) |
| `in` | Reserved, and in `column users.id in Orders: UserId` (SQL) |
| `sql`, `stream`, `timeout`, `fetch` | `.sql` before a block that starts as SQL does, or `.sql<T>`, and straight after the query (SQL) |
| `fixture` | At the top level, or after a `pub` there, followed by a name and `(` |
| `provide` | As a statement in a fixture, followed by a value |
| `skip` | As a statement, followed by a string |
| `blocking` | Before `fn` in an `extern` block |
| `checked` | After the header's name, before an `extern` block's `{` |
| `const` | In an `extern` block, followed by a name |
| `out`, `inout`, `pointer` | After a parameter's `:` in an `extern` block, followed by a type. `pointer` after a struct's field's `:` there too |
| `lengthOf` | After a parameter's `=` in an `extern` block, or a struct's field's, followed by a parameter's or a field's name |
| `struct` | After a type's `=` in an `extern` block, followed by `{` or a string |
| `frees` | After what a function in an `extern` block returns, or an `out` parameter's type, followed by a C function's name |
| `cint`, `cuint`, `clong`, `culong`, `csize` and the other C number types | As a whole type in an `extern` block |
| `view`, `changes` | After a type's `=`, followed by a type's name on the same line |
| `into` | After a value, followed by a type's name on the same line |
| `comptime` | Before a parameter's name |
| `scope` | As a statement, followed by a name and `{` |
| `cases` | First in a test's block, followed by `{` on its line |
| `inline`, `fieldsOf`, `variantsOf`, `typeArgsOf` | Followed by `for`, as a statement, in a record's literal or in brackets, and in that `for`'s header |
| `has`, `record`, `union` | As a `match type` arm, before its `=>` or, for `has`, a method's name |
| `where`, `Invalid` | After a type's body, and in its `else` |
| `drops` | After `type Name` in an `extern` block |
| `as` | After an import's path |
| `self` | As the first parameter |
| `_` | Where a `let`'s, a parameter's or a loop's name, or a pattern, goes, and never as the name a declaration gives |


## Accepted only to say what to write

The parser reads these to give one error that says what to write. None of them compile.

| Written | Says to write |
|---|---|
| `a ? b : c` | `if a { b } else { c }` |
| `f()?`, `x!`, `x!!` | `try f()`, `x.expect("why")` |
| `println!(...)` | `println(...)`, as there are no macros |
| `x++`, `++x`, `x--` | `x += 1` |
| `===`, `!==`, `and`, `or`, `not` | `==`, `!=`, `&&`, `\|\|`, `!` |
| `->`, in a closure, a return type or an arm | `=>`, `: T`, `=>` |
| `fn(x) { ... }`, `\|x\| x` | `(x) => { ... }`, `(x) => x` |
| `fn f() int`, `a int` | `fn f(): int`, `a: int` |
| `for (;;)`, `for (let i = 0; i < n; i++)` | `while true`, `for i in 0..n` |
| `type UserId = int`, `type Owner = UserId` | `type UserId(int)`, `alias Owner = UserId` |
| `x +%= y`, `-%=`, `*%=` | `x = x +% y` |
| `'a'..'z'` in a pattern | `'a'..='z'` |
| `return` or `try` straight in `f() { ... }` | `f(g: () => { ... })`, by the name of its parameter |
| `f<B: int>(x)`, `f(b = 1)` | `f<B = int>(x)`, `f(b: 1)` |
| `for (x of xs)`, `for x of xs`, `for x : xs` | `for x in xs` |
| `import { x } from "y"`, `from y import x`, `use y` | `import y { x }`, `import y` |
| `const`, `val`, `static`, `auto`, `final`, `let mut` | `let`, `var` |
| `function`, `def`, `func`, `fun`, `proc` | `fn` |
| `export`, `public`, `private`, `internal`, `async` | `pub`, or nothing |
| `await f()`, `new T { }`, `go f()`, `spawn f()` | `f()`, `T { }`, `scope s { s.spawn(() => f()) }` |
| `throw e`, `raise e`, `try { } catch` | `return Err(e)`, `match` or `if let Err(e) =` |
| `elif`, `elsif`, `switch`, `when`, `loop { }` | `else if`, `match`, `while true` |
| `class`, `struct`, `record`, `enum`, `impl`, `trait`, `protocol` | `type`, `fn T.name(self)`, `interface` |
| `package`, `module`, `namespace` | nothing: a package is its directory |
| `Foo::bar` | `Foo.bar` |
| `[T]`, `[]T`, `T[]` | `List<T>` |
| `{ a: 1 }`, `{ "a": 1 }` | `T { a: 1 }`, `Map.empty().put("a", 1)` |
| `#`, `@Override`, `@JsonProperty("id")` | `//`, nothing: `@` starts a path |
| `case 1:`, `default:` in a `match` | `1 =>`, `_ =>` |
| `if x = 1 { }` | `if x == 1 { }` |
| `let n = opt else 0`, `else \|e\| { }` | `let n = opt ?? 0`, `else e { }` |
| `T??` | `Option<T?>` |
| `@.lines(2)` | `@.lines[2]` |
| `${for x in xs} ... ${end}` in SQL | one list of rows after `values` |
| `P { a = 1 }` | `P { a: 1 }` |
| `0XFF`, `0b101`, `1.`, `.5`, `1__0` | `0xFF`, `0x5`, `1.0`, `0.5`, `1_0` |
| `“text”`, `−`, `×`, a no-break space | `"text"`, `-`, `*`, a space |
| a top-level `var`, or a `fn` inside a function, at any column | values passed around, `let f = (a: int) => { ... }` |
