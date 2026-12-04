# shellcheck shell=bash
# Sourced by run-integration.sh after reset-by-either-email.sh; uses its COMPOSE, kcadm, fail,
# json_assert, skynotify_fixture_records, v2_login_account_center, V2_REALM, V2_ACCESS_TOKEN,
# V2_ACCESS_PAYLOAD, V2_ID_PAYLOAD and TEST_STATE_DIR, K4's lbe_* and K4b's rbe_* helpers, and
# club_email_write (tests/club-email-write.sh).
#
# The Club e-mail (CONTEXT "Club e-mail", ADR-0100's addendum of 2026-12-03, ortak-kutu ticket 29):
# the clubEmail attribute SkyMail writes through the sky-club-email endpoint. The stage proves, on
# real Keycloak with the realm's mail leaving through SkyNotify (after K5):
#   - the User Profile lets nobody edit it: Admin REST drops it on create, refuses a change (the
#     value stays), and a read-modify-write that carries it unchanged or leaves it out keeps it;
#     the person's Account REST refuses a change too;
#   - the Club e-mail signs the person in with the password (any case, spaces around it), and neither
#     the ID token, the access token nor userinfo carries it;
#   - it names nobody, exactly as an unknown address (the wrong password's answer, user_not_found),
#     when two accounts hold it, when the stored value is not on the club's domain, when it sits on a
#     service account, and when the typed domain is a Unicode look-alike of the club's;
#   - "Şifremi unuttum" by the Club e-mail sends the link to the Primary e-mail, the page is the one
#     anybody gets and shows neither address; without a Primary e-mail nothing is mailed; no mail of
#     the stage reaches a club address;
#   - the identity of sky-account carries it (null for a person without one).
# The Login code by the Club e-mail is tests/login-by-email-code.sh's; the club domain refusals of
# the Personal e-mail and Self-registration are tests/sky-account-contract.sh's and
# tests/sign-up-by-email-code.sh's.

# jq programs name their arguments ($a, $sub) in single quotes on purpose.
# shellcheck disable=SC2016
CE_ADDRESS='ce.kisi@yildizskylab.com'
CE_PRIMARY='ce.kisi-personal@example.invalid'
CE_SHARED='ce.ortak@yildizskylab.com'
CE_OUTSIDE='ce.disari@example.invalid'
CE_SERVICE='ce.servis@yildizskylab.com'
CE_NO_PRIMARY='ce.primarysiz@yildizskylab.com'

# The newest LOGIN_ERROR event, as JSON.
ce_last_login_error() {
  kcadm get events -r "$V2_REALM" -q type=LOGIN_ERROR -q max=1 -c | jq -c '.[0] // {}'
}

# The reset-password mail tasks SkyNotify got for the stage's addresses (all start with "ce.").
ce_reset_mail_tasks() {
  skynotify_fixture_records \
    | jq -c 'select(.event == "mail_task" and .template_key == "keycloak.reset-password" and ((.recipient_email // "") | ascii_downcase | startswith("ce.")))'
}

# A refused sign-in by TYPED: the wrong password's answer, and Keycloak's user_not_found event for
# exactly what was typed, with nobody's id.
ce_expect_nobody() {
  local label=$1 typed=$2 password=$3 client_secret=$4 reference=$5
  shift 5
  lbe_attempt "$label" "$typed" "$password" "$client_secret"
  lbe_expect_answer "club e-mail $label" "$reference" "$@"
  json_assert "$(ce_last_login_error)" '.error == "user_not_found" and (.userId // null) == null and .details.username == $typed' \
    "club e-mail $label: the input was not logged as an unknown username" --arg typed "$typed"
}

stage_club_email() {
  CURRENT_STAGE='Club e-mail: User Profile, sign-in, reset and identity'
  local client_secret=$1
  local person shared_a shared_b outside no_primary dropped service_client service_user
  local reference stored status account changed tasks attempt identity userinfo
  person=$(lbe_create_person ce-kisi "$CE_PRIMARY" "$LBE_PASSWORD" \
    personalEmail="$CE_PRIMARY" "personalEmailVerifiedAt=$LBE_VERIFIED_AT")

  # Admin REST: a create with it is refused or drops it (nobody may edit it); the helper writes it
  # as the endpoint would.
  if dropped=$(kcadm create users -r "$V2_REALM" -i -s username=ce-yeni -s enabled=true -s firstName=Kulup \
    -s lastName=Fixture -s 'attributes.clubEmail=["ce.yeni@yildizskylab.com"]' 2>"$TEST_STATE_DIR/ce-admin-create.log"); then
    json_assert "$(kcadm get "users/$dropped" -r "$V2_REALM" -c)" '(.attributes.clubEmail // []) == []' \
      'club e-mail: Admin REST wrote clubEmail on a create'
    kcadm delete "users/$dropped" -r "$V2_REALM" >/dev/null
  fi
  club_email_write "$V2_REALM" "$person" "$CE_ADDRESS"

  # A change through Admin REST is refused and the value stays.
  if kcadm update "users/$person" -r "$V2_REALM" -s 'attributes.clubEmail=["ce.baska@yildizskylab.com"]' \
    >"$TEST_STATE_DIR/ce-admin-change.log" 2>&1; then
    fail 'club e-mail: Admin REST changed clubEmail'
  fi
  # A read-modify-write that carries it unchanged (core's person card, its SKY number) goes through.
  kcadm update "users/$person" -r "$V2_REALM" -s firstName=Kulup >/dev/null \
    || fail 'club e-mail: a read-modify-write carrying the unchanged clubEmail was refused'
  # A whole representation without it keeps it too.
  kcadm get "users/$person" -r "$V2_REALM" -c | jq -c 'del(.attributes.clubEmail)' \
    | kcadm update "users/$person" -r "$V2_REALM" -n -f - >/dev/null \
    || fail 'club e-mail: a whole representation without clubEmail was refused'
  stored=$(kcadm get "users/$person" -r "$V2_REALM" -c)
  json_assert "$stored" '.attributes.clubEmail == [$a] and .firstName == "Kulup" and .email == $p' \
    'club e-mail: an Admin REST write changed or dropped clubEmail' --arg a "$CE_ADDRESS" --arg p "$CE_PRIMARY"

  # The wrong password's answer for the person's username: what every refusal below must look like.
  lbe_attempt ce-wrong-password ce-kisi "$LBE_WRONG_PASSWORD" "$client_secret"
  [[ $LBE_STATUS == 200 ]] || fail "club e-mail wrong password: expected HTTP 200, got $LBE_STATUS"
  reference=$(lbe_answer "$LBE_BODY")
  kcadm delete "attack-detection/brute-force/users/$person" -r "$V2_REALM" >/dev/null

  # The Club e-mail signs in, in any case and with spaces around it; no token and no userinfo
  # answer carries it.
  lbe_expect_signed_in_as ce-club ' CE.Kisi@YildizSkyLab.COM ' "$client_secret" "$person"
  userinfo=$(curl --fail --silent --show-error -H "Authorization: Bearer $V2_ACCESS_TOKEN" \
    "http://localhost:18080/realms/$V2_REALM/protocol/openid-connect/userinfo")
  json_assert "$userinfo" '.sub == $sub' 'club e-mail: userinfo did not answer for the person' --arg sub "$person"
  for payload in "$V2_ID_PAYLOAD" "$V2_ACCESS_PAYLOAD" "$userinfo"; do
    json_assert "$payload" '([paths | .[] | strings] | index("clubEmail")) == null and ([.. | strings | ascii_downcase] | index($a)) == null' \
      'club e-mail: a token or userinfo carries the Club e-mail' --arg a "$CE_ADDRESS"
  done

  # The person's own Account REST: they see it and cannot change it.
  account=$(curl --fail --silent --show-error -H "Authorization: Bearer $V2_ACCESS_TOKEN" -H 'Accept: application/json' \
    "http://localhost:18080/realms/$V2_REALM/account/")
  json_assert "$account" '.attributes.clubEmail == [$a]' 'club e-mail: Account REST does not show the Club e-mail' \
    --arg a "$CE_ADDRESS"
  changed=$(jq -c '.attributes.clubEmail = ["ce.baska@yildizskylab.com"]' <<<"$account")
  status=$(curl --silent --show-error --output "$TEST_STATE_DIR/ce-account-change.body" --write-out '%{http_code}' \
    -X POST -H "Authorization: Bearer $V2_ACCESS_TOKEN" -H 'Content-Type: application/json' --data-binary "$changed" \
    "http://localhost:18080/realms/$V2_REALM/account/")
  [[ $status == 400 ]] || fail "club e-mail: Account REST answered a change of clubEmail with HTTP $status"
  grep -Fq clubEmail "$TEST_STATE_DIR/ce-account-change.body" \
    || { cat "$TEST_STATE_DIR/ce-account-change.body" >&2; fail 'club e-mail: the Account REST refusal does not name clubEmail'; }
  json_assert "$(kcadm get "users/$person" -r "$V2_REALM" -c)" '.attributes.clubEmail == [$a]' \
    'club e-mail: Account REST changed clubEmail' --arg a "$CE_ADDRESS"

  # sky-account's identity reads it.
  identity=$(curl --fail --silent --show-error -H "Authorization: Bearer $V2_ACCESS_TOKEN" -H 'Accept: application/json' \
    "http://localhost:18080/realms/$V2_REALM/sky-account/v1/identity")
  json_assert "$identity" '.clubEmail == $a and .email == $p and .primary == "personal"' \
    'club e-mail: the sky-account identity does not carry the Club e-mail' --arg a "$CE_ADDRESS" --arg p "$CE_PRIMARY"

  # Names nobody: two accounts, a value off the club's domain, a service account, a look-alike domain.
  shared_a=$(lbe_create_person ce-ortak-a ce.ortak-a@example.invalid "$LBE_PASSWORD")
  shared_b=$(lbe_create_person ce-ortak-b ce.ortak-b@example.invalid "$LBE_OTHER_PASSWORD")
  club_email_write "$V2_REALM" "$shared_a" "$CE_SHARED"
  club_email_write "$V2_REALM" "$shared_b" "$CE_SHARED"
  ce_expect_nobody ce-shared-a "$CE_SHARED" "$LBE_PASSWORD" "$client_secret" "$reference" ce-ortak-a ce-ortak-b
  ce_expect_nobody ce-shared-b "$CE_SHARED" "$LBE_OTHER_PASSWORD" "$client_secret" "$reference" ce-ortak-a ce-ortak-b
  outside=$(lbe_create_person ce-disari ce.disari-personal@example.invalid "$LBE_PASSWORD")
  club_email_write "$V2_REALM" "$outside" "$CE_OUTSIDE"
  ce_expect_nobody ce-outside "$CE_OUTSIDE" "$LBE_PASSWORD" "$client_secret" "$reference" ce-disari
  kcadm create clients -r "$V2_REALM" -s clientId=ce-servis -s publicClient=false \
    -s serviceAccountsEnabled=true -s standardFlowEnabled=false >/dev/null
  service_client=$(kcadm get clients -r "$V2_REALM" -q clientId=ce-servis -c | jq -r '.[0].id')
  service_user=$(kcadm get "clients/$service_client/service-account-user" -r "$V2_REALM" -c | jq -r .id)
  club_email_write "$V2_REALM" "$service_user" "$CE_SERVICE"
  ce_expect_nobody ce-service "$CE_SERVICE" "$LBE_PASSWORD" "$client_secret" "$reference" service-account-ce-servis
  # A fullwidth y: Keycloak's validator would take it, a mail server would deliver it to the club.
  ce_expect_nobody ce-look-alike "ce.kisi@$(printf '\357\275\231')ildizskylab.com" "$LBE_PASSWORD" "$client_secret" "$reference" ce-kisi
  for attempt in "$person" "$shared_a" "$shared_b" "$outside"; do
    kcadm delete "attack-detection/brute-force/users/$attempt" -r "$V2_REALM" >/dev/null
  done

  # "Şifremi unuttum": the link goes to the Primary e-mail, never to the club address; the page
  # is the one an unknown address gets and names neither.
  [[ -z $(ce_reset_mail_tasks) ]] || fail 'club e-mail: SkyNotify already holds reset mails for this stage'
  rbe_reset ce-reset-nobody ce.kimse@yildizskylab.com "$client_secret"
  [[ $RBE_STATUS == 200 ]] || fail "club e-mail reset of an unknown address: expected HTTP 200, got $RBE_STATUS"
  reference=$(lbe_answer "$RBE_BODY")
  rbe_reset ce-reset-club CE.Kisi@YildizSkyLab.com "$client_secret"
  rbe_expect_answer 'club e-mail reset' "$reference" ce-kisi
  [[ $RBE_BODY != *"$CE_PRIMARY"* ]] || fail 'club e-mail: the reset page shows the Primary e-mail'
  json_assert "$(rbe_last_event SEND_RESET_PASSWORD)" '.userId == $sub and .details.username == "CE.Kisi@YildizSkyLab.com" and .details.email == $p' \
    'club e-mail: the reset by the Club e-mail did not go to the Primary e-mail' --arg sub "$person" --arg p "$CE_PRIMARY"
  # Without a Primary e-mail Keycloak mails nothing; the page is the same.
  no_primary=$(kcadm create users -r "$V2_REALM" -i -s username=ce-primarysiz -s enabled=true -s firstName=Kulup -s lastName=Fixture)
  club_email_write "$V2_REALM" "$no_primary" "$CE_NO_PRIMARY"
  rbe_reset ce-reset-no-primary "$CE_NO_PRIMARY" "$client_secret"
  rbe_expect_answer 'club e-mail reset without a Primary e-mail' "$reference" ce-primarysiz
  json_assert "$(rbe_last_event RESET_PASSWORD_ERROR)" '.error == "invalid_email" and .userId == $sub' \
    'club e-mail: a reset without a Primary e-mail did not stop at Keycloak'"'"'s invalid_email' --arg sub "$no_primary"
  rbe_reset ce-reset-shared "$CE_SHARED" "$client_secret"
  rbe_expect_answer 'club e-mail of two accounts, reset' "$reference" ce-ortak-a ce-ortak-b
  # Exactly one reset mail, to the Primary e-mail; nothing to a club address.
  for attempt in $(seq 1 45); do
    tasks=$(ce_reset_mail_tasks)
    [[ -n $tasks ]] && break
    sleep 1
  done
  sleep 2
  tasks=$(ce_reset_mail_tasks)
  json_assert "$(jq -s -c '[.[].recipient_email]' <<<"$tasks")" '. == [$p]' \
    "club e-mail: the reset mails went to $(jq -s -c '[.[].recipient_email]' <<<"$tasks")" --arg p "$CE_PRIMARY"
  skynotify_fixture_records \
    | jq -s -e '[.[] | select(.event == "mail_task" and ((.recipient_email // "") | ascii_downcase | endswith("@yildizskylab.com")) and ((.recipient_email // "") | ascii_downcase | startswith("ce.")))] | length == 0' >/dev/null \
    || fail 'club e-mail: a mail of this stage went to a club address'

  # A person without a Club e-mail reads null.
  v2_login_account_center ce-without "$LBE_PASSWORD" "$client_secret" ce-disari
  identity=$(curl --fail --silent --show-error -H "Authorization: Bearer $V2_ACCESS_TOKEN" -H 'Accept: application/json' \
    "http://localhost:18080/realms/$V2_REALM/sky-account/v1/identity")
  json_assert "$identity" '.clubEmail == null' \
    'club e-mail: a stored value off the club domain was read as a Club e-mail'

  for attempt in "$person" "$shared_a" "$shared_b" "$outside" "$no_primary"; do
    kcadm delete "users/$attempt" -r "$V2_REALM" >/dev/null
  done
  kcadm delete "clients/$service_client" -r "$V2_REALM" >/dev/null
  printf '    clubEmail: nobody edits it; signs in; two holders, off-domain, service account, look-alike name nobody; reset to the Primary; identity\n'
}
