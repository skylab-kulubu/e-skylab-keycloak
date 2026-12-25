#!/usr/bin/env bash
# config/app-assignments.sh's drift decision without a Keycloak (ekip-yetkileri ticket 17): its own
# in_roots, panel_changed and missing_class, taken out of the script, against a decision table. A
# seeded Privileged role changed in its seed set (/<NAME>, /UYELER/<NAME>, a sub-group) is BILGI
# (S2-tohum); outside its seed set, or a write role of config/dk-read-only.sh on DK even when DK is in
# its seed set, it is drift; a prefix sibling (/UYELER/YKX) is no seed root; DK's temporary Forms roles
# missing are BILGI (S2-geçici). core's roles and their seed sets are the reconciler's own lists: it fails when
# one of the four roles named below is not seeded to ADMIN and YK there, or when a role of that list other
# than DK's three is no write role of dk-read-only.sh. It does not see DK added to a write role's seed set
# or any other role gone from the list: tests/core-roles.sh does. Needs bash 4 or later, no Keycloak.
set -euo pipefail
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$SCRIPT_DIR/../config/app-assignments.sh"
DK_SCRIPT="$SCRIPT_DIR/../config/dk-read-only.sh"
RECONCILER="$SCRIPT_DIR/../config/reconcile-account-center.sh"

# function_text NAME INDENT [FILE]: the function's text as the script (or FILE) holds it (INDENT: its
# leading spaces).
function_text() {
  local text file=${3:-$SCRIPT}
  text=$(sed -n "/^$2$1() {\$/,/^$2}\$/p" "$file")
  [[ -n $text ]] || { printf 'app-assignments drift check failed: %s() not found in %s\n' "$1" "$file" >&2; exit 1; }
  printf '%s\n' "$text"
}
eval "$(function_text in_roots '')"
eval "$(function_text panel_changed '  ')"
eval "$(function_text missing_class '  ')"
# core's roles and the Privileged names each is seeded to, as the reconciler holds them.
eval "$(grep -E '^CORE_PRIVILEGED_NAMES=\([A-Z ]+\)$' "$RECONCILER")"
eval "$(sed -n -e '/^CORE_ROLE_DEFINITIONS=($/,/^)$/p' -e '/^CORE_ROLE_SEED_GROUPS=($/,/^)$/p' "$RECONCILER")"
eval "$(function_text core_role_seed_names '' "$RECONCILER")"
[[ ${#CORE_PRIVILEGED_NAMES[@]} -gt 0 && ${#CORE_ROLE_DEFINITIONS[@]} -gt 0 && ${#CORE_ROLE_SEED_GROUPS[@]} -gt 0 ]] \
  || { printf 'app-assignments drift check failed: the core role lists were not found in %s\n' "$RECONCILER" >&2; exit 1; }

declare -A seeded=() seed_names=() dk_write=()
seed() { # seed CLIENT ROLE NAMES
  seeded[$1|$2]=1
  seed_names[$1|$2]=" $3"
}
seed skynotify skynotify:mails:approve 'YK'
core_roles=()
for definition in "${CORE_ROLE_DEFINITIONS[@]}"; do
  core_roles+=("${definition%%|*}")
  # A role seeded to no group (a permission package's) is in no Privileged expectation.
  names=$(core_role_seed_names "${definition%%|*}")
  [[ -n $names ]] || continue
  seed core "${definition%%|*}" "$names"
done
seed skynotify skynotify:mails:write 'ADMIN YK'
seed admin content:read 'ADMIN YK DK'
# Not the code's set (content:write is ADMIN and YK): DK in the seed set of a write role, so that the
# write role rule on DK is measured on its own.
seed admin content:write 'ADMIN YK DK'
seed forms 'skyforms:*' 'YK'
# The reconciler's set: DK alone reads who opened a masked mail (skymail-frontend-rewrite 32).
seed skynotify skynotify:audit:read 'DK'
# DK reads the sends: SkyNotify's seat and mails:read to ADMIN, YK and DK.
seed skynotify skynotify:mails:read 'ADMIN YK DK'
# SkyMail (ADR 0100): use and manage to YK (write roles), read to DK alone.
seed skymail skymail:use 'YK'
seed skymail skymail:manage 'YK'
seed skymail skymail:read 'DK'
# The club addresses: ADMIN and YK, a write role, no mail.
seed skymail skymail:addresses 'ADMIN YK'
dk_write_roles=$(bash "$DK_SCRIPT" --print-write-roles)
while IFS= read -r entry; do
  if [[ -n $entry ]]; then dk_write[$entry]=1; fi
done <<<"$dk_write_roles"
[[ -n ${dk_write["*|content:write"]:-} && -n ${dk_write["skynotify|skynotify:mails:approve"]:-} && -z ${dk_write["skynotify|skynotify:audit:read"]:-} \
  && -n ${dk_write["skymail|skymail:use"]:-} && -n ${dk_write["skymail|skymail:manage"]:-} && -z ${dk_write["skymail|skymail:read"]:-} \
  && -n ${dk_write["skymail|skymail:addresses"]:-} \
  && -z ${dk_write["skynotify|skynotify:mails:read"]:-} && -z ${dk_write["skynotify|skynotify:access"]:-} ]] \
  || { printf 'app-assignments drift check failed: dk-read-only.sh --print-write-roles lacks its write roles or holds a SkyNotify or SkyMail read role of DK\n' >&2; exit 1; }

status=0
cases=0
# fazla WANT PATH CLIENT ROLE: a mapping the realm has and the code does not expect.
fazla() {
  local want=$1 got=drift
  shift
  cases=$((cases + 1))
  if panel_changed "$1" "$2" "$3" fazla; then got=BILGI; fi
  if [[ $got != "$want" ]]; then
    printf 'app-assignments drift check failed: %s|%s on %s (more) is %s, not %s\n' "$2" "$3" "$1" "$got" "$want" >&2
    status=1
  fi
}
# eksik WANT PATH CLIENT ROLE VALUE: a mapping the code expects (VALUE) and the realm lacks.
eksik() {
  local want=$1 got
  shift
  cases=$((cases + 1))
  got=$(missing_class "$@")
  if [[ $got != "$want" ]]; then
    printf 'app-assignments drift check failed: %s|%s on %s (missing, %s) is %s, not %s\n' "$2" "$3" "$1" "$4" "$got" "$want" >&2
    status=1
  fi
}

# In the seed set: the root in both shapes and its sub-groups.
fazla BILGI /UYELER/YK skynotify skynotify:mails:approve
fazla BILGI /YK skynotify skynotify:mails:approve
fazla BILGI /UYELER/YK/ALT skynotify skynotify:mails:approve
fazla BILGI /UYELER/YK/ALT/X skynotify skynotify:mails:approve
fazla BILGI /ADMIN admin content:write
# Outside the seed set: a root, its sub-group, the other shape, a prefix sibling.
fazla drift /ADMIN skynotify skynotify:mails:approve
fazla drift /ADMIN/ALT skynotify skynotify:mails:approve
fazla drift /UYELER/ADMIN skynotify skynotify:mails:approve
fazla drift /UYELER/YKX skynotify skynotify:mails:approve
fazla drift /DKX admin content:read
# No seed: drift wherever.
fazla drift /ADMIN skynotify skynotify:templates:write
# DK: a read role of its seed set is the panel's; a write role never, DK in its seed set or not.
fazla BILGI /UYELER/DK/ALT admin content:read
fazla BILGI /DK admin content:read
fazla drift /UYELER/DK admin content:write
fazla drift /DK/ALT admin content:write
fazla drift /UYELER/DK skynotify skynotify:mails:write
# core's roles for ADMIN and YK, by name: a role the reconciler does not seed there is drift on them.
for role in news:approve news:manage subject-request:manage workspace:manage membership:manage; do
  fazla BILGI /ADMIN core "$role"
  fazla BILGI /UYELER/YK core "$role"
done
# The permission package's role belongs on its /ROLLER leaf only: on ADMIN or YK it is drift.
fazla drift /ADMIN core membership:record
fazla drift /UYELER/YK core membership:record
# On DK core's read roles and the holder's own short links are the panel's; every other core role the
# reconciler makes is a write role, always drift there.
for role in "${core_roles[@]}"; do
  case $role in
    global:read | audit:read | url:access) fazla BILGI /UYELER/DK core "$role" ;;
    *)
      fazla drift /UYELER/DK core "$role"
      if [[ -z ${dk_write["core|$role"]:-} ]]; then
        printf 'app-assignments drift check failed: core|%s is no write role of dk-read-only.sh\n' "$role" >&2
        status=1
      fi
      ;;
  esac
done
# The audit role: DK's own (a read role on DK and its sub-groups is the panel's after the seed); on
# ADMIN or YK, who may open the content it records, drift (S2-fazla).
fazla BILGI /UYELER/DK skynotify skynotify:audit:read
fazla BILGI /UYELER/DK/ALT skynotify skynotify:audit:read
fazla drift /UYELER/YK skynotify skynotify:audit:read
fazla drift /ADMIN skynotify skynotify:audit:read
eksik S2-tohum /UYELER/DK skynotify skynotify:audit:read evet
# mails:read on DK: a read role of its seed set, the panel's after the seed (no S2-fazla).
fazla BILGI /UYELER/DK skynotify skynotify:mails:read
eksik S2-tohum /UYELER/DK skynotify skynotify:mails:read evet
# SkyMail: use and manage on YK the panel's after the seed, on DK always drift (write roles); read on
# DK and its sub-groups the panel's after the seed, on YK or ADMIN drift (outside its seed set).
fazla BILGI /UYELER/YK skymail skymail:use
fazla BILGI /UYELER/YK/ALT skymail skymail:manage
fazla drift /UYELER/DK skymail skymail:use
fazla drift /DK skymail skymail:manage
fazla BILGI /UYELER/DK skymail skymail:read
fazla BILGI /UYELER/DK/ALT skymail skymail:read
fazla drift /UYELER/YK skymail skymail:read
fazla drift /ADMIN skymail skymail:use
eksik S2-tohum /UYELER/YK skymail skymail:manage evet
eksik S2-tohum /UYELER/DK skymail skymail:read evet
eksik S2-eksik /ADMIN skymail skymail:read evet
# skymail:addresses: on ADMIN and YK the panel's after the seed; on DK always drift (a write role).
fazla BILGI /ADMIN skymail skymail:addresses
fazla BILGI /UYELER/YK skymail skymail:addresses
fazla drift /UYELER/DK skymail skymail:addresses
eksik S2-tohum /ADMIN skymail skymail:addresses evet
# Missing: in the seed set BILGI (S2-tohum), DK's write role taken away included; DK's temporary
# Forms roles taken away S2-geçici; outside the seed set or never seeded S2-eksik.
eksik S2-tohum /ADMIN skynotify skynotify:mails:write evet
eksik S2-tohum /DK admin content:read evet
eksik S2-tohum /UYELER/DK admin content:write evet
eksik S2-geçici /UYELER/DK forms 'skyforms:*' geçici
eksik S2-geçici /DK forms 'skyforms:feedback:*' geçici
eksik S2-eksik /UYELER/YK forms skyforms:access evet
eksik S2-eksik /ADMIN skynotify skynotify:mails:approve evet

if [[ $status == 0 ]]; then
  printf 'app-assignments drift decision: %s cases as expected\n' "$cases"
fi
exit "$status"
