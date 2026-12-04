# shellcheck shell=bash
# Sourced by run-integration.sh after club-email.sh; uses its COMPOSE, kcadm, fail, json_assert,
# v2_login_account_center, V2_REALM, V2_ACCESS_TOKEN and TEST_STATE_DIR, lca_client_uuid from
# login-client-audiences.sh, csr_service_token, CSR_TOKEN and CSR_PAYLOAD from core-service-roles.sh,
# lbe_create_person and LBE_PASSWORD from login-by-either-email.sh and club_email_write
# (tests/club-email-write.sh).
#
# The sky-club-email provider (ortak-kutu ticket 30, docs/sky-club-email-api.md): SkyMail's writer of
# the Club e-mail, an Application permission (e-skylab ADR 0101). On real Keycloak with the reconciled
# User Profile, after the service-roles operator step gave skymail-service its own club-email:write
# (setup_operator_state; in a full run the roles-noop stages), the stage proves:
#   - without a token, or with one Keycloak cannot verify, the answer is 401, whatever the Content-Type
#     (the body is read only after the guard); a person's token
#     (Account Center's), another service account's (forms, even holding club-email:write; core) and
#     skymail-service's own without the role get the same 403; a token issued while the role was held
#     is refused once the role is taken away;
#   - PUT writes the value in lowercase (Admin REST reads it back), a repeat and a check write nothing,
#     a different value replaces the earlier one; the refusals: 400 invalid_request, 422
#     invalid_address (another domain, a subdomain, a Unicode look-alike), 404 user_not_found (nobody,
#     a service account), 409 address_taken (another account's username, Primary, School, Personal or
#     Club e-mail), 409 address_is_primary and address_is_personal (the person's own);
#   - of two concurrent PUTs of one address to two people exactly one wins (the e-mail ownership lock),
#     in every round; a concurrent removal of the old value and write of a new one on one person end
#     with the new value, whichever came first;
#   - a body over 1 KiB is 400 invalid_request;
#   - DELETE removes the named value ignoring case, answers 204 when it is already absent and for
#     nobody, refuses (409 club_email_changed) to remove a value written after the one it names, and
#     needs the address;
#   - GET lists the holders by sub, page by page after the last sub (keyset), without service accounts;
#   - the Keycloak log names the sub and the result, never an address;
#   - skymail-service holds no realm-management role (no Keycloak administration right).

# jq programs name their arguments ($c, $r) in single quotes on purpose.
# shellcheck disable=SC2016
SCE_CLIENT=skymail-service
SCE_ACCOUNT=service-account-skymail-service
SCE_ROLE=club-email:write
SCE_PREFIX=tag:yildizskylab.com,2026:sky-club-email:
SCE_ADDRESS=sce.kisi@yildizskylab.com
SCE_NEXT=sce.kisi2@yildizskylab.com
SCE_OTHER_CLUB=sce.baska-kulup@yildizskylab.com
SCE_OTHER_PRIMARY=sce.baska-birincil@yildizskylab.com
SCE_OTHER_SCHOOL=sce.baska-okul@yildizskylab.com
SCE_OTHER_PERSONAL=sce.baska-kisisel@yildizskylab.com
SCE_USERNAME=sce.kullanici@yildizskylab.com
SCE_OWN_PRIMARY=sce.kendi-birincil@yildizskylab.com
SCE_OWN_PERSONAL=sce.kendi-kisisel@yildizskylab.com
SCE_SERVICE_VALUE=sce.servis@yildizskylab.com
SCE_NOBODY=00000000-0000-4000-8000-000000000000
SCE_STATUS=''
SCE_BODY=''

# sce_request METHOD PATH TOKEN [BODY [CONTENT_TYPE]]: one request to the provider; leaves the HTTP
# status in SCE_STATUS and the body in SCE_BODY. TOKEN may be empty (no Authorization header).
sce_request() {
  local method=$1 path=$2 token=$3 body=${4:-} type=${5:-application/json} response
  local arguments=(--silent --show-error -X "$method" --write-out '\n%{http_code}')
  [[ -z $token ]] || arguments+=(-H "Authorization: Bearer $token")
  [[ -z $body ]] || arguments+=(-H "Content-Type: $type" --data-binary "$body")
  response=$(curl "${arguments[@]}" "http://localhost:18080/realms/$V2_REALM/sky-club-email/v1/$path")
  SCE_STATUS=${response##*$'\n'}
  SCE_BODY=${response%$'\n'*}
}

# sce_expect LABEL STATUS CODE METHOD PATH TOKEN [BODY]: the answer is STATUS and, when CODE is not
# empty, the sky-club-email problem CODE.
sce_expect() {
  local label=$1 status=$2 code=$3
  shift 3
  sce_request "$@"
  [[ $SCE_STATUS == "$status" ]] || fail "sky-club-email $label: HTTP $SCE_STATUS, not $status ($SCE_BODY)"
  if [[ -n $code ]]; then
    json_assert "$SCE_BODY" '.code == $c and .type == ($p + $c) and .status == ($s | tonumber)' \
      "sky-club-email $label: not the $code problem ($SCE_BODY)" --arg c "$code" --arg p "$SCE_PREFIX" --arg s "$status"
  fi
}

sce_body() {
  jq -cn --arg a "$1" '{address: $a}'
}

sce_uri() {
  jq -rn --arg a "$1" '$a | @uri'
}

# The Club e-mail values of a person as Admin REST reads them, JSON array.
sce_stored() {
  kcadm get "users/$1" -r "$V2_REALM" -c | jq -c '.attributes.clubEmail // []'
}

# Every holder the provider lists, page by page (PAGE accounts per request, each page after the last
# sub of the one before), as one JSON array.
sce_list_all() {
  local token=$1 page=$2 after='' all='[]' query
  while :; do
    query="users?max=$page"
    [[ -z $after ]] || query+="&after=$(sce_uri "$after")"
    sce_expect "list after '$after'" 200 '' GET "$query" "$token"
    json_assert "$SCE_BODY" 'type == "array" and ([.[].sub] | unique | length) <= ($m | tonumber) and all(.[]; (keys == ["address", "sub"]) and .sub > $a)' \
      "sky-club-email: a page is not {sub, address} of at most $page accounts after '$after' ($SCE_BODY)" --arg m "$page" --arg a "$after"
    [[ $(jq length <<<"$SCE_BODY") -gt 0 ]] || break
    all=$(jq -c --argjson page "$SCE_BODY" '. + $page' <<<"$all")
    after=$(jq -r '.[-1].sub' <<<"$SCE_BODY")
  done
  printf '%s\n' "$all"
}

stage_sky_club_email_contract() {
  CURRENT_STAGE='sky-club-email: the Application permission of skymail-service'
  local client_secret=$1
  local token person other own_primary own_personal username_holder racer_a racer_b service_sub
  local skymail_uuid account_id forms_account role_body round address pid_a pid_b status_a status_b
  local winners listed paged expected logs value
  csr_service_token "$SCE_CLIENT"
  token=$CSR_TOKEN
  json_assert "$CSR_PAYLOAD" '.azp == $c and .client_id == $c and (.resource_access[$c].roles // []) == [$r]' \
    "the $SCE_CLIENT token does not carry its own $SCE_ROLE" --arg c "$SCE_CLIENT" --arg r "$SCE_ROLE"
  skymail_uuid=$(lca_client_uuid "$SCE_CLIENT")
  account_id=$(kcadm get "clients/$skymail_uuid/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  json_assert "$(kcadm get "users/$account_id/role-mappings/clients/$(lca_client_uuid realm-management)/composite" -r "$V2_REALM" -c)" \
    'length == 0' "$SCE_ACCOUNT holds a realm-management role"

  person=$(lbe_create_person sce-kisi sce.kisi-birincil@example.invalid "$LBE_PASSWORD")
  sce_expect 'without a token' 401 invalid_token PUT "users/$person" '' "$(sce_body "$SCE_ADDRESS")"
  sce_expect 'with a token Keycloak cannot verify' 401 invalid_token PUT "users/$person" 'bm90LWEtdG9rZW4' "$(sce_body "$SCE_ADDRESS")"
  # The guard comes before the body: no 415, no 400 without a token.
  sce_expect 'without a token, as text/plain' 401 invalid_token PUT "users/$person" '' "$(sce_body "$SCE_ADDRESS")" text/plain
  sce_expect 'without a token, a body that is no JSON' 401 invalid_token PUT "users/$person" '' 'not json' application/xml
  sce_expect 'a list without a token' 401 invalid_token GET users ''
  sce_expect 'a removal without a token' 401 invalid_token DELETE "users/$person?address=$(sce_uri "$SCE_ADDRESS")" ''

  # A person's token, whatever it is for, is refused (ADR 0101).
  v2_login_account_center sce-person "$LBE_PASSWORD" "$client_secret" sce-kisi
  sce_expect "a person's token" 403 forbidden PUT "users/$person" "$V2_ACCESS_TOKEN" "$(sce_body "$SCE_ADDRESS")"
  sce_expect "a person's token on the list" 403 forbidden GET users "$V2_ACCESS_TOKEN"
  # Another service account's token is refused, even when it carries club-email:write (forms has full scope).
  forms_account=$(kcadm get "clients/$(lca_client_uuid forms)/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  role_body=$(kcadm get "clients/$skymail_uuid/roles/$SCE_ROLE" -r "$V2_REALM" -c | jq -c '[{id, name}]')
  kcadm create "users/$forms_account/role-mappings/clients/$skymail_uuid" -r "$V2_REALM" -b "$role_body" >/dev/null
  csr_service_token forms
  json_assert "$CSR_PAYLOAD" '(.resource_access[$c].roles // []) | index($r) != null' \
    "positive control: the forms token holding $SCE_ROLE does not carry it" --arg c "$SCE_CLIENT" --arg r "$SCE_ROLE"
  sce_expect "the forms token with $SCE_ROLE" 403 forbidden PUT "users/$person" "$CSR_TOKEN" "$(sce_body "$SCE_ADDRESS")"
  kcadm delete "users/$forms_account/role-mappings/clients/$skymail_uuid" -r "$V2_REALM" -b "$role_body" >/dev/null
  csr_service_token core
  sce_expect "core's token" 403 forbidden GET users "$CSR_TOKEN"
  # skymail-service without its role: a token issued while it was held is refused at once, a new one too.
  kcadm delete "users/$account_id/role-mappings/clients/$skymail_uuid" -r "$V2_REALM" -b "$role_body" >/dev/null
  sce_expect 'a token issued before the role was taken away' 403 forbidden GET users "$token"
  csr_service_token "$SCE_CLIENT"
  json_assert "$CSR_PAYLOAD" '(.resource_access[$c].roles // []) | index($r) == null' \
    "positive control: the $SCE_CLIENT token still carries $SCE_ROLE" --arg c "$SCE_CLIENT" --arg r "$SCE_ROLE"
  sce_expect "the $SCE_CLIENT token without $SCE_ROLE" 403 forbidden GET users "$CSR_TOKEN"
  kcadm create "users/$account_id/role-mappings/clients/$skymail_uuid" -r "$V2_REALM" -b "$role_body" >/dev/null
  csr_service_token "$SCE_CLIENT"
  token=$CSR_TOKEN
  sce_expect 'the token after the role came back' 200 '' GET users "$token"

  CURRENT_STAGE='sky-club-email: PUT writes, checks and refuses'
  sce_expect 'a body outside the contract' 400 invalid_request PUT "users/$person" "$token" \
    "$(jq -cn --arg a "$SCE_ADDRESS" '{address: $a, sub: "x"}')"
  sce_expect 'an address that is not a string' 400 invalid_request PUT "users/$person" "$token" '{"address":42}'
  sce_expect 'a body over 1 KiB' 400 invalid_request PUT "users/$person" "$token" \
    "$(jq -cn --arg a "$(printf 'a%.0s' $(seq 1 1100))@yildizskylab.com" '{address: $a}')"
  sce_expect 'a check that is neither true nor false' 400 invalid_request PUT "users/$person?check=yes" "$token" \
    "$(sce_body "$SCE_ADDRESS")"
  for address in sce.kisi@example.com sce.kisi@mail.yildizskylab.com "sce.kisi@$(printf '\357\275\231')ildizskylab.com" \
    'sce kisi@yildizskylab.com' sce.kisi@yildizskylab.com.tr; do
    sce_expect "the address $address" 422 invalid_address PUT "users/$person" "$token" "$(sce_body "$address")"
  done
  sce_expect 'nobody' 404 user_not_found PUT "users/$SCE_NOBODY" "$token" "$(sce_body "$SCE_ADDRESS")"
  service_sub=$(kcadm get "clients/$(lca_client_uuid forms)/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  sce_expect 'a service account' 404 user_not_found PUT "users/$service_sub" "$token" "$(sce_body "$SCE_ADDRESS")"
  [[ $(sce_stored "$service_sub") == '[]' ]] || fail 'sky-club-email wrote a service account'

  # Another account's five slots: username, Primary, School and Personal e-mail (Admin REST), Club e-mail (the endpoint).
  other=$(lbe_create_person sce-baska "$SCE_OTHER_PRIMARY" "$LBE_PASSWORD" \
    "schoolEmail=$SCE_OTHER_SCHOOL" "personalEmail=$SCE_OTHER_PERSONAL")
  username_holder=$(lbe_create_person "$SCE_USERNAME" sce.kullanici-birincil@example.invalid "$LBE_PASSWORD")
  sce_expect 'a Club e-mail for the other person' 204 '' PUT "users/$other" "$token" "$(sce_body "$SCE_OTHER_CLUB")"
  for address in "$SCE_OTHER_CLUB" "$SCE_OTHER_PRIMARY" "$SCE_OTHER_SCHOOL" "$SCE_OTHER_PERSONAL" "$SCE_USERNAME"; do
    sce_expect "another account's $address" 409 address_taken PUT "users/$person" "$token" "$(sce_body "$address")"
    sce_expect "another account's $address, checked" 409 address_taken PUT "users/$person?check=true" "$token" "$(sce_body "$address")"
  done
  # The person's own Primary and Personal e-mail (data from before the club domain was refused there).
  own_primary=$(lbe_create_person sce-kendi-birincil "$SCE_OWN_PRIMARY" "$LBE_PASSWORD")
  own_personal=$(lbe_create_person sce-kendi-kisisel sce.kendi-kisisel-birincil@example.invalid "$LBE_PASSWORD" \
    "personalEmail=$SCE_OWN_PERSONAL")
  sce_expect 'the own Primary e-mail' 409 address_is_primary PUT "users/$own_primary" "$token" \
    "$(sce_body "${SCE_OWN_PRIMARY^^}")"
  sce_expect 'the own Personal e-mail' 409 address_is_personal PUT "users/$own_personal" "$token" "$(sce_body "$SCE_OWN_PERSONAL")"
  [[ $(sce_stored "$person") == '[]' && $(sce_stored "$own_primary") == '[]' && $(sce_stored "$own_personal") == '[]' ]] \
    || fail 'sky-club-email: a refused write left a value'

  sce_expect 'a check' 204 '' PUT "users/$person?check=true" "$token" "$(sce_body "$SCE_ADDRESS")"
  [[ $(sce_stored "$person") == '[]' ]] || fail 'sky-club-email: a check wrote the Club e-mail'
  sce_expect 'a write in another case with spaces' 204 '' PUT "users/$person" "$token" "$(sce_body ' Sce.Kisi@YildizSkyLab.COM ')"
  [[ $(sce_stored "$person") == "[\"$SCE_ADDRESS\"]" ]] || fail "sky-club-email: the write left $(sce_stored "$person")"
  sce_expect 'the same write' 204 '' PUT "users/$person" "$token" "$(sce_body "$SCE_ADDRESS")"
  sce_expect 'a check of the held value' 204 '' PUT "users/$person?check=true" "$token" "$(sce_body "$SCE_ADDRESS")"
  sce_expect 'a different value' 204 '' PUT "users/$person" "$token" "$(sce_body "$SCE_NEXT")"
  [[ $(sce_stored "$person") == "[\"$SCE_NEXT\"]" ]] || fail "sky-club-email: the second write left $(sce_stored "$person")"
  # The User Profile still lets nobody edit it: the endpoint wrote around it, not through it.
  kcadm get users/profile -r "$V2_REALM" -c \
    | jq -e '[.attributes[] | select(.name == "clubEmail" and (.permissions.edit // []) == [])] | length == 1' >/dev/null \
    || fail 'sky-club-email: the User Profile lets someone edit clubEmail'

  CURRENT_STAGE='sky-club-email: DELETE removes only the value it names'
  sce_expect 'removing the earlier value' 409 club_email_changed DELETE "users/$person?address=$(sce_uri "$SCE_ADDRESS")" "$token"
  [[ $(sce_stored "$person") == "[\"$SCE_NEXT\"]" ]] || fail 'sky-club-email: a removal of the earlier value took the later one'
  sce_expect 'a removal without an address' 400 invalid_request DELETE "users/$person" "$token"
  sce_expect 'removing the value' 204 '' DELETE "users/$person?address=$(sce_uri "${SCE_NEXT^^}")" "$token"
  [[ $(sce_stored "$person") == '[]' ]] || fail "sky-club-email: the removal left $(sce_stored "$person")"
  sce_expect 'removing it again' 204 '' DELETE "users/$person?address=$(sce_uri "$SCE_NEXT")" "$token"
  sce_expect 'removing from nobody' 204 '' DELETE "users/$SCE_NOBODY?address=$(sce_uri "$SCE_NEXT")" "$token"
  # A value the endpoint would never write (off the domain) is still removed by name.
  club_email_write "$V2_REALM" "$person" sce.disari@example.invalid
  sce_expect 'removing a value off the club domain' 204 '' DELETE "users/$person?address=$(sce_uri sce.disari@example.invalid)" "$token"
  [[ $(sce_stored "$person") == '[]' ]] || fail 'sky-club-email: the off-domain value was not removed'

  CURRENT_STAGE='sky-club-email: of two concurrent writes of one address exactly one wins'
  racer_a=$(lbe_create_person sce-yaris-a sce.yaris-a@example.invalid "$LBE_PASSWORD")
  racer_b=$(lbe_create_person sce-yaris-b sce.yaris-b@example.invalid "$LBE_PASSWORD")
  for round in 1 2 3 4 5; do
    address="sce.yaris$round@yildizskylab.com"
    (sce_request PUT "users/$racer_a" "$token" "$(sce_body "$address")"; printf '%s\n%s\n' "$SCE_STATUS" "$SCE_BODY") \
      >"$TEST_STATE_DIR/sce-race-a" &
    pid_a=$!
    (sce_request PUT "users/$racer_b" "$token" "$(sce_body "$address")"; printf '%s\n%s\n' "$SCE_STATUS" "$SCE_BODY") \
      >"$TEST_STATE_DIR/sce-race-b" &
    pid_b=$!
    wait "$pid_a"
    wait "$pid_b"
    status_a=$(head -n 1 "$TEST_STATE_DIR/sce-race-a")
    status_b=$(head -n 1 "$TEST_STATE_DIR/sce-race-b")
    [[ "$(printf '%s\n%s\n' "$status_a" "$status_b" | sort | paste -sd' ' -)" == '204 409' ]] \
      || fail "sky-club-email race $round: the two writes answered $status_a and $status_b, not one 204 and one 409"
    tail -n +2 "$TEST_STATE_DIR/sce-race-$([[ $status_a == 409 ]] && printf a || printf b)" \
      | jq -e '.code == "address_taken"' >/dev/null || fail "sky-club-email race $round: the loser is not address_taken"
    winners=0
    for value in "$(sce_stored "$racer_a")" "$(sce_stored "$racer_b")"; do
      [[ $value != "[\"$address\"]" ]] || winners=$((winners + 1))
    done
    [[ $winners == 1 ]] || fail "sky-club-email race $round: $winners accounts hold the address"
  done

  CURRENT_STAGE='sky-club-email: a removal and a write on one person, at once, end with the write'
  # Without the lock (or with a stale read) the removal of the old value could take the new one.
  for round in 1 2 3 4 5; do
    address="sce.ayni$round@yildizskylab.com"
    sce_expect "the old value of round $round" 204 '' PUT "users/$racer_a" "$token" "$(sce_body "sce.eski$round@yildizskylab.com")"
    (sce_request DELETE "users/$racer_a?address=$(sce_uri "sce.eski$round@yildizskylab.com")" "$token"; printf '%s\n%s\n' "$SCE_STATUS" "$SCE_BODY") \
      >"$TEST_STATE_DIR/sce-race-a" &
    pid_a=$!
    (sce_request PUT "users/$racer_a" "$token" "$(sce_body "$address")"; printf '%s\n%s\n' "$SCE_STATUS" "$SCE_BODY") \
      >"$TEST_STATE_DIR/sce-race-b" &
    pid_b=$!
    wait "$pid_a"
    wait "$pid_b"
    status_a=$(head -n 1 "$TEST_STATE_DIR/sce-race-a")
    status_b=$(head -n 1 "$TEST_STATE_DIR/sce-race-b")
    [[ $status_b == 204 && ( $status_a == 204 || $status_a == 409 ) ]] \
      || fail "sky-club-email same-person race $round: the removal answered $status_a and the write $status_b"
    [[ $status_a == 204 ]] || tail -n +2 "$TEST_STATE_DIR/sce-race-a" | jq -e '.code == "club_email_changed"' >/dev/null \
      || fail "sky-club-email same-person race $round: the refused removal is not club_email_changed"
    [[ $(sce_stored "$racer_a") == "[\"$address\"]" ]] \
      || fail "sky-club-email same-person race $round: the person holds $(sce_stored "$racer_a"), not the new value"
  done

  CURRENT_STAGE='sky-club-email: the holders, page by page, by sub'
  sce_expect 'a Club e-mail for the person again' 204 '' PUT "users/$person" "$token" "$(sce_body "$SCE_ADDRESS")"
  # A service account's value (only by hand) is no holder here.
  club_email_write "$V2_REALM" "$service_sub" "$SCE_SERVICE_VALUE"
  for value in 'after=a%0Ab' "after=$(printf 's%.0s' $(seq 1 256))" 'max=0' 'max=501' 'max=ten'; do
    sce_expect "a list with $value" 400 invalid_request GET "users?$value" "$token"
  done
  listed=$(sce_list_all "$token" 500)
  paged=$(sce_list_all "$token" 2)
  [[ $listed == "$paged" ]] || fail "sky-club-email: the pages of two do not add up to the list ($paged; $listed)"
  # Exactly the people of this stage who hold one (a race's loser may hold none), by sub; Admin REST
  # reads the same values.
  expected=$(for value in "$person" "$other" "$racer_a" "$racer_b"; do
    sce_stored "$value" | jq -c --arg s "$value" '.[] | {sub: $s, address: .}'
  done | jq -sc 'sort_by(.sub, .address)')
  json_assert "$listed" '. == $e and any(.[]; .sub == $p and .address == $a) and all(.[]; .sub != $s)' \
    "sky-club-email: the list is not the holders by sub without the service account ($listed; expected $expected)" \
    --argjson e "$expected" --arg p "$person" --arg a "$SCE_ADDRESS" --arg s "$service_sub"
  club_email_write "$V2_REALM" "$service_sub" ''

  CURRENT_STAGE='sky-club-email: the log names the sub and the result, never an address'
  logs=$("${COMPOSE[@]}" logs --no-color keycloak 2>&1)
  for value in "sky-club-email: put $person written" "sky-club-email: put $person unchanged" \
    "sky-club-email: put $person checked" "sky-club-email: put $person refused address_taken" \
    "sky-club-email: put $own_primary refused address_is_primary" "sky-club-email: delete $person removed" \
    "sky-club-email: delete $person refused club_email_changed" "sky-club-email: delete $person absent" \
    "sky-club-email: put $SCE_NOBODY refused user_not_found" "sky-club-email: delete $SCE_NOBODY no_account"; do
    grep -Fq -- "$value" <<<"$logs" || fail "sky-club-email: the Keycloak log lacks: $value"
  done
  # The addresses only this endpoint was given (the others also went through Admin REST).
  for value in "$SCE_ADDRESS" "$SCE_NEXT" "$SCE_OTHER_CLUB" sce.yaris1@yildizskylab.com; do
    ! grep -Fiq -- "$value" <<<"$logs" || fail "sky-club-email: the Keycloak log names an address ($value)"
  done

  for value in "$person" "$other" "$username_holder" "$own_primary" "$own_personal" "$racer_a" "$racer_b"; do
    kcadm delete "users/$value" -r "$V2_REALM" >/dev/null
  done
  printf '    sky-club-email: Application permission; writes, checks, refusals; one winner of a race; conditional removal; list; log without addresses\n'
}
