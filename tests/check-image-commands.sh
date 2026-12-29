#!/usr/bin/env bash
# Every command a config/ script calls is in the image it runs in (KEYCLOAK_TEST_IMAGE, already built;
# the Keycloak image has no awk, jq, perl or python). The scripts' commands are read from their code: a
# word in command position, in command substitutions and after command, exec, env, xargs, timeout, nice and nohup too. The
# image's own bash then says which of them it does not know; functions of config/ are left out. A
# command whose name is a variable ("$KCADM") and code inside a string (trap, bash -c) are not seen.
# Keycloak is not started.
#
#   tests/check-image-commands.sh           the check
#   tests/check-image-commands.sh --list    the commands, one per line: COMMAND SCRIPT:LINE; no image
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
CONFIG_DIR=$(cd -- "$SCRIPT_DIR/../config" && pwd)

# commands FILE...: "COMMAND FILE:LINE" for each command word that is no function of the files.
commands() {
  python3 -I - "$@" <<'PYTHON'
import os, re, sys

KEYWORDS = {"if", "then", "else", "elif", "fi", "do", "done", "while", "until", "!", "{", "}", "time", "esac", "coproc"}
WRAPPERS = {"command", "builtin", "exec", "env", "xargs", "timeout", "nice", "nohup"}
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=")
LITERAL = re.compile(r"[A-Za-z0-9_./+:-]+")
functions, found = set(), []


class Script:
    def __init__(self, text, name):
        self.text, self.name = text, name

    def note(self, word, at):
        word = re.sub(r"[\"'\\]", "", word)  # "awk" and \awk call awk
        if LITERAL.fullmatch(word) and not word.isdigit():
            found.append((word, f"{self.name}:{self.text.count(chr(10), 0, at) + 1}"))

    def arithmetic(self, i):  # after "((": to its "))"
        depth = 2
        while depth:
            if self.text.startswith("$(", i) and not self.text.startswith("$((", i):
                i = self.commands(i + 2, ")")
                continue
            depth += {"(": 1, ")": -1}.get(self.text[i], 0)
            i += 1
        return i

    def expansion(self, i):  # at "$" or "`": past what it opens
        t = self.text
        if t[i] == "`":
            return self.commands(i + 1, "`")
        if t.startswith("$((", i):
            return self.arithmetic(i + 3)
        if t.startswith("$(", i):
            return self.commands(i + 2, ")")
        if t.startswith("${", i):
            i += 2
            while t[i] != "}":
                i = self.piece(i)
            return i + 1
        return i + 1

    def piece(self, i):  # one character or one quoted or expanded part
        t = self.text
        if t[i] == "\\":
            return i + 2
        if t[i] == "'":
            return t.index("'", i + 1) + 1
        if t.startswith("$'", i):
            i += 2
            while t[i] != "'":
                i += 2 if t[i] == "\\" else 1
            return i + 1
        if t[i] == '"':
            i += 1
            while t[i] != '"':
                i = i + 2 if t[i] == "\\" else self.expansion(i) if t[i] in "$`" else i + 1
            return i + 1
        return self.expansion(i) if t[i] in "$`" else i + 1

    def word(self, i):
        t = self.text
        while i < len(t):
            if t[i] in "<>" and t[i + 1:i + 2] == "(":
                i = self.commands(i + 2, ")")
            elif t[i] in " \t\n;&|()<>" or (t[i] == "`" and self.backquoted):
                break
            else:
                i = self.piece(i)
        return i

    def heredocs(self, i, waiting):  # at the line after "<<"
        t = self.text
        for tag, quoted, tabs in waiting:
            while i < len(t):
                end = t.find("\n", i)
                end = len(t) if end < 0 else end
                line = t[i:end]
                if (line.lstrip("\t") if tabs else line) == tag:
                    i = end
                    break
                j = i
                while not quoted and j < end:
                    j = j + 2 if t[j] == "\\" else self.expansion(j) if t[j] in "$`" else j + 1
                i = max(j, end)
                end = t.find("\n", i)
                i = len(t) if end < 0 else end + 1
        return i

    def commands(self, i, closer=""):  # a list of commands up to closer; returns the index after it
        t, outer = self.text, getattr(self, "backquoted", False)
        self.backquoted = closer == "`"
        expect, wrapper, waiting, cases, pattern = True, "", [], 0, False
        while True:
            if i >= len(t):
                if closer:
                    raise SystemExit(f"{self.name}: no {closer} found")
                return i
            c = t[i]
            if pattern:  # a case pattern, or esac
                if c in " \t\n":
                    i += 1
                elif c == "#":
                    i = t.index("\n", i)
                elif re.match(r"esac\b", t[i:i + 5]):
                    pattern, cases, i, expect = False, cases - 1, i + 4, False
                else:
                    i += c == "("
                    while t[i] != ")":
                        i = self.piece(i)
                    pattern, i, expect, wrapper = False, i + 1, True, ""
                continue
            if closer and c == closer:
                self.backquoted = outer
                return i + 1
            if c in " \t":
                i += 1
            elif c == "\\" and t[i + 1:i + 2] == "\n":
                i += 2
            elif c == "\n":
                i, expect, wrapper = i + 1, True, ""
                if waiting:
                    i, waiting = self.heredocs(i, waiting), []
            elif c == "#":
                i = t.find("\n", i)
                i = len(t) if i < 0 else i
            elif t.startswith(";;", i) or t.startswith(";&", i):
                i = i + (3 if t.startswith(";;&", i) else 2)
                pattern = cases > 0
            elif c in "<>" and t[i + 1:i + 2] != "(" or t.startswith("&>", i):
                operator = re.match(r"&>>?|<<<|<<-?|<>|>>|[<>]&|>\||[<>]", t[i:i + 3]).group()
                i += len(operator)
                while t[i] in " \t":
                    i += 1
                end = self.word(i)
                if operator in ("<<", "<<-"):
                    raw = t[i:end]
                    waiting.append((re.sub(r"[\"'\\]", "", raw), raw != re.sub(r"[\"'\\]", "", raw), operator == "<<-"))
                i = end
            elif t.startswith("((", i) and expect:
                i, expect = self.arithmetic(i + 2), False
            elif c in ";&|(":
                i, expect, wrapper = i + 1, True, ""
            elif c == ")":  # the end of a subshell
                i, expect = i + 1, False
            else:
                start = i
                i = self.word(i)
                word = t[start:i]
                if t[i:i + 1] in ("<", ">") and (word.isdigit() or re.fullmatch(r"\{\w+\}", word)):
                    continue
                if ASSIGNMENT.match(word):  # after local and the like too
                    if t[i:i + 1] == "(" and word.endswith("="):  # an array: its words are no commands
                        i += 1
                        while t[i] != ")":
                            if t[i] == "#":
                                i = t.index("\n", i)
                            else:
                                i = self.piece(i)
                        i += 1
                    continue
                if not expect:
                    continue
                if wrapper:
                    if word.startswith("-") or re.fullmatch(r"[0-9.]+[smhd]?|[A-Z]+", word):
                        # command -v NAME asks, it does not call; a duration or a signal is no command.
                        expect = not (wrapper == "command" and word in ("-v", "-V"))
                        continue
                    self.note(word, start)
                    expect = word in WRAPPERS
                    wrapper = word if expect else ""
                elif word in KEYWORDS:
                    continue
                elif re.match(r"[ \t]*\(\)", t[i:]):
                    functions.add(word)
                    i = t.index(")", i) + 1
                elif word == "function":
                    name = re.match(r"\s*(\S+?)(\s*\(\))?\s", t[i:])
                    functions.add(name.group(1))
                    i += name.end()
                elif word in ("for", "select"):
                    header = re.match(r"[ \t]*\(\(", t[i:])
                    if header:
                        i = self.arithmetic(i + header.end())
                    expect = False
                elif word == "case":
                    while not re.match(r"\s+in\b", t[i:]):
                        i = self.piece(i)
                    i += re.match(r"\s+in\b", t[i:]).end()
                    cases, pattern = cases + 1, True
                elif word == "[[":
                    while not re.match(r"\s\]\]", t[i:]):
                        i = self.piece(i)
                    i, expect = i + 3, False
                elif word in WRAPPERS:
                    self.note(word, start)
                    wrapper = word
                else:
                    self.note(word, start)
                    expect = False


for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as file:
        Script(file.read(), os.path.basename(path)).commands(0)
for word, place in found:
    if word not in functions:
        print(word, place)
PYTHON
}

# The reading itself, against a script that calls each command one way.
SAMPLE=$(mktemp "${TMPDIR:-/tmp}/check-image-commands.XXXXXX")
trap 'rm -f -- "$SAMPLE"' EXIT
cat >"$SAMPLE" <<'SAMPLE'
#!/bin/bash
# no1 | no2
own() { c1 "no3 $(c2 'no4 | no5')" | c3; }
own; A=no6 c4 && ! c5 >"$no7" 2>&1 || { c6; }
if c7; then c8; elif [[ $no8 == no9 && -n $(c9) ]]; then c10; fi
case $(c11) in # no10
  no11 | "no12") c12 ;;
  no13) ;;
esac
for no14 in no15 $(c13); do c14; done
B=(no16 "$(c15)" no17) C=${D:-$(c16)}
local E=(-s no30) F+=(no31)
c17 <<EOF
no18 $(c18) no19
EOF
c19 <<'EOF' | c20
no20 $(no21)
EOF
command c21; exec c22 no22; command -v no23; D=1 env E=2 c23; c24 | xargs -n 1 c25
((no24 = 1 + $(c26))); while IFS= read -r x; do :; done < <(c27); "$no25" no26
(c28; c29) <<<"no27" &
c30 'no28
no29' `c31`
timeout -k 5 10s c32; nice -n 15 nohup "c33" no32; 'c34' no33; \c35
SAMPLE
got=$(commands "$SAMPLE" | cut -d' ' -f1 | grep -E '^(c|no)[0-9]+$' | sort -u | sort -V | tr '\n' ' ')
wanted=$(seq -s ' ' -f 'c%g' 1 35)
[[ ${got% } == "${wanted% }" ]] || { printf 'check-image-commands: the reading is wrong: %s\n' "$got" >&2; exit 1; }

if [[ ${1:-} == --list ]]; then
  commands "$CONFIG_DIR"/*.sh
  exit 0
fi
IMAGE=${KEYCLOAK_TEST_IMAGE:?set KEYCLOAK_TEST_IMAGE to the already-built image}
calls=$(commands "$CONFIG_DIR"/*.sh)
missing=$(cut -d' ' -f1 <<<"$calls" | sort -u | docker run --rm -i --network none --entrypoint /bin/bash "$IMAGE" -c \
  'while IFS= read -r name; do type -t -- "$name" >/dev/null || printf "%s\n" "$name"; done; echo asked')
# The last line proves the image answered to the end.
[[ $missing == *asked ]] || { printf 'check-image-commands: the image %s did not answer\n' "$IMAGE" >&2; exit 1; }
missing=${missing%asked}
if [[ -n $missing ]]; then
  while IFS= read -r name; do
    [[ -z $name ]] || printf 'check-image-commands: the image has no %s: %s\n' "$name" \
      "$(grep -F -- "$name " <<<"$calls" | sed -n "s/^${name//\//\\/} //p" | paste -sd' ' -)" >&2
  done <<<"$missing"
  exit 1
fi
printf 'The image has every command the config scripts call (%s).\n' "$(cut -d' ' -f1 <<<"$calls" | sort -u | grep -c .)"
