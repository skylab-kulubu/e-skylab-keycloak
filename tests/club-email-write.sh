# shellcheck shell=bash
# Sourced by the harnesses that need a Club e-mail on a person (tests/club-email.sh through
# run-integration.sh, tests/login-by-email-code.sh). Uses the caller's kcadm (writes through
# kcadm.sh, reads may go through Admin REST) and fail.
#
# Only the sky-club-email endpoint writes clubEmail in production (ADR-0100's addendum of
# 2026-12-03); the User Profile lets nobody edit it (permissions.edit = []), so Admin REST drops it
# on create and refuses a change. A harness puts one on a person the way an operator would in an
# emergency: it opens the attribute to admin, without its validators (a case needs a value outside
# the club's domain), writes the one value, and puts the User Profile back exactly as it was.

# club_email_write REALM USER_ID ADDRESS: ADDRESS "" removes the Club e-mail.
club_email_write() {
  local realm=$1 user=$2 address=$3 profile opened value
  profile=$(kcadm get users/profile -r "$realm" -c)
  opened=$(jq -c '.attributes |= map(if .name == "clubEmail" then (.permissions.edit = ["admin"] | .validations = {}) else . end)' \
    <<<"$profile")
  kcadm update users/profile -r "$realm" -n -f - <<<"$opened" >/dev/null
  if [[ -n $address ]]; then
    value=$(jq -cn --arg address "$address" '[$address]')
  else
    value='[]'
  fi
  kcadm update "users/$user" -r "$realm" -s "attributes.clubEmail=$value" >/dev/null
  kcadm update users/profile -r "$realm" -n -f - <<<"$profile" >/dev/null
  kcadm get users/profile -r "$realm" -c \
    | jq -e '[.attributes[] | select(.name == "clubEmail" and (.permissions.edit // []) == [])] | length == 1' >/dev/null \
    || fail 'club e-mail write: the User Profile was not put back (clubEmail editable)'
  kcadm get "users/$user" -r "$realm" -c \
    | jq -e --arg address "$address" '(.attributes.clubEmail // []) == (if $address == "" then [] else [$address] end)' >/dev/null \
    || fail 'club e-mail write: the value did not reach the person'
}
