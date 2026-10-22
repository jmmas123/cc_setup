#!/bin/bash
# PreToolUse safety guard — blocks dangerous Bash patterns
# Exit 0 = allow, Exit 2 = block with message
# Reads the command from stdin (JSON with tool_input.command)

INPUT=$(cat)

# Extract the command. jq decodes the JSON escapes, which matters: without it
# an embedded newline arrives as the two characters \ and n, so the whole
# command is one line and the heredoc scoping below cannot see its structure.
# Falls back to the old grep/sed extraction when jq is unavailable.
if command -v jq >/dev/null 2>&1; then
  COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)
else
  COMMAND=$(printf '%s' "$INPUT" | grep -o '"command"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/"command"[[:space:]]*:[[:space:]]*"//' | sed 's/"$//')
fi

# If we couldn't extract a command, allow (don't block non-Bash tools)
[ -z "$COMMAND" ] && exit 0

# --- Scope: one exact documentation-write shape is data, not a command ---
# The checks below grep the whole command string, so without this they also
# read the *contents* of a document the command happens to be writing: a note
# or runbook naming a destructive command in order to warn about it gets
# blocked, and a file cannot document the hazard it guards against.
#
# Exactly one shape is exempt, and only as the WHOLE command:
#
#     cat > <literal path> <<'DELIM'      # or >>, or `cat <<'DELIM' > path`,
#     ...body...                          # or `tee [-a] <literal path>`
#     DELIM
#
# Every clause is load-bearing, and each is a counterexample a review of the
# matching kika hook (KIK-454) found in a looser first attempt:
#
#   * The delimiter must be QUOTED. Bash expands an unquoted heredoc body, so
#     `cat > f <<EOF` containing $(git push --force origin main) really does
#     run that command — redirecting cat to a file does not make a body inert.
#   * The destination must be a literal path, so a process substitution
#     (`cat > >(psql)`) cannot stand in for a file.
#   * cat/tee must be in command position and the line must END at the heredoc
#     operator: `tee f <<'EOF' | psql` writes the file *and* feeds psql, and
#     `psql cat >log <<'SQL'` merely contains the word cat.
#   * The closing delimiter must be present, be the first one, and be the last
#     line — otherwise a shell comment, a quoted argument or a here-string that
#     only looks like a header swallows the commands that follow it.
#
# Anything else is scanned verbatim. This is a whitelist of the one shape used
# to write a note, not a shell parser.
strip_documentation_body() {
  local command="$1"
  local sq tab dest quoted_delim form token line delim dash
  local -a lines
  local count=0 n last i terminator=-1

  sq=$(printf "'")
  tab=$(printf '\t')

  # Bash splits words only on space/tab, so a CR/VT/FF would make bash's
  # delimiter differ from the one matched here. Never exempt such a command.
  case "$command" in
    *[$'\r\v\f']*)
      printf '%s' "$command"
      return 0
      ;;
  esac

  while IFS= read -r line; do
    lines[count]="$line"
    count=$((count + 1))
  done <<<"$command"

  n=$count
  last=$((n - 1))
  # A command ending in a newline yields one trailing empty line.
  if [ "$last" -ge 1 ] && [ -z "${lines[$last]}" ]; then
    last=$((last - 1))
  fi
  # A header and a closing delimiter, at the very least.
  if [ "$last" -lt 1 ]; then
    printf '%s' "$command"
    return 0
  fi

  dest="([A-Za-z0-9_.,%+:@/~-]+|\"[A-Za-z0-9_.,%+:@/~ -]+\"|${sq}[A-Za-z0-9_.,%+:@/~ -]+${sq})"
  quoted_delim="<<-?(\"[A-Za-z_][A-Za-z0-9_]*\"|${sq}[A-Za-z_][A-Za-z0-9_]*${sq})"
  form="^[ ${tab}]*(cat[ ${tab}]+>>?[ ${tab}]*${dest}[ ${tab}]+${quoted_delim}"
  form="${form}|cat[ ${tab}]+${quoted_delim}[ ${tab}]+>>?[ ${tab}]*${dest}"
  form="${form}|tee[ ${tab}]+(-a[ ${tab}]+)?${dest}[ ${tab}]+${quoted_delim})[ ${tab}]*\$"
  token="<<(-?)[\"${sq}]([A-Za-z_][A-Za-z0-9_]*)"

  if ! [[ ${lines[0]} =~ $form ]] || ! [[ ${lines[0]} =~ $token ]]; then
    printf '%s' "$command"
    return 0
  fi
  dash=${BASH_REMATCH[1]}
  delim=${BASH_REMATCH[2]}

  i=1
  while [ "$i" -le "$last" ]; do
    line=${lines[$i]}
    # `<<-` strips leading tabs from the terminator, and only tabs.
    if [ -n "$dash" ]; then
      while [ "${line#"$tab"}" != "$line" ]; do line=${line#"$tab"}; done
    fi
    if [ "$line" = "$delim" ]; then
      terminator=$i
      break
    fi
    i=$((i + 1))
  done
  if [ "$terminator" -ne "$last" ]; then
    printf '%s' "$command"
    return 0
  fi

  printf '%s\n%s\n' "${lines[0]}" "${lines[$last]}"
}

# Fail closed: anything unexpected falls back to scanning the raw command.
SCAN=$(strip_documentation_body "$COMMAND") || SCAN="$COMMAND"
[ -z "$SCAN" ] && SCAN="$COMMAND"

# --- Catastrophic deletion ---
# shellcheck disable=SC2016  # $HOME is a literal regex pattern here, not an expansion
if printf '%s' "$SCAN" | grep -qE 'rm\s+(-[a-zA-Z]*f[a-zA-Z]*\s+)?(-[a-zA-Z]*r[a-zA-Z]*\s+)?(\/|~|\$HOME)\s*$'; then
  echo "BLOCKED: Catastrophic deletion detected (rm -rf / or ~). This would destroy your filesystem." >&2
  exit 2
fi
# shellcheck disable=SC2016  # $HOME is a literal regex pattern here, not an expansion
if printf '%s' "$SCAN" | grep -qE 'rm\s+-rf\s+(\/|~|\$HOME)\s*$'; then
  echo "BLOCKED: Catastrophic deletion detected (rm -rf / or ~)." >&2
  exit 2
fi

# --- Force push to main/master ---
if printf '%s' "$SCAN" | grep -qE 'git\s+push\s+.*--force.*\s+(main|master)'; then
  echo "BLOCKED: Force push to main/master. Use a feature branch or --force-with-lease." >&2
  exit 2
fi
if printf '%s' "$SCAN" | grep -qE 'git\s+push\s+.*-f\s+.*\s+(main|master)'; then
  echo "BLOCKED: Force push to main/master." >&2
  exit 2
fi

# --- DROP TABLE / DROP DATABASE without safeguards ---
# Deliberately the broad keyword match (as committed in 56cc747): a quoted
# identifier may start with a digit and SQL comments may sit between the
# tokens, so requiring an identifier after the keyword misses real statements.
# The cost is that an inline mention in prose also blocks — write that through
# the documentation heredoc above, or reword.
if printf '%s' "$SCAN" | grep -qiE '(DROP\s+TABLE|DROP\s+DATABASE)'; then
  echo "BLOCKED: DROP TABLE/DATABASE detected. Run this manually if intentional." >&2
  exit 2
fi

# Allow everything else
exit 0
