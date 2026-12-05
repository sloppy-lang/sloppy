#!/usr/bin/env bash
# Asks xmllint (libxml2) about the hand-made XSD corpus beside this, and prints each file it answers differently from what the file's name says.
#
#   cases/NAME/schema.xsd      has to compile
#   cases/NAME/ok-*.xml        has to validate, which is exit code 0
#   cases/NAME/bad-*.xml       has to be refused as invalid, which is exit code 3, and has to start with a `<!-- wrong: ... -->` line
#   cases/NAME/xmllint-differs.tsv   file name, TAB, reason: libxml2 is wrong about that file by XML Schema 1.0, so the opposite answer is expected from it
#                                    (or a schema that doesn't compile), and it's printed as a `known difference`
#   refused/NOTES.tsv          name, TAB, 0 or 5, TAB, reason: whether xmllint compiles refused/NAME.xsd (or refused/NAME/schema.xsd): 0 is that it does, 5 that it doesn't
#   refused/NAME-ok.xml, refused/NAME-bad.xml   for the schemas xmllint compiles and that may be supported later: exit codes 0 and 3
#
# It exits 0 only if all of that agrees. Without xmllint it prints SKIPPED and exits 0.
guard_seconds=600
. "$(dirname "$0")/../guard.sh"
set -u
cd "$(dirname "$0")" || exit 1

if ! command -v xmllint >/dev/null 2>&1; then
    echo "SKIPPED tests/xsd/xmllint.sh: xmllint isn't on PATH"
    exit 0
fi

wrong=0
agreed=0
known=0

lint() { # a schema, then a document: prints xmllint's exit code
    nice -n 19 xmllint --noout --nonet --schema "$1" "$2" >/dev/null 2>&1
    echo $?
}

for dir in cases/*/; do
    dir=${dir%/}
    if [ ! -f "$dir/schema.xsd" ]; then
        echo "$dir: no schema.xsd"
        wrong=$((wrong + 1))
        continue
    fi
    documents=0
    for doc in "$dir"/ok-*.xml "$dir"/bad-*.xml; do
        [ -f "$doc" ] || continue
        documents=$((documents + 1))
        name=${doc##*/}
        case $name in
        ok-*) expected=0 ;;
        *)
            expected=3
            case $(head -n 1 "$doc") in
            '<!-- wrong: '*' -->') ;;
            *)
                echo "$doc: doesn't start with a <!-- wrong: ... --> line"
                wrong=$((wrong + 1))
                ;;
            esac
            ;;
        esac
        code=$(lint "$dir/schema.xsd" "$doc")
        reason=""
        if [ -f "$dir/xmllint-differs.tsv" ]; then
            reason=$(awk -F '\t' -v name="$name" '$1 == name { print $2; exit }' "$dir/xmllint-differs.tsv")
        fi
        if [ -n "$reason" ]; then
            if [ "$code" -ne "$expected" ] && { [ "$code" -eq 0 ] || [ "$code" -eq 3 ] || [ "$code" -eq 5 ]; }; then
                echo "known difference: $doc: xmllint exits $code where XML Schema 1.0 says $expected: $reason"
                known=$((known + 1))
            else
                echo "$doc: listed in xmllint-differs.tsv, but xmllint exits $code, and $expected is what's right"
                wrong=$((wrong + 1))
            fi
        elif [ "$code" -eq "$expected" ]; then
            agreed=$((agreed + 1))
        else
            echo "$doc: xmllint exits $code, expected $expected"
            wrong=$((wrong + 1))
        fi
    done
    if [ "$documents" -eq 0 ]; then
        echo "$dir: no documents"
        wrong=$((wrong + 1))
    fi
    if [ -f "$dir/xmllint-differs.tsv" ]; then
        while IFS=$'\t' read -r name reason; do
            [ -f "$dir/$name" ] && [ -n "$reason" ] && continue
            echo "$dir/xmllint-differs.tsv: \`$name\` isn't a file there, or has no reason"
            wrong=$((wrong + 1))
        done <"$dir/xmllint-differs.tsv"
    fi
done

refused=0
if [ -f refused/NOTES.tsv ]; then
    while IFS=$'\t' read -r name expected reason; do
        [ -n "$name" ] || continue
        schema=refused/$name.xsd
        [ -f "$schema" ] || schema=refused/$name/schema.xsd
        if [ ! -f "$schema" ]; then
            echo "refused/NOTES.tsv: no schema for \`$name\`"
            wrong=$((wrong + 1))
            continue
        fi
        if [ -z "$reason" ]; then
            echo "refused/NOTES.tsv: no reason for \`$name\`"
            wrong=$((wrong + 1))
        fi
        code=$(echo '<nothing-declares-this/>' | nice -n 19 xmllint --noout --nonet --schema "$schema" - >/dev/null 2>&1; echo $?)
        case $code in
        0 | 3) code=0 ;; # it compiled, and then said something about the document
        esac
        if [ "$code" = "$expected" ]; then
            refused=$((refused + 1))
        else
            echo "$schema: xmllint exits $code compiling it, and NOTES.tsv says $expected"
            wrong=$((wrong + 1))
        fi
        for doc in "refused/$name"-ok*.xml "refused/$name"-bad*.xml; do
            [ -f "$doc" ] || continue
            case $doc in
            "refused/$name"-ok*) want=0 ;;
            *)
                want=3
                case $(head -n 1 "$doc") in
                '<!-- wrong: '*' -->') ;;
                *)
                    echo "$doc: doesn't start with a <!-- wrong: ... --> line"
                    wrong=$((wrong + 1))
                    ;;
                esac
                ;;
            esac
            code=$(lint "$schema" "$doc")
            if [ "$code" -eq "$want" ]; then
                agreed=$((agreed + 1))
            else
                echo "$doc: xmllint exits $code, expected $want"
                wrong=$((wrong + 1))
            fi
        done
    done <refused/NOTES.tsv
    for schema in refused/*.xsd refused/*/schema.xsd; do
        [ -f "$schema" ] || continue
        name=${schema#refused/}
        name=${name%/schema.xsd}
        name=${name%.xsd}
        if ! awk -F '\t' -v name="$name" '$1 == name { found = 1 } END { exit !found }' refused/NOTES.tsv; then
            echo "$schema: not in refused/NOTES.tsv"
            wrong=$((wrong + 1))
        fi
    done
fi

summary="$agreed documents as expected, $known known differences, $refused refused schemas as noted, $wrong wrong"
if [ "$wrong" -gt 0 ]; then
    echo "FAILED tests/xsd/xmllint.sh: $summary"
    exit 1
fi
echo "ok tests/xsd/xmllint.sh: $summary"
