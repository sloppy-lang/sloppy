#+build !wasi
package sloppy

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
format_text :: proc(text: string, path := "x.slop") -> (string, bool) {
	file := new(Source_File)
	file.path, file.text = path, text
	return format_source(file)
}

// What was written, what should come out of it.
@(test)
fmt_writes_the_one_style :: proc(t: ^testing.T) {
	cases := [][2]string {
		// Indentation, whatever it was, and a newline at the end.
		{"fn main(){\n\t\tlet x=1\n\n\n\n        print(\"${x}\")}", "fn main() {\n  let x = 1\n\n  print(\"${x}\") }\n"},
		{"\n\n// top\n\n\nfn a(){}\n\n\n", "// top\n\nfn a() {}\n"},
		{"", ""},
		{"\n\nfn a(){}\n", "fn a() {}\n"},
		{"\n\n\n", ""},
		// An interface method's default is a body as any other: on its line when it was, and indented under its method when it wasn't.
		{"interface Shape {\n  fn area(self): float\n  fn describe(self): string {return \"a ${self.area()}\"}\n  fn long(self,   times: int): string {\n        var out = \"\"\n    for _ in 0..times {   out = \"${out}${self.describe()}\" }\n      return out\n  }\n      fn none(self): List<(string, string)> { return [] }   // nothing\n}\n", "interface Shape {\n  fn area(self): float\n  fn describe(self): string { return \"a ${self.area()}\" }\n  fn long(self, times: int): string {\n    var out = \"\"\n    for _ in 0..times { out = \"${out}${self.describe()}\" }\n    return out\n  }\n  fn none(self): List<(string, string)> { return [] } // nothing\n}\n"},
		// `defines` after a `link` is a word, not something indexed.
		{"link   \"one.h\"   defines[ \"ONE_IMPLEMENTATION\" ,\"LEVEL=2\"]\n", "link \"one.h\" defines [\"ONE_IMPLEMENTATION\", \"LEVEL=2\"]\n"},
		// No blank line just inside a bracket.
		{"fn a() {\n\n  b()\n\n}\n", "fn a() {\n  b()\n}\n"},
		{"let a = [\n\n  1,\n\n  2,\n\n]\n", "let a = [\n  1,\n\n  2,\n]\n"},
		// Operators, and what only looks like them.
		{"let a=1+2*3-4/5%6\n", "let a = 1 + 2 * 3 - 4 / 5 % 6\n"},
		{"fn f(){\nlet x=c.query<List<T>>{\n query {\n   # unmatched ' {\n   item(id: ${id})\n }\n}.go()\n}\n", "fn f() {\n  let x = c.query<List<T>> {\n    query {\n      # unmatched ' {\n      item(id: ${id})\n    }\n  }.go()\n}\n"},
		{"let x=sh.run{git status}\n", "let x = sh.run { git status }\n"},
		{"fn f(){\nlet x=c.body {\r\n   a\r\n  \r\n   b\r\n\r\n}\n}\n", "fn f() {\n  let x = c.body {\n    a\n\n    b\n\n  }\n}\n"},
		{"let a=-1\nlet b= - x\nlet c=f(-1,-x)\nlet d=x - -y\nlet e=x-y\nlet f=!a&&!b\nlet g=~a\nlet h=[-1]\n", "let a = -1\nlet b = -x\nlet c = f(-1, -x)\nlet d = x - -y\nlet e = x - y\nlet f = !a && !b\nlet g = ~a\nlet h = [-1]\n"},
		{"fn a(){\n  x\n  -y\n}\n", "fn a() {\n  x\n  -y\n}\n"},
		// What a type of one value holds, with a name or without, and its rule.
		{"type Age( years :int )where self>=0&&self.years<150\ntype Id (int)\npub opaque type Key<T>( item:T ):Marshal\n", "type Age(years: int) where self >= 0 && self.years < 150\ntype Id(int)\npub opaque type Key<T>(item: T): Marshal\n"},
		// Marked `pub`, for another package to read.
		{"opaque type Error( pub  message :string )// a message\npub opaque type C<T>(pub   items:List<T>)where self.length<3\nmutable opaque type M( pub n:int )\n", "opaque type Error(pub message: string) // a message\npub opaque type C<T>(pub items: List<T>) where self.length < 3\nmutable opaque type M(pub n: int)\n"},
		// `inline for` stays as it's written, and `inline` alone is a name.
		{"fn a<T>(){\n  inline   for  i ,f in fieldsOf<T>(){\nprint(f.name)}\n  let inline=1\n}\n", "fn a<T>() {\n  inline for i, f in fieldsOf<T>() {\n    print(f.name) }\n  let inline = 1\n}\n"},
		// A method can be called what a keyword is.
		{"fn Url.with ( self ) { }\ninterface P { fn match ( self ) : bool }\nlet a=u . with ( ) . match ( 1 )\n", "fn Url.with(self) {}\ninterface P { fn match(self): bool }\nlet a = u.with().match(1)\n"},
		// `match type`, whose arm words are names anywhere else.
		{"fn a<T>(v:T):string{\n  return match  type  T{\n    int=>\"n\"\n    has   toWire=>\"w\"\n    record=>\"r\"\n    _=>\"y\"\n  }\n}\n", "fn a<T>(v: T): string {\n  return match type T {\n    int => \"n\"\n    has toWire => \"w\"\n    record => \"r\"\n    _ => \"y\"\n  }\n}\n"},
		{"let a=x>>2\nlet b=x<<2\nlet c=x&y|z^w\nlet d=x+%y\n", "let a = x >> 2\nlet b = x << 2\nlet c = x & y | z ^ w\nlet d = x +% y\n"},
		{"fn a(){x+=1;y-=2;z>>=1;w%=1}\n", "fn a() { x += 1; y -= 2; z >>= 1; w %= 1 }\n"},
		{"let a=b<c\nlet d=b>c\nlet e=b<=c\nlet f=b!=c\n", "let a = b < c\nlet d = b > c\nlet e = b <= c\nlet f = b != c\n"},
		{"let a=x??y\nlet b=x ?. y\nlet c=x . y\n", "let a = x ?? y\nlet b = x?.y\nlet c = x.y\n"},
		{"let a=0 .. 9\nlet b='a' .. 'z'\nlet c=0 ..= 9\n", "let a = 0..9\nlet b = 'a'..'z'\nlet c = 0..=9\n"},
		// Types.
		{"let a : List < List < int > > = b\nfn f < T > ( x : T ) : T ? { return x }\n", "let a: List<List<int>> = b\nfn f<T>(x: T): T? { return x }\n"},
		{"let a=List . empty < int > ( )\nlet b : Option < int ? > = c\n", "let a = List.empty<int>()\nlet b: Option<int?> = c\n"},
		{"let a=b<c>(d)\nlet e=b<c\nlet f=g>(h)\n", "let a = b<c>(d)\nlet e = b < c\nlet f = g > (h)\n"},
		{"let f:fn( int ):string=g\nlet h:mutable fn()=i\nlet j:(int,string)=k\nalias U=A|B\n", "let f: fn(int): string = g\nlet h: mutable fn() = i\nlet j: (int, string) = k\nalias U = A | B\n"},
		// A rule can take several lines, indented under the type.
		{"type Q(int) where self>0\n", "type Q(int) where self > 0\n"},
		{"type Q( int ) where self>0 else\"a\"\n", "type Q(int) where self > 0 else \"a\"\n"},
		{"type Q(int) where self>0 else Invalid(\"a\",\"b\")\n", "type Q(int) where self > 0 else Invalid(\"a\", \"b\")\n"},
		{"pub opaque type W<T>(List<T>):Marshal\npub alias  O<T> =W<T>\n", "pub opaque type W<T>(List<T>): Marshal\npub alias O<T> = W<T>\n"},
		{"type S={a:int} where\n  self.a>0\n  else \"b\"\nfn a(){}\n", "type S = { a: int } where\n  self.a > 0\n  else \"b\"\nfn a() {}\n"},
		{"type S={a:int} where self.a>0&&self.a<9\n", "type S = { a: int } where self.a > 0 && self.a < 9\n"},
		{"pub opaque type D={m:int}where\n      self.m>=1&&\nself.m<=12\nfn a(){}\n", "pub opaque type D = { m: int } where\n  self.m >= 1 &&\n  self.m <= 12\nfn a() {}\n"},
		{"type S={\n  a:int,\n} where self.a>0\n", "type S = {\n  a: int,\n} where self.a > 0\n"},
		{"mutable type T<A=int>:B,C={a:A,var b:int}\n", "mutable type T<A = int>: B, C = { a: A, var b: int }\n"},
		// Braces, calls and indexes.
		{"let a=U{x:1,y}\nlet b=U{}\nlet c=a with{x:2}\nlet d=.{x:1}\nlet e=.A{x:1}\n", "let a = U { x: 1, y }\nlet b = U {}\nlet c = a with { x: 2 }\nlet d = .{ x: 1 }\nlet e = .A { x: 1 }\n"},
		// `into` and `..`, in its braces and in a view's list, and a long one broken inside its braces.
		{"let a=b  into  U{x:1,..}\nlet c=b into U{..}\nlet d=b into U{}.e\ntype V=view U{x,..}\nlet f=req.body into U {\nx:1,\n..\n}\nlet g=b into U{} with{x:2}\nlet h=into\nlet i=(b\ninto U{})\n", "let a = b into U { x: 1, .. }\nlet c = b into U { .. }\nlet d = b into U {}.e\ntype V = view U { x, .. }\nlet f = req.body into U {\n  x: 1,\n  ..\n}\nlet g = b into U {} with { x: 2 }\nlet h = into\nlet i = (b\n  into U {})\n"},
		{"let a=f ( x ) [ 1 ] . g\nlet b=[ 1 , 2 ]\nlet c=( 1 , 2 )\nfn g(){for x in [1]{}}\nlet d=(a)=>a\nlet e=x=>x\n", "let a = f(x)[1].g\nlet b = [1, 2]\nlet c = (1, 2)\nfn g() { for x in [1] {} }\nlet d = (a) => a\nlet e = x => x\n"},
		{"fn a(){Box(gap:8){Text(\"x\")}\nf(){x=>x}\nif(a){b}else if c{d}else{e}}\n", "fn a() { Box(gap: 8) { Text(\"x\") }\n  f() { x => x }\n  if (a) { b } else if c { d } else { e } }\n"},
		{"let a=x.type\nlet b=x.match(y)\nlet c=U{type:1}\nlet d=x?.if(y)\n", "let a = x.type\nlet b = x.match(y)\nlet c = U { type: 1 }\nlet d = x?.if(y)\n"},
		{"let a=U{}.b\nlet c=U{x:1}[0]\nlet d=U{}-1\n", "let a = U {}.b\nlet c = U { x: 1 }[0]\nlet d = U {} - 1\n"},
		// Patterns, and `else e`.
		{"fn a(){match x{.A|.B=>1\n  Some(y) if y>1=>2\n  .C{d}=>3\n  'a'..='z'=>4\n  _=>5}\n  let y=z else e{return}\n  let(p,q)=r\n  if let .V{t}=u,let v=t,v>1{}\n}\n", "fn a() { match x { .A | .B => 1\n  Some(y) if y > 1 => 2\n  .C { d } => 3\n  'a'..='z' => 4\n  _ => 5 }\n  let y = z else e { return }\n  let (p, q) = r\n  if let .V { t } = u, let v = t, v > 1 {}\n}\n"},
		// Imports.
		{"import  a / b  as  c\nimport std/gooey . *\nimport std/time{PlainDate,Instant}\n", "import a/b as c\nimport std/gooey.*\nimport std/time { PlainDate, Instant }\n"},
		{"import a/b\nlet c=d/e\nlet f=g.import/h\n", "import a/b\nlet c = d / e\nlet f = g.import / h\n"},
		// A line that carries on from the last goes one level further, once, and a bracket's contents are indented from the line it opens on.
		{"fn a(){\nreturn b\n.c(d)\n?.e({\nf()\n})\n}\n", "fn a() {\n  return b\n    .c(d)\n    ?.e({\n      f()\n    })\n}\n"},
		{"let a =\n1\nlet b = c ||\nd\n|| e\n", "let a =\n  1\nlet b = c ||\n  d\n  || e\n"},
		{"type A =\n| B\n| C {\nd: int\n}\n", "type A =\n  | B\n  | C {\n    d: int\n  }\n"},
		{"fn f(\na: int,\nb: int,\n): int {\nreturn g(a,\nb)\n}\n", "fn f(\n  a: int,\n  b: int,\n): int {\n  return g(a,\n    b)\n}\n"},
		{"fn a(){\nf(g(\nx\n))\nh(i, {\nj\n}, k)\n}\n", "fn a() {\n  f(g(\n    x\n  ))\n  h(i, {\n    j\n  }, k)\n}\n"},
		{"fn a(){\nif b ||\nc {\nd()\n} else if e &&\nf {\ng()\n}\nwhile h ||\ni {\nj()\n}\nfor k in l\n.m() {\nn()\n}\nmatch o\n.p() {\n_ => 1\n}\nlet q =\nif r {\ns\n} else {\nt\n}\n}\n", "fn a() {\n  if b ||\n      c {\n    d()\n  } else if e &&\n      f {\n    g()\n  }\n  while h ||\n      i {\n    j()\n  }\n  for k in l\n      .m() {\n    n()\n  }\n  match o\n      .p() {\n    _ => 1\n  }\n  let q =\n    if r {\n      s\n    } else {\n      t\n    }\n}\n"},
		// A guard's `if` takes no `{`, so this `{` isn't its.
		{"fn a(){\nif b(c => match c {\n.D if e => 1\n_ => 2\n}) ||\nf {\ng()\n}\n}\n", "fn a() {\n  if b(c => match c {\n    .D if e => 1\n    _ => 2\n  }) ||\n      f {\n    g()\n  }\n}\n"},
		{"type A={\nb:int\nc:int\n}\nfn d(){\nlet E{\nf\ng\n}=h\n}\n", "type A = {\n  b: int\n  c: int\n}\nfn d() {\n  let E {\n    f\n    g\n  } = h\n}\n"},
		{"fn a(){\nmatch b {\n.C =>\nd\n.E(f)\n| .G(f) =>\nh\n}\nlet i=[\n1\n2\n]\nlet j=K{\nl:1\nm:2\n}\n}\n", "fn a() {\n  match b {\n    .C =>\n      d\n    .E(f)\n      | .G(f) =>\n      h\n  }\n  let i = [\n    1\n    2\n  ]\n  let j = K {\n    l: 1\n    m: 2\n  }\n}\n"},
		{"fn a(){\nif b {\nc\n}\nelse {\nd\n}\n}\nextern \"e.h\" {\ntype F\npub fn g(): F\n}\ninterface H {\nfn i(self)\nfn j(self)\n}\n", "fn a() {\n  if b {\n    c\n  }\n  else {\n    d\n  }\n}\nextern \"e.h\" {\n  type F\n  pub fn g(): F\n}\ninterface H {\n  fn i(self)\n  fn j(self)\n}\n"},
		// A chain that starts on its bracket's line is the bracket's content, one level in. Anywhere else it carries on from a line above.
		{"fn z(){\na()\n.b(\"c\") { d => d\n.e(1)\n.f(g => {\nh\n})\n.i(\"j\") { k => k\n.l()\n}\n}\n.m()\n}\n", "fn z() {\n  a()\n    .b(\"c\") { d => d\n      .e(1)\n      .f(g => {\n        h\n      })\n      .i(\"j\") { k => k\n        .l()\n      }\n    }\n    .m()\n}\n"},
		{"fn z(){\na() { b =>\nc\n.d()\n}\n}\n", "fn z() {\n  a() { b =>\n    c\n      .d()\n  }\n}\n"},
		// Inside brackets, a line that carries on an item goes one level past the line the item started on, as it would without them. In a
		// condition it goes one more, so it doesn't line up with the block.
		{"fn a(){\nlet b=(c\n+d)\nlet e=f(g,\nh\n+i)\nlet j=f(\nk\n*l,\nm)\nif (n\n&&o) {\np()\n}\n}\n", "fn a() {\n  let b = (c\n    + d)\n  let e = f(g,\n    h\n      + i)\n  let j = f(\n    k\n      * l,\n    m)\n  if (n\n      && o) {\n    p()\n  }\n}\n"},
		// `else` after a value carries on its line, and after a `}` lines up with the `if`.
		{"fn a(){\nlet b=c\nelse{return}\nlet d=if e {f} else {g}\n}\n", "fn a() {\n  let b = c\n    else { return }\n  let d = if e { f } else { g }\n}\n"},
		{"let a:List</* b */int/* c */> =d\n", "let a: List</* b */ int /* c */> = d\n"},
		// Comments stay where they are, and go with what follows them.
		{"fn a(){\n// one\nb() // two\n    // three\n}\n", "fn a() {\n  // one\n  b() // two\n  // three\n}\n"},
		{"fn a(){\nb\n// c\n.d()\n/* e\n   f */\ng()\n}\n", "fn a() {\n  b\n    // c\n    .d()\n  /* e\n   f */\n  g()\n}\n"},
		{"let a=1   // trailing   \t\n", "let a = 1 // trailing\n"},
		{"let a=b/*c*/+/*d*/e\nlet f=g(/*h*/i/*j*/,k/*l*/)\nlet m=[/*n*/1]\nlet o=p(// q\nr)\n", "let a = b /*c*/ + /*d*/ e\nlet f = g(/*h*/ i /*j*/, k /*l*/)\nlet m = [/*n*/ 1]\nlet o = p( // q\n  r)\n"},
		{"/* a /* nested */ b */ let c=1\n", "/* a /* nested */ b */ let c = 1\n"},
		{"// no newline at the end", "// no newline at the end\n"},
		// Text is what the program says, so it's left alone, whatever it holds.
		{"let a=\"  x  ${ b+\"  ${c  }  \" }  \"\n", "let a = \"  x  ${ b+\"  ${c  }  \" }  \"\n"},
		{"fn a(){\nlet b=\"\"\"\n      c   d\n    e  ${ f }\n    \"\"\"\n}\n", "fn a() {\n  let b = \"\"\"\n      c   d\n    e  ${ f }\n    \"\"\"\n}\n"},
		{"fn a(db:Db){\ntry db.sql   {   select  1  -- x\n}\ndb.sql<User>{select 2}\n}\nschema{  create  table a(b int)  }\n", "fn a(db: Db) {\n  try db.sql {   select  1  -- x\n}\n  db.sql<User> {select 2}\n}\nschema {  create  table a(b int)  }\n"},
		{"let a='x'\nlet b='\\n'\nlet c=0xFF\nlet d=1_000\nlet e=1.5e-7\n", "let a = 'x'\nlet b = '\\n'\nlet c = 0xFF\nlet d = 1_000\nlet e = 1.5e-7\n"},
		// A space before a method of a number goes.
		{"let b=1 .second\n", "let b = 1.second\n"},
		// CRLF and anything else that isn't ASCII.
		{"fn a() {\r\n  // b \r\n  c()\r\n\r\n\r\n  /* d\r\n e */\r\n}\r\n", "fn a() {\n  // b\n  c()\n\n  /* d\n e */\n}\n"},
		{"let høyde=\"blåbær ${æ}\" // grønn ☃\nlet 名前='字'\n", "let høyde = \"blåbær ${æ}\" // grønn ☃\nlet 名前 = '字'\n"},
		{"let a=\"\"\"\r\n    b  \r\n\r\n    c\r\n    \"\"\"\r\nlet d=```\r\n  e\r\n  ```\r\n", "let a = \"\"\"\n    b  \n\n    c\n    \"\"\"\nlet d = ```\n  e\n  ```\n"},
		// A constraint's name is left as it's written, as a query is.
		{"let a=Db.sql{unique   users(email)}\nlet b=Db.sql {  /* x */ PRIMARY  KEY users }\nlet c = Db.sql { check \"Odd\"\"Name\" n }\n", "let a = Db.sql {unique   users(email)}\nlet b = Db.sql {  /* x */ PRIMARY  KEY users }\nlet c = Db.sql { check \"Odd\"\"Name\" n }\n"},
		{"schema {\r\n  create table a(b int)\r\n}\r\nfn c(db:Db){\r\ntry db.sql {\r\n  select 1\r\n}\r\n}\r\n", "schema {\n  create table a(b int)\n}\nfn c(db: Db) {\n  try db.sql {\n  select 1\n}\n}\n"},
		// `where` and `provide` aren't called, though a `(` comes after them.
		{"type A(n:int) where (self.n<10)&&(self.n>0)\nfixture b():(int,int){\nprovide (1,2)\n}\nfn where(n:int):int{return where(n)}\n", "type A(n: int) where (self.n < 10) && (self.n > 0)\nfixture b(): (int, int) {\n  provide (1, 2)\n}\nfn where(n: int): int { return where(n) }\n"},
		// Raw strings are text too, and what's in a `${...}` doesn't end it early.
		{"let a=`  x  ${ b }  \\n  // c`\nlet d=f(`e`,`g`)[`h`]\nlet i=``\n", "let a = `  x  ${ b }  \\n  // c`\nlet d = f(`e`, `g`)[`h`]\nlet i = ``\n"},
		{"let a=`b`-c\nlet d=`e`[0]\nlet f=`g`<h\n", "let a = `b` - c\nlet d = `e`[0]\nlet f = `g` < h\n"},
		{"fn a(){\nlet b=```\n      c   `d`\n    e  ${ f }\n    ```\n}\n", "fn a() {\n  let b = ```\n      c   `d`\n    e  ${ f }\n    ```\n}\n"},
		{"let a=\"${c=='}'}\"\nlet b=\"${d??\"}\"}x\"\nlet e=\"${f/* } */}\"\nlet g=\"${H{n:1}}\"\nlet i='\\u{1F600}'\nlet j=\"\\u{e9}${k}\"\n", "let a = \"${c=='}'}\"\nlet b = \"${d??\"}\"}x\"\nlet e = \"${f/* } */}\"\nlet g = \"${H{n:1}}\"\nlet i = '\\u{1F600}'\nlet j = \"\\u{e9}${k}\"\n"},
		// A path: nothing after its `@`, between its steps, or in what its root is given.
		{"let a=f(@.b [ i+1 ] .c,@D< E >.f [\"g\"])\nlet h=[@I,@.j.under(@K . l)]\nlet m=@n.O.p\n", "let a = f(@.b[i + 1].c, @D<E>.f[\"g\"])\nlet h = [@I, @.j.under(@K.l)]\nlet m = @n.O.p\n"},
		// A loop that takes its item apart.
		{"fn a(){for(b,c)in d{}\nfor e,(f,g)in h{}\nfor((i,j),k)in l{}\n}\n", "fn a() { for (b, c) in d {}\n  for e, (f, g) in h {}\n  for ((i, j), k) in l {}\n}\n"},
	}
	for c, i in cases {
		out, ok := format_text(c[0])
		testing.expectf(t, ok, "case %d doesn't parse: %q", i, c[0])
		testing.expectf(t, out == c[1], "case %d: %q\n  got  %q\n  want %q", i, c[0], out, c[1])
		again, again_ok := format_text(out)
		testing.expectf(t, again_ok && again == out, "case %d changes again:\n  %q\n  %q", i, out, again)
	}
}

// A `cases` table's bars line up: every cell but a row's last is padded to its column's widest, counted in characters, with a space on each side
// of a bar. Comments and blank lines between rows stay put, and a `|` inside brackets belongs to the cell.
@(test)
fmt_lines_up_a_table :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"test \"a\" {\ncases{\ninput|valid\n\"a@b.no\"|true\n\"\"|false\n}\nassert ok(input)==valid\n}\n", "test \"a\" {\n  cases {\n    input    | valid\n    \"a@b.no\" | true\n    \"\"       | false\n  }\n  assert ok(input) == valid\n}\n"},
		// Written types, and cells that got narrower.
		{"test \"a\" {\n  cases {\n    text:string    |    want : int ?|ok\n    \"41\"           | 41|true\n    \"x\"   |None   |   false\n  }\n  assert f(text) == want && ok\n}\n", "test \"a\" {\n  cases {\n    text: string | want: int? | ok\n    \"41\"         | 41         | true\n    \"x\"          | None       | false\n  }\n  assert f(text) == want && ok\n}\n"},
		// One column has no bars, and nothing to line up.
		{"test \"a\" {\n  cases {\n      n\n   1\n  22\n  }\n  assert n > 0\n}\n", "test \"a\" {\n  cases {\n    n\n    1\n    22\n  }\n  assert n > 0\n}\n"},
		// Comments, blank lines, and a comment at the end of a row, which isn't a cell.
		{"test \"a\" {\n  cases {\n    // the header\n    a|b // names\n\n\n    1|22 // one\n    // between\n    333|4\n  }\n  assert a < b\n}\n", "test \"a\" {\n  cases {\n    // the header\n    a   | b // names\n\n    1   | 22 // one\n    // between\n    333 | 4\n  }\n  assert a < b\n}\n"},
		// What's in brackets is one cell: `||`, a closure, a `match` with `|` in its patterns, and a `|` in parentheses.
		{"test \"a\" {\n  cases {\n    a|b|c\n    x||y|(1|2)|xs.any(n=>n>1)\n    .Dot|-1|match k { 1|2=>true, _=>false }\n  }\n  assert f(a, b, c)\n}\n", "test \"a\" {\n  cases {\n    a      | b       | c\n    x || y | (1 | 2) | xs.any(n => n > 1)\n    .Dot   | -1      | match k { 1 | 2 => true, _ => false }\n  }\n  assert f(a, b, c)\n}\n"},
		// Characters, not bytes.
		{"test \"a\" {\n  cases {\n    word|size\n    \"blåbær\"|6\n    \"te\"|2\n  }\n  assert word.chars().count() == size\n}\n", "test \"a\" {\n  cases {\n    word     | size\n    \"blåbær\" | 6\n    \"te\"     | 2\n  }\n  assert word.chars().count() == size\n}\n"},
		// Each table has its own widths, and a `|` anywhere else is as it was.
		{"test \"a\" {\n  cases {\n    long_name|b\n    1|2\n  }\n  assert long_name|1 == b\n}\ntest \"b\" {\n  cases {\n    a|b\n    1|2\n  }\n  assert a < b\n}\n", "test \"a\" {\n  cases {\n    long_name | b\n    1         | 2\n  }\n  assert long_name | 1 == b\n}\ntest \"b\" {\n  cases {\n    a | b\n    1 | 2\n  }\n  assert a < b\n}\n"},
		// A comment of several lines in a row leaves that row's cell as it is.
		{"test \"a\" {\n  cases {\n    a|b\n    1 /* x\n    y */|2\n    333|4\n  }\n  assert a < b\n}\n", "test \"a\" {\n  cases {\n    a   | b\n    1 /* x\n    y */ | 2\n    333 | 4\n  }\n  assert a < b\n}\n"},
	}
	for c, i in cases {
		out, ok := format_text(c[0])
		testing.expectf(t, ok, "case %d doesn't parse: %q", i, c[0])
		testing.expectf(t, out == c[1], "case %d:\n%s\n  got\n%s\n  want\n%s", i, c[0], out, c[1])
		again, again_ok := format_text(out)
		testing.expectf(t, again_ok && again == out, "case %d changes again:\n%s\n%s", i, out, again)
	}
	// A cell on several lines has no width, so the table is refused with its error and left as it was.
	for broken in ([]string{"test \"a\" {\n  cases {\n    a | f\n    1 | (x: int) => {\n      return x\n    }\n  }\n  assert f(a) == 1\n}\n", "test \"a\" {\n  cases {\n    a | b\n    \"\"\"\n    x\n    \"\"\" | 1\n  }\n  assert a.length > b\n}\n"}) {
		file := new(Source_File)
		file.path, file.text = "x.slop", broken
		_, ok := format_source(file)
		testing.expectf(t, !ok && len(file.diagnostics) == 1 && strings.contains(file.diagnostics[0].message, "a cell is on one line"), "%s\n%s", broken, format_diagnostics(file))
	}
}

// What checks all that on the way out.
@(test)
fmt_checks_what_it_wrote :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.text = "let a = 1 // b\nlet c = 2\n"
	tokens, comments := parse_for_format(file)
	testing.expect(t, same_tokens(tokens, comments, file.text))
	testing.expect(t, same_tokens(tokens, comments, "let a=1 // b  \n\n\nlet c=2"))
	testing.expect(t, !same_tokens(tokens, comments, "let a = 1 // b\nlet c = 3\n"), "a token changed")
	testing.expect(t, !same_tokens(tokens, comments, "let a = 1 // z\nlet c = 2\n"), "a comment changed")
	testing.expect(t, !same_tokens(tokens, comments, "let a = 1\nlet c = 2\n"), "a comment went missing")
	testing.expect(t, !same_tokens(tokens, comments, "let a = 1 // b\nlet c =\n2\n"), "a line break moved")
	testing.expect(t, !same_tokens(tokens, comments, "let a = 1 // b\nlet c = \"\n"), "it doesn't lex")
}

@(private = "file")
comments_of :: proc(text: string) -> []string {
	found := make([dynamic]Token)
	tokenize(new(Source_File), text, Pos{0, 1, 1}, &found)
	out := make([]string, len(found))
	for f, i in found {
		cleaned, _ := strings.replace_all(f.text, "\r", "")
		out[i] = strings.trim_right_space(cleaned)
	}
	return out
}

@(private = "file")
every_slop_file :: proc(dir: string, out: ^[dynamic]string) {
	entries, _ := os.read_all_directory_by_path(dir, context.allocator)
	for e in entries {
		if e.type == .Directory {
			if e.name != ".git" && e.name != ".claude" && e.name != "build" do every_slop_file(e.fullpath, out)
		} else if strings.has_suffix(e.name, ".slop") {
			append(out, e.fullpath)
		}
	}
}

// For every file in the repository that parses, formatting once is enough, and no comment is lost.
@(test)
fmt_is_stable_and_keeps_every_comment :: proc(t: ^testing.T) {
	paths := make([dynamic]string)
	every_slop_file("..", &paths)
	testing.expect(t, len(paths) > 200, "the whole repository should be there")
	formatted, refused := 0, 0
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	for path in paths {
		context.allocator = virtual.arena_allocator(&arena)
		defer free_all(context.allocator)
		data, err := os.read_entire_file(path, context.allocator)
		testing.expect(t, err == nil, path)
		out, ok := format_text(string(data), path)
		if !ok {
			refused += 1
			continue
		}
		formatted += 1
		again, again_ok := format_text(out, path)
		testing.expectf(t, again_ok && again == out, "%s changes when formatted twice", path)
		testing.expectf(t, slice.equal(comments_of(string(data)), comments_of(out)), "%s lost or changed a comment", path)
		testing.expectf(t, !strings.contains(out, " \n") || strings.contains(string(data), "\"\"\"") || strings.contains(string(data), ".sql") || strings.contains(string(data), "schema") || strings.contains(string(data), "/*"), "%s has spaces at the end of a line", path)
		testing.expect(t, out == "" || (strings.has_suffix(out, "\n") && !strings.has_suffix(out, "\n\n")), path)
		testing.expectf(t, !strings.contains(out, "\n\n\n") || strings.contains(string(data), "\"\"\"") || strings.contains(string(data), ".sql") || strings.contains(string(data), "schema"), "%s has two blank lines", path)
	}
	// The deliberate mistakes are most of what gets refused.
	testing.expectf(t, formatted > 180, "only %d of them were formatted, with %d refused", formatted, refused)
	fmt.printfln("formatted %d files, and %d have syntax errors on purpose", formatted, refused)
}

// A comment between any two tokens, even ones that must stay together for the program to mean what it does, and at the end of every line.
@(test)
fmt_survives_comments_anywhere :: proc(t: ^testing.T) {
	paths := slice.concatenate([][]string{list_slop(TESTS_DIR + "/ok"), list_slop(TESTS_DIR + "/run")})
	done := 0
	for path in paths {
		if path_is_dir(path) do continue
		data, _ := os.read_entire_file(path, context.allocator)
		text := string(data)
		tokens := tokenize(new(Source_File), text)
		b := strings.builder_make()
		from, count := 0, 0
		for token, i in tokens[1:] {
			if token.kind == .EOF do break
			gap_from := tokens[i].end
			strings.write_string(&b, text[from:gap_from])
			if token.newline_before do fmt.sbprintf(&b, " //%d", count)
			strings.write_string(&b, text[gap_from:token.pos.offset])
			// After the `/` of a path, as in `std/time`, a comment right after it would make `//`.
			if gap_from == token.pos.offset && text[gap_from - 1] == '/' do strings.write_byte(&b, ' ')
			fmt.sbprintf(&b, "/*%d*/ ", count)
			from = token.pos.offset
			count += 1
		}
		strings.write_string(&b, text[from:])
		commented := strings.to_string(b)
		out, ok := format_text(commented)
		// `>>`, `schema` at the start of a line and a few others really do care, and the parser says so.
		if !ok do continue
		done += 1
		again, again_ok := format_text(out)
		testing.expectf(t, again_ok && again == out, "%s changes when formatted twice", path)
		testing.expectf(t, slice.equal(comments_of(commented), comments_of(out)), "%s lost a comment", path)
		// Taking the comments out again leaves the same tokens.
		plain := tokenize(new(Source_File), out)
		testing.expectf(t, len(plain) == len(tokens), "%s has different tokens", path)
		for token, i in tokens {
			if i < len(plain) do testing.expectf(t, plain[i].kind == token.kind && plain[i].text == token.text, "%s: %v became %v", path, token.text, plain[i].text)
		}
	}
	testing.expectf(t, done > 40, "only %d of the samples took comments everywhere", done)
}

// The C, without where in the source each part came from, the spaces in the text an `assert` shows, and how its names happen to be
// numbered (that follows the order of things in a map, and costs nothing).
c_without_positions :: proc(source: string) -> string {
	is_word :: proc(c: u8) -> bool {
		return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
	}
	numbered := make(map[string]int)
	b := strings.builder_make()
	i := 0
	for i < len(source) {
		// A position in the prelude is written `<prelude>:2040`, and moves when the prelude does, as when part of it is cut out.
		for place in ([]string{".slop:", "<prelude>:"}) {
			if !strings.has_prefix(source[i:], place) do continue
			strings.write_string(&b, place)
			i += len(place)
			for i < len(source) && source[i] >= '0' && source[i] <= '9' do i += 1
			break
		}
		if i >= len(source) do break
		c := source[i]
		if is_word(c) {
			from := i
			for i < len(source) && is_word(source[i]) do i += 1
			word := source[from:i]
			stem := strings.trim_right(word, "0123456789")
			if stem == "" || stem == word {
				strings.write_string(&b, word)
			} else {
				if word not_in numbered do numbered[word] = len(numbered)
				fmt.sbprintf(&b, "%s#%d", stem, numbered[word])
			}
			continue
		}
		if c != ' ' && c != '\n' && c != '\t' do strings.write_byte(&b, c)
		i += 1
	}
	return strings.to_string(b)
}

// A program gives the same C with every file formatted: that's the point of touching only the space between tokens. The corpus is shared out over the
// tests below, as one of it would hold a shard of the suite to itself for most of its run.
@(private = "file")
fmt_keeps_the_c_of :: proc(t: ^testing.T, paths: []string, least: int) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	emit :: proc(file: ^Source_File) -> (string, bool) {
		check_program(file)
		if program_has_errors(file) do return "", false
		c_source := generate_c(file, .Program)
		return c_without_positions(c_source), !program_has_errors(file)
	}

	compared := 0
	for path in paths {
		context.allocator = virtual.arena_allocator(&arena)
		defer {
			free_all(context.allocator)
			free_all(context.temp_allocator)
		}
		program := load_file(path)
		before, before_ok := emit(program)
		if !before_ok do continue

		fresh := load_file(path)
		formatted := fresh
		for part in parts_of(fresh) {
			out, ok := format_text(fresh.text[part.start:part.end], part.path)
			testing.expectf(t, ok, "%s doesn't format", part.path)
			if ok do formatted = with_text(formatted, part_named(formatted, part.path), out)
		}
		after, after_ok := emit(formatted)
		testing.expectf(t, after_ok && before == after, "%s generates different C once it's formatted", path)
		compared += 1
	}
	testing.expectf(t, compared > least, "only compared %d programs", compared)
	fmt.printfln("compared the C of %d programs", compared)
}

@(test)
fmt_doesnt_change_what_the_samples_do :: proc(t: ^testing.T) {
	// Most of `tests/ok` is checker exercises with no program to generate, so they get as far as checking and no further; the examples are where formatting
	// has the most to reach, as many files and the biggest programs there are.
	paths := make([dynamic]string)
	append(&paths, ..list_slop(TESTS_DIR + "/ok"))
	for app in ([]string{"../examples/gallery", "../examples/chat", "../examples/spa/src", "../examples/events/demo", "../benchmarks/http/sloppy"}) do append(&paths, app)
	fmt_keeps_the_c_of(t, paths[:], 5)
}

@(test)
fmt_doesnt_change_what_the_run_programs_do :: proc(t: ^testing.T) {
	paths := list_slop(TESTS_DIR + "/run")
	fmt_keeps_the_c_of(t, paths[:len(paths) / 2], 80)
}

@(test)
fmt_doesnt_change_what_the_rest_of_the_run_programs_do :: proc(t: ^testing.T) {
	paths := list_slop(TESTS_DIR + "/run")
	fmt_keeps_the_c_of(t, paths[len(paths) / 2:], 80)
}

@(private = "file")
part_named :: proc(file: ^Source_File, path: string) -> Source_Part {
	for part in parts_of(file) {
		if part.path == path do return part
	}
	return {}
}

// Half-typed code either formats, and then stays that way, or gets its error. It never crashes or hangs.
@(test)
fmt_survives_broken_code :: proc(t: ^testing.T) {
	paths := slice.concatenate([][]string{list_slop(TESTS_DIR + "/ok"), list_slop(TESTS_DIR + "/err")})
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	formatted, refused := 0, 0
	for path in paths {
		program := load_file(path)
		for part in parts_of(program) {
			original := program.text[part.start:part.end]
			step := max(len(original) / 150, 1)
			for cut := 0; cut < len(original); cut += step {
				context.allocator = virtual.arena_allocator(&arena)
				for text in ([]string{original[:cut], strings.concatenate({original[:cut], original[min(cut + 7, len(original)):]})}) {
					out, ok := format_text(text)
					if ok {
						formatted += 1
						again, again_ok := format_text(out)
						testing.expectf(t, again_ok && again == out, "%s cut at %d changes when formatted twice", part.path, cut)
					} else {
						refused += 1
					}
				}
				free_all(context.allocator)
				free_all(context.temp_allocator)
			}
		}
	}
	fmt.printfln("of the broken programs, %d formatted and %d were refused", formatted, refused)
	testing.expect(t, formatted > 0 && refused > 0)
}

@(private = "file")
read_text :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.allocator)
	return string(data)
}

@(private = "file")
shell_in :: proc(dir, command: string) -> (int, string, string) {
	cwd, _ := os.get_working_directory(context.allocator)
	full := strings.concatenate({"SLOPPY=", cwd, "/build/sloppy; ", command})
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"bash", "-c", full}, working_dir = dir})
	return state.exit_code, string(stdout), string(stderr)
}

@(test)
fmt_rewrites_files_and_says_which :: proc(t: ^testing.T) {
	dir :: "build/fmt_project"
	UGLY :: "fn a(){b()}\n"
	NICE :: "fn a() { b() }\n"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"top.slop", UGLY}, {"fine.slop", NICE}, {"broken.slop", "fn (\n"}})
	for sub in ([]string{"deep/er", ".hidden", "build", "other"}) {
		testing.expect(t, os.make_directory_all(fmt.tprintf("%s/%s", dir, sub)) == nil)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s/x.slop", dir, sub), UGLY) == nil)
	}
	testing.expect(t, os.write_entire_file(dir + "/other/sloppy.scoop", "") == nil)
	testing.expect(t, os.write_entire_file(dir + "/notes.txt", "fn a(){}\n") == nil)

	// `--check` writes nothing, and lists what it would.
	code, output := sloppy_in(dir, "fmt", "--check")
	testing.expectf(t, code == 1 && strings.contains(output, "top.slop\n") && strings.contains(output, "deep/er/x.slop\n") && !strings.contains(output, "fine.slop"), "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "broken.slop:1:"), "the broken one has its error:\n%s", output)
	testing.expect_value(t, read_text(dir + "/top.slop"), UGLY)

	// From anywhere in the project, it formats the whole project, and leaves a file with a mistake as it was.
	code, output = sloppy_in(dir + "/deep", "fmt")
	testing.expectf(t, code == 1 && strings.contains(output, "broken.slop:1:"), "exit %d:\n%s", code, output)
	testing.expect_value(t, read_text(dir + "/top.slop"), NICE)
	testing.expect_value(t, read_text(dir + "/deep/er/x.slop"), NICE)
	testing.expect_value(t, read_text(dir + "/broken.slop"), "fn (\n")
	testing.expect_value(t, read_text(dir + "/notes.txt"), "fn a(){}\n")
	for left_alone in ([]string{".hidden", "build", "other"}) {
		testing.expect_value(t, read_text(fmt.tprintf("%s/%s/x.slop", dir, left_alone)), UGLY)
	}

	// Given a name, it does just that one file or directory.
	code, output = sloppy_in(dir, "fmt", "other/x.slop")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)
	testing.expect_value(t, read_text(dir + "/other/x.slop"), NICE)
	testing.expect_value(t, read_text(dir + "/build/x.slop"), UGLY)
	code, output = sloppy_in(dir, "fmt", "--check", "deep")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)

	// A directory covers the projects inside it too, but not what's built or hidden.
	testing.expect(t, os.write_entire_file(dir + "/other/y.slop", UGLY) == nil)
	code, output = sloppy_in(dir, "fmt", "--check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "other/y.slop\n") && !strings.contains(output, "build/") && !strings.contains(output, ".hidden"), "exit %d:\n%s", code, output)
	testing.expect(t, os.remove(dir + "/other/y.slop") == nil)

	// With nothing wrong left, nothing to report.
	testing.expect(t, os.remove(dir + "/broken.slop") == nil)
	code, output = sloppy_in(dir, "fmt", "--check")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)

	// And something to report again, with nothing else going wrong.
	testing.expect(t, os.write_entire_file(dir + "/top.slop", UGLY) == nil)
	code, output = sloppy_in(dir, "fmt", "--check")
	testing.expectf(t, code == 1 && output == "top.slop\n", "exit %d:\n%s", code, output)
	testing.expect_value(t, read_text(dir + "/top.slop"), UGLY)

	// Stdin to stdout, for an editor.
	code2, out, err := shell_in(dir, `printf 'let a=1\n' | "$SLOPPY" fmt -`)
	testing.expectf(t, code2 == 0 && out == "let a = 1\n" && err == "", "exit %d: %q %q", code2, out, err)
	code2, out, err = shell_in(dir, `printf 'let a = 1\n' | "$SLOPPY" fmt --check -`)
	testing.expectf(t, code2 == 0 && out == "" && err == "", "exit %d: %q %q", code2, out, err)
	code2, out, err = shell_in(dir, `printf 'let a=1\n' | "$SLOPPY" fmt --check -`)
	testing.expectf(t, code2 == 1 && out == "<stdin>\n", "exit %d: %q %q", code2, out, err)
	code2, out, err = shell_in(dir, `printf 'fn (\n' | "$SLOPPY" fmt -`)
	testing.expectf(t, code2 == 1 && out == "" && strings.contains(err, "<stdin>:1:"), "exit %d: %q %q", code2, out, err)
	code2, out, err = shell_in(dir, `printf 'let a = "\xff"\n' | "$SLOPPY" fmt -`)
	testing.expectf(t, code2 == 1 && out == "" && strings.contains(err, "isn't valid UTF-8"), "exit %d: %q %q", code2, out, err)

	// It keeps what isn't its business: a file's permissions, and that it's a link.
	code2, out, err = shell_in(dir, `printf 'fn a(){}\n' > script.slop; chmod 750 script.slop; printf 'fn a(){}\n' > real.txt; ln -s real.txt linked.slop; "$SLOPPY" fmt script.slop && "$SLOPPY" fmt linked.slop; stat -c %a script.slop; test -L linked.slop && echo link; cat real.txt`)
	testing.expectf(t, code2 == 0 && out == "750\nlink\nfn a() {}\n", "exit %d: %q %q", code2, out, err)

	// Without a project, it must be told what to format.
	outside :: "build/fmt_no_project"
	write_program(t, outside, {{"a.slop", UGLY}})
	if find_project_root(outside) == "" {
		code, output = sloppy_in(outside, "fmt")
		testing.expectf(t, code == 1 && strings.contains(output, "`sloppy.scoop`"), "exit %d:\n%s", code, output)
		testing.expect_value(t, read_text(outside + "/a.slop"), UGLY)
	}
}

add_package :: proc(t: ^testing.T, root, dir, source: string) {
	_ = os.make_directory_all(fmt.tprintf("%s/%s", root, dir))
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s/code.slop", root, dir), source) == nil)
}

@(test)
a_project_runs_all_its_packages_tests :: proc(t: ^testing.T) {
	dir :: "build/test_project"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"root.slop", "test \"at the root\" { assert 1 == 1 }\n"}})
	add_package(t, dir, "a", "test \"apple\" { assert 1 == 1 }\ntest \"avocado\" { assert 2 == 2 }\n")
	add_package(t, dir, "b/deep", "fn hidden(): int { return 1 }\ntest \"banana sees private names\" { assert hidden() == 1 }\n")
	add_package(t, dir, "no_tests", "pub fn nothing(): int { return 1 }\n")
	for left_out in ([]string{".hidden", "build", "own/sub"}) do add_package(t, dir, left_out, "test \"never runs\" { assert 1 == 2 }\n")
	testing.expect(t, os.write_entire_file(dir + "/own/sloppy.scoop", "") == nil)

	// From anywhere in the project.
	code, output := sloppy_in(dir + "/b", "test")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "at the root") && strings.contains(output, "apple") && strings.contains(output, "avocado") && strings.contains(output, "banana"), "all of them:\n%s", output)
	testing.expectf(t, !strings.contains(output, "never runs"), "hidden directories, `build` and other projects stay out of it:\n%s", output)
	testing.expectf(t, strings.contains(output, "4 passed, 0 failed, in 3 packages\n"), "the total:\n%s", output)

	code, output = sloppy_in(dir, "test", "--only", "avo")
	testing.expectf(t, code == 0 && strings.contains(output, "1 passed, 0 failed, in 1 package\n") && !strings.contains(output, "apple"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "--only", "nothing like it")
	testing.expectf(t, code == 1 && strings.contains(output, "no test has `nothing like it` in its name"), "exit %d:\n%s", code, output)
	// A path still means just that one.
	code, output = sloppy_in(dir, "test", "a")
	testing.expectf(t, code == 0 && strings.contains(output, "2 passed, 0 failed") && !strings.contains(output, "in 1 package"), "exit %d:\n%s", code, output)

	// A test that fails fails the run, and the others still run.
	add_package(t, dir, "bad", "test \"sour\" { assert 1 == 2 }\ntest \"sweet\" { assert 1 == 1 }\n")
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code == 1 && strings.contains(output, "5 passed, 1 failed, in 4 packages\n") && strings.contains(output, "apple") && strings.contains(output, "banana"), "exit %d:\n%s", code, output)
	testing.expect(t, os.remove_all(dir + "/bad") == nil)

	// So does a package that can't get as far as running its tests, whether it has any or not, since there's no knowing whether it would.
	add_package(t, dir, "bad", "test \"typed wrong\" { let a: int = \"x\" }\n")
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code == 1 && strings.contains(output, "expected `int`") && strings.contains(output, "4 passed, 0 failed, in 4 packages, and 1 that didn't finish\n"), "exit %d:\n%s", code, output)
	add_package(t, dir, "bad", "fn (\n")
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code == 1 && strings.contains(output, "bad/code.slop:1:") && strings.contains(output, "and 1 that didn't finish\n"), "exit %d:\n%s", code, output)
	// Or exits early, whatever it printed last and whatever its exit code.
	add_package(t, dir, "bad", "test \"leaves\" {\n  print(\"1 2 3 4\")\n  stdout.flush()\n  exit(0)\n}\n")
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code == 1 && strings.contains(output, "4 passed, 0 failed, in 4 packages, and 1 that didn't finish\n"), "exit %d:\n%s", code, output)
	// Or says every test passed, and then fails anyway, as a leak checker does.
	add_package(t, dir, "bad", "link \"bye.c\"\ntest \"fine\" { assert 1 == 1 }\n")
	testing.expect(t, os.write_entire_file(dir + "/bad/bye.c", "#include <unistd.h>\n__attribute__((destructor)) static void bye(void) { _exit(3); }\n") == nil)
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code == 1 && strings.contains(output, "5 passed, 0 failed, in 4 packages, and 1 that didn't finish\n"), "exit %d:\n%s", code, output)
	testing.expect(t, os.remove_all(dir + "/bad") == nil)
}

@(test)
a_project_with_nothing_to_run_says_so :: proc(t: ^testing.T) {
	dir :: "build/test_empty_project"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"code.slop", "pub fn a(): int { return 1 }\n"}})
	code, output := sloppy_in(dir, "test")
	testing.expectf(t, code == 0 && strings.contains(output, "no tests in this project"), "exit %d:\n%s", code, output)

	outside :: "build/test_no_project"
	write_program(t, outside, {{"a.slop", "test \"x\" { assert 1 == 1 }\n"}})
	if find_project_root(outside) == "" {
		code, output = sloppy_in(outside, "test")
		testing.expectf(t, code == 1 && strings.contains(output, "`sloppy.scoop`"), "exit %d:\n%s", code, output)
	}
}

// `sloppy test DIR/...` is every project in or under `DIR`, each tested as it would be from inside it, with one total. What a project was given, in
// `vendor`, isn't one of them. A failure in one fails the run and the rest still run.
@(test)
projects_under_a_directory_are_tested_together :: proc(t: ^testing.T) {
	dir :: "build/test_several_projects"
	write_program(t, dir, {
		{"apps/shop/sloppy.scoop", ""},
		{"apps/shop/a.slop", "test \"apple\" { assert 1 == 1 }\n"},
		{"apps/shop/inner/b.slop", "test \"banana\" { assert 1 == 1 }\ntest \"berry\" { assert 2 == 2 }\n"},
		{"apps/admin/sloppy.scoop", ""},
		{"apps/admin/c.slop", "test \"cherry\" { assert 1 == 1 }\n"},
		{"apps/admin/vendor/given/sloppy.scoop", ""},
		{"apps/admin/vendor/given/d.slop", "test \"never runs\" { assert 1 == 2 }\n"},
		{"libs/text/sloppy.scoop", ""},
		{"libs/text/e.slop", "pub fn e(): int { return 1 }\n"},
	})
	if find_project_root(dir) != "" do return // somewhere a project is above the build directory, each of these would be that one
	code, output := sloppy_in(dir, "test", "./...")
	testing.expectf(t, code == 0 && strings.contains(output, "=== 4 passed, 0 failed, in 3 projects\n"), "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "=== apps/admin\n") && strings.contains(output, "=== apps/shop\n") && strings.contains(output, "=== libs/text\nno tests in this project\n") && !strings.contains(output, "never runs"), "each is said, and what's in `vendor` isn't one:\n%s", output)
	code, output = sloppy_in(dir, "test", "apps/...", "--only", "an")
	testing.expectf(t, code == 0 && strings.contains(output, "=== 1 passed, 0 failed, in 1 project\n") && strings.contains(output, "banana") && !strings.contains(output, "apple") && !strings.contains(output, "admin"), "what else is asked for is asked of each, and a project with no such test is left out. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "apps/...", "--only", "nothing like it")
	testing.expectf(t, code == 1 && strings.contains(output, "no test has `nothing like it` in its name"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "--machine", "...")
	testing.expectf(t, code == 0 && strings.contains(output, "project\tapps/shop\n") && strings.has_suffix(output, "summary\t4\t0\t3\t0\n") && strings.count(output, "summary\t") == 1, "exit %d:\n%s", code, output)
	// With no project here or above, a plain `sloppy test` says where they are.
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code == 1 && strings.contains(output, "`sloppy test ./...` tests them all"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "libs/text/e.slop/...")
	testing.expectf(t, code == 1 && strings.contains(output, "isn't a directory"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir + "/libs/text", "test", "--watch", "...")
	testing.expectf(t, code == 2 && strings.contains(output, "`--watch` is for one project"), "exit %d:\n%s", code, output)

	testing.expect(t, os.write_entire_file(dir + "/apps/admin/c.slop", "test \"cherry\" { assert 1 == 2 }\n") == nil)
	code, output = sloppy_in(dir, "test", "./...")
	testing.expectf(t, code == 1 && strings.contains(output, "=== 3 passed, 1 failed, in 3 projects\nnot right: apps/admin\n") && strings.contains(output, "banana"), "exit %d:\n%s", code, output)
}

@(test)
a_package_in_a_message_is_where_you_can_find_it :: proc(t: ^testing.T) {
	// A file under the directory it was asked from is shown by its path from there, at any depth. `--machine` always gives the full path.
	root :: PROJECTS + "/dep_error"
	code, output := sloppy_in(root, "check", ".")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "broken/two.slop:3:"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(root, "check", "--machine", ".")
	whole, _ := absolute_path(root, context.allocator)
	testing.expectf(t, code == 1 && strings.has_prefix(output, fmt.aprintf("error\t%s/broken/two.slop\t3\t", whole)), "for a tool it's always the whole of it. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", root)
	testing.expectf(t, code == 1 && strings.has_prefix(output, PROJECTS + "/dep_error/broken/two.slop:3:"), "exit %d:\n%s", code, output)
	// Anywhere else, it's shown by its full path.
	project :: "build/message_paths"
	write_program(t, project, {{"sloppy.scoop", "source: \".\"\n"}, {"main.slop", "import broken\nfn main() { broken.go() }\n"}})
	add_package(t, project, "broken", "pub fn go(): string { return 1 }\n")
	add_package(t, project, "elsewhere", "")
	code, output = sloppy_in(project + "/elsewhere", "check", "../main.slop")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "/") && strings.contains(output, "message_paths/broken/code.slop:1:"), "exit %d:\n%s", code, output)
}

// An import cycle is one mistake, however many places use what it kept from loading.
@(test)
an_import_that_failed_is_only_reported_once :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "check", PROJECTS + "/cycle")
	testing.expectf(t, code == 1 && strings.contains(output, "these packages import each other") && strings.contains(output, "1 error\n") && !strings.contains(output, "nothing called"), "exit %d:\n%s", code, output)
}

// A `.feature` file has one style too: two spaces for each thing something is under, columns as wide as their widest cell, and a blank
// line above a scenario. What a step, a cell, a comment or a doc string says is as it was.
@(test)
fmt_formats_a_feature_file :: proc(t: ^testing.T) {
	dir :: "build/fmt_feature"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir + "/sub") == nil)
	defer os.remove_all(dir)
	UGLY_FEATURE :: "\n# top\n  @a   @b  # why\n\nFeature:   Shop  \n A cart.\n  # about it\n  Background:\n        Given   an  empty cart\n   # the last of it\n\n\n  @slow\n  Scenario: Table\n    Given these lines\n\n    | sku | quantity |\n    | a\\|b | 1 |\n\n    | pære |  |\n    But the receipt says\n   \"\"\"\n   4 items\n     indented\n\n  less\n   \"\"\"\n    Scenario Outline: O\n    Then <n> is n\n    Examples:\n    | n |\n    | 1 |\n  Rule: R\n  Background:\n  Given x\n  Scenario: In a rule\r\n  Then y\n\n"
	FINE_FEATURE :: `# top
@a @b # why
Feature: Shop
  A cart.

  # about it
  Background:
    Given an  empty cart
    # the last of it

  @slow
  Scenario: Table
    Given these lines
      | sku  | quantity |
      | a\|b | 1        |
      | pære |          |
    But the receipt says
      """
      4 items
        indented

      less
      """

  Scenario Outline: O
    Then <n> is n

    Examples:
      | n |
      | 1 |

  Rule: R
    Background:
      Given x

    Scenario: In a rule
      Then y
`
	testing.expect(t, os.write_entire_file(dir + "/shop.feature", UGLY_FEATURE) == nil)
	testing.expect(t, os.write_entire_file(dir + "/sub/shop.feature", UGLY_FEATURE) == nil)
	testing.expect(t, os.write_entire_file(dir + "/fine.feature", FINE_FEATURE) == nil)
	testing.expect(t, os.write_entire_file(dir + "/wrong.feature", "Feature: F\n  Scenario: S\n    Given a\n    | a | b |\n    | c |\n") == nil)
	testing.expect(t, os.write_entire_file(dir + "/sloppy.scoop", "") == nil)

	code, output := sloppy_in(dir, "fmt", "--check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "/shop.feature\n") && strings.contains(output, "sub/shop.feature\n") && !strings.contains(output, "fine.feature"), "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "wrong.feature:5:5: error: this row has 1 cell"), "the wrong one has its error:\n%s", output)
	testing.expect_value(t, read_text(dir + "/shop.feature"), UGLY_FEATURE)

	code, output = sloppy_in(dir, "fmt", "shop.feature")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	testing.expect_value(t, read_text(dir + "/shop.feature"), FINE_FEATURE)
	testing.expect_value(t, read_text(dir + "/sub/shop.feature"), UGLY_FEATURE)

	// With no path it's the project's, and the one with a mistake is as it was.
	code, output = sloppy_in(dir, "fmt")
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	testing.expect_value(t, read_text(dir + "/sub/shop.feature"), FINE_FEATURE)
	testing.expect(t, strings.has_suffix(read_text(dir + "/wrong.feature"), "| c |\n"))
}

@(test)
literal_braces_leave_conditions_alone :: proc(t: ^testing.T) {
	for text in ([]string{
		"if v.ready { go() }", "for x in v.items { go(x) }", "while task.busy { yield() }",
		"match d.kind { .X => 1, _ => 2 }", "if let A.Box { item } = x, item.ready { go() }",
		"if a &&\n   b.ok { go() }", "if f(v) && w.ready { go() }",
	}) {
		for tok in tokenize(new(Source_File), text) do testing.expectf(t, tok.kind != .Literal_Block, "the body was taken as a literal in %s", text)
	}
}

// What follows `.sql {` is a block of Sloppy, and not a query or a constraint's name, where it starts as Sloppy does, on the next line too:
// a binding's guard in a `match`, a field set, a test of a value. And a constraint's name or a statement is a query, on the next line too.
@(test)
a_block_of_sloppy_isnt_a_query :: proc(t: ^testing.T) {
	blocks := []string {
		"let b = match c.sql {\n  unique if unique > 9 => 1\n  _ => 0\n}",
		"let b = match c.sql { check if check > 3 => 1, _ => 0 }",
		"if o.sql {\n  unique = true\n}",
		"if o.sql { check is Ok(_) }",
	}
	for text in blocks {
		for token in tokenize(new(Source_File), text) do testing.expectf(t, token.kind != .Sql_Block, "%q has a query: %q", text, token.text)
	}
	queries := []string {
		"let k = Db.sql {\n  unique users (email)\n}",
		"let k = Db.sql { primary key users }",
		"let q = db.sql {\n  select 1\n}",
	}
	for text in queries {
		found := false
		for token in tokenize(new(Source_File), text) do found = found || token.kind == .Sql_Block
		testing.expectf(t, found, "%q has no query", text)
	}
}
