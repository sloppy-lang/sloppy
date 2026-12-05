# A second opinion on `import std/url`, from Python's urllib.parse: `cross.py make` prints questions, one a line with tabs between its parts, and `cross.py answer FILE`
# prints what urllib makes of each, in the form tests/url/cross.slop prints its own. The two outputs should be the same file.
#
# It's only asked what the two agree on by design. urllib reads `http:g` as `g`, drops empty segments when it resolves, leaves dots and case in a path it only
# splits, and turns a run of bad UTF-8 into one U+FFFD where this makes one for each byte, so none of those are asked.
import random
import sys
from urllib.parse import parse_qsl, quote, quote_plus, unquote, urlencode, urljoin, urlsplit

PORTS = {"http": 80, "https": 443, "ws": 80, "wss": 443, "ftp": 21}

RFC_BASE = "http://a/b/c/d;p?q"
RFC_REFERENCES = [
    "g:h", "g", "./g", "g/", "/g", "?y", "g?y", "#s", "g#s", "g?y#s", ";x", "g;x", "g;x?y#s", "", ".", "./", "..", "../", "../g", "../..", "../../", "../../g",
    "../../../g", "../../../../g", "/./g", "/../g", "g.", ".g", "g..", "..g", "./../g", "./g/.", "g/./h", "g/../h", "g;x=1/./y", "g;x=1/../y", "g?y/./x", "g?y/../x",
    "g#s/./x", "g#s/../x",
]

SPLIT = [
    "http://example.com/",
    "HTTPS://Example.COM/a/b?x=1&y=2#top",
    "http://example.com:8080/a;b=c?q#",
    "https://ada@example.com/x",
    "https://ada:pw@example.com:8443/x?y",
    "http://[2001:db8::1]:8080/a",
    "http://[::1]/",
    "http://192.0.2.1/a/b/",
    "ws://localhost:3000/socket?token=abc",
    "wss://example.com/s",
    "ftp://ftp.example.com/pub/file.txt",
    "http://a.b-c.d_e.example/%7Euser/a%20b?q=%C3%A5#%C3%B8",
    "https://example.com/a?b?c#d?e",
    "https://example.com/?",
]


def make():
    dice = random.Random(20261120)
    for reference in RFC_REFERENCES:
        print(f"join\t{RFC_BASE}\t{reference}")
    bases = ["http://a/b/c/d;p?q", "https://example.com/", "https://example.com/a/b/", "http://example.com/a/b/c?x#y", "https://example.com:8443/x"]
    for _ in range(400):
        parts = [dice.choice(["a", "b", "..", ".", "c;x", "d.e", "..f", "g..", "%2f", "h:i", "~j"]) for _ in range(dice.randint(1, 6))]
        reference = "/".join(parts)
        if parts[0] == "h:i":
            reference = "./" + reference
        reference = dice.choice(["", "", "/"]) + reference + dice.choice(["", "", "/", "?q=1", "?q/../r", "#f", "?q#f/./g"])
        print(f"join\t{dice.choice(bases)}\t{reference}")
    for text in SPLIT:
        print(f"split\t{text}")
    alphabet = [chr(c) for c in range(0x20, 0x7F)] + list("åæøÅβ中文💩‥ ​﻿") + ["%", "%", "+", "+", "&", "=", "/", "?", "#", " "]
    for _ in range(600):
        text = "".join(dice.choice(alphabet) for _ in range(dice.randint(0, 12)))
        print(f"encode\t{text}")
    escapes = ["%41", "%7a", "%7E", "%20", "%2B", "%2b", "%26", "%3D", "%25", "%00", "%0A", "%C3%A5", "%c3%a6", "%E4%BD%A0", "%F0%9F%92%A9", "%FF(", "%80x", "%C3(", "%", "%4", "%zz", "%%", "+", "+", "&", "&", "=", "=", "a", "b", "å", "x y"]
    for _ in range(600):
        text = "".join(dice.choice(escapes) for _ in range(dice.randint(0, 8)))
        print(f"decode\t{text}")


def answer(path):
    for line in open(path, encoding="utf-8").read().split("\n"):
        if not line:
            continue
        parts = line.split("\t")
        kind = parts[0]
        if kind == "join":
            print(f"join\t{urljoin(parts[1], parts[2])}")
        elif kind == "split":
            read = urlsplit(parts[1])
            host = read.hostname or ""
            if ":" in host:
                host = f"[{host}]"
            port = read.port or PORTS.get(read.scheme)
            print(f"split\t{read.scheme}|{host}|{port}|{read.path}|{read.query}|{read.fragment}|{read.username or ''}|{read.password or ''}")
        elif kind == "encode":
            text = parts[1]
            segment = quote(text, safe="!$&'()*+,;=:@")
            form = quote_plus(text, safe="*").replace("~", "%7E")
            print(f"encode\t{segment}\t{quote(text, safe='')}\t{form}\t{urlencode([(text, text), ('k', text)], quote_via=quote)}\t{urlencode([(text, text), ('k', text)]).replace('~', '%7E').replace('%2A', '*')}")
        elif kind == "decode":
            text = parts[1]
            pairs = "&".join(f"{quote(k, safe='')}={quote(v, safe='')}" for k, v in parse_qsl(text, keep_blank_values=True, errors="replace"))
            print(f"decode\t{quote(unquote(text), safe='')}\t{quote(unquote(text.replace('+', ' ')), safe='')}\t{pairs}")


sys.stdout.reconfigure(encoding="utf-8")
if sys.argv[1] == "make":
    make()
else:
    answer(sys.argv[2])
