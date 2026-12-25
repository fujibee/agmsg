#!/usr/bin/env bash
# The network environment agmsgd needs on a host whose egress goes through a proxy
# (a Muse VM): the proxy and CA variables the agent's own shell has. A process started
# from the host's scheduler or runtime hook does not carry the shell's environment, so
# every request it made failed (TLS "wrong version number") while the same request
# from the shell worked.
#
#   agmsg_daemon_env_record <install-root>  called where the shell's environment is
#       present (`agmsg daemon start` run by the agent): writes run/agmsgd-env (0600)
#       with the allowed variables that are set, when a proxy is among them.
#   agmsg_daemon_env_load <install-root>    called before agmsgd is started from
#       anywhere: exports each recorded variable the caller does not already have.
#
# Values can carry credentials: the file is 0600 and nothing here ever prints a
# value. Builtins only, except when the record changes (mktemp, chmod, mv).

_AGMSG_DAEMON_ENV_NAMES="HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy NO_PROXY no_proxy SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS CURL_CA_BUNDLE REQUESTS_CA_BUNDLE NODE_USE_ENV_PROXY"

agmsg_daemon_env_record() {   # <install-root>
  local root="$1" name value body="" proxy=0 file old="" tmp
  file="$root/run/agmsgd-env"
  for name in $_AGMSG_DAEMON_ENV_NAMES; do
    value="${!name:-}"
    [ -n "$value" ] || continue
    case "$value" in *[[:cntrl:]]*) continue ;; esac
    case "$name" in
      NO_PROXY|no_proxy) ;;
      *[Pp][Rr][Oo][Xx][Yy]) proxy=1 ;;
    esac
    body="$body$name=$value"$'\n'
  done
  # Nothing to hand on without a proxy: an earlier record is kept (agmsg daemon env clear
  # removes it).
  [ "$proxy" = 1 ] || return 0
  # Never write through a link: a record that is one is refused, not replaced.
  if [ -L "$file" ]; then return 1; fi
  if [ -f "$file" ]; then
    old="$(< "$file")" || old=""
    [ "$old" != "${body%$'\n'}" ] || { chmod 600 "$file" 2>/dev/null || true; return 0; }
  elif [ -e "$file" ]; then
    return 1
  fi
  mkdir -p "$root/run" 2>/dev/null || return 1
  tmp="$(mktemp "$root/run/.agmsgd-env.XXXXXX" 2>/dev/null)" || return 1
  if chmod 600 "$tmp" && printf '%s' "$body" > "$tmp" && mv -f "$tmp" "$file"; then return 0; fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

# A variable the caller has set at all, even to nothing, is the caller's: an explicit
# NO_PROXY= or HTTPS_PROXY= is not replaced by the record.
agmsg_daemon_env_load() {   # <install-root>
  local file="$1/run/agmsgd-env" line name value allowed
  [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    name="${line%%=*}"
    [ "$name" != "$line" ] || continue
    value="${line#*=}"
    allowed=0
    case " $_AGMSG_DAEMON_ENV_NAMES " in *" $name "*) allowed=1 ;; esac
    [ "$allowed" = 1 ] || continue
    [ -z "${!name+x}" ] || continue
    export "$name=$value"
  done < "$file"
  return 0
}

# The names (never the values) of the allowed variables this process has set, space-separated.
agmsg_daemon_env_names() {
  local name out=""
  for name in $_AGMSG_DAEMON_ENV_NAMES; do
    [ -z "${!name+x}" ] || out="${out:+$out }$name"
  done
  printf '%s' "$out"
}
