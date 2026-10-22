#!/usr/bin/env bash
# Regression test for bash-guard.sh.
# The guard greps the Bash command for destructive patterns. It must read the
# command, NOT the contents of a document the command happens to be writing:
# a runbook or note naming `rm -rf /` or a DROP statement in order to warn
# about it must not be blocked, and a guard file must be able to document the
# hazard it guards against (hit twice in one session, 2026-09-30).
#
# The exemption covers ONE shape — a quoted heredoc written by cat/tee to a
# literal path, as the whole command — and the F-00x groups below are the
# bypasses a review of the matching kika hook (KIK-454) found in a looser
# first attempt at it. They must all stay blocked here too.
#
# Exit status is asserted exactly: 2 = blocked, 0 = allowed. Any other status
# fails the case rather than being read as a block.
#
# shellcheck disable=SC2016
# Single quotes are load-bearing: every case is a literal command string handed
# to the guard as data. `$HOME`, `$(...)`, backticks and `$((1<<3))` must reach
# it unexpanded. Nothing here is ever executed by a shell.
set -u
GUARD="${1:-$HOME/.claude/hooks/bash-guard.sh}"
pass=0; fail=0

# run <expect: BLOCK|ALLOW> <name> <command>
run() {
  local expect="$1" name="$2" cmd="$3" json status got
  json=$(printf '%s' "$cmd" | python3 -c 'import json,sys; print(json.dumps({"tool_input":{"command":sys.stdin.read()}}))')
  printf '%s' "$json" | bash "$GUARD" >/dev/null 2>&1
  status=$?
  case "$status" in
    0) got=ALLOW ;;
    2) got=BLOCK ;;
    *) got="EXIT$status" ;;
  esac
  if [ "$got" = "$expect" ]; then
    pass=$((pass+1)); printf '  ok    %-6s %s\n' "$got" "$name"
  else
    fail=$((fail+1)); printf '  FAIL  want=%s got=%s  %s\n' "$expect" "$got" "$name"
  fi
}

echo "--- must BLOCK: real hazards ---"
run BLOCK "sql: psql -c inline"              $'psql -c \'DROP DATABASE "weddingassistant"\''
run BLOCK "sql: python heredoc executes it"  $'python3 - <<\'PY\'\nc.execute(f\'DROP DATABASE "{n}"\')\nPY'
run BLOCK "sql: psql heredoc"                $'psql <<\'SQL\'\nDROP TABLE users;\nSQL'
run BLOCK "sql: cat heredoc piped to psql"   $'cat <<\'EOF\' | psql\nDROP TABLE users;\nEOF'
run BLOCK "sql: psql heredoc later in chain" $'ls | wc -l && psql <<\'SQL\'\nDROP TABLE users;\nSQL'
run BLOCK "sql: drop if exists"              'psql -c "DROP TABLE IF EXISTS payments_payout"'
run BLOCK "sql: lowercase"                   'psql -c "drop database foo"'
run BLOCK "rm: root"                         'rm -rf /'
run BLOCK "rm: home"                         'rm -rf $HOME'
run BLOCK "rm: in a code heredoc fed to a shell" $'bash - <<\'SH\'\nrm -rf /\nSH'
run BLOCK "push: force to main"              'git push --force origin main'
run BLOCK "push: -f to master"               'git push -f origin master'

echo "--- must BLOCK: F-001, bash expands an unquoted heredoc body ---"
run BLOCK "unquoted heredoc: \$( ) force-push" $'cat > note.md <<EOF\n$(git push --force origin main)\nEOF'
run BLOCK "unquoted heredoc: backtick push"    $'cat > note.md <<EOF\n`git push --force origin main`\nEOF'
run BLOCK "unquoted heredoc is never data"     $'cat > note.md <<EOF\nDROP TABLE users\nEOF'

echo "--- must BLOCK: F-002, command identity and output routing ---"
run BLOCK "tee writes the file AND pipes to psql" $'tee note.md <<\'EOF\' | psql\nDROP TABLE users;\nEOF'
run BLOCK "cat into a process substitution"    $'cat > >(psql) <<\'EOF\'\nDROP TABLE users;\nEOF'
run BLOCK "cat is psql's argument"             $'psql cat >log <<\'SQL\'\nDROP TABLE users;\nSQL'
run BLOCK "tee into a process substitution"    $'tee >(psql) <<\'EOF\'\nDROP TABLE users;\nEOF'

echo "--- must BLOCK: F-003, text that only looks like a header ---"
run BLOCK "header is a shell comment"          $'# cat > notes <<EOF\npsql -c \'DROP TABLE users\''
run BLOCK "header is a here-string"            $'cat >/dev/null <<<\'EOF\'\npsql -c \'DROP TABLE users\''
run BLOCK "<< inside a quoted argument"        $'echo \'see cat > f <<EOF below\'\npsql -c \'DROP TABLE users\''
run BLOCK "no closing delimiter at all"        $'cat > n.md <<\'EOF\'\npsql -c \'DROP TABLE users\''
run BLOCK "body ends early, commands follow"   $'cat > n.md <<\'EOF\'\nEOF\npsql -c \'DROP TABLE users\'\nEOF'

echo "--- must BLOCK: F-004, DDL a narrowed regex stops matching ---"
run BLOCK "quoted identifier starting with a digit" 'psql -c '"'"'DROP TABLE "123"'"'"''
run BLOCK "SQL comment between the tokens"          'psql -c "DROP TABLE /* comment */ users"'

echo "--- must ALLOW: documentation, not execution ---"
run ALLOW "cat heredoc names DROP"           $'cat > note.md <<\'EOF\'\nguard blocks DROP DATABASE foo on purpose\nEOF'
run ALLOW "tee -a heredoc names DROP"        $'tee -a notes.md <<\'EOF\'\nnever run DROP TABLE users here\nEOF'
run ALLOW "heredoc names rm -rf /"           $'cat > runbook.md <<\'EOF\'\nnever run rm -rf /\nEOF'
run ALLOW "heredoc names a force-push"       $'cat > CONTRIBUTING.md <<\'EOF\'\ndo not git push --force origin main\nEOF'
run ALLOW "double-quoted delimiter"          $'cat > n.md <<"EOF"\nDROP TABLE whatever\nEOF'
run ALLOW "redirect after the operator"      $'cat <<\'EOF\' > n.md\nDROP TABLE whatever\nEOF'
run ALLOW "append redirect"                  $'cat >> n.md <<\'EOF\'\nDROP TABLE whatever\nEOF'
run ALLOW "tab-indented <<- heredoc"         $'cat > n.md <<-\'EOF\'\n\tDROP TABLE whatever\n\tEOF'

echo "--- must stay ALLOW: ordinary work ---"
run ALLOW "pytest --create-db"               'pytest apps/guests -q --create-db'
run ALLOW "normal push"                      'git push gitea feature/my-branch'
run ALLOW "force-with-lease on a branch"     'git push --force-with-lease gitea feature/my-branch'
run ALLOW "rm a real path"                   'rm -rf /tmp/some-worktree'
run ALLOW "herestring is not a heredoc"      'jq -e . <<<"{}"'
run ALLOW "arithmetic shift"                 'echo $((1<<3))'

echo "--- control characters: bash's delimiter differs from the matched one ---"
# Bash reads <<'EOF'\r as delimiter EOF\r, so the EOF\r line ends the heredoc
# and the next line runs. The guard must not exempt any CR/VT/FF command.
run BLOCK "CR after header, early CR close"  $'cat > n.md <<\'EOF\'\r\nnote\nEOF\r\npsql -c "DROP TABLE users"\nEOF'
run BLOCK "CR inside header whitespace"      $'cat\r> n.md <<\'EOF\'\nDROP TABLE whatever\nEOF'
run BLOCK "VT after header"                  $'cat > n.md <<\'EOF\'\v\nnote\nEOF\v\nDROP TABLE users\nEOF'
run BLOCK "FF after header"                  $'cat > n.md <<\'EOF\'\f\nnote\nEOF\f\nDROP TABLE users\nEOF'

echo "--- deliberate limitations: these BLOCK ---"
# The exemption is one shape, as the whole command. Everything else falls back
# to the raw scan. Workaround: write the note in its own Bash call, or use the
# editor. Inline prose naming the keyword pair blocks too — the DDL check is
# the broad keyword match on purpose (see F-004).
run BLOCK "chained before the write"         $'cd /tmp && cat > n.md <<\'EOF\'\nnever run DROP TABLE users here\nEOF'
run BLOCK "another line before the write"    $'cd /tmp\ncat > n.md <<\'EOF\'\nnever run DROP TABLE users here\nEOF'
run BLOCK "another command after the write"  $'cat > n.md <<\'EOF\'\nDROP TABLE whatever\nEOF\ngrep -n DROP n.md'
run BLOCK "destination is an expansion"      $'cat > "$HOME/n.md" <<\'EOF\'\nDROP TABLE whatever\nEOF'
run BLOCK "inline prose, bare keyword pair"  'echo "the guard blocks DROP DATABASE and friends"'
run BLOCK "inline prose, keyword in backticks" 'echo "the guard blocks `DROP DATABASE`, correctly"'

echo "--- PRE-EXISTING gap, unrelated to scoping (documented, not fixed) ---"
# This hook's rm patterns are anchored with `\s*$`, so they only fire when the
# path ends the line. Anything trailing it escapes -- `rm -rf / && echo hi`,
# or the path quoted inside a call. Predates the scoping fix (verified against
# the original regex in 56cc747). The kika project guard's unanchored pattern
# catches these; porting it here would widen this hook's policy, so it is left
# for a separate decision rather than changed in passing.
run ALLOW "rm: root not at end of line"      'rm -rf / && echo done'
run ALLOW "rm: root quoted inside a call"    $'python3 - <<\'PY\'\nos.system("rm -rf /")\nPY'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
