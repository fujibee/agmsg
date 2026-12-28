#!/usr/bin/env bash
# guides-only.sh <changed-files-list>
#
# Prints "true" when the list is non-empty and every line names a guide
# article or one of its images, and "false" for everything else, including an
# empty list, a list that cannot be read and any line that is not clearly one
# of the allowed paths. Exit status is 0 in all of those cases; a caller that
# sees anything other than the word "true" runs everything.
#
# Allowed:
#   site/src/content/guides/en/<name>.md
#   site/src/content/guides/ja/<name>.md
#   site/public/guides/<slug>/<image file>   (png jpg jpeg gif webp avif svg)
#
# The list holds one path per line, with a rename or a copy listed under both
# its old and its new name (git diff --name-only --no-renames), so moving a
# file into these places from anywhere else, or out of them, is not guides-only.
# A deletion is listed under its name like any other change.
set -u

list="${1:-}"
if [ -z "$list" ] || [ ! -f "$list" ] || [ ! -r "$list" ]; then
  echo false
  exit 0
fi

ok=true
seen=0
while IFS= read -r line || [ -n "$line" ]; do
  # A blank line is not a path; a list with one in it is not trusted.
  if [ -z "$line" ]; then ok=false; break; fi
  case "$line" in
    # A quoted name (git quotes odd bytes), a name with a dot-dot part, a
    # leading slash or a backslash: not one of the plain paths below.
    \"*|/*|*\\*|*..*|*//*) ok=false; break ;;
  esac
  case "$line" in
    site/src/content/guides/en/*.md|site/src/content/guides/ja/*.md)
      rest="${line#site/src/content/guides/??/}"
      case "$rest" in */*|.md) ok=false; break ;; esac
      ;;
    site/public/guides/*/*.png|site/public/guides/*/*.jpg|site/public/guides/*/*.jpeg|site/public/guides/*/*.gif|site/public/guides/*/*.webp|site/public/guides/*/*.avif|site/public/guides/*/*.svg)
      rest="${line#site/public/guides/}"
      slug="${rest%%/*}"
      file="${rest#*/}"
      case "$slug" in ''|.*) ok=false; break ;; esac
      case "$file" in ''|*/*) ok=false; break ;; esac
      ;;
    *) ok=false; break ;;
  esac
  seen=$((seen + 1))
done < "$list" || ok=false

if [ "$ok" = true ] && [ "$seen" -gt 0 ]; then
  echo true
else
  echo false
fi
