# A second opinion on tests/xml/conformance.tsv and whole documents, from Python's `xml.etree` on expat: prints what `conform.slop` prints for each, with only
# `invalid` for one that isn't read, so the two can be compared. Run as `python3 -I cross.py conformance.tsv FILE...`. A case with a fifth column is one
# where expat is known to differ, and is left out.
import sys
import xml.etree.ElementTree as ET


def unescaped(text):
    out = bytearray()
    at = 0
    while at < len(text):
        c = text[at]
        if c != "\\":
            out += c.encode()
            at += 1
        elif text[at + 1] == "x":
            out.append(int(text[at + 2 : at + 4], 16))
            at += 4
        else:
            out += {"n": b"\n", "r": b"\r", "t": b"\t", "\\": b"\\"}[text[at + 1]]
            at += 2
    return bytes(out)


def quoted(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t") + '"'


def shape(element):
    out = "(" + element.tag
    for name, value in element.attrib.items():
        out += " @" + name + "=" + quoted(value)
    if element.text:
        out += " " + quoted(element.text)
    for child in element:
        out += " " + shape(child)
        if child.tail:
            out += " " + quoted(child.tail)
    return out + ")"


def verdict(data):
    try:
        return "ok " + shape(ET.fromstring(data))
    except (ET.ParseError, ValueError, LookupError):
        return "invalid"


for path in sys.argv[1:]:
    if not path.endswith(".tsv"):
        with open(path, "rb") as f:
            print(path.split("/")[-1] + ": " + verdict(f.read()))
        continue
    with open(path, encoding="utf-8") as f:
        for line in f.read().split("\n"):
            cells = line.split("\t")
            if line.startswith("#") or len(cells) != 4:
                continue
            print(cells[1] + ": " + verdict(unescaped(cells[3])))
