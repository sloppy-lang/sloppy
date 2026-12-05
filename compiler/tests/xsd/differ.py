# Asks xmllint and tests/xsd/tool.slop about thousands of documents made by changing the ones in cases/, and fails where their verdicts differ.
#
#   python3 -I differ.py TOOL WORK COUNT CASES [CASE...]
#
# TOOL is the built tool, WORK a directory to make the documents in, COUNT how many to make from each document, and CASES the directory of cases. With
# CASE names, only those are run. Each changed document has one to three changes: an element removed, copied, moved, swapped with a sibling or renamed, text
# or an attribute's value replaced or damaged, an attribute removed or added, text put where elements go, an element emptied, `xsi:nil` or `xsi:type` added.
# The changes come from a fixed seed, so a run is the same every time.
#
# Where libxml2 is known to differ, by a bug of its own or a choice the specification leaves open, `known` below says why, and those aren't failures. Each was
# looked at by hand: the reason is with it.
import copy
import os
import random
import re
import subprocess
import sys

from lxml import etree

XSI = "http://www.w3.org/2001/XMLSchema-instance"
XS = "http://www.w3.org/2001/XMLSchema"

VALUES = [
    "", " ", "0", "1", "-1", "+1", "1.0", "1.50", "01", "1e3", "1E-2", "abc", "ABC", "true", "false", "TRUE", "2026-02-30", "2026-11-20", "2024-02-29",
    "2026-11-20T09:30:00", "2026-11-20T09:30:00Z", "2026-11-20T24:00:00", "09:30:00", "09:30:00+14:00", "P1Y", "PT1H", "P", "-P1D", "INF", "-INF", "NaN",
    "+INF", "0FB7", "0FB", "SGVsbG8=", "SGVsbG8", "a b", " a ", "a\tb", "a\nb", "x" * 300, "99999999999999999999999999", "0.000000000000000001", "é", "中文",
    "http://example.com/a b", "urn:x", "en", "nb-NO", "a:b", "_a", "1a", "-", ".5", "5.", "1,5", "--11-20", "---20", "--11", "2026", "2026-11", "-0001",
    "12:00:00Z", "1.0E400", "00", "-0", "2", "10", "100", "1000", "255", "256", "-129", "32768", "65536", "4294967296",
]


def elements(root):
    return [e for e in root.iter() if isinstance(e.tag, str)]


def change(root, rng, pool, types):
    all_elements = elements(root)
    target = rng.choice(all_elements)
    parent = target.getparent()
    kind = rng.randrange(16)
    if kind == 0 and parent is not None:
        parent.remove(target)
    elif kind == 1 and parent is not None:
        parent.insert(parent.index(target) + 1, copy.deepcopy(target))
    elif kind == 2 and parent is not None and len(parent) > 1:
        other = rng.choice([c for c in parent if c is not target])
        a, b = parent.index(target), parent.index(other)
        parent[a], parent[b] = copy.deepcopy(other), copy.deepcopy(target)
    elif kind == 3 and parent is not None:
        where = rng.choice(all_elements)
        if where is not target and target not in where.iterancestors() and where not in target.iter():
            moved = copy.deepcopy(target)
            parent.remove(target)
            where.insert(rng.randrange(len(where) + 1), moved)
    elif kind == 4:
        other = rng.choice(all_elements)
        if rng.random() < 0.5:
            target.tag = other.tag
        else:
            name = etree.QName(target)
            target.tag = rng.choice([name.localname, "{urn:example:nowhere}" + name.localname, "{%s}%s" % (etree.QName(other).namespace or "", name.localname), name.localname + "x"])
    elif kind in (5, 6, 7):
        if len(target) == 0:
            old = target.text or ""
            pick = rng.randrange(6)
            if pick == 0:
                target.text = rng.choice(VALUES)
            elif pick == 1:
                target.text = rng.choice(pool)
            elif pick == 2 and old:
                at = rng.randrange(len(old))
                target.text = old[:at] + old[at + 1:]
            elif pick == 3:
                at = rng.randrange(len(old) + 1)
                target.text = old[:at] + rng.choice("aZ09 .-+:_/é\n") + old[at:]
            elif pick == 4:
                target.text = " " + old + "\n"
            else:
                target.text = old.swapcase() if rng.random() < 0.5 else old + old
        else:
            target.text = rng.choice(["stray", " ", "0"])
    elif kind == 8 and target.attrib:
        del target.attrib[rng.choice(list(target.attrib))]
    elif kind == 9 and target.attrib:
        name = rng.choice(list(target.attrib))
        old = target.attrib[name]
        target.attrib[name] = rng.choice([rng.choice(VALUES), rng.choice(pool), old + "x", old[:-1], " " + old + " ", old.swapcase()])
    elif kind == 10:
        source = rng.choice(all_elements)
        if source.attrib and rng.random() < 0.7:
            name = rng.choice(list(source.attrib))
            target.attrib[name] = source.attrib[name]
        else:
            target.attrib[rng.choice(["id", "x", "{urn:example:nowhere}a", "{http://www.w3.org/XML/1998/namespace}lang"])] = rng.choice(VALUES)
    elif kind == 11:
        for child in list(target):
            target.remove(child)
        target.text = rng.choice([None, "", " ", rng.choice(VALUES)])
    elif kind == 12:
        target.attrib["{%s}nil" % XSI] = rng.choice(["true", "false", "1", "maybe"])
    elif kind == 13 and types:
        namespace, local = rng.choice(types)
        prefix = None
        for known, uri in target.nsmap.items():
            if uri == namespace and known:
                prefix = known
        if namespace == XS:
            target.attrib["{%s}type" % XSI] = "xs:" + local
            target.attrib["{urn:differ}keep"] = "x"
            del target.attrib["{urn:differ}keep"]
        elif prefix:
            target.attrib["{%s}type" % XSI] = prefix + ":" + local
        elif namespace in (None, "") or target.nsmap.get(None) == namespace:
            target.attrib["{%s}type" % XSI] = local
    elif kind == 14 and len(target):
        child = rng.choice(list(target))
        child.tail = rng.choice(["text", " ", "\n", "0"])
    else:
        source = rng.choice(all_elements)
        if source is not target and target not in source.iter():
            target.append(copy.deepcopy(source))


def schema_types(case):
    found = [(XS, name) for name in ("string", "int", "decimal", "date", "anyType", "token", "boolean")]
    for folder, _, files in os.walk(case):
        for name in files:
            if not name.endswith(".xsd"):
                continue
            try:
                root = etree.parse(os.path.join(folder, name)).getroot()
            except etree.XMLSyntaxError:
                continue
            target = root.get("targetNamespace") or ""
            for node in root:
                if isinstance(node.tag, str) and etree.QName(node).localname in ("complexType", "simpleType") and node.get("name"):
                    found.append((target, node.get("name")))
    return found


# Why xmllint's verdict on a document isn't the one to go by, or None if it is. `message` is what xmllint said about it, `said` what the tool said, and
# `text` the document.
def known(case, text, ours, theirs, message, said):
    if ours == "invalid" and theirs == "valid":
        problems = [line for line in said.split("\n")[1:] if line.strip()]
        if case == "substitution-block" and re.search(r"<narrow[^<]*>.*<sealed", text, re.S) and all("can't come here" in line for line in problems):
            return "libxml2 takes `sealed` after `narrow` in a sequence of `sealed*` then `narrow*`, where both are heads of substitution groups"
        if problems and all(re.search(r"`-?P[^`]*\.S` isn't a duration", line) for line in problems):
            return "libxml2 takes a duration whose seconds end in a `.` with no digits after it"
        if problems and all("refers to an ID, and no element in the document has that ID" in line or "is used earlier in the document, and an ID is for one element" in line for line in problems):
            return "libxml2 doesn't check that an IDREF has its ID, and finds a second use of an ID only in attributes"
        if problems and all("this is empty, and has to have at least 1 item" in line for line in problems):
            return "libxml2 takes an empty value for a list that has to have an item"
        if problems and all("isn't bytes in base64" in line for line in problems) and re.search(r"=[^<]*[^<=\s][^<]*<", text):
            return "libxml2 stops reading base64 at its padding, and takes whatever follows"
    if ours == "valid" and "is not accepted by the pattern" in message and "\\p{" in message and re.search(r"[^\x00-\x7f]", text):
        return "libxml2's tables for \\p{...} hold only the first and last character of a large range such as the CJK ideographs"
    if ours == "valid" and "The actual value '" in message and "Element '" in message and theirs == "invalid":
        return "libxml2 compares an element's text with its fixed value as written, where the specification compares what they mean, as libxml2 does for attributes"
    if ours == "valid" and re.search(r"\[facet 'm[^\]]*\] The value '\s*\d\d:\d\d:\d\d[^']*[+-]\d\d:\d\d", message):
        return "libxml2 orders an xs:time with an offset against a bound with Z as if the offset weren't there"
    if ours == "valid" and ("has no corresponding namespace declaration in scope" in message or "of the xsi:type attribute does not resolve" in message) and re.search(r"The QName value '(\s[^']*|[^']*\s)'", message):
        return "libxml2 looks up the prefix of an xsi:type without taking the spaces round it off first"
    return None


def main():
    tool, work, count, cases = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
    only = sys.argv[5:]
    rng = random.Random(20261120)
    os.makedirs(work, exist_ok=True)
    total = differ = explained = seeds = 0
    reasons = {}
    for case in sorted(os.listdir(cases)):
        if only and case not in only:
            continue
        folder = os.path.join(cases, case)
        schema = os.path.join(folder, "schema.xsd")
        types = schema_types(folder)
        made = []
        out = os.path.join(work, case)
        os.makedirs(out, exist_ok=True)
        documents = sorted(name for name in os.listdir(folder) if name.endswith(".xml"))
        trees = {}
        pool = ["x"]
        for name in documents:
            try:
                trees[name] = etree.parse(os.path.join(folder, name))
            except etree.XMLSyntaxError:
                continue
            for element in elements(trees[name].getroot()):
                if element.text and element.text.strip():
                    pool.append(element.text)
                pool.extend(element.attrib.values())
        for name, tree in trees.items():
            if not name.startswith("ok-"):
                continue
            seeds += 1
            for i in range(count):
                changed = copy.deepcopy(tree)
                for _ in range(rng.choice([1, 1, 1, 2, 3])):
                    try:
                        change(changed.getroot(), rng, pool, types)
                    except (ValueError, TypeError):
                        pass
                path = os.path.join(out, "%s-%04d.xml" % (name[:-4], i))
                try:
                    data = etree.tostring(changed, xml_declaration=True, encoding="UTF-8")
                except (ValueError, etree.SerialisationError):
                    continue
                open(path, "wb").write(data)
                made.append(path)
        if not made:
            continue
        listing = os.path.join(out, "list.txt")
        open(listing, "w").write("\n".join(made) + "\n")
        said = subprocess.run([tool, "verdicts", schema, listing], capture_output=True, text=True, timeout=1200)
        ours = said.stdout.split("\n")[:-1]
        if said.returncode != 0 or len(ours) != len(made):
            print("%s: the tool stopped with %d after %d of %d documents: %s" % (case, said.returncode, len(ours), len(made), said.stderr[-400:]))
            differ += 1
            continue
        theirs = {}
        messages = {}
        for start in range(0, len(made), 200):
            batch = made[start:start + 200]
            result = subprocess.run(["xmllint", "--noout", "--schema", schema] + batch, capture_output=True, text=True, errors="replace", timeout=1200)
            if "failed to compile" in result.stderr:
                theirs = None
                break
            for line in result.stderr.split("\n"):
                if line.endswith(" validates"):
                    theirs[line[:-len(" validates")]] = "valid"
                elif line.endswith(" fails to validate"):
                    theirs[line[:-len(" fails to validate")]] = "invalid"
                else:
                    match = re.match(r"^(.*?\.xml):\d+: ", line)
                    if match:
                        messages.setdefault(match.group(1), []).append(line[len(match.group(1)) + 1:])
        if theirs is None:
            print("%s: skipped, as xmllint doesn't compile its schema" % case)
            continue
        for path, mine in zip(made, ours):
            total += 1
            other = theirs.get(path, "malformed")
            if mine == other:
                continue
            text = open(path, encoding="utf-8").read()
            shown = subprocess.run([tool, "check", schema, path], capture_output=True, text=True, timeout=600)
            reason = known(case, text, mine, other, "\n".join(messages.get(path, [])), shown.stdout)
            if reason:
                explained += 1
                reasons[reason] = reasons.get(reason, 0) + 1
                continue
            differ += 1
            if differ <= 40:
                print("%s: here %s, xmllint %s" % (path, mine, other))
                for line in messages.get(path, [])[:3]:
                    print("    xmllint: " + line[:300])
                for line in shown.stdout.split("\n")[1:4]:
                    print("    here:  " + line[:300])
    for reason, times in sorted(reasons.items()):
        print("known difference, %d times: %s" % (times, reason))
    print("%d documents changed from %d valid ones: xmllint agrees on all but %d, of which %d are known differences" % (total, seeds, differ + explained, explained))
    sys.exit(1 if differ else 0)


main()
