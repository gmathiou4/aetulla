#!/usr/bin/env bash
# Optional services behind a compose profile (Y-173: n8n). Sourced by lib/aetulla.sh, setup.sh and bin/egress-check.sh.
# bash 3.2 compatible.
# Also the one shell reader of .env (env_get, env_raw); lib/envfile.py is its Python twin.
#
# n8n is on when COMPOSE_PROFILES lists it. A fresh n8n has no owner and does not check Host, so it is off by default.
# AETULLA_N8N_DECIDED in .env records that the choice was made. Without it (an install from before the profile)
# an existing n8n data volume keeps n8n on, so an update never silently drops anyone's workflows.

_env_read() { # _env_read FILE KEY value|raw
    [[ -f $1 ]] || return 0
    LC_ALL=C awk -v want="$2" -v mode="$3" '
    { line=$0; if (NR==1) sub(/^\357\273\277/,"",line)
      sub(/\r$/,"",line); sub(/^[ \t]+/,"",line)
      sub(/^export[ \t]+/,"",line)
      if (!match(line,/^[A-Za-z_][A-Za-z0-9_]*[ \t]*=/)) next
      name=substr(line,1,RLENGTH-1); sub(/[ \t]+$/,"",name)
      if (name != want) next
      v=substr(line,RLENGTH+1); sub(/^[ \t]+/,"",v)
      q=substr(v,1,1); plain=v
      if (q=="\"" || q=="\047") {
          i=index(substr(v,2),q)
          if (i) { plain=substr(v,2,i-1); v=substr(v,1,i+1) }
      } else { i=index(v," #"); if (i) v=substr(v,1,i-1); sub(/[ \t]+$/,"",v); plain=v }
      if (mode=="raw") { if (plain!="") out=v } else out=plain
    }
    END { printf "%s", out }' < "$1"
} # rules follow Compose; no $ expansion, no backslash escapes, no multi-line values

env_get() { local v; v=$(_env_read "$1" "$2" value) || return 1; printf '%s\n' "${v:-${3:-}}"; } # env_get FILE KEY [DEFAULT]
# raw: as written (quotes kept), last NON-EMPTY value, so a stored secret is never dropped by a later empty line
env_raw() { local v; v=$(_env_read "$1" "$2" raw) || return 1; printf '%s\n' "$v"; } # env_raw FILE KEY

profile_list() { # profile_list VALUE... -> one profile name per line, no duplicates
    printf '%s\n' "$@" | tr -d " \"'\r" | tr ',' '\n' | awk 'NF && !seen[$0]++'
}
profile_join() { profile_list "$@" | paste -sd, -; }

# The process environment is added to .env, not preferred over it: `COMPOSE_PROFILES=voice` in a shell must not turn n8n off.
in_profiles() { # in_profiles FILE NAME
    profile_list "$(env_get "$1" COMPOSE_PROFILES)" "${COMPOSE_PROFILES:-}" | grep -xE "$2|\*" >/dev/null
}
n8n_in_profiles() { in_profiles "$1" n8n; }
n8n_decided() { [[ -n "$(env_get "$1" AETULLA_N8N_DECIDED)" ]]; }
n8n_data_exists() { docker volume inspect "$1_n8n_data" >/dev/null 2>&1; }   # n8n_data_exists PROJECT
n8n_enabled() { # n8n_enabled FILE PROJECT
    n8n_in_profiles "$1" && return 0
    ! n8n_decided "$1" && n8n_data_exists "$2"
}

env_put() { # env_put FILE KEY VALUE : replace or append, atomically, mode 600
    local t; t=$(mktemp "$1.bak.XXXXXX") || return 1          # *.bak* is gitignored
    { grep -v "^$2=" "$1"; echo "$2=$3"; } > "$t" && chmod 600 "$t" && mv "$t" "$1"
}
# Write the choice into .env. Other profiles (voice, ...) are kept. The old file is copied first.
n8n_record() { # n8n_record FILE on|off
    local cur new copy
    cur=$(env_get "$1" COMPOSE_PROFILES)
    if [[ $2 == on ]]; then new=$(profile_join "$cur" n8n)
    else new=$(profile_list "$cur" | grep -vx n8n | paste -sd, -); fi
    copy="$1.bak.$(date +%s)"
    cp "$1" "$copy" && chmod 600 "$copy" || return 1
    env_put "$1" COMPOSE_PROFILES "$new" && env_put "$1" AETULLA_N8N_DECIDED 1
}
