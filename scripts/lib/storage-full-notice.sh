#!/usr/bin/env bash
# storage-full-notice.sh -- read the sync engine's own over_capacity refusal
# record so send.sh, inbox.sh and remote.sh's `status` can all say the same
# thing about a full account, from one place.
#
#   storage_full_detail <team> [connection_root]  the server's own sentence,
#                                                   or "" when the record is
#                                                   absent, stale, or does not
#                                                   name over_capacity
#   storage_full_present <team> [connection_root]  0 (true) / 1 (false), with
#                                                    no output -- for a caller
#                                                    that only needs the fact
#
# Process launches: ZERO when no record is on file, which is the ordinary
# case for every send/inbox call on an account that is not full -- a caller
# tests the record's path itself with a bare `[ -f ]` and never even SOURCES
# this file (nothing here runs, not even this comment's own cost) unless that
# finds one. The record is a flat, single-line JSON object written by
# remote-sync.mjs's recordRefusal (JSON.stringify of a plain object -- no
# nested objects in the fields read here), read the same way down-notice.sh
# reads its own records: `$(<file)` plus a character scan, not a JSON tool.
#
# With a record present: one sqlite3 call for the team's current binding
# (_storage_full_binding_current, shared by storage_full_detail_from and
# storage_full_is_cloud_from reading the SAME validated record, so a caller
# wanting both still pays for only one), one sha256 digest of the current
# endpoint (agmsg_sha256, itself two runs of the underlying tool -- see
# lib/hash.sh), and a `uname`/`date` call each for the freshness check. None
# of this runs when the account is not full.
#
# connection_root defaults to $AGMSG_SYNC_CONNECTION_DIR, matching
# remote.sh's own CONNECTION_ROOT, so this never drifts from the path the
# engine itself wrote to.

[ -n "${_AGMSG_STORAGE_FULL_NOTICE_SH:-}" ] && return 0
_AGMSG_STORAGE_FULL_NOTICE_SH=1

_storage_full_within_5m() {
  local at="${1:-}" at_epoch now_epoch
  [ -n "$at" ] || return 1
  case "$(uname -s 2>/dev/null)" in
    Darwin) at_epoch="$(TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%S' "${at:0:19}" +%s 2>/dev/null)" ;;
    *) at_epoch="$(date -u -d "$at" +%s 2>/dev/null)" ;;
  esac
  [ -n "$at_epoch" ] || return 1
  now_epoch="$(date -u +%s 2>/dev/null)" || return 1
  # A future `at` (clock skew, or a record this reader cannot trust the
  # clock behind) is not "fresh" either: age must be non-negative as well as
  # within the window, or a record that will never age past 300 would stay
  # "current" forever.
  local age=$((now_epoch - at_epoch))
  [ "$age" -ge 0 ] && [ "$age" -le 300 ]
}

# Parameter expansion only -- no $( ), no external dirname. This file is
# itself sourced lazily (only after a caller's own bare [ -f <record> ]
# finds one), so this line only ever runs on the record-present path; it
# still costs nothing extra there on principle, since a subshell here would
# undercut the exact claim this whole file exists to make.
_AGMSG_STORAGE_FULL_LIB_DIR="${BASH_SOURCE[0]%/*}"
source "$_AGMSG_STORAGE_FULL_LIB_DIR/sqlpath.sh"
source "$_AGMSG_STORAGE_FULL_LIB_DIR/sqlite-crlf.sh"
source "$_AGMSG_STORAGE_FULL_LIB_DIR/hash.sh"

# <json> <field> -> the field's decoded string value, or nothing if absent.
# Copied from down-notice.sh's _down_notice_field (same JSON shape, same
# escaping convention): only `\\` and `\"` are unescaped; `\n`/`\t`/`\u00XX`
# are left as literal text, which is fine for a sentence meant for display.
_storage_full_field() {
  local json="$1" dq='"' bs='\' rest i ch out="" escaped=0
  rest="${json#*\""$2"\":\"}"
  [ "$rest" != "$json" ] || return 1
  for ((i = 0; i < ${#rest}; i++)); do
    ch="${rest:i:1}"
    if [ "$escaped" = 1 ]; then
      case "$ch" in
        "$bs") out="$out$bs" ;;
        "$dq") out="$out$dq" ;;
        *) out="$out$bs$ch" ;;
      esac
      escaped=0
      continue
    fi
    case "$ch" in
      "$bs") escaped=1 ;;
      "$dq") break ;;
      *) out="$out$ch" ;;
    esac
  done
  printf '%s' "$out"
}

# A bare numeric field (status), read the same way but stopping at the
# closing `,` or `}` instead of a quote -- status/code/detail/at are never
# nested, so this is exact for this one record shape.
_storage_full_numeric_field() {
  local json="$1" rest ch out="" i
  rest="${json#*\""$2"\":}"
  [ "$rest" != "$json" ] || return 1
  for ((i = 0; i < ${#rest}; i++)); do
    ch="${rest:i:1}"
    case "$ch" in
      [0-9]) out="$out$ch" ;;
      *) break ;;
    esac
  done
  printf '%s' "$out"
}

# The refusal record's engine-running counterpart in status ("must not
# outlive the fault") needs a live process match this cheap read cannot
# afford -- two more ps calls on every call, when the whole point is zero.
# What costs nothing is the same currency check `status` already uses: a
# refusal older than the last successful cycle is stale even though the file
# remains, because a cycle that succeeded after it either pushed the queued
# messages through (the ordinary case) or recorded ITS OWN, newer refusal
# (which this reads instead, since it is the live file's current content).
# The validated record itself (one sqlite3 call, only while a record is
# present at all), for a caller that wants BOTH the detail and the cloud
# check without re-validating -- and so without a second sqlite3 call. Pass
# the printed string to storage_full_detail_from / storage_full_is_cloud_from.
storage_full_record() {
  _storage_full_current_json "$@"
}

storage_full_detail() {
  local json
  json="$(storage_full_record "$@")" || return 1
  storage_full_detail_from "$json"
}

# Pure extraction over an already-validated record (storage_full_record's
# output) -- no file read, no sqlite3, no subshell cost beyond the one the
# caller already paid to capture $json.
storage_full_detail_from() {
  # Print whatever the field decoded to, even "" -- a present-but-empty
  # detail is still over_capacity and current, and the caller tells "no
  # sentence" from "" apart from "not full at all" by THIS function's own
  # return code, not by the printed text.
  _storage_full_field "$1" detail || true
  return 0
}

storage_full_present() {
  storage_full_detail "$@" >/dev/null
}

# The record's path formula, restated here as a comment rather than a
# function: $root/run/remote-sync.$team.refusal.json. A caller wanting the
# ordinary (file-absent) case to cost 0 subshells -- not just 0 external
# processes -- builds that path itself as a plain variable assignment and
# tests it with a bare [ -f ... ] BEFORE calling storage_full_detail /
# storage_full_is_cloud at all; calling a function through $( ) to get the
# path would itself be the subshell this exists to avoid.

# The one function that validates a record before anyone reads it: currency
# against the last successful cycle (file read and character scan, no
# process), freshness within 5 minutes (_storage_full_within_5m, a uname and
# a date call), and whose binding it names (_storage_full_binding_current,
# the one sqlite3 call this whole lib ever spends) -- all three only while a
# record is present at all. storage_full_record is the public name for this.
_storage_full_current_json() {
  local team="${1:?Usage: _storage_full_current_json <team> [connection_root]}" \
    root="${2:-${AGMSG_SYNC_CONNECTION_DIR:-}}" file stamp json code status \
    refused_at last_cycle
  [ -n "$root" ] || return 1
  file="$root/run/remote-sync.$team.refusal.json"
  [ -f "$file" ] || return 1
  { json="$(<"$file")"; } 2>/dev/null || return 1
  [ -n "$json" ] || return 1
  status="$(_storage_full_numeric_field "$json" status)" || status=""
  code="$(_storage_full_field "$json" code)" || code=""
  [ "$status" = "413" ] && [ "$code" = "over_capacity" ] || return 1
  refused_at="$(_storage_full_field "$json" at)" || refused_at=""
  [ -n "$refused_at" ] || return 1
  stamp="$root/run/remote-sync.$team.cycles.json"
  if [ -f "$stamp" ]; then
    local stamp_json
    { stamp_json="$(<"$stamp")"; } 2>/dev/null || stamp_json=""
    if [ -n "$stamp_json" ]; then
      last_cycle="$(_storage_full_field "$stamp_json" last_success_at)" || last_cycle=""
      if [ -n "$last_cycle" ] && [[ "$last_cycle" > "$refused_at" ]]; then
        return 1
      fi
    fi
  fi
  # A stopped engine's record must not go on being shown either, and send/
  # inbox have no cheap way to check engine liveness the way `status` does
  # (that needs a live-process match, a cost this whole lib exists to avoid).
  # What is cheap: a live engine rewrites this record on every refused round,
  # so its `at` stays within one ordinary gap between rounds -- 60s at the
  # worst backoff (MAX_BACKOFF_MS in remote-sync.mjs's runLoop). 5 minutes is
  # comfortably longer than that, so a record older than 5 minutes means the
  # engine stopped writing it, not that it is merely between rounds.
  if ! _storage_full_within_5m "$refused_at"; then
    return 1
  fi
  # Whose it is: a rebind, a team moved to another server, or two teams
  # sharing a host, must all show nothing -- the record naming no current
  # binding is exactly the same "stale" as an outdated timestamp, just not
  # caught by the clock. One sqlite read of the team's OWN config, plus
  # agmsg_sha256 of its current endpoint (itself two runs of the underlying
  # tool -- see lib/hash.sh) to compare against the record's own digest
  # without ever storing or printing the endpoint text. All of it only
  # while a record is present at all.
  _storage_full_binding_current "$team" "$root" "$json" || return 1
  printf '%s' "$json"
  return 0
}

# Does this record's team_id/remote_team_id/server_instance_id match the
# team's CURRENT remote_binding in teams/<team>/config.json? A record with no
# identity fields at all (written before this check existed) is treated as
# unmatched, not as a pass -- an old record naming nobody current is exactly
# what this guards against.
_storage_full_binding_current() {
  local team="$1" root="$2" json="$3" cfg="$root/teams/$team/config.json" \
    rec_team rec_remote rec_server rec_endpoint_sha256 \
    cur_remote cur_server cur_disconnected cur_endpoint cur_endpoint_sha256
  [ -f "$cfg" ] || return 1
  rec_team="$(_storage_full_field "$json" team_id)" || rec_team=""
  rec_remote="$(_storage_full_field "$json" remote_team_id)" || rec_remote=""
  rec_server="$(_storage_full_field "$json" server_instance_id)" || rec_server=""
  rec_endpoint_sha256="$(_storage_full_field "$json" endpoint_sha256)" || rec_endpoint_sha256=""
  [ -n "$rec_team" ] && [ -n "$rec_remote" ] && [ -n "$rec_server" ] && [ -n "$rec_endpoint_sha256" ] || return 1
  [ "$rec_team" = "$team" ] || return 1
  local cur
  cur="$(agmsg_sqlite_mem "WITH c AS (SELECT readfile('$(agmsg_sql_readfile_path "$cfg")') AS doc)
    SELECT json_extract(doc, '\$.remote_binding.remote_team_id') || char(10) ||
           json_extract(doc, '\$.remote_binding.server_instance_id') || char(10) ||
           coalesce(json_extract(doc, '\$.remote_binding.disconnected_at'), '') || char(10) ||
           coalesce(json_extract(doc, '\$.remote_binding.endpoint'), '') FROM c;" 2>/dev/null)"
  cur_remote="$(printf '%s' "$cur" | sed -n '1p')"
  cur_server="$(printf '%s' "$cur" | sed -n '2p')"
  cur_disconnected="$(printf '%s' "$cur" | sed -n '3p')"
  cur_endpoint="$(printf '%s' "$cur" | sed -n '4p')"
  [ -z "$cur_disconnected" ] || return 1
  [ -n "$cur_endpoint" ] || return 1
  cur_endpoint_sha256="$(printf '%s' "$cur_endpoint" | agmsg_sha256 2>/dev/null)" || return 1
  [ "$cur_remote" = "$rec_remote" ] && [ "$cur_server" = "$rec_server" ] \
    && [ "$cur_endpoint_sha256" = "$rec_endpoint_sha256" ]
}

# Same host check remote.sh's own _remote_is_agmsg_cloud makes for the
# current endpoint (the agmsg.cloud suffix match; its credentials-file
# fallback for a self-hosted mirror is not repeated here -- that is a second
# process this lib does not spend, and the suffix match is what decides the
# ordinary case). Reads the host the record's OWN refusing request hit
# (endpoint_host, written by the same recordRefusal call as status/code),
# never the team's current binding, which can disagree with it after a
# reconnect.
#
# Takes the same <team> [connection_root] storage_full_detail does. With no
# current record this is unknown, not false (return 2) -- a caller must not
# take that as "not cloud" and print the cloud-specific wording anyway.
storage_full_is_cloud() {
  local json
  json="$(storage_full_record "$@")" || return 2
  storage_full_is_cloud_from "$json"
}

# Pure extraction, same contract as storage_full_detail_from: takes the
# already-validated record, re-reads and re-validates nothing.
storage_full_is_cloud_from() {
  local host
  host="$(_storage_full_field "$1" endpoint_host)" || host=""
  host="${host%%:*}"
  case "$host" in agmsg.cloud|*.agmsg.cloud) return 0 ;; esac
  return 1
}
