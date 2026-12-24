#!/usr/bin/env bash
#
# Fail when a shell script holds a `case` inside `$( )` whose patterns are not
# written with a leading parenthesis.
#
# bash 3.2, the /bin/bash of every stock macOS, reads the `)` that ends the first
# case pattern as the end of the command substitution and stops with
#   syntax error near unexpected token `newline'
# bash 4 and later parse it. A runner whose PATH starts with a newer bash never
# sees it, which is how the idiom `$(_d=...; case "$_d" in */*) ...; esac; ...)`
# reached ten scripts before a test that runs /bin/bash found it. Writing the
# pattern as `(*/*)` is read the same everywhere.
#
# Scope: one line, `$(` ... `case ... in <pattern>` with the pattern not starting
# with `(`. Multi-line substitutions are not looked at.
set -euo pipefail
ROOT="${1:-.}"
hits="$(grep -rnE --include='*.sh' --include='*.bash' '\$\([^)]*\bcase [^)]* in +[^( ]' "$ROOT/scripts" "$ROOT/install.sh" 2>/dev/null || true)"
if [ -n "$hits" ]; then
  echo "check-bash32-case-in-substitution: a case inside \$( ) with an unparenthesised pattern; bash 3.2 cannot parse it:" >&2
  printf '%s\n' "$hits" | cut -c1-200 >&2
  echo "write the pattern as (pattern) instead of pattern)" >&2
  exit 1
fi
echo "check-bash32-case-in-substitution: none."
