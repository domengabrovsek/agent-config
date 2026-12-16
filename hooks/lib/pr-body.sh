#!/bin/bash
# Shared PR body extraction for the `gh pr` hooks.
#
# Several hooks read fields out of one command string: the prose gate lints the
# body wording, the body gate checks it against rules/git-conventions.md, the
# test gate reads the title, and the reply gate reads the `gh api` body field.
# The parse lives here once so every hook reads the same command the same way.
#
# Handles the three shapes gh accepts: `--body-file <path>`, a `--body`
# heredoc, and a quoted `--body` / `-b` value. A command with no body prints
# nothing, which every caller already treats as "nothing to check".
#
# pr_fields runs every parse in one python call and leaves the results in five
# shell variables. The older per-field functions remain as wrappers, so a
# caller that only needs one field still pays one interpreter start, not one
# per field.

# pr_fields <command> [strict]
#
# Sets, for one command:
#   PR_FILES     --body-file / -F paths, one per line
#   PR_BODY      the body text the command sends
#   PR_SCOPE     only the gh pr / gh issue call segments
#   PR_TITLE     the --title / -t value
#   PR_API_BODY  the body= field of a `gh api` call
#
# The python reader returns all five in one process, separated by \x1f, so a
# hook that needs three fields starts python once.
_PR_FIELDS_PY='
import glob, os, re, shlex, sys

cmd = sys.stdin.read()
strict = os.environ.get("STRICT") == "strict"


# heredoc(cmd, start) returns the body of the first heredoc opened at or after
# start, or None. The body ends at its delimiter, not at the end of the
# command, so a later flag on the same line never gets read as prose.
def heredoc(cmd, start):
    m = re.compile(r"<<-?[\x27\"]?(\w+)[\x27\"]?").search(cmd, start)
    if not m:
        return None
    after = cmd[m.end():]
    nl = after.find("\n")
    if nl == -1:
        return None
    out = []
    for line in after[nl + 1:].split("\n"):
        if line.strip() == m.group(1):
            break
        out.append(line)
    return "\n".join(out)


# A "$f" path resolves through `f=<path>` or `for f in <paths>; do` earlier in
# the same command, so a loop posting several bodies lists each file. A glob
# resolves to nothing, because the hook would expand it before the command
# runs. With strict, a file the command also names elsewhere resolves to
# nothing too, since the command may write it after the hook reads it.
def body_files(cmd):
    m = re.search(r"(?:^|\s)(?:--body-file|-F)[=\s]+[\x27\"]?([^\x27\"\s]+)", cmd)
    if not m:
        return ""
    path = m.group(1)
    rest = cmd[:m.start(1)] + cmd[m.end(1):]

    def literal(word):
        if strict and word in rest:
            return None
        word = os.path.expanduser(os.path.expandvars(word))
        if re.search(r"[$`]", word) or glob.has_magic(word):
            return None
        return [word]

    v = re.fullmatch(r"\$\{?(\w+)\}?", path)
    words = [path]
    if v:
        before = cmd[:m.start()]
        name = re.escape(v.group(1))
        sources = list(re.finditer(r"\bfor\s+%s\s+in\s+([^;\n]*?)\s*[;\n]\s*do\b" % name, before))
        sources += re.finditer(r"(?:^|[\s;&|(])%s=(\x22[^\x22]*\x22|\x27[^\x27]*\x27|[^\s;&|]+)" % name, before)
        last = max(sources, key=lambda s: s.start(), default=None)
        if last:
            try:
                words = shlex.split(last.group(1))
            except ValueError:
                pass
            else:
                rest = cmd[:last.start(1)] + cmd[last.end(1):]
    paths = []
    for word in words:
        found = literal(word)
        if found is None:
            return ""
        paths += found
    return "\n".join(paths)


def body_text(cmd):
    m = re.search(r"--body[=\s]+(?=<<)", cmd)
    if m:
        body = heredoc(cmd, m.end())
        if body is not None:
            return body
    # The backreference keeps a quote of the other kind inside the body from
    # ending the match early.
    vals = [m.group(2) for m in
            re.finditer(r"(?:-b|--body)[=\s]+([\x27\"])(.*?)\1", cmd, re.S)]
    return "\n".join(vals)


def command_segment(cmd):
    # A backslash before a newline continues the line, so it never separates
    # commands.
    c = cmd.replace("\\\n", " ")
    ops = set(";&|()\n")
    try:
        lex = shlex.shlex(c, posix=True, punctuation_chars="".join(ops))
        lex.whitespace = " \t\r"
        lex.whitespace_split = True
        lex.commenters = ""
        tokens = list(lex)
    except ValueError:
        return c
    segments, current = [], []
    for tok in tokens + [";"]:
        if tok and set(tok) <= ops:
            if any(current[i:i + 3] in (["gh", k, s] for k in ("pr", "issue") for s in ("create", "edit"))
                   for i in range(len(current))):
                segments.append(" ".join(current))
            current = []
        else:
            current.append(tok)
    return "\n".join(segments) if segments else c


def title(cmd):
    # A quoted body can mention -t, so drop body values before looking for one.
    c = re.sub(r"(?:^|\s)(?:-b|--body)[=\s]+([\x27\"])(.*?)\1", " ", cmd, flags=re.S)
    m = re.search(r"(?:^|\s)(?:-t|--title)[=\s]+([\x27\"])(.*?)\1", c, re.S)
    if m:
        quote, t = m.group(1), m.group(2)
    else:
        m = re.search(r"(?:^|\s)(?:-t|--title)[=\s]+([^\s\x27\"]+)", c)
        quote, t = "", m.group(1) if m else ""
    if quote != "\x27" and re.search(r"[$`]", t):
        t = ""
    return t


def api_body(cmd):
    m = re.search(r"(?:^|\s)(-f|-F|--field|--raw-field)[=\s]+"
                  r"(?:([\x27\"])body=(.*?)\2|body=(?:([\x27\"])(.*?)\4|(\S+)))", cmd, re.S)
    if not m:
        return ""
    if m.group(2):
        val = m.group(3)
    elif m.group(4):
        val = m.group(5)
    else:
        val = m.group(6)
    if m.group(1) in ("-F", "--field") and val.startswith("@"):
        # "@-" reads the heredoc in the command, so it resolves here. Any
        # other "@path" stays a path: only extract_api_body opens files, so a
        # create or edit hook never touches a file the command names.
        if val == "@-":
            val = heredoc(cmd, m.end()) or ""
    return val


# One NUL after each field. A body holding a control byte cannot shift the
# fields, because a bash variable cannot hold NUL.
for field in (body_files(cmd), body_text(cmd), command_segment(cmd), title(cmd), api_body(cmd)):
    sys.stdout.write(field + "\0")
'

pr_fields() {
  local command="$1" f all=1 nl=$'\n'
  {
    IFS= read -r -d '' PR_FILES
    IFS= read -r -d '' PR_BODY
    IFS= read -r -d '' PR_SCOPE
    IFS= read -r -d '' PR_TITLE
    IFS= read -r -d '' PR_API_BODY
  } < <(printf '%s' "$command" | STRICT="${2:-}" python3 -c "$_PR_FIELDS_PY" 2>/dev/null)
  PR_FILES=${PR_FILES:-}
  if [ -n "$PR_FILES" ]; then
    while IFS= read -r f; do [ -f "$f" ] || all=0; done <<< "$PR_FILES"
    if [ "$all" -eq 1 ]; then
      PR_BODY=$(while IFS= read -r f; do cat -- "$f"; echo; done <<< "$PR_FILES")
    fi
  fi
  # command substitution used to strip trailing newlines off each field, so
  # every reader below still sees the text the same way.
  PR_BODY=${PR_BODY:-}
  PR_SCOPE=${PR_SCOPE:-}
  PR_TITLE=${PR_TITLE:-}
  PR_API_BODY=${PR_API_BODY:-}
  while [ "${PR_FILES%$nl}" != "$PR_FILES" ]; do PR_FILES=${PR_FILES%$nl}; done
  while [ "${PR_BODY%$nl}" != "$PR_BODY" ]; do PR_BODY=${PR_BODY%$nl}; done
  while [ "${PR_SCOPE%$nl}" != "$PR_SCOPE" ]; do PR_SCOPE=${PR_SCOPE%$nl}; done
  while [ "${PR_TITLE%$nl}" != "$PR_TITLE" ]; do PR_TITLE=${PR_TITLE%$nl}; done
  while [ "${PR_API_BODY%$nl}" != "$PR_API_BODY" ]; do PR_API_BODY=${PR_API_BODY%$nl}; done
}

# The per-field wrappers each cost one python start, through pr_fields.
# pr_body_files <command> [strict]
pr_body_files() {
  pr_fields "$1" "${2:-}"
  [ -z "$PR_FILES" ] || printf '%s\n' "$PR_FILES"
}

# pr_command_segment <command>
pr_command_segment() {
  pr_fields "$1"
  printf '%s\n' "$PR_SCOPE"
}

# extract_pr_body <command>
extract_pr_body() {
  pr_fields "$1"
  [ -z "$PR_BODY" ] || printf '%s\n' "$PR_BODY"
}

# extract_api_body <command>
# Reads the @path a -F body=@path names. Only this function opens that file,
# and only when it is a regular file: a fifo or device would block the hook.
extract_api_body() {
  pr_fields "$1"
  case "$PR_API_BODY" in
    @*)
      local body_file=${PR_API_BODY#@}
      [ -f "$body_file" ] || return 0
      cat -- "$body_file"
      ;;
    *) [ -z "$PR_API_BODY" ] || printf '%s\n' "$PR_API_BODY" ;;
  esac
}

# extract_pr_title <command>
extract_pr_title() {
  pr_fields "$1"
  printf '%s\n' "$PR_TITLE"
}
