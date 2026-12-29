#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit

umask 077

KCADM=${KCADM_BIN:-/opt/keycloak/bin/kcadm.sh}
JAVA_BIN=${JAVA_BIN:-java}
# The session (config/ReconcileSession.java, started by config/reconcile-session.sh): every kcadm
# call (reads and writes; the login aside) and every ReconcileJson call of the run in one JVM. A
# kcadm.sh call starts a JVM of its own, and a whole reconciliation made some two hundred of them
# (about 8.5 minutes in production, 2026-10-27). The session runs each call as that JVM's main would,
# and session_call gives back the same bytes on stdout and stderr, in the same order, and the same
# exit status, so every line, warning, dry run line and exit status of the run stays the same
# (tests/run-integration.sh compares whole runs both ways, and the realm a writing run leaves).
# KEYCLOAK_RECONCILE_SESSION: on (the default; a JVM per call when the session cannot start), off (a
# JVM per call: as before, the rollback and the comparison base) or required (on, but the run stops
# when the session cannot start; the tests). With a KCADM_BIN (the tests' injected kcadm failures)
# every call keeps its own JVM, whatever this says. The operator scripts role-groups.sh,
# leader-app-roles.sh and app-assignments.sh, which this one runs as steps, take the same variable.
SESSION_MODE=${KEYCLOAK_RECONCILE_SESSION:-on}
KEYCLOAK_LIB_DIR=${KEYCLOAK_LIB_DIR:-/opt/keycloak/lib/lib/main}
CONFIG_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ADMIN_URL=${KEYCLOAK_ADMIN_URL:-http://keycloak:8080}
TARGET_REALM=${KEYCLOAK_REALM:-e-skylab}
BASE_URL=${ACCOUNT_CENTER_BASE_URL:-https://my.yildizskylab.com}
REQUIRE_PRODUCTION_HOST=${ACCOUNT_CENTER_REQUIRE_PRODUCTION_HOST:-false}
CONFIG_CLIENT_ID=${KEYCLOAK_CONFIG_CLIENT_ID:-account-center-config}
PASSKEY_RP_ID=${KEYCLOAK_PASSKEY_RP_ID:-yildizskylab.com}
PASSKEY_EXTRA_ORIGINS=${KEYCLOAK_PASSKEY_EXTRA_ORIGINS:-https://my.yildizskylab.com}
# Realm attribute that records (ISO-8601 UTC) when the passwordless relying party id last
# changed; cleanup-legacy-passkeys.sh uses it as the cutover and refuses a later one.
PASSKEY_SWITCH_ATTRIBUTE=skylab.passkeyRpIdSwitchedAt
CLIENT_ID=account-center
# The retired client-specific browser flow of the native handoff; removed on sight. The handoff now
# lives in Keycloak's sky-handoff provider (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md).
LEGACY_FLOW_ALIAS=account-center-browser
# The realm browser flow signs in with the SKY LAB username/password form, which also takes
# the School and Personal e-mail. KEYCLOAK_PASSWORD_FORM=auth-username-password-form puts
# Keycloak's own form back (the rollback; run it before going back to an image without the
# SKY LAB form, or every password login of the realm fails).
BROWSER_FLOW_ALIAS='browser plus passkey'
STOCK_PASSWORD_FORM=auth-username-password-form
SKY_PASSWORD_FORM=sky-username-password-form
PASSWORD_FORM=${KEYCLOAK_PASSWORD_FORM:-$SKY_PASSWORD_FORM}
# The first step of the realm's reset credentials flow ("Şifremi unuttum") finds the person by
# the same identifiers as the password form; the mail still goes to the Primary e-mail.
# KEYCLOAK_RESET_CHOOSE_USER=reset-credentials-choose-user puts Keycloak's own step back (the
# rollback; run it before going back to an image without the SKY LAB step, or every reset-password
# request of the realm fails). A realm bound to Keycloak's built-in flow moves to an editable copy.
RESET_FLOW_COPY_ALIAS='sky reset credentials'
STOCK_RESET_CHOOSE_USER=reset-credentials-choose-user
SKY_RESET_CHOOSE_USER=sky-reset-credentials-choose-user
RESET_CHOOSE_USER=${KEYCLOAK_RESET_CHOOSE_USER:-$SKY_RESET_CHOOSE_USER}
# A person with an OTP authenticator proves it on the reset: the realm's reset credentials flow
# asks for the code of the registered authenticator (auth-otp-form, "verify") in the place of
# Keycloak's reset-otp, which asks every such person to set up a new authenticator and keeps the
# old one. The condition of the subflow (user configured) is Keycloak's: a person without OTP is
# never asked. KEYCLOAK_RESET_OTP_STEP=reset puts Keycloak's step back (the rollback). Only an
# editable flow (the copy made for the SKY LAB choose-user step) changes; Keycloak's built-in flow is never touched.
STOCK_RESET_OTP_STEP=reset-otp
VERIFY_RESET_OTP_STEP=auth-otp-form
RESET_OTP_STEP=${KEYCLOAK_RESET_OTP_STEP:-verify}
# Set by reconcile_reset_otp_step when the OTP step is in place but never runs; every other step
# still runs, then the reconciliation ends with exit status 3 instead of reporting success.
RESET_OTP_UNGUARDED=''
# A new account opened by a first YTÜ login starts with the School e-mail as its verified Primary
# e-mail (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md, decision 5). The realm's first broker login flow moves to an
# editable copy of Keycloak's built-in one (FIRST_BROKER_FLOW_COPY_ALIAS) that runs the SKY LAB step
# sky-ytu-first-login before the review profile step, shows the review profile page only when a
# required field is missing, and never verifies an existing account by a mailed link: an existing
# account is confirmed only by signing in again (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0044-two-e-mails-per-person-either-signs-in-primary-is-chosen.md).
# Turning it on is an explicit KEYCLOAK_YTU_FIRST_LOGIN=on run (realm by realm: sandbox first);
# KEYCLOAK_YTU_FIRST_LOGIN=off binds the realm back to the built-in flow (the rollback; run it
# before going back to an image without the SKY LAB step, or every first YTÜ login fails). The
# copy stays. The default, keep, leaves the binding as it is and only keeps an already bound copy
# in shape, so a full reconciliation never turns the feature on or off. An identity provider with its own first login flow override ignores the realm
# binding; the reconciler identity cannot read identity providers, so an operator session
# (KEYCLOAK_RECONCILE_ONLY=first-broker-login) makes OBS follow the realm binding once.
# Production's OBS has its own override, YTU_IDP_LEGACY_FIRST_BROKER_FLOWS: an Admin Console
# duplicate of the built-in flow (first named "first broker login kopyasi", then renamed), made by
# hand before 2026-09-21. With on, the operator session removes it too, but only while that flow has
# the built-in flow's shape (see reconcile_ytu_idp_first_login_flow); the flow itself stays, and
# off writes the override back from the note on OBS (YTU_IDP_PREVIOUS_FLOW_SETTING).
FIRST_BROKER_FLOW_BUILT_IN='first broker login'
FIRST_BROKER_FLOW_COPY_ALIAS='sky first broker login'
YTU_FIRST_LOGIN_STEP=sky-ytu-first-login
YTU_IDP_ALIAS=OBS
YTU_IDP_LEGACY_FIRST_BROKER_FLOWS=('first broker login for obs' 'first broker login kopyasi')
YTU_IDP_PREVIOUS_FLOW_SETTING=skyFirstLoginFlowBeforeYtuStep
REVIEW_PROFILE_SETTING=update.profile.on.first.login
YTU_FIRST_LOGIN=${KEYCLOAK_YTU_FIRST_LOGIN:-keep}
# The operator step KEYCLOAK_RECONCILE_ONLY=broker-flows owns
# two broker flows production had made by hand (runbook §22).
#   - OBS's post broker login flow POST_BROKER_FLOW_ALIAS (its production name), which runs after
#     every YTÜ login: the passkey offer (POST_BROKER_OFFER_STEP, REQUIRED) and nothing else. The
#     hand-made flow also held a CONDITIONAL subflow POST_BROKER_DEAD_SUBFLOW (a role condition,
#     DISABLED, and auth-otp-form). Keycloak 26.7.4 counts only enabled conditions of a CONDITIONAL
#     subflow and skips one without any (DefaultAuthenticationFlow.isConditionalSubflowDisabled), so
#     it never asked anyone for an OTP; the step removes it, and refuses (nothing changed, exit 1)
#     while any condition in it is enabled or it is REQUIRED: then removing it would change who is
#     asked. Any other step in the flow is refused the same way.
#   - BROKER_FLOWS_TO_DELETE: hand-made first broker login duplicates no identity provider uses. Each
#     is deleted only while nothing binds it (a realm binding, an identity provider's first or post
#     broker login flow, a client's flow override); a bound one stops the step (exit 1, nothing
#     deleted).
# Only an operator session reads identity providers, so this is an operator step; with
# KEYCLOAK_RECONCILE_CHECK=true it is a dry run ("would ..." lines, nothing written).
POST_BROKER_FLOW_ALIAS=post-broker-passkey-offer
POST_BROKER_OFFER_STEP=passkey-offer-authenticator
POST_BROKER_DEAD_SUBFLOW='cond 2fa'
BROKER_FLOWS_TO_DELETE=('first broker login + http ')
# At a first Microsoft login the person may optionally prove they already have an account, which
# links the two (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md, decision 4). Installing the image
# never enables this flow. Explicit on/off only edits our existing first-broker-login copy.
EXISTING_ACCOUNT_PROMPT=${KEYCLOAK_EXISTING_ACCOUNT_PROMPT:-keep}
# Once, at the end of a first YTÜ login that opened an account with the School
# e-mail as its Primary e-mail, sky-ytu-first-login puts the SPI's required action
# sky-personal-email-offer on the sign-in session ("Kişisel e-postanı ekle": address, code, or
# "Şimdilik geç"). The realm runs it only while the action is registered and enabled.
# KEYCLOAK_PERSONAL_EMAIL_OFFER=on registers and enables it (realm by realm: sandbox first), off
# disables it (the rollback; run it before going back to an image without the action). The default,
# keep, changes nothing, so a full reconciliation never turns the offer on or off. It is never a
# default action (that would put it on every new account).
PERSONAL_EMAIL_OFFER_ACTION=sky-personal-email-offer
PERSONAL_EMAIL_OFFER_NAME='SKY LAB personal e-mail offer (first YTÜ login)'
PERSONAL_EMAIL_OFFER=${KEYCLOAK_PERSONAL_EMAIL_OFFER:-keep}
# "Bu cihazda oturumum açık kalsın mı?" (Microsoft's "Stay signed in?"):
# at the end of every YTÜ login the SPI's required action sky-stay-signed-in asks once
# whether the new session stays signed in on this device ("Evet, açık kalsın": a remember-me session;
# "Hayır": an ordinary one), with a warning against yes on a shared computer. The password form's
# "Beni hatırla" box is unchanged. KEYCLOAK_STAY_SIGNED_IN=on registers and enables it and runs it
# after every other required action (realm by realm: sandbox first), off disables it (the rollback;
# run it before going back to an image without the action). The default, keep, changes nothing, so a
# full reconciliation never turns the question on or off.
STAY_SIGNED_IN_ACTION=sky-stay-signed-in
STAY_SIGNED_IN_NAME='SKY LAB stay signed in (after a YTÜ login)'
STAY_SIGNED_IN=${KEYCLOAK_STAY_SIGNED_IN:-keep}
# An account whose Primary e-mail is on the club's domain (yildizskylab.com and its subdomains) meets the SPI's required action
# sky-club-primary at its next sign-in, before every other page ("Birincil e-postanı değiştir"; no
# skip): the School or Personal e-mail, or a new Personal e-mail proven with a code, becomes the
# Primary e-mail. The action puts itself on the sign-in session (never on the user) while the
# Primary e-mail is on the club's domain. KEYCLOAK_CLUB_PRIMARY_CHANGE=on registers and enables it and
# runs it before every other required action (realm by realm: sandbox first), off disables it (the
# rollback; run it before going back to an image without the action). The default, keep, changes
# nothing and only reports when it no longer comes first. Also the operator step
# KEYCLOAK_RECONCILE_ONLY=club-primary. Decided in https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md (addendum of 2026-12-03,
# decision 7).
CLUB_PRIMARY_ACTION=sky-club-primary
CLUB_PRIMARY_NAME='SKY LAB Primary e-mail off the club domain'
CLUB_PRIMARY=${KEYCLOAK_CLUB_PRIMARY_CHANGE:-keep}
# "E-postayla devam et": sign in with a code mailed to the Primary e-mail (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md,
# decision 2; "Login code" in e-skylab's glossary CONTEXT.md). With
# KEYCLOAK_EMAIL_CODE_LOGIN=on the realm's browser flow gets the ALTERNATIVE subflow
# EMAIL_CODE_FLOW_ALIAS next to the password form's subflow: the SPI step sky-email-code (address or
# username, then the code mailed to the Primary e-mail), Keycloak's conditional OTP (a person with TOTP
# is asked for it after the code) and the passkey offer. The login theme offers it only while the
# subflow is there. off makes the subflow DISABLED (the rollback; the password and passkey paths never
# change; run it before going back to an image without the step). The default, keep, only reports, so
# a full reconciliation never turns it on or off. Realm by realm (sandbox first), also as an operator
# step (KEYCLOAK_RECONCILE_ONLY=email-code-login).
EMAIL_CODE_LOGIN=${KEYCLOAK_EMAIL_CODE_LOGIN:-keep}
# Set by reconcile_email_code_login (keep) when the subflow runs but may no longer ask a person with
# TOTP for it after the code (an Admin Console change; the security review keeps TOTP required
# after the code for whoever has one). Like
# RESET_OTP_UNGUARDED, every other step still runs, then the run ends with exit status 3. The SPI
# step refuses such a person meanwhile (OtpAfterCode).
EMAIL_CODE_UNGUARDED=''
EMAIL_CODE_STEP=sky-email-code
EMAIL_CODE_FLOW_ALIAS='sky email code'
EMAIL_CODE_OTP_FLOW_ALIAS='sky email code conditional otp'
# Self-registration: a person without an account signs up with a mailed code (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md,
# decision 1; "Self-registration" in e-skylab's glossary CONTEXT.md). With
# KEYCLOAK_EMAIL_CODE_SIGN_UP=on the realm's sky-email-code step gets its sign-up setting (Keycloak's
# authenticator config EMAIL_CODE_SIGN_UP_CONFIG_ALIAS, EMAIL_CODE_SIGN_UP_SETTING=true): an e-mail
# address without an account is mailed a sign-up code and the right code opens the sign-up form (SPI
# 1.22.0). off sets it to false (the rollback; sign-in codes are not touched). The default, keep, only
# reports, so a full reconciliation never turns sign-up on or off. Realm by realm (sandbox first); it
# needs the step (KEYCLOAK_EMAIL_CODE_LOGIN=on, which may run in the same call). Also part of the
# operator step KEYCLOAK_RECONCILE_ONLY=email-code-login. Keycloak's own registration page
# (registrationAllowed) stays off whatever this says. In production it goes on only after
# tickets 11 and 12 are live (spec §10).
EMAIL_CODE_SIGN_UP=${KEYCLOAK_EMAIL_CODE_SIGN_UP:-keep}
EMAIL_CODE_SIGN_UP_SETTING=sign-up
EMAIL_CODE_SIGN_UP_CONFIG_ALIAS='sky email code sign-up'
PASSKEY_OFFER_STEP=passkey-offer-authenticator
# Registration-only continuation. keep never mutates this feature; on activates the realm flag
# only after the email child-flow leaf and session-only required action have been read back.
AFTER_SIGN_UP=${KEYCLOAK_AFTER_SIGN_UP:-keep}
AFTER_SIGN_UP_ATTRIBUTE=skyAfterSignUpEnabled
AFTER_SIGN_UP_STEP=sky-after-login
AFTER_SIGN_UP_ACTION=sky-sign-up-credentials
SCOPE_NAME=account-center-account-api
CORE_SCOPE_NAME=account-center-core-claims
SKYAPP_CLIENT_ID=skyapp
SKYAPP_SCOPE_NAME=skyapp-account-center-audience
# sky-app calls core with the person's own skyapp token (/v1/users/me, tickets, SkyPass, check-in,
# media, team pages; core-backend docs/sky-app-team-workspace.md), and core wants aud core on every
# Bearer. skyapp keeps its full scope, so a person gets aud core only through audience-resolve of a
# core role (a Privileged group's); a member without one has none: a fixed Audience mapper, as
# skyforms' and the sites'.
SKYAPP_CORE_SCOPE_NAME=skyapp-core-audience
# Login clients whose access token must name the API they call in aud (made by hand in
# production first, adopted here by name; see reconcile_login_client_audience).
FRONTEND_MAIN_CLIENT_ID=frontend-main
FRONTEND_MAIN_SCOPE_NAME=frontend-main-core-audience
FRONTEND_ARGE_CLIENT_ID=frontend-arge
FRONTEND_ARGE_SCOPE_NAME=frontend-arge-core-audience
SKYFORMS_CLIENT_ID=skyforms
SKYFORMS_SCOPE_NAME=skyforms-forms-audience
SKYFORMS_GROUPS_SCOPE_NAME=skyforms-groups
# forms-frontend calls core with the person's own skyforms token (the person picker, /v1/groups),
# and core wants aud core. Members got it only through audience-resolve
# of core roles some composite or default role gave them, which the role clean-up takes away: a
# fixed Audience mapper, as frontend-main's.
SKYFORMS_CORE_SCOPE_NAME=skyforms-core-audience
# Login clients whose token is narrowed to the APIs their app calls, so it stays small and holds only
# what the app needs (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md; see
# reconcile_login_clients). skycms-audience is the realm scope that puts inscribed's audience into
# the Site clients' tokens: the event sites' clients (site-clients.sh) and skyapp
# (skyapp-cms-editor.sh) carry it too. It has two writers: this step, which must not turn the full
# scope off without it, and site-clients.sh --shared-scope, which repairs it alone before a release.
# Both write the same attributes and the same mapper (config/skycms-audience-mappers.json is
# site-clients.sh's audience_mapper_body); tests/login-clients.sh proves that neither changes what
# the other wrote. They differ only on another mapper in the scope: this step prunes it, as in every
# scope it owns, while site-clients.sh stops on a foreign audience. SkyNotify's login client is also
# SkyNotify's API client (SKYNOTIFY_CLIENT_ID, mailer-client-contract.sh): its own scope names it as the
# audience.
SKYCMS_SCOPE_NAME=skycms-audience
SKYNOTIFY_SCOPE_NAME=skynotify-api-audience
# The SkyNotify UI calls core with the person's own skynotify token (GET /v1/users/me/shell: the app
# launcher and the profile photo; sky_lab_genel urun-gecisi 2026-12-06), and core wants aud core on
# every Bearer. skynotify is a public client (PKCE) whose token reaches the browser: with aud core it
# is in sky-app's risk class (a person's token that core accepts, held on the device). skynotify's full scope is off, so audience-resolve never adds core: a fixed Audience
# mapper in its own scope, as the admin panel's core-audience. Not in skynotify-api-audience, which
# skyapp shares (reconcile_skyapp_audience).
SKYNOTIFY_CORE_SCOPE_NAME=skynotify-core-audience
# The SkyNotify UI's addresses (product hostnames are English: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0090-product-hostnames-are-english-proper-names-stay-old-names-are-deleted.md):
# notify.yildizskylab.com,
# sandbox-notify. in the sandbox realm, where local development (next dev on http://localhost:3000)
# also signs in; production has no localhost. The old iletisim. and mail. names are not kept, not
# even as redirects (see reconcile_skynotify_client_addresses). KEYCLOAK_SKYNOTIFY_UI_ORIGINS overrides
# the list (space-separated origins, the first one the UI's own: rootUrl and baseUrl), for a rollback
# to the old name, for example "https://iletisim.yildizskylab.com"; mail. (sandbox-mail.) is not one:
# it belongs to SkyMail now (runbook §37), and two clients must not share an origin.
# http://localhost is refused outside the sandbox realm.
if [[ $TARGET_REALM == e-skylab-sandbox ]]; then
  SKYNOTIFY_UI_ORIGINS_DEFAULT='https://sandbox-notify.yildizskylab.com http://localhost:3000'
else
  SKYNOTIFY_UI_ORIGINS_DEFAULT=https://notify.yildizskylab.com
fi
# check_ui_origins VARIABLE ORIGIN...: the origins of a UI's login client (VARIABLE names the setting
# in the messages); anything but an https origin without a path, or http://localhost:PORT in the
# sandbox realm, stops the run before anything is read (exit 2).
check_ui_origins() {
  local variable=$1 origin
  shift
  if [[ $# == 0 ]]; then
    printf '%s must name at least one origin\n' "$variable" >&2
    exit 2
  fi
  for origin in "$@"; do
    if [[ $origin =~ ^https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
      continue
    fi
    if [[ $origin =~ ^http://localhost:[0-9]{1,5}$ && $TARGET_REALM == e-skylab-sandbox ]]; then
      continue
    fi
    printf '%s: %s is not an https origin without a path (http://localhost:PORT only in e-skylab-sandbox)\n' "$variable" "$origin" >&2
    exit 2
  done
}
read -r -a SKYNOTIFY_UI_ORIGINS <<<"${KEYCLOAK_SKYNOTIFY_UI_ORIGINS:-$SKYNOTIFY_UI_ORIGINS_DEFAULT}"
check_ui_origins KEYCLOAK_SKYNOTIFY_UI_ORIGINS ${SKYNOTIFY_UI_ORIGINS[@]+"${SKYNOTIFY_UI_ORIGINS[@]}"}
# SkyMail: YK's club addresses and the shared info@ mailbox (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md), its own
# product since SkyNotify took its old names (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md). Its UI
# (skymail-frontend, Next.js with Auth.js) is a BFF: the login client skymail is confidential, the code
# is exchanged and the tokens refreshed with the client secret on the UI's server, PKCE (S256) on top;
# the browser never holds a token. The same client is skymail-backend's API audience (its
# KEYCLOAK_CLIENT_ID): the backend takes a token only when aud names skymail and reads the roles of
# resource_access.skymail (skymail:use, skymail:manage, skymail:read, skymail:addresses). Addresses as SkyNotify's:
# mail.yildizskylab.com, sandbox-mail. and local development's http://localhost:3000 in the sandbox
# realm; KEYCLOAK_SKYMAIL_UI_ORIGINS overrides the list (the first origin is rootUrl and baseUrl).
# skymail-service is SkyMail's service account (client credentials only): the new mail notification
# through SkyNotify (skynotify:notifications:send and /v1's gate skynotify:access,
# SKYNOTIFY_SERVICE_ROLE_DEFINITIONS), reading YK's members from core, and writing the Club e-mail through this image's sky-club-email provider (its
# own club-email:write, SKYMAIL_SERVICE_ROLE_DEFINITIONS). See reconcile_skymail_client (runbook §37).
# skymail-exchange-worker is SkyMail's Exchange worker (client credentials only; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md): it
# reads a live Exchange command's record from SkyMail's /v1 (skymail's skymail:exchange,
# SKYMAIL_API_SERVICE_ROLE_DEFINITIONS). See reconcile_skymail_exchange_worker_client.
SKYMAIL_CLIENT_ID=skymail
SKYMAIL_SCOPE_NAME=skymail-api-audience
# SkyMail's BFF calls core with the person's own skymail token (GET /v1/users/me/shell, as SkyNotify's
# above): its own scope with one Audience mapper naming core.
SKYMAIL_CORE_SCOPE_NAME=skymail-core-audience
SKYMAIL_SERVICE_CLIENT_ID=skymail-service
SKYMAIL_EXCHANGE_WORKER_CLIENT_ID=skymail-exchange-worker
if [[ $TARGET_REALM == e-skylab-sandbox ]]; then
  SKYMAIL_UI_ORIGINS_DEFAULT='https://sandbox-mail.yildizskylab.com http://localhost:3000'
else
  SKYMAIL_UI_ORIGINS_DEFAULT=https://mail.yildizskylab.com
fi
read -r -a SKYMAIL_UI_ORIGINS <<<"${KEYCLOAK_SKYMAIL_UI_ORIGINS:-$SKYMAIL_UI_ORIGINS_DEFAULT}"
check_ui_origins KEYCLOAK_SKYMAIL_UI_ORIGINS ${SKYMAIL_UI_ORIGINS[@]+"${SKYMAIL_UI_ORIGINS[@]}"}
# The admin panel's login client; its tokens stay on the panel's server (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md; see
# reconcile_admin_panel_client): admin, superadmin in
# the sandbox realm (as in inscribed-cms-roles.sh); KEYCLOAK_ADMIN_PANEL_CLIENT_ID names another.
if [[ $TARGET_REALM == e-skylab-sandbox ]]; then
  ADMIN_PANEL_CLIENT_ID=${KEYCLOAK_ADMIN_PANEL_CLIENT_ID:-superadmin}
else
  ADMIN_PANEL_CLIENT_ID=${KEYCLOAK_ADMIN_PANEL_CLIENT_ID:-admin}
fi
ADMIN_PANEL_SCOPE_NAME=admin-panel-api-audience
# Seconds the panel's client session lives at most, remember-me or not (see reconcile_admin_panel_client).
ADMIN_PANEL_CLIENT_SESSION_MAX_LIFESPAN=43200
# The API clients whose every role the panel's token may carry (skycms reads the panel's own roles).
ADMIN_PANEL_API_CLIENTS=(core forms)
# Optional client scopes of the panel, for the panel server's token exchange to SkyNotify only (see
# reconcile_admin_panel_skynotify_scopes): the audience, and the person's SkyNotify roles.
ADMIN_PANEL_SKYNOTIFY_AUDIENCE_SCOPE_NAME=admin-panel-skynotify-audience
ADMIN_PANEL_SKYNOTIFY_ROLES_SCOPE_NAME=admin-panel-skynotify-roles
# An operator runs one step with a kcadm session they logged in themselves (the sandbox realm has no
# reconciler identity): KEYCLOAK_RECONCILE_KCADM_CONFIG names that session's kcadm config file, which
# is never deleted here, and KEYCLOAK_RECONCILE_ONLY the step. The whole reconciliation still runs
# only as the scoped reconciler identity, so an operator session requires KEYCLOAK_RECONCILE_ONLY.
OPERATOR_KCADM_CONFIG=${KEYCLOAK_RECONCILE_KCADM_CONFIG:-}
RECONCILE_ONLY=${KEYCLOAK_RECONCILE_ONLY:-}
# KEYCLOAK_RECONCILE_CHECK=true: a dry run. Of the operator's service-roles step (runbook §20), of the
# role-groups, leader-app-roles and tohum-atamalar steps (§26, §27, §33) and of the default-roles step
# (§33): it prints "would ..." for each change and writes nothing. Of the whole reconciliation (the
# reconciler identity, no KEYCLOAK_RECONCILE_ONLY) and of the operator's core-roles, broker-flows
# (§22), login-clients (§21), news-publisher, skymail (§37) and api-docs (§39) steps: every write
# is withheld (see kcadm below): each one is a "[reconcile] would kcadm VERB PATH ..." line instead,
# the step's own lines say what a real run would log, and the run ends with "... is checked; nothing
# was written (N write(s) withheld)." A step that reads back what it would have written (a flow it
# would have copied, say) may then stop the dry run (exit 1): the dry run cannot show that change, and
# the real run must wait for someone to look. The release wizard compares the dry run with its plan
# and runs the real reconciliation only when they match.
# role-groups, leader-app-roles and tohum-atamalar are operator scripts of their own
# (config/role-groups.sh, config/leader-app-roles.sh, config/app-assignments.sh --seed: a dry run by
# default, --apply writes); this step runs the script with the operator's kcadm session and --apply
# unless KEYCLOAK_RECONCILE_CHECK=true. app-assignments (config/app-assignments.sh --check) only reads:
# the code and panel areas of every role mapping (§33).
RECONCILE_CHECK=${KEYCLOAK_RECONCILE_CHECK:-false}
# Event retention, part of account erasure. Keycloak deletes no event with the person core's
# erasure saga removes: CREATE and UPDATE admin events hold the whole user representation
# (e-mail, names, school and personal e-mail), DELETE holds the username, LOGIN and LOGIN_ERROR
# user events hold the typed address, and admin events without an expiration are kept forever.
# Both stores therefore expire after 30 days, the period KVKK (Law 6698, art. 13) gives for
# concluding an erasure request. Admin event details stay on: they are the audit trail of who
# changed what. Enabled event types are not managed; of the listeners
# only keycloak-to-rabbitmq is (KEYCLOAK_RABBITMQ_EVENTS below).
EVENT_RETENTION_SECONDS=2592000
EVENT_RETENTION_SETTINGS="{\"eventsEnabled\":true,\"eventsExpiration\":$EVENT_RETENTION_SECONDS,\"adminEventsEnabled\":true,\"adminEventsDetailsEnabled\":true}"
# The admin event expiration is a realm attribute (seconds), read by Keycloak's scheduled task.
ADMIN_EVENTS_EXPIRATION_ATTRIBUTE=adminEventsExpiration
# Keycloak's events go to RabbitMQ like every other service's cross-service events
# (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md, decision 8; docs/keycloak-events-to-rabbitmq.md): the realm's event listener
# RABBITMQ_EVENT_LISTENER, which publishes the event catalog to RabbitMQ. KEYCLOAK_RABBITMQ_EVENTS=on
# adds it to the realm's eventsListeners, off removes it (the rollback); every other listener
# (jboss-logging) stays as it is. The default, keep, only reports, so a release never turns it on or
# off: production turns it on once its broker, its KK_TO_RMQ_* settings and this image are live.
# The sandbox realm is never connected to a broker: the provider's
# connection is one per Keycloak, the production one, so on is refused there before anything is read.
RABBITMQ_EVENTS=${KEYCLOAK_RABBITMQ_EVENTS:-keep}
RABBITMQ_EVENT_LISTENER=keycloak-to-rabbitmq
ACCOUNT_ROLE_ALLOWLIST=(manage-account view-profile manage-account-links)
case $RECONCILE_ONLY in
  '' | admin-panel-client | admin-api | retired-clients | login-clients | core-roles | service-roles | news-publisher | skymail | api-docs | sandbox-skyapp | first-broker-login | broker-flows | email-code-login | club-primary | role-groups | leader-app-roles | default-roles | app-assignments | tohum-atamalar) ;;
  # The step's name before core's service roles became a list.
  media-attach) RECONCILE_ONLY=service-roles ;;
  *)
    printf 'KEYCLOAK_RECONCILE_ONLY must be empty, admin-panel-client, admin-api, retired-clients, login-clients, core-roles, service-roles, news-publisher, skymail, api-docs, sandbox-skyapp, first-broker-login, broker-flows, email-code-login, club-primary, role-groups, leader-app-roles, default-roles, app-assignments or tohum-atamalar, not %s\n' "$RECONCILE_ONLY" >&2
    exit 2
    ;;
esac
case $RECONCILE_CHECK in
  false) ;;
  true)
    # The whole reconciliation (the reconciler identity) or one operator step that has a dry run.
    if [[ -n $RECONCILE_ONLY ]] \
      && [[ ! $RECONCILE_ONLY =~ ^(service-roles|news-publisher|skymail|api-docs|sandbox-skyapp|admin-api|retired-clients|role-groups|leader-app-roles|core-roles|default-roles|broker-flows|login-clients|app-assignments|tohum-atamalar)$ || -z $OPERATOR_KCADM_CONFIG ]]; then
      printf 'KEYCLOAK_RECONCILE_CHECK=true is a dry run of the operator step KEYCLOAK_RECONCILE_ONLY=service-roles (or news-publisher, skymail, api-docs, sandbox-skyapp, admin-api, retired-clients, core-roles, role-groups, leader-app-roles, default-roles, broker-flows, login-clients, tohum-atamalar) with KEYCLOAK_RECONCILE_KCADM_CONFIG only, or of the whole reconciliation with the reconciler identity\n' >&2
      exit 2
    fi
    ;;
  *)
    printf 'KEYCLOAK_RECONCILE_CHECK must be true or false, not %s\n' "$RECONCILE_CHECK" >&2
    exit 2
    ;;
esac
case $RABBITMQ_EVENTS in
  keep | off) ;;
  on)
    if [[ $TARGET_REALM == e-skylab-sandbox ]]; then
      printf 'KEYCLOAK_RABBITMQ_EVENTS=on is refused for e-skylab-sandbox: the sandbox realm is never connected to a broker; nothing was read or changed\n' >&2
      exit 2
    fi
    ;;
  *)
    printf 'KEYCLOAK_RABBITMQ_EVENTS must be keep, on or off, not %s\n' "$RABBITMQ_EVENTS" >&2
    exit 2
    ;;
esac
# sandbox-skyapp writes localhost addresses into a client: refused in every realm but the sandbox's.
if [[ $RECONCILE_ONLY == sandbox-skyapp && $TARGET_REALM != e-skylab-sandbox ]]; then
  printf 'KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp is refused for %s: SkyApp'"'"'s local development client lives in e-skylab-sandbox only; nothing was read or changed\n' \
    "$TARGET_REALM" >&2
  exit 2
fi
if [[ -n $OPERATOR_KCADM_CONFIG ]]; then
  if [[ -z $RECONCILE_ONLY ]]; then
    printf 'KEYCLOAK_RECONCILE_KCADM_CONFIG needs KEYCLOAK_RECONCILE_ONLY: an operator session runs one step; the whole reconciliation runs as %s\n' \
      "$CONFIG_CLIENT_ID" >&2
    exit 2
  fi
  if [[ ! -r $OPERATOR_KCADM_CONFIG ]]; then
    printf 'KEYCLOAK_RECONCILE_KCADM_CONFIG is not a readable kcadm config file: %s\n' "$OPERATOR_KCADM_CONFIG" >&2
    exit 2
  fi
  KCADM_CONFIG=$OPERATOR_KCADM_CONFIG
else
  KCADM_CONFIG=$(mktemp /tmp/account-center-kcadm.XXXXXX)
fi
if [[ $RECONCILE_ONLY =~ ^(default-roles|broker-flows|app-assignments|tohum-atamalar)$ && -z $OPERATOR_KCADM_CONFIG ]]; then
  rm -f "$KCADM_CONFIG"
  printf 'KEYCLOAK_RECONCILE_ONLY=%s is an operator step: set KEYCLOAK_RECONCILE_KCADM_CONFIG (it reads or maps roles of groups and people, or identity providers, which the reconciler identity %s may not)\n' \
    "$RECONCILE_ONLY" "$CONFIG_CLIENT_ID" >&2
  exit 2
fi
if [[ $RECONCILE_ONLY == sandbox-skyapp && -z $OPERATOR_KCADM_CONFIG ]]; then
  rm -f "$KCADM_CONFIG"
  printf 'KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp is an operator step: set KEYCLOAK_RECONCILE_KCADM_CONFIG (the sandbox realm has no reconciler identity)\n' >&2
  exit 2
fi
if [[ $RECONCILE_ONLY == retired-clients && -z $OPERATOR_KCADM_CONFIG ]]; then
  rm -f "$KCADM_CONFIG"
  printf 'KEYCLOAK_RECONCILE_ONLY=retired-clients is an operator step: set KEYCLOAK_RECONCILE_KCADM_CONFIG (it removes realm-management roles from service accounts, which the reconciler identity %s may not)\n' \
    "$CONFIG_CLIENT_ID" >&2
  exit 2
fi
if [[ $RECONCILE_ONLY == role-groups || $RECONCILE_ONLY == leader-app-roles ]]; then
  if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
    rm -f "$KCADM_CONFIG"
    printf 'KEYCLOAK_RECONCILE_ONLY=%s is an operator step: set KEYCLOAK_RECONCILE_KCADM_CONFIG (mapping roles to groups needs user permissions the reconciler identity %s does not have)\n' \
      "$RECONCILE_ONLY" "$CONFIG_CLIENT_ID" >&2
    exit 2
  fi
  operator_step_arguments=(--kcadm-config "$OPERATOR_KCADM_CONFIG")
  [[ $RECONCILE_CHECK == true ]] || operator_step_arguments+=(--apply)
  KEYCLOAK_REALM=$TARGET_REALM KEYCLOAK_ADMIN_URL=$ADMIN_URL \
    exec bash "$CONFIG_DIR/$RECONCILE_ONLY.sh" "${operator_step_arguments[@]}"
fi
WORK_DIR=$(mktemp -d /tmp/account-center-reconcile.XXXXXX)
JSON_TOOL_CLASSPATH=''
ENSURED_SCOPE_ID=''
ACCOUNT_CENTER_UUID=''
PASSKEY_EXTRA_ORIGIN_LIST=()

# shellcheck source=account-center-origin.sh
source "$CONFIG_DIR/account-center-origin.sh"
# shellcheck source=mailer-client-contract.sh
source "$CONFIG_DIR/mailer-client-contract.sh"
# shellcheck source=erasure-client-contract.sh
source "$CONFIG_DIR/erasure-client-contract.sh"
# shellcheck source=reconcile-session.sh
source "$CONFIG_DIR/reconcile-session.sh"

cleanup() {
  stop_session
  if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
    rm -f "$KCADM_CONFIG"
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

log() {
  printf '[reconcile] %s\n' "$1"
}

warn() {
  printf '[reconcile] WARNING: %s\n' "$1" >&2
}

require() {
  local variable_name=$1
  if [[ -z ${!variable_name:-} ]]; then
    printf 'Missing required environment variable: %s\n' "$variable_name" >&2
    exit 1
  fi
}

if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
  require KEYCLOAK_CONFIG_CLIENT_SECRET
fi

case $PASSWORD_FORM in
  "$SKY_PASSWORD_FORM" | "$STOCK_PASSWORD_FORM") ;;
  *)
    printf 'KEYCLOAK_PASSWORD_FORM must be %s (default) or %s (rollback), not %s\n' \
      "$SKY_PASSWORD_FORM" "$STOCK_PASSWORD_FORM" "$PASSWORD_FORM" >&2
    exit 1
    ;;
esac
case $RESET_CHOOSE_USER in
  "$SKY_RESET_CHOOSE_USER" | "$STOCK_RESET_CHOOSE_USER") ;;
  *)
    printf 'KEYCLOAK_RESET_CHOOSE_USER must be %s (default) or %s (rollback), not %s\n' \
      "$SKY_RESET_CHOOSE_USER" "$STOCK_RESET_CHOOSE_USER" "$RESET_CHOOSE_USER" >&2
    exit 1
    ;;
esac
case $RESET_OTP_STEP in
  verify | reset) ;;
  *)
    printf 'KEYCLOAK_RESET_OTP_STEP must be verify (default) or reset (rollback), not %s\n' "$RESET_OTP_STEP" >&2
    exit 1
    ;;
esac
case $YTU_FIRST_LOGIN in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_YTU_FIRST_LOGIN must be keep (default), on or off (rollback), not %s\n' "$YTU_FIRST_LOGIN" >&2
    exit 1
    ;;
esac
case $EXISTING_ACCOUNT_PROMPT in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_EXISTING_ACCOUNT_PROMPT must be keep (default), on or off, not %s\n' "$EXISTING_ACCOUNT_PROMPT" >&2
    exit 1
    ;;
esac
case $PERSONAL_EMAIL_OFFER in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_PERSONAL_EMAIL_OFFER must be keep (default), on or off (rollback), not %s\n' "$PERSONAL_EMAIL_OFFER" >&2
    exit 1
    ;;
esac
case $STAY_SIGNED_IN in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_STAY_SIGNED_IN must be keep (default), on or off (rollback), not %s\n' "$STAY_SIGNED_IN" >&2
    exit 1
    ;;
esac
case $CLUB_PRIMARY in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_CLUB_PRIMARY_CHANGE must be keep (default), on or off (rollback), not %s\n' "$CLUB_PRIMARY" >&2
    exit 1
    ;;
esac
case $EMAIL_CODE_LOGIN in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_EMAIL_CODE_LOGIN must be keep (default), on or off (rollback), not %s\n' "$EMAIL_CODE_LOGIN" >&2
    exit 1
    ;;
esac
case $EMAIL_CODE_SIGN_UP in
  keep | on | off) ;;
  *)
    printf 'KEYCLOAK_EMAIL_CODE_SIGN_UP must be keep (default), on or off (rollback), not %s\n' "$EMAIL_CODE_SIGN_UP" >&2
    exit 1
    ;;
esac
case $AFTER_SIGN_UP in
  keep | on | off) ;;
  *) printf 'KEYCLOAK_AFTER_SIGN_UP must be keep (default), on or off, not %s\n' "$AFTER_SIGN_UP" >&2; exit 1 ;;
esac
session_mode_valid || exit 1

BASE_URL=$(normalize_account_center_base_url \
  "$BASE_URL" \
  "$REQUIRE_PRODUCTION_HOST")

# The dry run of the whole reconciliation, of core-roles, default-roles, broker-flows and
# login-clients (KEYCLOAK_RECONCILE_CHECK=true, see above): every kcadm create, update and delete is withheld. Each one is logged on the
# run's own stderr (file descriptor CHECK_FD, so that a caller that captures or silences the call's
# output, as kcadm_quiet does, cannot hide it) as "[reconcile] would kcadm VERB PATH (-s KEY=VALUE
# ... body)" ("(body)" for a body alone), with a person's id masked; nothing the reconciler writes is secret. A create that asks
# for the new id (-i) answers a placeholder (CHECK_ID_PREFIX<n>), and a read of a path that holds a
# placeholder answers an empty list (an empty object for one resource or a mapping set, nothing in
# CSV), so that a step goes on as if the thing were made and empty. Anything else is read live.
CHECK_WRITES=false
if [[ $RECONCILE_CHECK == true && ( -z $RECONCILE_ONLY || $RECONCILE_ONLY =~ ^(core-roles|default-roles|broker-flows|login-clients|news-publisher|skymail|api-docs|sandbox-skyapp|admin-api|retired-clients)$ ) ]]; then
  CHECK_WRITES=true
fi
CHECK_ID_PREFIX=checked-not-created-
CHECK_FD=8
exec 8>&2
# session_lost writes there too.
SESSION_ERR_FD=$CHECK_FD

check_write() {
  local verb=$1 path=$2 summary='' argument
  shift 2
  while [[ $# -gt 0 ]]; do
    argument=$1
    shift
    case $argument in
      -s) summary="$summary -s ${1:0:160}"; shift ;;
      -b | -f) summary="$summary body"; shift ;;
      -r | -q) shift ;;
      *) ;;
    esac
  done
  printf '%s\n' "$verb $path" >>"$WORK_DIR/check-writes"
  path=$(sed -E 's#users/[0-9a-f-]{36}#users/<person>#g' <<<"$path")
  printf '[reconcile] would kcadm %s %s%s\n' "$verb" "$path" "${summary:+ (${summary# })}" >&"$CHECK_FD"
}

check_placeholder_read() {
  local path=$1 argument csv=false
  for argument in "$@"; do
    [[ $argument != csv ]] || csv=true
  done
  if [[ $csv == true ]]; then
    return 0
  fi
  path=${path%%\?*}
  case ${path##*/} in
    models | default-client-scopes | optional-client-scopes | executions | roles | composites | members | groups \
      | users | children | clients | realm | flows | mappers)
      printf '[]\n' ;;
    *) printf '{}\n' ;;
  esac
}

kcadm() {
  local command=$1
  shift
  # After a lost session not even a dry run's "would kcadm" line follows the reason.
  session_guard
  if [[ $CHECK_WRITES == true ]]; then
    case $command in
      create | update | delete)
        check_write "$command" "$@"
        if [[ $command == create && " $* " == *' -i '* ]]; then
          printf '%s%s\n' "$CHECK_ID_PREFIX" "$(wc -l <"$WORK_DIR/check-writes" | tr -d ' ')"
        fi
        return 0
        ;;
      get)
        if [[ $1 == *"$CHECK_ID_PREFIX"* ]]; then
          check_placeholder_read "$@"
          return 0
        fi
        ;;
    esac
  fi
  session_kcadm "$command" "$@"
}

# The number of writes the dry run withheld so far.
check_writes_withheld() {
  if [[ -f $WORK_DIR/check-writes ]]; then
    wc -l <"$WORK_DIR/check-writes" | tr -d ' '
  else
    printf '0\n'
  fi
}

authenticate() {
  local attempt
  for attempt in $(seq 1 60); do
    if "$KCADM" config credentials \
      --config "$KCADM_CONFIG" \
      --server "$ADMIN_URL" \
      --realm "$TARGET_REALM" \
      --client "$CONFIG_CLIENT_ID" \
      --secret "$KEYCLOAK_CONFIG_CLIENT_SECRET" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  printf 'Keycloak did not become ready for reconciliation\n' >&2
  return 1
}

# The Keycloak image has no jq. ReconcileJson.java is compiled once per run with the JDK
# that ships in the image and gives every comparison real JSON semantics.
compile_json_tool() {
  local jackson_jars=("$KEYCLOAK_LIB_DIR"/com.fasterxml.jackson.core.jackson-*.jar)
  local classpath jar sources=("$CONFIG_DIR/ReconcileJson.java")
  if [[ ! -f ${jackson_jars[0]} ]]; then
    printf 'Jackson libraries were not found under %s\n' "$KEYCLOAK_LIB_DIR" >&2
    return 1
  fi
  classpath=''
  for jar in "${jackson_jars[@]}"; do
    classpath="$classpath$jar:"
  done
  mkdir -p "$WORK_DIR/classes"
  if session_wanted; then
    sources+=("$CONFIG_DIR/ReconcileSession.java")
  fi
  "$JAVA_BIN" -XX:TieredStopAtLevel=1 -XX:+UseSerialGC \
    -m jdk.compiler/com.sun.tools.javac.Main \
    -d "$WORK_DIR/classes" \
    -cp "$classpath" \
    "${sources[@]}" >/dev/null
  JSON_TOOL_CLASSPATH="$WORK_DIR/classes:$classpath"
}

json_tool() {
  if session_takes json "$@"; then
    session_call json "$@"
    return
  fi
  "$JAVA_BIN" -XX:TieredStopAtLevel=1 -XX:+UseSerialGC \
    -cp "$JSON_TOOL_CLASSPATH" ReconcileJson "$@"
}

# kcadm prints informational lines on stderr ("Created new model with id ...", an empty line
# for every JSON read). Keep the reconcile log to its own lines while still surfacing the
# diagnostics of a failed call.
kcadm_quiet() {
  local stderr_file status
  stderr_file=$(mktemp "$WORK_DIR/stderr.XXXXXX")
  if kcadm "$@" 2>"$stderr_file" >/dev/null; then
    status=0
  else
    status=$?
  fi
  if [[ $status != 0 ]]; then
    cat "$stderr_file" >&2
  fi
  rm -f "$stderr_file"
  return "$status"
}

kcadm_json() {
  local stderr_file status
  stderr_file=$(mktemp "$WORK_DIR/stderr.XXXXXX")
  if kcadm get "$@" 2>"$stderr_file"; then
    status=0
  else
    status=$?
  fi
  if [[ $status != 0 ]]; then
    cat "$stderr_file" >&2
  fi
  rm -f "$stderr_file"
  return "$status"
}

# id_from_csv WANTED CSV: the id of the "id,name" line whose name is WANTED (status 1: none).
id_from_csv() {
  local wanted=$1 csv=$2 id name
  while IFS=, read -r id name; do
    if [[ $name == "$wanted" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done <<<"$csv"
  return 1
}

# cached_id_by_name PATH FIELD WANTED WHAT: the id of the PATH entry (clients, client-scopes) whose
# FIELD is WANTED; status 1 when there is none, 2 when the list cannot be read. Each kcadm call starts
# a JVM, and a run looks the same few clients up some twenty times, so the "id,FIELD" list is kept in
# WORK_DIR (a file, since most callers run in a command substitution) and an id found there is used
# again: a run deletes no client, and a client scope only as its last use of that name (the sandbox's
# skyapp-account-center-audience, retire_skyapp_account_center_scope); Keycloak never changes an id. A
# name not in the kept list is read again, because a step of the run may have created it since.
cached_id_by_name() {
  local path=$1 field=$2 wanted=$3 what=$4
  local cache="$WORK_DIR/ids-$path.csv" csv
  if [[ -f $cache ]] && id_from_csv "$wanted" "$(<"$cache")"; then
    return 0
  fi
  if ! csv=$(kcadm get "$path" -r "$TARGET_REALM" \
    --fields "id,$field" \
    --format csv \
    --noquotes); then
    printf 'Failed to read %s while looking up %s\n' "$what" "$wanted" >&2
    return 2
  fi
  printf '%s\n' "$csv" >"$cache"
  id_from_csv "$wanted" "$csv"
}

client_id_by_client_id() {
  cached_id_by_name clients clientId "$1" clients
}

flow_id_by_alias() {
  local wanted=$1
  local flows_csv id alias
  if ! flows_csv=$(kcadm get authentication/flows -r "$TARGET_REALM" \
    --fields id,alias \
    --format csv \
    --noquotes); then
    printf 'Failed to read authentication flows while looking up %s\n' "$wanted" >&2
    return 2
  fi
  while IFS=, read -r id alias; do
    if [[ $alias == "$wanted" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done <<<"$flows_csv"
  return 1
}

client_scope_id_by_name() {
  cached_id_by_name client-scopes name "$1" 'client scopes'
}

client_role_id_by_name() {
  local client_id=$1
  local wanted=$2
  local roles_csv id name
  if ! roles_csv=$(kcadm get "clients/$client_id/roles" -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes); then
    printf 'Failed to read client roles while looking up %s\n' "$wanted" >&2
    return 2
  fi
  while IFS=, read -r id name; do
    if [[ $name == "$wanted" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done <<<"$roles_csv"
  return 1
}

optional_lookup() {
  local result status
  if result=$("$@"); then
    printf '%s\n' "$result"
    return 0
  else
    status=$?
  fi
  if [[ $status == 1 ]]; then
    return 0
  fi
  return "$status"
}

# account-center signs in through the realm's own browser flow. The retired native handoff
# needed a client-specific copy of it (account-center-browser, with the sky-native-handoff
# subflow) bound to the client; the Web handoff in Keycloak (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md) does not. An older deployment is
# brought back here: the client's browser binding is removed, then that flow is deleted
# together with its subflows. Both steps are no-ops once done. Keycloak 26.7.4 refuses to
# delete a flow that something still points to, but only with "unknown_error"; a realm flow
# binding or another client that still uses it stops the run first and is named.
retire_account_center_browser_flow() {
  local live_file overrides flow_id realm_bindings clients_json
  live_file=$(mktemp "$WORK_DIR/client-flow.XXXXXX")
  kcadm_json "clients/$ACCOUNT_CENTER_UUID" -r "$TARGET_REALM" >"$live_file"
  overrides=$(json_tool field authenticationFlowBindingOverrides <"$live_file")
  if [[ $overrides =~ \"browser\"[[:space:]]*:[[:space:]]*\"[^\"]+\" ]]; then
    kcadm update "clients/$ACCOUNT_CENTER_UUID" -r "$TARGET_REALM" \
      -s 'authenticationFlowBindingOverrides.browser=' >/dev/null
    log "client $CLIENT_ID browser flow binding: updated (removed; the realm browser flow applies)"
  else
    log "client $CLIENT_ID browser flow binding: unchanged (the realm browser flow applies)"
  fi

  if flow_id=$(optional_lookup flow_id_by_alias "$LEGACY_FLOW_ALIAS"); then
    :
  else
    return $?
  fi
  if [[ -z $flow_id ]]; then
    log "authentication flow $LEGACY_FLOW_ALIAS: unchanged (absent)"
    return 0
  fi
  # No -c with --fields: kcadm then prints nothing and still exits 0. A map field needs (*), or
  # kcadm returns it empty.
  realm_bindings=$(kcadm_json "realms/$TARGET_REALM" \
    --fields browserFlow,registrationFlow,directGrantFlow,resetCredentialsFlow,clientAuthenticationFlow,dockerAuthenticationFlow,firstBrokerLoginFlow)
  if [[ $realm_bindings == *"\"$LEGACY_FLOW_ALIAS\""* ]]; then
    printf 'A realm flow binding still uses %s; bind the realm to its own flows before this flow can be retired\n' \
      "$LEGACY_FLOW_ALIAS" >&2
    return 1
  fi
  clients_json=$(kcadm_json clients -r "$TARGET_REALM" --fields 'clientId,authenticationFlowBindingOverrides(*)')
  if [[ $clients_json == *"$flow_id"* ]]; then
    printf 'Another client is still bound to %s; unbind it before this flow can be retired\n' \
      "$LEGACY_FLOW_ALIAS" >&2
    return 1
  fi
  kcadm delete "authentication/flows/$flow_id" -r "$TARGET_REALM" >/dev/null
  log "authentication flow $LEGACY_FLOW_ALIAS: deleted (with its retired native handoff subflow)"
}

# Kcadm path segment for a flow alias. Aliases outside this conservative set are refused
# rather than encoded, so an unexpected name can never address another resource.
flow_alias_path() {
  local alias=$1
  if [[ ! $alias =~ ^[A-Za-z0-9._\ -]+$ ]]; then
    printf 'Unsupported characters in authentication flow alias: %s\n' "$alias" >&2
    return 1
  fi
  printf '%s\n' "${alias// /%20}"
}

# Puts authenticator TO in the place of authenticator FROM in FLOW_ALIAS and logs one line
# "NOUN of flow 'FLOW_ALIAS': unchanged|updated (...)" (the SKY LAB password form, the SKY LAB choose-user step,
# the reset credentials OTP step). Admin REST cannot change the provider of an execution, so the
# new one is added under the same parent flow with the same priority (Keycloak orders executions
# by priority alone) and made REQUIRED (Admin REST adds it DISABLED when its factory offers more
# than one requirement, as auth-otp-form and reset-otp do), then the old one is deleted. For that
# moment the flow runs the step twice; there is never a moment without it. ReconcileJson (its
# password-form planner, which names no provider of its own) refuses, and nothing is written,
# unless the flow holds exactly one of the two, REQUIRED, without an authenticator config and with
# a priority none of its siblings shares. A run cut between the writes leaves both side by side,
# which the next run finishes; a DISABLED FROM next to a REQUIRED TO in the same flow (the state an
# Admin Console change leaves) is removed, and so is a DISABLED TO elsewhere next to a REQUIRED
# FROM (that change taken back) before the swap. The flow's other executions are never touched. Keycloak
# refuses any change to a built-in flow, so FLOW_ALIAS must name an editable one.
swap_flow_execution() {
  local flow_alias=$1 from=$2 to=$3 noun=$4
  local flow_path live_file plan_file status action execution_id parent_id priority parent_alias parent_path added_id
  flow_path=$(flow_alias_path "$flow_alias")
  live_file=$(mktemp "$WORK_DIR/flow-execution.XXXXXX")
  plan_file=$(mktemp "$WORK_DIR/flow-execution-plan.XXXXXX")
  kcadm_json "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" >"$live_file"
  if json_tool password-form "$from" "$to" <"$live_file" >"$plan_file"; then
    status=0
  else
    status=$?
  fi
  if [[ $status == 4 ]]; then
    printf "%s of flow '%s' was not changed: the step above explains why\n" "${noun^}" "$flow_alias" >&2
    return 1
  elif [[ $status != 0 ]]; then
    printf "Could not plan the %s of flow '%s' (status %s)\n" "$noun" "$flow_alias" "$status" >&2
    return 1
  fi
  # The third field is the parent flow id for swap and the id of TO for resume.
  IFS=$'\t' read -r action execution_id parent_id priority <"$plan_file"
  case $action in
    unchanged)
      log "$noun of flow '$flow_alias': unchanged ($to)"
      return 0
      ;;
    finish)
      kcadm delete "authentication/executions/$execution_id" -r "$TARGET_REALM" >/dev/null
      log "$noun of flow '$flow_alias': updated (finished an interrupted swap: removed $from next to $to)"
      ;;
    resume)
      kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
        -b "{\"id\":\"$parent_id\",\"requirement\":\"REQUIRED\",\"priority\":$priority}" >/dev/null
      kcadm delete "authentication/executions/$execution_id" -r "$TARGET_REALM" >/dev/null
      log "$noun of flow '$flow_alias': updated (finished an interrupted swap: $to DISABLED -> REQUIRED, removed $from)"
      ;;
    retire)
      kcadm delete "authentication/executions/$execution_id" -r "$TARGET_REALM" >/dev/null
      log "$noun of flow '$flow_alias': updated (removed the DISABLED $from next to the REQUIRED $to)"
      ;;
    discard)
      kcadm delete "authentication/executions/$execution_id" -r "$TARGET_REALM" >/dev/null
      log "$noun of flow '$flow_alias': updated (removed the DISABLED $to next to the REQUIRED $from)"
      swap_flow_execution "$flow_alias" "$from" "$to" "$noun"
      return
      ;;
    swap)
      if [[ $parent_id == - ]]; then
        parent_alias=$flow_alias
      else
        parent_alias=$(kcadm_json "authentication/flows/$parent_id" -r "$TARGET_REALM" | json_tool field alias)
      fi
      parent_path=$(flow_alias_path "$parent_alias")
      added_id=$(kcadm create "authentication/flows/$parent_path/executions/execution" -r "$TARGET_REALM" -i \
        -b "{\"provider\":\"$to\",\"priority\":$priority}")
      # A no-op when the factory already added it REQUIRED (its only requirement).
      kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
        -b "{\"id\":\"$added_id\",\"requirement\":\"REQUIRED\",\"priority\":$priority}" >/dev/null
      kcadm delete "authentication/executions/$execution_id" -r "$TARGET_REALM" >/dev/null
      log "$noun of flow '$flow_alias': updated ($from -> $to in subflow '$parent_alias', priority $priority, REQUIRED)"
      ;;
    *)
      printf "Unexpected %s plan for flow '%s': %s\n" "$noun" "$flow_alias" "$action" >&2
      return 1
      ;;
  esac
  kcadm_json "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" >"$live_file"
  if ! json_tool password-form "$from" "$to" <"$live_file" >"$plan_file" \
    || [[ $(cut -f1 "$plan_file") != unchanged ]]; then
    printf "%s of flow '%s' is not in place after the swap; inspect it in the Admin Console\n" \
      "${noun^}" "$flow_alias" >&2
    return 1
  fi
}

# Puts PASSWORD_FORM in the place of the other username/password form in FLOW_ALIAS
# (default: the SKY LAB form replaces Keycloak's; the rollback swaps it back). The flow's other
# executions (passkey, OTP, passkey offer, organization) are never touched.
reconcile_password_form() {
  local flow_alias=$1 from
  if [[ $PASSWORD_FORM == "$SKY_PASSWORD_FORM" ]]; then
    from=$STOCK_PASSWORD_FORM
  else
    from=$SKY_PASSWORD_FORM
  fi
  swap_flow_execution "$flow_alias" "$from" "$PASSWORD_FORM" 'password form'
}

# Puts RESET_CHOOSE_USER in the place of the other choose-user step in the realm's reset
# credentials flow (default: the SKY LAB step replaces Keycloak's; the rollback swaps it back),
# with swap_flow_execution. Keycloak's built-in "reset credentials" flow cannot be edited: a realm
# still bound to a built-in flow gets an editable copy of it (RESET_FLOW_COPY_ALIAS, made once and
# reused afterwards, even by a run cut short), the swap happens in the copy, and only then is the
# realm bound to the copy, so no request ever meets a half-made flow. The rollback swaps back in
# whichever flow is bound and keeps that binding: the copy then holds exactly Keycloak's steps.
# A realm bound to a built-in flow already runs Keycloak's own step, which the rollback leaves as
# it is. Binding the copy is a realm PUT of that one field, the same kind every realm step makes.
reconcile_reset_choose_user() {
  local from bound bound_path flow_id built_in target rebound
  if [[ $RESET_CHOOSE_USER == "$SKY_RESET_CHOOSE_USER" ]]; then
    from=$STOCK_RESET_CHOOSE_USER
  else
    from=$SKY_RESET_CHOOSE_USER
  fi
  bound=$(kcadm_json "realms/$TARGET_REALM" --fields resetCredentialsFlow | json_tool field resetCredentialsFlow)
  if [[ -z $bound ]]; then
    printf 'The realm has no reset credentials flow binding; nothing was changed\n' >&2
    return 1
  fi
  if flow_id=$(optional_lookup flow_id_by_alias "$bound"); then
    :
  else
    return $?
  fi
  if [[ -z $flow_id ]]; then
    printf "The realm's reset credentials flow '%s' does not exist; nothing was changed\n" "$bound" >&2
    return 1
  fi
  built_in=$(kcadm_json "authentication/flows/$flow_id" -r "$TARGET_REALM" | json_tool field builtIn)
  target=$bound
  if [[ $built_in == true && $RESET_CHOOSE_USER == "$SKY_RESET_CHOOSE_USER" ]]; then
    target=$RESET_FLOW_COPY_ALIAS
    if flow_id=$(optional_lookup flow_id_by_alias "$target"); then
      :
    else
      return $?
    fi
    if [[ -z $flow_id ]]; then
      bound_path=$(flow_alias_path "$bound")
      kcadm create "authentication/flows/$bound_path/copy" -r "$TARGET_REALM" \
        -s "newName=$target" >/dev/null
      log "authentication flow '$target': created (an editable copy of the built-in '$bound')"
    fi
  fi
  swap_flow_execution "$target" "$from" "$RESET_CHOOSE_USER" 'choose-user step'
  if [[ $target == "$bound" ]]; then
    log "realm reset credentials flow binding: unchanged ($bound)"
    return 0
  fi
  kcadm update "realms/$TARGET_REALM" -n -b "{\"resetCredentialsFlow\":\"$target\"}" >/dev/null
  rebound=$(kcadm_json "realms/$TARGET_REALM" --fields resetCredentialsFlow | json_tool field resetCredentialsFlow)
  if [[ $rebound != "$target" ]]; then
    printf "The realm's reset credentials flow is '%s', not '%s', after binding it; inspect it in the Admin Console\n" \
      "$rebound" "$target" >&2
    return 1
  fi
  log "realm reset credentials flow binding: updated ($bound -> $target)"
}

# In the realm's reset credentials flow, the OTP step of Keycloak's
# "Reset - Conditional OTP" subflow (its condition, user configured, stays): auth-otp-form asks a
# person with OTP for the code of the registered authenticator (the default, verify), reset-otp
# is Keycloak's own step (the rollback, reset). Runs after reconcile_reset_choose_user, so the
# realm is already bound to its editable copy; swap_flow_execution makes the change. In verify,
# ReconcileJson otp-guard then checks that the step actually runs (CONDITIONAL subflow on "user
# configured" with no other REQUIRED or CONDITIONAL step, nothing above it DISABLED); if not, a WARNING line replaces the "unchanged" line
# and the run ends with exit status 3 after its other steps. A realm
# still bound to Keycloak's built-in flow (only after a choose-user rollback on a realm that never
# had the copy) runs reset-otp, which cannot be changed there: verify warns, reset has nothing to do.
reconcile_reset_otp_step() {
  local from to bound flow_id built_in swap_lines guard status
  if [[ $RESET_OTP_STEP == verify ]]; then
    from=$STOCK_RESET_OTP_STEP
    to=$VERIFY_RESET_OTP_STEP
  else
    from=$VERIFY_RESET_OTP_STEP
    to=$STOCK_RESET_OTP_STEP
  fi
  bound=$(kcadm_json "realms/$TARGET_REALM" --fields resetCredentialsFlow | json_tool field resetCredentialsFlow)
  if [[ -z $bound ]]; then
    printf 'The realm has no reset credentials flow binding; nothing was changed\n' >&2
    return 1
  fi
  if flow_id=$(optional_lookup flow_id_by_alias "$bound"); then
    :
  else
    return $?
  fi
  if [[ -z $flow_id ]]; then
    printf "The realm's reset credentials flow '%s' does not exist; nothing was changed\n" "$bound" >&2
    return 1
  fi
  built_in=$(kcadm_json "authentication/flows/$flow_id" -r "$TARGET_REALM" | json_tool field builtIn)
  if [[ $built_in == true ]]; then
    if [[ $RESET_OTP_STEP == verify ]]; then
      warn "OTP step of flow '$bound' was not changed: Keycloak's built-in flow cannot be edited and runs $STOCK_RESET_OTP_STEP; a run with the default KEYCLOAK_RESET_CHOOSE_USER binds the realm to '$RESET_FLOW_COPY_ALIAS' first"
    else
      log "OTP step of flow '$bound': unchanged ($STOCK_RESET_OTP_STEP, Keycloak's built-in flow)"
    fi
    return 0
  fi
  # The swap's lines are held back until the guard below has looked at the result.
  swap_lines=$(swap_flow_execution "$bound" "$from" "$to" 'OTP step')
  if [[ $RESET_OTP_STEP == reset ]]; then
    printf '%s\n' "$swap_lines"
    return 0
  fi
  # A step in place proves nothing when its subflow never runs it (an Admin Console change):
  # the subflow must be CONDITIONAL on "user configured" alone, hold no other REQUIRED or CONDITIONAL
  # step (user configured would then need it too) and no enclosing subflow be DISABLED.
  # Otherwise a person with OTP resets by e-mail alone, which the run must not call unchanged.
  if guard=$(kcadm_json "authentication/flows/$(flow_alias_path "$bound")/executions" -r "$TARGET_REALM" \
    | json_tool otp-guard "$to"); then
    printf '%s\n' "$swap_lines"
    return 0
  else
    status=$?
  fi
  if [[ $status != 4 ]]; then
    printf "Could not check the OTP step of flow '%s' (status %s)\n" "$bound" "$status" >&2
    return 1
  fi
  grep -v ': unchanged (' <<<"$swap_lines" || true
  warn "OTP step of flow '$bound': $guard; OTP is not verified on reset as intended"
  RESET_OTP_UNGUARDED="OTP step of flow '$bound': $guard"
}

# The e-mail code subflow of the realm's browser flow (see EMAIL_CODE_LOGIN
# above). ReconcileJson email-code-flow plans it: the subflow belongs next to the password form's
# subflow (in production 'browser plus passkey' forms: passwordless WebAuthn ALTERNATIVE, password flow
# ALTERNATIVE), and is refused, with nothing written, when a REQUIRED or CONDITIONAL execution there
# would keep an ALTERNATIVE from ever running, or when someone added an execution to the subflow by
# hand. on adds what is missing (the subflow DISABLED first, then its parts, then their
# requirements), and only then makes the subflow ALTERNATIVE, so it never runs without its steps; a
# run cut in between is finished by the next one. Every write is read back. The realm's own browser
# flow binding is followed; a realm bound to Keycloak's built-in flow is refused (it cannot be edited).
reconcile_email_code_login() {
  local flow_alias built_in flow_id providers parent_alias subflow_path otp_path was executions
  local changes=()
  flow_alias=$(kcadm_json "realms/$TARGET_REALM" --fields browserFlow | json_tool field browserFlow)
  if [[ -z $flow_alias ]]; then
    if [[ $EMAIL_CODE_LOGIN == keep ]]; then
      warn "realm $TARGET_REALM has no browser flow binding; the e-mail code sign-in step has nothing to report"
      return 0
    fi
    printf 'Realm %s has no browser flow binding\n' "$TARGET_REALM" >&2
    return 1
  fi
  flow_id=$(flow_id_by_alias "$flow_alias")
  built_in=$(kcadm_json "authentication/flows/$flow_id" -r "$TARGET_REALM" | json_tool field builtIn)
  if [[ $built_in == true ]]; then
    if [[ $EMAIL_CODE_LOGIN == on ]]; then
      printf "Realm %s is bound to Keycloak's built-in browser flow '%s', which cannot be edited; nothing was changed\n" \
        "$TARGET_REALM" "$flow_alias" >&2
      return 1
    fi
    log "e-mail code sign-in of flow '$flow_alias': unchanged (Keycloak's built-in flow)"
    return 0
  fi
  # A full reconciliation (keep) never stops on a flow this step could not change: it says why, and
  # when the flow holds the e-mail code step it cannot vouch for the OTP after the code either.
  if [[ $EMAIL_CODE_LOGIN == keep ]]; then
    if ! plan_email_code_flow "$flow_alias" 2>"$WORK_DIR/email-code-keep.err"; then
      warn "e-mail code sign-in of flow '$flow_alias' could not be planned ($(head -n 1 "$WORK_DIR/email-code-keep.err")); KEYCLOAK_EMAIL_CODE_LOGIN=on or off would stop here"
      # Read whole first: grep -q stopping early would fail the pipe under pipefail.
      executions=$(kcadm_json "authentication/flows/$(flow_alias_path "$flow_alias")/executions" -r "$TARGET_REALM")
      if grep -Fq "\"$EMAIL_CODE_STEP\"" <<<"$executions"; then
        EMAIL_CODE_UNGUARDED="flow '$flow_alias' holds $EMAIL_CODE_STEP but could not be planned"
      fi
      return 0
    fi
  else
    plan_email_code_flow "$flow_alias" || return 1
  fi
  case $EMAIL_CODE_LOGIN in
    keep)
      if [[ $ECF_SUBFLOW == - ]]; then
        log "e-mail code sign-in of flow '$flow_alias': unchanged (no subflow; KEYCLOAK_EMAIL_CODE_LOGIN=on adds it)"
      else
        log "e-mail code sign-in of flow '$flow_alias': unchanged (subflow '$EMAIL_CODE_FLOW_ALIAS' $ECF_SUBFLOW_REQ; KEYCLOAK_EMAIL_CODE_LOGIN=on or off changes it)"
        if [[ $ECF_SUBFLOW_REQ != DISABLED ]] && ! email_code_parts_in_place; then
          warn "subflow '$EMAIL_CODE_FLOW_ALIAS' of flow '$flow_alias' runs without all its parts ($(email_code_parts_summary)); a person with TOTP may not be asked for it after the code; KEYCLOAK_EMAIL_CODE_LOGIN=on completes it, off turns it off"
          EMAIL_CODE_UNGUARDED="subflow '$EMAIL_CODE_FLOW_ALIAS' of flow '$flow_alias' runs without all its parts"
        fi
      fi
      return 0
      ;;
    off)
      if [[ $ECF_SUBFLOW == - ]]; then
        log "e-mail code sign-in of flow '$flow_alias': unchanged (no subflow; KEYCLOAK_EMAIL_CODE_LOGIN=off)"
      elif [[ $ECF_SUBFLOW_REQ == DISABLED ]]; then
        log "e-mail code sign-in of flow '$flow_alias': unchanged (subflow '$EMAIL_CODE_FLOW_ALIAS' DISABLED)"
      else
        was=$ECF_SUBFLOW_REQ
        set_email_code_requirement "$flow_alias" "$ECF_SUBFLOW" DISABLED "$ECF_SUBFLOW_PRIO"
        plan_email_code_flow "$flow_alias" || return 1
        if [[ $ECF_SUBFLOW_REQ != DISABLED ]]; then
          printf "Subflow '%s' of flow '%s' is %s after the change, not DISABLED; inspect it in the Admin Console\n" \
            "$EMAIL_CODE_FLOW_ALIAS" "$flow_alias" "$ECF_SUBFLOW_REQ" >&2
          return 1
        fi
        log "e-mail code sign-in of flow '$flow_alias': updated (subflow '$EMAIL_CODE_FLOW_ALIAS' $was -> DISABLED)"
      fi
      return 0
      ;;
  esac
  providers=$(kcadm get authentication/authenticator-providers -r "$TARGET_REALM" --fields id --format csv --noquotes)
  if ! grep -Fxq "$EMAIL_CODE_STEP" <<<"$providers"; then
    printf 'The image offers no %s authenticator (SPI 1.21.0 or later); nothing was changed\n' "$EMAIL_CODE_STEP" >&2
    return 1
  fi
  if [[ $ECF_SUBFLOW == - ]]; then
    if [[ $ECF_FORMS == - ]]; then
      parent_alias=$flow_alias
    else
      parent_alias=$(kcadm_json "authentication/flows/$ECF_FORMS" -r "$TARGET_REALM" | json_tool field alias)
    fi
    kcadm create "authentication/flows/$(flow_alias_path "$parent_alias")/executions/flow" -r "$TARGET_REALM" -i \
      -b "{\"alias\":\"$EMAIL_CODE_FLOW_ALIAS\",\"type\":\"basic-flow\",\"description\":\"SKY LAB: e-postaya gelen kodla giris (eskylab-login-ux 08)\",\"priority\":$ECF_NEXT}" >/dev/null
    changes+=("added subflow '$EMAIL_CODE_FLOW_ALIAS' to '$parent_alias' at priority $ECF_NEXT")
    plan_email_code_flow "$flow_alias" || return 1
  fi
  subflow_path=$(flow_alias_path "$EMAIL_CODE_FLOW_ALIAS")
  if [[ $ECF_STEP == - ]]; then
    kcadm create "authentication/flows/$subflow_path/executions/execution" -r "$TARGET_REALM" -i \
      -b "{\"provider\":\"$EMAIL_CODE_STEP\",\"priority\":10}" >/dev/null
    changes+=("added $EMAIL_CODE_STEP")
  fi
  if [[ $ECF_OTP == - ]]; then
    kcadm create "authentication/flows/$subflow_path/executions/flow" -r "$TARGET_REALM" -i \
      -b "{\"alias\":\"$EMAIL_CODE_OTP_FLOW_ALIAS\",\"type\":\"basic-flow\",\"description\":\"SKY LAB: koddan sonra TOTP (yalniz TOTP sahibine)\",\"priority\":20}" >/dev/null
    changes+=("added subflow '$EMAIL_CODE_OTP_FLOW_ALIAS'")
  fi
  if [[ $ECF_OFFER == - ]]; then
    kcadm create "authentication/flows/$subflow_path/executions/execution" -r "$TARGET_REALM" -i \
      -b "{\"provider\":\"$PASSKEY_OFFER_STEP\",\"priority\":30}" >/dev/null
    changes+=("added $PASSKEY_OFFER_STEP")
  fi
  otp_path=$(flow_alias_path "$EMAIL_CODE_OTP_FLOW_ALIAS")
  if [[ $ECF_COND == - ]]; then
    kcadm create "authentication/flows/$otp_path/executions/execution" -r "$TARGET_REALM" -i \
      -b '{"provider":"conditional-user-configured","priority":10}' >/dev/null
    changes+=("added conditional-user-configured")
  fi
  if [[ $ECF_OTP_FORM == - ]]; then
    kcadm create "authentication/flows/$otp_path/executions/execution" -r "$TARGET_REALM" -i \
      -b '{"provider":"auth-otp-form","priority":20}' >/dev/null
    changes+=("added auth-otp-form")
  fi
  plan_email_code_flow "$flow_alias" || return 1
  if ! email_code_parts_present; then
    printf "Subflow '%s' of flow '%s' still lacks a part after the additions; inspect it in the Admin Console\n" \
      "$EMAIL_CODE_FLOW_ALIAS" "$flow_alias" >&2
    return 1
  fi
  # The parts first, the subflow last: it never runs without its steps.
  set_email_code_requirement "$flow_alias" "$ECF_STEP" REQUIRED "$ECF_STEP_PRIO" "$ECF_STEP_REQ" "$EMAIL_CODE_STEP"
  set_email_code_requirement "$flow_alias" "$ECF_COND" REQUIRED "$ECF_COND_PRIO" "$ECF_COND_REQ" conditional-user-configured
  set_email_code_requirement "$flow_alias" "$ECF_OTP_FORM" REQUIRED "$ECF_OTP_FORM_PRIO" "$ECF_OTP_FORM_REQ" auth-otp-form
  set_email_code_requirement "$flow_alias" "$ECF_OTP" CONDITIONAL "$ECF_OTP_PRIO" "$ECF_OTP_REQ" "subflow '$EMAIL_CODE_OTP_FLOW_ALIAS'"
  set_email_code_requirement "$flow_alias" "$ECF_OFFER" REQUIRED "$ECF_OFFER_PRIO" "$ECF_OFFER_REQ" "$ECF_OFFER_PROVIDER"
  set_email_code_requirement "$flow_alias" "$ECF_SUBFLOW" ALTERNATIVE "$ECF_SUBFLOW_PRIO" "$ECF_SUBFLOW_REQ" "subflow '$EMAIL_CODE_FLOW_ALIAS'"
  plan_email_code_flow "$flow_alias" || return 1
  if [[ $ECF_SUBFLOW_REQ != ALTERNATIVE ]] || ! email_code_parts_in_place; then
    printf "Subflow '%s' of flow '%s' is not in place after the changes; inspect it in the Admin Console\n" \
      "$EMAIL_CODE_FLOW_ALIAS" "$flow_alias" >&2
    return 1
  fi
  if ((${#changes[@]} == 0)); then
    log "e-mail code sign-in of flow '$flow_alias': unchanged (subflow '$EMAIL_CODE_FLOW_ALIAS' ALTERNATIVE)"
  else
    local joined
    printf -v joined '%s; ' "${changes[@]}"
    log "e-mail code sign-in of flow '$flow_alias': updated (${joined%; })"
  fi
}

# Reads ReconcileJson email-code-flow's plan of FLOW_ALIAS into the ECF_* globals (one per line of
# the plan; "-" for a part that is missing). Runs in the caller's shell, never inside $( ).
plan_email_code_flow() {
  local flow_alias=$1 live_file plan_file status kind a b c d
  live_file=$(mktemp "$WORK_DIR/email-code.XXXXXX")
  plan_file=$(mktemp "$WORK_DIR/email-code-plan.XXXXXX")
  kcadm_json "authentication/flows/$(flow_alias_path "$flow_alias")/executions" -r "$TARGET_REALM" >"$live_file"
  if json_tool email-code-flow "$EMAIL_CODE_STEP" "$EMAIL_CODE_FLOW_ALIAS" "$EMAIL_CODE_OTP_FLOW_ALIAS" \
    "$PASSKEY_OFFER_STEP,$AFTER_SIGN_UP_STEP" "$SKY_PASSWORD_FORM" "$STOCK_PASSWORD_FORM" <"$live_file" >"$plan_file"; then
    status=0
  else
    status=$?
  fi
  if [[ $status != 0 ]]; then
    printf "E-mail code sign-in of flow '%s' was not changed (status %s): the step above explains why\n" \
      "$flow_alias" "$status" >&2
    return 1
  fi
  ECF_FORMS=- ECF_NEXT=-
  ECF_SUBFLOW=- ECF_SUBFLOW_REQ=- ECF_SUBFLOW_PRIO=-
  ECF_STEP=- ECF_STEP_REQ=- ECF_STEP_PRIO=-
  ECF_OTP=- ECF_OTP_REQ=- ECF_OTP_PRIO=-
  ECF_OFFER=- ECF_OFFER_REQ=- ECF_OFFER_PRIO=-
  ECF_OFFER_PROVIDER=-
  ECF_COND=- ECF_COND_REQ=- ECF_COND_PRIO=-
  ECF_OTP_FORM=- ECF_OTP_FORM_REQ=- ECF_OTP_FORM_PRIO=-
  while IFS=$'\t' read -r kind a b c d; do
    case $kind in
      forms) ECF_FORMS=$a ECF_NEXT=$b ;;
      subflow) ECF_SUBFLOW=$a ECF_SUBFLOW_REQ=$c ECF_SUBFLOW_PRIO=$d ;;
      step) ECF_STEP=$a ECF_STEP_REQ=$b ECF_STEP_PRIO=$c ;;
      otp) ECF_OTP=$a ECF_OTP_REQ=$c ECF_OTP_PRIO=$d ;;
      offer) ECF_OFFER=$a ECF_OFFER_REQ=$b ECF_OFFER_PRIO=$c ;;
      offer-provider) ECF_OFFER_PROVIDER=$a ;;
      otp-condition) ECF_COND=$a ECF_COND_REQ=$b ECF_COND_PRIO=$c ;;
      otp-form) ECF_OTP_FORM=$a ECF_OTP_FORM_REQ=$b ECF_OTP_FORM_PRIO=$c ;;
    esac
  done <"$plan_file"
}

email_code_parts_present() {
  [[ $ECF_STEP != - && $ECF_OTP != - && $ECF_OFFER != - && $ECF_COND != - && $ECF_OTP_FORM != - ]]
}

# What each part of the subflow is now, for a warning: "sky-email-code REQUIRED, subflow '…' DISABLED, …".
email_code_parts_summary() {
  printf "%s %s, subflow '%s' %s, conditional-user-configured %s, auth-otp-form %s, %s %s" \
    "$EMAIL_CODE_STEP" "${ECF_STEP_REQ/#-/missing}" "$EMAIL_CODE_OTP_FLOW_ALIAS" "${ECF_OTP_REQ/#-/missing}" \
    "${ECF_COND_REQ/#-/missing}" "${ECF_OTP_FORM_REQ/#-/missing}" "${ECF_OFFER_PROVIDER/#-/missing}" "${ECF_OFFER_REQ/#-/missing}"
}

email_code_parts_in_place() {
  email_code_parts_present \
    && [[ $ECF_STEP_REQ == REQUIRED && $ECF_OTP_REQ == CONDITIONAL && $ECF_OFFER_REQ == REQUIRED \
      && $ECF_COND_REQ == REQUIRED && $ECF_OTP_FORM_REQ == REQUIRED ]]
}

# set_email_code_requirement FLOW_ALIAS ID WANTED PRIORITY [CURRENT LABEL]: makes the execution ID
# WANTED with its own priority (Admin REST would otherwise move it to priority 0) and, with CURRENT
# and LABEL, notes the change in the caller's changes array when there is one.
set_email_code_requirement() {
  local flow_alias=$1 id=$2 wanted=$3 priority=$4 current=${5:-} label=${6:-}
  [[ $current != "$wanted" ]] || return 0
  kcadm update "authentication/flows/$(flow_alias_path "$flow_alias")/executions" -r "$TARGET_REALM" -n \
    -b "{\"id\":\"$id\",\"requirement\":\"$wanted\",\"priority\":$priority}" >/dev/null
  if [[ -n $label ]]; then
    changes+=("$label $current -> $wanted")
  fi
}

# B10 changes only the offer in the email-code child flow. Disable the child during replacement;
# a cut leaves it closed. Rerun with EMAIL_CODE_LOGIN=on to complete a cut/disabled swap explicitly.
after_sign_up_flag() {
  local attributes
  # kcadm --fields attributes projects an EMPTY map. The wildcard keeps every existing key.
  attributes=$(kcadm_json "realms/$TARGET_REALM" --fields 'attributes(*)' | json_tool field attributes)
  [[ -n $attributes ]] || attributes='{}'
  json_tool field "$AFTER_SIGN_UP_ATTRIBUTE" <<<"$attributes"
}

set_after_sign_up_flag() {
  local wanted=$1 live_file="$WORK_DIR/after-sign-up-realm.json" body="$WORK_DIR/after-sign-up-write.json"
  [[ $(after_sign_up_flag) != "$wanted" ]] || return 0
  kcadm_json "realms/$TARGET_REALM" --fields 'attributes(*)' >"$live_file"
  json_tool realm-attribute "$AFTER_SIGN_UP_ATTRIBUTE" "$wanted" <"$live_file" >"$body"
  kcadm update "realms/$TARGET_REALM" -n -f "$body" >/dev/null
  [[ $(after_sign_up_flag) == "$wanted" ]] || { printf 'Registration continuation flag readback failed\n' >&2; return 1; }
}

reconcile_after_sign_up() {
  local flag flow_alias wanted providers original_requirement offer_priority actions password_priority passkey_priority
  local mine minimum stay last action enabled row
  local changes=()
  flag=$(after_sign_up_flag)
  if [[ $AFTER_SIGN_UP == keep && $flag != true ]]; then
    log 'registration continuation: unchanged (off; KEYCLOAK_AFTER_SIGN_UP=on activates it)'
    return 0
  fi
  # Rollback must close new continuations before touching registrations or executions.
  if [[ $AFTER_SIGN_UP == off ]]; then set_after_sign_up_flag false; fi
  flow_alias=$(kcadm_json "realms/$TARGET_REALM" --fields browserFlow | json_tool field browserFlow)
  [[ -n $flow_alias ]] || { printf 'Registration continuation needs the realm browser flow\n' >&2; return 1; }
  plan_email_code_flow "$flow_alias" || return 1
  if [[ $ECF_SUBFLOW == - ]]; then
    if [[ $AFTER_SIGN_UP == off ]]; then
      reconcile_switched_required_action 'registration credentials' "$AFTER_SIGN_UP_ACTION" \
        'SKY LAB sign-up credential choices' KEYCLOAK_AFTER_SIGN_UP off 1.27.0
      log 'registration continuation: unchanged (off, no email-code child flow)'
      return 0
    fi
    printf 'Registration continuation needs KEYCLOAK_EMAIL_CODE_LOGIN=on\n' >&2
    return 1
  fi
  wanted=$AFTER_SIGN_UP_STEP
  [[ $AFTER_SIGN_UP != off ]] || wanted=$PASSKEY_OFFER_STEP
  providers=$(kcadm get authentication/authenticator-providers -r "$TARGET_REALM" --fields id --format csv --noquotes)
  grep -Fxq "$wanted" <<<"$providers" || { printf 'The image offers no %s (SPI 1.27.0 or later)\n' "$wanted" >&2; return 1; }
  actions=$(kcadm get authentication/required-actions -r "$TARGET_REALM" \
    --fields alias,providerId,enabled,defaultAction,priority --format csv --noquotes)
  row=$(grep -E "^$AFTER_SIGN_UP_ACTION," <<<"$actions" || true)
  if [[ -n $row && $row != "$AFTER_SIGN_UP_ACTION,$AFTER_SIGN_UP_ACTION,"* ]]; then
    printf 'Registration credential alias belongs to another provider; inspect it before changing anything\n' >&2
    return 1
  fi
  if [[ $AFTER_SIGN_UP != off ]]; then
    # These remain native optional actions; do not grant roles/scopes or change their policies.
    for action in UPDATE_PASSWORD webauthn-register-passwordless; do
      row=$(grep -E "^$action,$action,true,false," <<<"$actions" || true)
      [[ -n $row ]] || { printf 'Registration continuation needs enabled non-default native action %s\n' "$action" >&2; return 1; }
    done
    password_priority=$(grep '^UPDATE_PASSWORD,' <<<"$actions" | cut -d, -f5)
    passkey_priority=$(grep '^webauthn-register-passwordless,' <<<"$actions" | cut -d, -f5)
    minimum=$password_priority
    ((passkey_priority >= minimum)) || minimum=$passkey_priority
    ((minimum > -2147483648)) || { printf 'Native action priorities leave no room for registration choices\n' >&2; return 1; }
    mine=$(grep -E "^$AFTER_SIGN_UP_ACTION,$AFTER_SIGN_UP_ACTION,true,false," <<<"$actions" | cut -d, -f5 || true)
    stay=$(grep -E "^$STAY_SIGNED_IN_ACTION,$STAY_SIGNED_IN_ACTION,true," <<<"$actions" | cut -d, -f5 || true)
    last=$(grep -Ev "^$STAY_SIGNED_IN_ACTION," <<<"$actions" | cut -d, -f5 | sort -n | tail -1)
    if [[ $flag == true && $ECF_SUBFLOW_REQ == ALTERNATIVE && $ECF_OFFER_PROVIDER == "$wanted" ]] \
      && email_code_parts_in_place && [[ -n $mine ]] && ((mine < minimum)) \
      && { [[ -z $stay ]] || ((stay > last)); }; then
      log 'registration continuation: unchanged (on; native action order verified)'
      return 0
    fi
    if [[ $AFTER_SIGN_UP == keep ]]; then
      printf 'Registration continuation is on with flow/action drift; use KEYCLOAK_AFTER_SIGN_UP=on to repair or off to roll back\n' >&2
      return 1
    fi
    if [[ $ECF_SUBFLOW_REQ != ALTERNATIVE || $ECF_STEP_REQ != REQUIRED || $ECF_OTP_REQ != CONDITIONAL \
      || $ECF_COND_REQ != REQUIRED || $ECF_OTP_FORM_REQ != REQUIRED || $ECF_OFFER == - ]]; then
      printf 'Complete the email-code subflow with KEYCLOAK_EMAIL_CODE_LOGIN=on before registration continuation\n' >&2
      return 1
    fi
  fi
  if [[ $AFTER_SIGN_UP == on ]]; then
    # A repair is closed while its dependencies change. In a steady state the early return above
    # means on is a real no-op, including no realm-attribute write/admin event.
    set_after_sign_up_flag false
    reconcile_switched_required_action 'registration credentials' "$AFTER_SIGN_UP_ACTION" \
      'SKY LAB sign-up credential choices' KEYCLOAK_AFTER_SIGN_UP on 1.27.0
    if [[ -z $mine ]] || ((mine >= minimum)); then
      kcadm update "authentication/required-actions/$AFTER_SIGN_UP_ACTION" -r "$TARGET_REALM" \
        -s "priority=$((minimum - 1))" >/dev/null
    fi
    actions=$(kcadm get authentication/required-actions -r "$TARGET_REALM" \
      --fields alias,providerId,enabled,defaultAction,priority --format csv --noquotes)
    mine=$(grep -E "^$AFTER_SIGN_UP_ACTION,$AFTER_SIGN_UP_ACTION,true,false," <<<"$actions" | cut -d, -f5 || true)
    [[ -n $mine ]] && ((mine < minimum)) || { printf 'Registration credential action priority readback failed\n' >&2; return 1; }
    if [[ -n $stay ]]; then
      last=$(grep -Ev "^$STAY_SIGNED_IN_ACTION," <<<"$actions" | cut -d, -f5 | sort -n | tail -1)
      if ((stay <= last)); then
        kcadm update "authentication/required-actions/$STAY_SIGNED_IN_ACTION" -r "$TARGET_REALM" \
          -s "priority=$((last + 1))" >/dev/null
        row=$(kcadm get "authentication/required-actions/$STAY_SIGNED_IN_ACTION" -r "$TARGET_REALM" --fields priority | json_tool field priority)
        [[ $row == "$((last + 1))" ]] || { printf 'Stay signed in priority readback failed\n' >&2; return 1; }
      fi
    fi
  fi
  original_requirement=$ECF_SUBFLOW_REQ
  offer_priority=$ECF_OFFER_PRIO
  [[ $offer_priority != - ]] || offer_priority=$((ECF_OTP_PRIO + 10))
  if [[ $ECF_OFFER_PROVIDER != "$wanted" ]]; then
    set_email_code_requirement "$flow_alias" "$ECF_SUBFLOW" DISABLED "$ECF_SUBFLOW_PRIO" "$ECF_SUBFLOW_REQ"
    [[ $ECF_OFFER == - ]] || kcadm delete "authentication/executions/$ECF_OFFER" -r "$TARGET_REALM" >/dev/null
    kcadm create "authentication/flows/$(flow_alias_path "$EMAIL_CODE_FLOW_ALIAS")/executions/execution" -r "$TARGET_REALM" \
      -b "{\"provider\":\"$wanted\",\"priority\":$offer_priority}" >/dev/null
    plan_email_code_flow "$flow_alias" || return 1
    [[ $ECF_OFFER_PROVIDER == "$wanted" ]] || { printf 'Registration offer swap readback failed\n' >&2; return 1; }
    set_email_code_requirement "$flow_alias" "$ECF_OFFER" REQUIRED "$offer_priority"
    set_email_code_requirement "$flow_alias" "$ECF_SUBFLOW" "$original_requirement" "$ECF_SUBFLOW_PRIO" "$ECF_SUBFLOW_REQ"
  fi
  plan_email_code_flow "$flow_alias" || return 1
  [[ $ECF_OFFER_PROVIDER == "$wanted" && $ECF_OFFER_REQ == REQUIRED ]] || { printf 'Registration offer final readback failed\n' >&2; return 1; }
  if [[ $AFTER_SIGN_UP == on ]]; then
    email_code_parts_in_place && [[ $ECF_SUBFLOW_REQ == ALTERNATIVE ]] || return 1
    set_after_sign_up_flag true
  else
    reconcile_switched_required_action 'registration credentials' "$AFTER_SIGN_UP_ACTION" \
      'SKY LAB sign-up credential choices' KEYCLOAK_AFTER_SIGN_UP off 1.27.0
  fi
  log "registration continuation: reconciled ($AFTER_SIGN_UP; only the email-code offer changed)"
}

# Self-registration on the e-mail code step (see EMAIL_CODE_SIGN_UP above). The
# step's sign-up setting lives in its Keycloak authenticator config: on creates the config
# (EMAIL_CODE_SIGN_UP_CONFIG_ALIAS) or sets the setting to true, off sets it to false; both read the
# config back. The step is found with the e-mail code planner, so a flow that one would refuse is
# refused here too. keep only reports.
reconcile_email_code_sign_up() {
  local flow_alias flow_id built_in config_id config_file body_file status state wanted
  flow_alias=$(kcadm_json "realms/$TARGET_REALM" --fields browserFlow | json_tool field browserFlow)
  if [[ -z $flow_alias ]]; then
    if [[ $EMAIL_CODE_SIGN_UP == on ]]; then
      printf 'Realm %s has no browser flow binding\n' "$TARGET_REALM" >&2
      return 1
    fi
    log "e-mail code sign-up: unchanged (realm $TARGET_REALM has no browser flow binding)"
    return 0
  fi
  flow_id=$(flow_id_by_alias "$flow_alias")
  built_in=$(kcadm_json "authentication/flows/$flow_id" -r "$TARGET_REALM" | json_tool field builtIn)
  if [[ $built_in == true ]]; then
    if [[ $EMAIL_CODE_SIGN_UP == on ]]; then
      printf "Realm %s is bound to Keycloak's built-in browser flow '%s', which has no e-mail code step; nothing was changed\n" \
        "$TARGET_REALM" "$flow_alias" >&2
      return 1
    fi
    log "e-mail code sign-up of flow '$flow_alias': unchanged (Keycloak's built-in flow)"
    return 0
  fi
  if [[ $EMAIL_CODE_SIGN_UP == keep ]]; then
    if ! plan_email_code_flow "$flow_alias" 2>/dev/null; then
      log "e-mail code sign-up of flow '$flow_alias': unchanged (the flow could not be planned; see the e-mail code sign-in line)"
      return 0
    fi
  else
    plan_email_code_flow "$flow_alias" || return 1
  fi
  if [[ $ECF_STEP == - ]]; then
    if [[ $EMAIL_CODE_SIGN_UP == on ]]; then
      printf "Flow '%s' has no %s step for the sign-up setting; KEYCLOAK_EMAIL_CODE_LOGIN=on adds it (it may run in the same call)\n" \
        "$flow_alias" "$EMAIL_CODE_STEP" >&2
      return 1
    fi
    log "e-mail code sign-up of flow '$flow_alias': unchanged (no $EMAIL_CODE_STEP step)"
    return 0
  fi
  config_file=$(mktemp "$WORK_DIR/sign-up-config.XXXXXX")
  body_file=$(mktemp "$WORK_DIR/sign-up-body.XXXXXX")
  config_id=$(kcadm_json "authentication/executions/$ECF_STEP" -r "$TARGET_REALM" | json_tool field authenticatorConfig)
  state=off
  if [[ -n $config_id ]]; then
    kcadm_json "authentication/config/$config_id" -r "$TARGET_REALM" >"$config_file"
    if json_tool config-value "$EMAIL_CODE_SIGN_UP_SETTING" true <"$config_file" >/dev/null; then
      state=on
    fi
  fi
  case $EMAIL_CODE_SIGN_UP in
    keep)
      log "e-mail code sign-up of flow '$flow_alias': unchanged ($state; KEYCLOAK_EMAIL_CODE_SIGN_UP=on or off changes it)"
      return 0
      ;;
    on)
      if [[ $state == on ]]; then
        log "e-mail code sign-up of flow '$flow_alias': unchanged (on)"
        return 0
      fi
      if [[ -z $config_id ]]; then
        kcadm create "authentication/executions/$ECF_STEP/config" -r "$TARGET_REALM" \
          -b "{\"alias\":\"$EMAIL_CODE_SIGN_UP_CONFIG_ALIAS\",\"config\":{\"$EMAIL_CODE_SIGN_UP_SETTING\":\"true\"}}" >/dev/null
      else
        if json_tool config-value "$EMAIL_CODE_SIGN_UP_SETTING" true <"$config_file" >"$body_file"; then
          status=0
        else
          status=$?
        fi
        if [[ $status != 3 ]]; then
          printf "Could not plan the sign-up setting of %s in flow '%s' (status %s)\n" "$EMAIL_CODE_STEP" "$flow_alias" "$status" >&2
          return 1
        fi
        kcadm update "authentication/config/$config_id" -r "$TARGET_REALM" -n -f "$body_file" >/dev/null
      fi
      ;;
    off)
      if [[ $state == off ]]; then
        log "e-mail code sign-up of flow '$flow_alias': unchanged (off)"
        return 0
      fi
      if json_tool config-value "$EMAIL_CODE_SIGN_UP_SETTING" false <"$config_file" >"$body_file"; then
        status=0
      else
        status=$?
      fi
      if [[ $status != 3 ]]; then
        printf "Could not plan the sign-up setting of %s in flow '%s' (status %s)\n" "$EMAIL_CODE_STEP" "$flow_alias" "$status" >&2
        return 1
      fi
      kcadm update "authentication/config/$config_id" -r "$TARGET_REALM" -n -f "$body_file" >/dev/null
      ;;
  esac
  # Read back: the setting is what was asked for.
  config_id=$(kcadm_json "authentication/executions/$ECF_STEP" -r "$TARGET_REALM" | json_tool field authenticatorConfig)
  if [[ -z $config_id ]]; then
    printf "The %s step of flow '%s' has no config after the change; inspect it in the Admin Console\n" "$EMAIL_CODE_STEP" "$flow_alias" >&2
    return 1
  fi
  kcadm_json "authentication/config/$config_id" -r "$TARGET_REALM" >"$config_file"
  wanted=false
  if [[ $EMAIL_CODE_SIGN_UP == on ]]; then
    wanted=true
  fi
  if ! json_tool config-value "$EMAIL_CODE_SIGN_UP_SETTING" "$wanted" <"$config_file" >/dev/null; then
    printf "The sign-up setting of %s in flow '%s' is not %s after the change; inspect it in the Admin Console\n" \
      "$EMAIL_CODE_STEP" "$flow_alias" "$EMAIL_CODE_SIGN_UP" >&2
    return 1
  fi
  log "e-mail code sign-up of flow '$flow_alias': updated ($state -> $EMAIL_CODE_SIGN_UP)"
}

# The realm's first broker login flow. With KEYCLOAK_YTU_FIRST_LOGIN=on the
# realm runs FIRST_BROKER_FLOW_COPY_ALIAS, an editable copy of Keycloak's built-in flow (made once,
# reused afterwards, even by a run cut short) in which
#   - YTU_FIRST_LOGIN_STEP runs at the top level just before the review profile step (REQUIRED,
#     the only requirement its factory offers);
#   - the review profile step shows its page only when a required field is missing
#     (REVIEW_PROFILE_SETTING=missing in its own config; the built-in flow's config is not touched);
#   - every "Verify Existing Account By Email" step (idp-email-verification) is DISABLED, so an
#     existing account is only ever confirmed by re-authentication, never by a mailed link
#     (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0044-two-e-mails-per-person-either-signs-in-primary-is-chosen.md).
# The copy is edited first and only then is the realm bound to it, so no login meets a half-made
# flow. A realm bound to any other flow than these two is refused: the rollback has to be able to
# give back exactly Keycloak's built-in flow. KEYCLOAK_YTU_FIRST_LOGIN=off binds the realm back to
# the built-in flow and leaves the copy as it is. Binding is a realm PUT of that one field. With
# keep (the default) the binding is left as it is; a realm already bound to the copy gets the copy's
# three edits checked and repaired.
reconcile_first_broker_login() {
  local bound flow_id built_in
  bound=$(kcadm_json "realms/$TARGET_REALM" --fields firstBrokerLoginFlow | json_tool field firstBrokerLoginFlow)
  if [[ $YTU_FIRST_LOGIN == keep ]]; then
    if [[ $bound == "$FIRST_BROKER_FLOW_COPY_ALIAS" ]]; then
      edit_first_broker_login_flow "$FIRST_BROKER_FLOW_COPY_ALIAS"
    fi
    log "realm first broker login flow binding: unchanged (${bound:-none}; KEYCLOAK_YTU_FIRST_LOGIN=on or off changes it)"
    return 0
  fi
  if [[ $YTU_FIRST_LOGIN == off ]]; then
    if [[ $bound == "$FIRST_BROKER_FLOW_COPY_ALIAS" ]]; then
      bind_first_broker_login_flow "$bound" "$FIRST_BROKER_FLOW_BUILT_IN"
    else
      log "realm first broker login flow binding: unchanged (${bound:-none}; KEYCLOAK_YTU_FIRST_LOGIN=off)"
    fi
    reconcile_ytu_idp_first_login_flow
    return 0
  fi
  if [[ -z $bound ]]; then
    printf 'The realm has no first broker login flow binding; nothing was changed\n' >&2
    return 1
  fi
  if [[ $bound != "$FIRST_BROKER_FLOW_COPY_ALIAS" ]]; then
    if flow_id=$(optional_lookup flow_id_by_alias "$bound"); then
      :
    else
      return $?
    fi
    built_in=''
    if [[ -n $flow_id ]]; then
      built_in=$(kcadm_json "authentication/flows/$flow_id" -r "$TARGET_REALM" | json_tool field builtIn)
    fi
    if [[ $bound != "$FIRST_BROKER_FLOW_BUILT_IN" || $built_in != true ]]; then
      printf "The realm's first broker login flow is '%s', neither Keycloak's built-in '%s' nor '%s'; nothing was changed\n" \
        "$bound" "$FIRST_BROKER_FLOW_BUILT_IN" "$FIRST_BROKER_FLOW_COPY_ALIAS" >&2
      return 1
    fi
    if flow_id=$(optional_lookup flow_id_by_alias "$FIRST_BROKER_FLOW_COPY_ALIAS"); then
      :
    else
      return $?
    fi
    if [[ -z $flow_id ]]; then
      kcadm create "authentication/flows/$(flow_alias_path "$bound")/copy" -r "$TARGET_REALM" \
        -s "newName=$FIRST_BROKER_FLOW_COPY_ALIAS" >/dev/null
      log "authentication flow '$FIRST_BROKER_FLOW_COPY_ALIAS': created (an editable copy of the built-in '$bound')"
    fi
  fi
  edit_first_broker_login_flow "$FIRST_BROKER_FLOW_COPY_ALIAS"
  if [[ $bound == "$FIRST_BROKER_FLOW_COPY_ALIAS" ]]; then
    log "realm first broker login flow binding: unchanged ($bound)"
  else
    bind_first_broker_login_flow "$bound" "$FIRST_BROKER_FLOW_COPY_ALIAS"
  fi
  reconcile_ytu_idp_first_login_flow
}

# The three edits of reconcile_first_broker_login in FLOW_ALIAS, each logged as unchanged or
# updated; ReconcileJson's first-broker-login planner refuses a flow it cannot place them in.
edit_first_broker_login_flow() {
  local flow_alias=$1
  local flow_path live_file plan_file config_file body_file status kind id priority requirement
  local review_id='' review_config=''
  flow_path=$(flow_alias_path "$flow_alias")
  live_file=$(mktemp "$WORK_DIR/first-broker.XXXXXX")
  plan_file=$(mktemp "$WORK_DIR/first-broker-plan.XXXXXX")
  config_file=$(mktemp "$WORK_DIR/review-config.XXXXXX")
  body_file=$(mktemp "$WORK_DIR/review-config-body.XXXXXX")
  kcadm_json "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" >"$live_file"
  if json_tool first-broker-login "$YTU_FIRST_LOGIN_STEP" <"$live_file" >"$plan_file"; then
    status=0
  else
    status=$?
  fi
  if [[ $status != 0 ]]; then
    printf "Flow '%s' was not changed (status %s): the step above explains why\n" "$flow_alias" "$status" >&2
    return 1
  fi
  while IFS=$'\t' read -r kind id priority requirement; do
    case $kind in
      step)
        if [[ $id == - ]]; then
          kcadm create "authentication/flows/$flow_path/executions/execution" -r "$TARGET_REALM" \
            -b "{\"provider\":\"$YTU_FIRST_LOGIN_STEP\",\"priority\":$priority}" >/dev/null
          log "first login step of flow '$flow_alias': updated (added $YTU_FIRST_LOGIN_STEP before the review profile step, priority $priority, REQUIRED)"
        elif [[ $requirement != REQUIRED ]]; then
          kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
            -b "{\"id\":\"$id\",\"requirement\":\"REQUIRED\",\"priority\":$priority}" >/dev/null
          log "first login step of flow '$flow_alias': updated ($YTU_FIRST_LOGIN_STEP $requirement -> REQUIRED)"
        else
          log "first login step of flow '$flow_alias': unchanged ($YTU_FIRST_LOGIN_STEP, priority $priority)"
        fi
        ;;
      review)
        review_id=$id
        review_config=$priority
        ;;
      email-verification)
        if [[ $requirement == DISABLED ]]; then
          log "link verification of flow '$flow_alias': unchanged (idp-email-verification DISABLED)"
        else
          kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
            -b "{\"id\":\"$id\",\"requirement\":\"DISABLED\",\"priority\":$priority}" >/dev/null
          log "link verification of flow '$flow_alias': updated (idp-email-verification $requirement -> DISABLED)"
        fi
        ;;
    esac
  done <"$plan_file"
  if [[ -z $review_id ]]; then
    printf "Flow '%s' has no review profile step to configure\n" "$flow_alias" >&2
    return 1
  fi
  if [[ $review_config == - ]]; then
    kcadm create "authentication/executions/$review_id/config" -r "$TARGET_REALM" \
      -b "{\"alias\":\"$flow_alias review profile config\",\"config\":{\"$REVIEW_PROFILE_SETTING\":\"missing\"}}" >/dev/null
    log "review profile of flow '$flow_alias': updated (created its config, $REVIEW_PROFILE_SETTING=missing)"
  else
    kcadm_json "authentication/config/$review_config" -r "$TARGET_REALM" >"$config_file"
    if json_tool config-value "$REVIEW_PROFILE_SETTING" missing <"$config_file" >"$body_file"; then
      log "review profile of flow '$flow_alias': unchanged ($REVIEW_PROFILE_SETTING=missing)"
    else
      status=$?
      if [[ $status != 3 ]]; then
        printf "Could not plan the review profile config of flow '%s' (status %s)\n" "$flow_alias" "$status" >&2
        return 1
      fi
      kcadm update "authentication/config/$review_config" -r "$TARGET_REALM" -n -f "$body_file" >/dev/null
      log "review profile of flow '$flow_alias': updated ($REVIEW_PROFILE_SETTING=missing)"
    fi
  fi
  # Read back: the step is in place and REQUIRED, and no link verification is left.
  kcadm_json "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" >"$live_file"
  if ! json_tool first-broker-login "$YTU_FIRST_LOGIN_STEP" <"$live_file" >"$plan_file" \
    || ! grep -Eq "^step"$'\t'"[^-]"".*"$'\t'"REQUIRED\$" "$plan_file" \
    || grep -Eq "^email-verification"$'\t'".*"$'\t'"(REQUIRED|ALTERNATIVE|CONDITIONAL)\$" "$plan_file"; then
    printf "Flow '%s' is not in place after the edits; inspect it in the Admin Console\n" "$flow_alias" >&2
    return 1
  fi
  check_first_broker_login_copy_shape "$flow_alias" "$live_file"
}

# Apart from the step and the disabled link verification, the copy must stay the built-in flow
# because every first YTÜ login runs it, and an execution added by hand
# (idp-auto-link, idp-detect-existing-broker-user, idp-confirm-override-link, …) would change who can
# link which account. A difference is reported loudly (the release wizards treat it as a failure)
# and nothing is changed: removing someone's execution is a decision, not a repair. A Keycloak
# upgrade that changes the built-in flow is reported the same way (the copy does not follow it).
check_first_broker_login_copy_shape() {
  local flow_alias=$1 live_file=$2 built_in_file difference_file
  built_in_file=$(mktemp "$WORK_DIR/built-in-flow.XXXXXX")
  difference_file=$(mktemp "$WORK_DIR/copy-shape.XXXXXX")
  kcadm_json "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_BUILT_IN")/executions" -r "$TARGET_REALM" >"$built_in_file"
  if json_tool same-shape "$built_in_file" "$YTU_FIRST_LOGIN_STEP" <"$live_file" 2>"$difference_file"; then
    log "shape of flow '$flow_alias': unchanged (the built-in '$FIRST_BROKER_FLOW_BUILT_IN' plus the SKY LAB edits)"
  else
    warn "flow '$flow_alias' is not shaped like the built-in '$FIRST_BROKER_FLOW_BUILT_IN' apart from the SKY LAB edits: $(head -n 1 "$difference_file"); nothing was changed; inspect it in the Admin Console"
  fi
}

# The native create/confirm/reauthentication/OTP branches stay intact. Only their known review
# step gets a config-preserving wrapper; a proven-link alternative runs before native creation.
# The planner refuses any extra/moved native execution before the first mutation.
reconcile_existing_account_prompt() {
  local mode=$EXISTING_ACCOUNT_PROMPT flow_id bound live_file builtin_file plan_file providers_file
  local kind id parent provider priority extra last added config_source config_body line
  flow_id=$(optional_lookup flow_id_by_alias "$FIRST_BROKER_FLOW_COPY_ALIAS")
  if [[ -z $flow_id ]]; then
    if [[ $mode == on ]]; then
      printf 'Existing-account protection requires KEYCLOAK_YTU_FIRST_LOGIN=on first; no flow was changed\n' >&2
      return 1
    fi
    return 0
  fi
  live_file=$(mktemp "$WORK_DIR/existing-account-live.XXXXXX")
  builtin_file=$(mktemp "$WORK_DIR/existing-account-builtin.XXXXXX")
  plan_file=$(mktemp "$WORK_DIR/existing-account-plan.XXXXXX")
  providers_file=$(mktemp "$WORK_DIR/existing-account-providers.XXXXXX")
  kcadm_json "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_COPY_ALIAS")/executions" -r "$TARGET_REALM" >"$live_file"
  if [[ $mode == keep ]]; then
    if ! grep -Eq '"providerId"[[:space:]]*:[[:space:]]*"(sky-existing-account-prompt|sky-existing-account-proven|sky-broker-review-profile)"' "$live_file"; then
      log 'existing-account protection: unchanged (not enabled; explicit KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on is required)'
      return 0
    fi
    mode=on
  fi
  if [[ $mode == on ]]; then
    bound=$(kcadm_json "realms/$TARGET_REALM" --fields firstBrokerLoginFlow | json_tool field firstBrokerLoginFlow)
    if [[ $bound != "$FIRST_BROKER_FLOW_COPY_ALIAS" ]]; then
      printf 'Existing-account protection only edits the active SKY LAB first-broker-login copy; enable the school-primary step first\n' >&2
      return 1
    fi
    kcadm_json authentication/authenticator-providers -r "$TARGET_REALM" >"$providers_file"
    json_tool existing-account-providers <"$providers_file" || return 1
  fi
  kcadm_json "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_BUILT_IN")/executions" -r "$TARGET_REALM" >"$builtin_file"
  json_tool existing-account-flow "$mode" "$flow_id" "$builtin_file" <"$live_file" >"$plan_file" || return 1
  while IFS=$'\t' read -r kind id parent provider priority extra last; do
    case $kind in
      remove)
        kcadm delete "authentication/executions/$id" -r "$TARGET_REALM" >/dev/null
        log "existing-account protection: updated (removed replaced execution $id)"
        ;;
      review)
        added=$id
        if [[ $added == - ]]; then
          added=$(kcadm create authentication/executions -r "$TARGET_REALM" -i \
            -b "{\"parentFlow\":\"$parent\",\"authenticator\":\"$provider\",\"priority\":$priority,\"requirement\":\"REQUIRED\",\"authenticatorFlow\":false}")
          log "existing-account protection: updated (added $provider at the native review position)"
        fi
        # EXTRA is the replaced review's config; LAST is the desired review's config. Never
        # share the old config: native execution deletion may remove it too.
        if [[ $last == - ]]; then
          config_source=$(mktemp "$WORK_DIR/existing-review-source.XXXXXX")
          config_body=$(mktemp "$WORK_DIR/existing-review-body.XXXXXX")
          if [[ $extra != - ]]; then
            kcadm_json "authentication/config/$extra" -r "$TARGET_REALM" >"$config_source"
          else
            printf '{}\n' >"$config_source"
          fi
          json_tool copy-broker-review-config "$FIRST_BROKER_FLOW_COPY_ALIAS $provider config" <"$config_source" >"$config_body"
          kcadm create "authentication/executions/$added/config" -r "$TARGET_REALM" -f "$config_body" >/dev/null
          log 'existing-account protection: updated (copied review config; missing fields only)'
        fi
        ;;
      ensure)
        if [[ $last == same ]]; then
          continue
        fi
        added=$id
        if [[ $added == - ]]; then
          added=$(kcadm create authentication/executions -r "$TARGET_REALM" -i \
            -b "{\"parentFlow\":\"$parent\",\"authenticator\":\"$provider\",\"priority\":$priority,\"requirement\":\"$extra\",\"authenticatorFlow\":false}")
        else
          kcadm update "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_COPY_ALIAS")/executions" -r "$TARGET_REALM" -n \
            -b "{\"id\":\"$added\",\"priority\":$priority,\"requirement\":\"$extra\"}" >/dev/null
        fi
        log "existing-account protection: updated ($provider $extra at priority $priority)"
        ;;
      *)
        printf 'Unexpected existing-account flow plan row: %s\n' "$kind" >&2
        return 1
        ;;
    esac
  done <"$plan_file"
  kcadm_json "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_COPY_ALIAS")/executions" -r "$TARGET_REALM" >"$live_file"
  json_tool existing-account-flow "$mode" "$flow_id" "$builtin_file" <"$live_file" >"$plan_file" || return 1
  while IFS=$'\t' read -r kind id parent provider priority extra last; do
    if [[ $kind == remove || $id == - || ( $kind == review && $last == - ) || ( $kind == ensure && $last != same ) ]]; then
      printf 'Existing-account protection did not converge; inspect the flow before enabling registration\n' >&2
      return 1
    fi
  done <"$plan_file"
  json_tool same-shape "$builtin_file" "$YTU_FIRST_LOGIN_STEP" <"$live_file" || return 1
  log "existing-account protection: reconciled ($mode; native duplicate, confirmation, reauthentication and OTP paths preserved)"
}

bind_first_broker_login_flow() {
  local from=$1 to=$2 rebound
  kcadm update "realms/$TARGET_REALM" -n -b "{\"firstBrokerLoginFlow\":\"$to\"}" >/dev/null
  rebound=$(kcadm_json "realms/$TARGET_REALM" --fields firstBrokerLoginFlow | json_tool field firstBrokerLoginFlow)
  if [[ $rebound != "$to" ]]; then
    printf "The realm's first broker login flow is '%s', not '%s', after binding it; inspect it in the Admin Console\n" \
      "$rebound" "$to" >&2
    return 1
  fi
  log "realm first broker login flow binding: updated ($from -> $to)"
}

# OBS follows the realm's first broker login flow binding when it has no override of its own.
# With KEYCLOAK_YTU_FIRST_LOGIN=on its override is cleared when it names
#   - one of the two flows above, or
#   - one of YTU_IDP_LEGACY_FIRST_BROKER_FLOWS (production's hand-made duplicate of the built-in
#     flow), and only when that flow has the built-in flow's shape: the same executions in the same
#     order, levels, indexes and requirements (ReconcileJson same-shape; ids, names, priorities and
#     config values are not compared, so its review profile "on" does not count). OBS then gets
#     what the copy adds and nothing it had is lost. A flow of another shape is refused with a
#     WARNING and nothing on OBS changes (exit status 0: the realm binding is already done and
#     harmless; the operator reads the warning). The cleared alias is noted on OBS itself, in its
#     config YTU_IDP_PREVIOUS_FLOW_SETTING, in the same update; the flow is kept, unused.
# With off the override is written back from that note and the note emptied, so the rollback gives
# back exactly the pre-on state, but only while the note names one of YTU_IDP_LEGACY_FIRST_BROKER_FLOWS
# and that flow still exists with the built-in flow's shape (otherwise a WARNING, and OBS follows the
# built-in binding); an override naming the copy is cleared as before. The note, not a fixed name, decides: off restores only what on removed, never
# an override someone removed by hand. Any other override is reported and kept. Sync mode FORCE is
# reported loudly: the SKY LAB step then leaves an address another account already has unwritten
# (Keycloak would copy it onto the account being linked). The reconciler identity cannot read
# identity providers (no identity provider permissions, by design), so a reconcile run only says
# so; an operator session (KEYCLOAK_RECONCILE_ONLY=first-broker-login) does the check.
reconcile_ytu_idp_first_login_flow() {
  local idp_file stderr_file override previous
  idp_file=$(mktemp "$WORK_DIR/idp.XXXXXX")
  stderr_file=$(mktemp "$WORK_DIR/idp-stderr.XXXXXX")
  if ! kcadm get "identity-provider/instances/$YTU_IDP_ALIAS" -r "$TARGET_REALM" >"$idp_file" 2>"$stderr_file"; then
    if grep -Eqi '403|forbidden' "$stderr_file"; then
      log "identity provider $YTU_IDP_ALIAS first login flow: unchanged (not readable with this identity; an operator checks it with KEYCLOAK_RECONCILE_ONLY=first-broker-login)"
      return 0
    fi
    if grep -Eqi '404|not found' "$stderr_file"; then
      log "identity provider $YTU_IDP_ALIAS first login flow: unchanged (absent)"
      return 0
    fi
    cat "$stderr_file" >&2
    return 1
  fi
  if [[ $(json_tool field config <"$idp_file") =~ \"syncMode\"[[:space:]]*:[[:space:]]*\"FORCE\" ]]; then
    warn "identity provider $YTU_IDP_ALIAS syncs with FORCE: a first YTÜ login whose School e-mail or username another account already has opens the review profile page instead of linking that account; turn the step off (KEYCLOAK_YTU_FIRST_LOGIN=off) before keeping OBS on FORCE"
  fi
  override=$(json_tool field firstBrokerLoginFlowAlias <"$idp_file")
  previous=$(json_tool field config <"$idp_file" | json_tool field "$YTU_IDP_PREVIOUS_FLOW_SETTING")
  if [[ $YTU_FIRST_LOGIN == off && ( -z $override || $override == "$FIRST_BROKER_FLOW_COPY_ALIAS" ) && -n $previous ]]; then
    restore_ytu_idp_first_login_flow "$previous" "$override"
  elif [[ -z $override ]]; then
    log "identity provider $YTU_IDP_ALIAS first login flow: unchanged (follows the realm binding)"
  elif [[ ( $YTU_FIRST_LOGIN == on && ( $override == "$FIRST_BROKER_FLOW_BUILT_IN" || $override == "$FIRST_BROKER_FLOW_COPY_ALIAS" ) ) \
    || ( $YTU_FIRST_LOGIN == off && $override == "$FIRST_BROKER_FLOW_COPY_ALIAS" ) ]]; then
    set_ytu_idp_first_login_flow ''
    log "identity provider $YTU_IDP_ALIAS first login flow: updated (its override is removed; it follows the realm binding)"
  elif is_ytu_idp_legacy_flow "$override"; then
    if [[ $YTU_FIRST_LOGIN == on ]]; then
      remove_ytu_idp_legacy_flow "$override"
    else
      log "identity provider $YTU_IDP_ALIAS first login flow: unchanged (keeps its own first login flow '$override', as before KEYCLOAK_YTU_FIRST_LOGIN=on)"
    fi
  else
    warn "identity provider $YTU_IDP_ALIAS keeps its own first login flow '$override' and ignores the realm binding"
  fi
}

is_ytu_idp_legacy_flow() {
  local candidate
  for candidate in "${YTU_IDP_LEGACY_FIRST_BROKER_FLOWS[@]}"; do
    [[ $1 == "$candidate" ]] && return 0
  done
  return 1
}

# set_ytu_idp_first_login_flow OVERRIDE [NOTE]: one update of OBS, its override and (when given)
# the note YTU_IDP_PREVIOUS_FLOW_SETTING, read back. Without NOTE the note is left as it is.
set_ytu_idp_first_login_flow() {
  local want_override=$1 idp_file override previous
  local arguments=(-s "firstBrokerLoginFlowAlias=$want_override")
  if [[ $# == 2 ]]; then
    arguments+=(-s "config.$YTU_IDP_PREVIOUS_FLOW_SETTING=$2")
  fi
  kcadm update "identity-provider/instances/$YTU_IDP_ALIAS" -r "$TARGET_REALM" "${arguments[@]}" >/dev/null
  idp_file=$(mktemp "$WORK_DIR/idp-after.XXXXXX")
  kcadm_json "identity-provider/instances/$YTU_IDP_ALIAS" -r "$TARGET_REALM" >"$idp_file"
  override=$(json_tool field firstBrokerLoginFlowAlias <"$idp_file")
  previous=$(json_tool field config <"$idp_file" | json_tool field "$YTU_IDP_PREVIOUS_FLOW_SETTING")
  if [[ $override != "$want_override" || ( $# == 2 && $previous != "$2" ) ]]; then
    printf "Identity provider %s overrides the first login flow with '%s' (note: '%s') after the update, not '%s'; inspect it in the Admin Console\n" \
      "$YTU_IDP_ALIAS" "$override" "$previous" "$want_override" >&2
    return 1
  fi
}

# on: OBS's override names a legacy duplicate of the built-in flow. Cleared (and noted) only while
# that flow has the built-in flow's shape.
remove_ytu_idp_legacy_flow() {
  local legacy=$1 legacy_file built_in_file difference_file bound
  legacy_file=$(mktemp "$WORK_DIR/legacy-flow.XXXXXX")
  built_in_file=$(mktemp "$WORK_DIR/built-in-flow.XXXXXX")
  difference_file=$(mktemp "$WORK_DIR/flow-shape.XXXXXX")
  kcadm_json "authentication/flows/$(flow_alias_path "$legacy")/executions" -r "$TARGET_REALM" >"$legacy_file"
  kcadm_json "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_BUILT_IN")/executions" -r "$TARGET_REALM" >"$built_in_file"
  if ! json_tool same-shape "$built_in_file" <"$legacy_file" 2>"$difference_file"; then
    warn "identity provider $YTU_IDP_ALIAS: first login flow binding refused (its override '$legacy' is not shaped like the built-in '$FIRST_BROKER_FLOW_BUILT_IN': $(head -n 1 "$difference_file"); OBS keeps it and ignores the realm binding; nothing on OBS was changed; inspect the flow in the Admin Console)"
    return 0
  fi
  set_ytu_idp_first_login_flow '' "$legacy"
  bound=$(kcadm_json "realms/$TARGET_REALM" --fields firstBrokerLoginFlow | json_tool field firstBrokerLoginFlow)
  log "identity provider $YTU_IDP_ALIAS: first login flow binding removed (follows realm binding '$bound'; previous '$legacy' kept, unused)"
}

# off: OBS's override goes back to the alias the on run noted, but only while that alias is one of
# YTU_IDP_LEGACY_FIRST_BROKER_FLOWS, the flow still exists and it still has the built-in flow's shape
# (review F1: the note and the unused flow can be edited after on). Otherwise nothing is written
# back: a WARNING, OBS follows the realm binding (the built-in flow after off; an override naming
# the copy is cleared first) and the note stays for the operator to read.
restore_ytu_idp_first_login_flow() {
  local previous=$1 override=$2 flow_id legacy_file built_in_file difference_file why='' bound
  if ! is_ytu_idp_legacy_flow "$previous"; then
    why="its note names '$previous', not one of the known earlier flows"
  else
    if flow_id=$(optional_lookup flow_id_by_alias "$previous"); then
      :
    else
      return $?
    fi
    if [[ -z $flow_id ]]; then
      why="the flow '$previous' it had before KEYCLOAK_YTU_FIRST_LOGIN=on is absent"
    else
      legacy_file=$(mktemp "$WORK_DIR/legacy-flow.XXXXXX")
      built_in_file=$(mktemp "$WORK_DIR/built-in-flow.XXXXXX")
      difference_file=$(mktemp "$WORK_DIR/flow-shape.XXXXXX")
      kcadm_json "authentication/flows/$(flow_alias_path "$previous")/executions" -r "$TARGET_REALM" >"$legacy_file"
      kcadm_json "authentication/flows/$(flow_alias_path "$FIRST_BROKER_FLOW_BUILT_IN")/executions" -r "$TARGET_REALM" >"$built_in_file"
      if ! json_tool same-shape "$built_in_file" <"$legacy_file" 2>"$difference_file"; then
        why="the flow '$previous' is not shaped like the built-in '$FIRST_BROKER_FLOW_BUILT_IN' any more: $(head -n 1 "$difference_file")"
      fi
    fi
  fi
  if [[ -n $why ]]; then
    if [[ $override == "$FIRST_BROKER_FLOW_COPY_ALIAS" ]]; then
      set_ytu_idp_first_login_flow ''
    fi
    bound=$(kcadm_json "realms/$TARGET_REALM" --fields firstBrokerLoginFlow | json_tool field firstBrokerLoginFlow)
    warn "identity provider $YTU_IDP_ALIAS: first login flow binding not restored ($why; OBS follows the realm binding '$bound'; inspect it in the Admin Console)"
    return 0
  fi
  set_ytu_idp_first_login_flow "$previous" ''
  log "identity provider $YTU_IDP_ALIAS: first login flow binding restored ('$previous', as before KEYCLOAK_YTU_FIRST_LOGIN=on)"
}

# OBS's post broker login flow (see POST_BROKER_FLOW_ALIAS above). OBS absent
# (the sandbox): nothing to do. OBS bound to another post broker login flow: reported and kept.
# Otherwise the flow is made or put in shape (only the offer, REQUIRED; the dead subflow removed)
# before OBS is bound to it, so no login meets a half-made flow.
reconcile_obs_post_broker_flow() {
  local idp_file stderr_file bound flow_id flow_path rows rows_file id level requirement priority provider is_flow name
  local offer_id='' offer_requirement='' offer_priority=0 offer_count=0 dead_id='' dead_requirement='' refused='' enabled_condition=''
  idp_file=$(mktemp "$WORK_DIR/post-broker-idp.XXXXXX")
  stderr_file=$(mktemp "$WORK_DIR/post-broker-idp-stderr.XXXXXX")
  if ! kcadm get "identity-provider/instances/$YTU_IDP_ALIAS" -r "$TARGET_REALM" >"$idp_file" 2>"$stderr_file"; then
    if grep -Eqi '404|not found' "$stderr_file"; then
      log "identity provider $YTU_IDP_ALIAS post broker login flow: unchanged (absent)"
      return 0
    fi
    cat "$stderr_file" >&2
    printf 'Identity provider %s is not readable with this session; KEYCLOAK_RECONCILE_ONLY=broker-flows needs an administrator session\n' \
      "$YTU_IDP_ALIAS" >&2
    return 1
  fi
  bound=$(json_tool field postBrokerLoginFlowAlias <"$idp_file")
  if [[ -n $bound && $bound != "$POST_BROKER_FLOW_ALIAS" ]]; then
    warn "identity provider $YTU_IDP_ALIAS keeps its own post broker login flow '$bound'; '$POST_BROKER_FLOW_ALIAS' was not checked"
    return 0
  fi
  flow_path=$(flow_alias_path "$POST_BROKER_FLOW_ALIAS")
  if flow_id=$(optional_lookup flow_id_by_alias "$POST_BROKER_FLOW_ALIAS"); then
    :
  else
    return $?
  fi
  if [[ -z $flow_id ]]; then
    kcadm create authentication/flows -r "$TARGET_REALM" -s "alias=$POST_BROKER_FLOW_ALIAS" -s providerId=basic-flow \
      -s topLevel=true -s builtIn=false -s 'description=After every YTÜ login: the passkey offer (keycloak-yayin 02)' >/dev/null
    kcadm create "authentication/flows/$flow_path/executions/execution" -r "$TARGET_REALM" \
      -b "{\"provider\":\"$POST_BROKER_OFFER_STEP\"}" >/dev/null
    if [[ $CHECK_WRITES == true ]]; then
      log "post broker login flow '$POST_BROKER_FLOW_ALIAS': would be created ($POST_BROKER_OFFER_STEP REQUIRED)"
    else
      rows=$(kcadm get "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" \
        --fields id,providerId --format csv --noquotes)
      offer_id=$(id_from_csv "$POST_BROKER_OFFER_STEP" "$rows" || true)
      [[ -n $offer_id ]] || { printf "Flow '%s' has no %s after it was made\n" "$POST_BROKER_FLOW_ALIAS" "$POST_BROKER_OFFER_STEP" >&2; return 1; }
      kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
        -b "{\"id\":\"$offer_id\",\"requirement\":\"REQUIRED\"}" >/dev/null
      log "post broker login flow '$POST_BROKER_FLOW_ALIAS': created ($POST_BROKER_OFFER_STEP REQUIRED)"
    fi
  else
    rows_file=$(mktemp "$WORK_DIR/post-broker-flow.XXXXXX")
    kcadm get "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" \
      --fields id,level,requirement,priority,providerId,authenticationFlow,displayName --format csv --noquotes >"$rows_file"
    while IFS=, read -r id level requirement priority provider is_flow name; do
      [[ -n $id ]] || continue
      if [[ $level == 0 && $is_flow != true && $provider == "$POST_BROKER_OFFER_STEP" ]]; then
        offer_id=$id
        offer_requirement=$requirement
        offer_priority=${priority:-0}
        offer_count=$((offer_count + 1))
      elif [[ $level == 0 && $is_flow == true && $name == "$POST_BROKER_DEAD_SUBFLOW" && -z $dead_id ]]; then
        dead_id=$id
        dead_requirement=$requirement
      elif [[ $level == 1 && -n $dead_id && $is_flow != true && $provider == conditional-* ]]; then
        [[ $requirement == DISABLED ]] || enabled_condition="$provider $requirement"
      elif [[ $level == 1 && -n $dead_id && $is_flow != true && $provider == auth-otp-form ]]; then
        :
      else
        refused="${refused:+$refused; }level $level ${name:-$provider} $requirement"
      fi
    done <"$rows_file"
    if ((offer_count > 1)); then
      refused="${refused:+$refused; }$POST_BROKER_OFFER_STEP $offer_count times"
    fi
    if [[ -n $dead_id && -z $enabled_condition && $dead_requirement != CONDITIONAL && $dead_requirement != DISABLED ]]; then
      enabled_condition="subflow $dead_requirement"
    fi
    if [[ -n $refused ]]; then
      printf "Post broker login flow '%s' holds steps this step does not know (%s); nothing was changed: inspect it in the Admin Console\n" \
        "$POST_BROKER_FLOW_ALIAS" "$refused" >&2
      return 1
    fi
    if [[ -n $enabled_condition ]]; then
      printf "Subflow '%s' of post broker login flow '%s' can run (%s): removing it would change who is asked for an OTP; nothing was changed\n" \
        "$POST_BROKER_DEAD_SUBFLOW" "$POST_BROKER_FLOW_ALIAS" "$enabled_condition" >&2
      return 1
    fi
    if [[ -n $dead_id ]]; then
      kcadm delete "authentication/executions/$dead_id" -r "$TARGET_REALM" >/dev/null
      if [[ $CHECK_WRITES == true ]]; then
        log "post broker login flow '$POST_BROKER_FLOW_ALIAS': would remove subflow '$POST_BROKER_DEAD_SUBFLOW' ($dead_requirement; no enabled condition: it never runs)"
      else
        log "post broker login flow '$POST_BROKER_FLOW_ALIAS': updated (removed subflow '$POST_BROKER_DEAD_SUBFLOW', $dead_requirement; no enabled condition: it never ran)"
      fi
    fi
    if [[ -z $offer_id ]]; then
      kcadm create "authentication/flows/$flow_path/executions/execution" -r "$TARGET_REALM" \
        -b "{\"provider\":\"$POST_BROKER_OFFER_STEP\"}" >/dev/null
      if [[ $CHECK_WRITES != true ]]; then
        rows=$(kcadm get "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" \
          --fields id,providerId --format csv --noquotes)
        offer_id=$(id_from_csv "$POST_BROKER_OFFER_STEP" "$rows" || true)
        [[ -n $offer_id ]] || { printf "Flow '%s' has no %s after it was added\n" "$POST_BROKER_FLOW_ALIAS" "$POST_BROKER_OFFER_STEP" >&2; return 1; }
        kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
          -b "{\"id\":\"$offer_id\",\"requirement\":\"REQUIRED\"}" >/dev/null
      fi
      log "post broker login flow '$POST_BROKER_FLOW_ALIAS': updated (added $POST_BROKER_OFFER_STEP, REQUIRED)"
    elif [[ $offer_requirement != REQUIRED ]]; then
      kcadm update "authentication/flows/$flow_path/executions" -r "$TARGET_REALM" -n \
        -b "{\"id\":\"$offer_id\",\"requirement\":\"REQUIRED\",\"priority\":$offer_priority}" >/dev/null
      log "post broker login flow '$POST_BROKER_FLOW_ALIAS': updated ($POST_BROKER_OFFER_STEP $offer_requirement -> REQUIRED)"
    elif [[ -z $dead_id ]]; then
      log "post broker login flow '$POST_BROKER_FLOW_ALIAS': unchanged ($POST_BROKER_OFFER_STEP REQUIRED, nothing else)"
    fi
  fi
  if [[ $bound == "$POST_BROKER_FLOW_ALIAS" ]]; then
    log "identity provider $YTU_IDP_ALIAS post broker login flow: unchanged ('$POST_BROKER_FLOW_ALIAS')"
  else
    kcadm update "identity-provider/instances/$YTU_IDP_ALIAS" -r "$TARGET_REALM" -s "postBrokerLoginFlowAlias=$POST_BROKER_FLOW_ALIAS" >/dev/null
    log "identity provider $YTU_IDP_ALIAS post broker login flow: updated (none -> '$POST_BROKER_FLOW_ALIAS')"
  fi
}

# Deletes each of BROKER_FLOWS_TO_DELETE that nothing binds (see above). What
# binds a flow: the realm's seven flow bindings, an identity provider's first or post broker login
# flow and another flow's subflow execution (by alias), a client's flow overrides (by id). Every
# identity provider is read, a page of BROKER_FLOWS_IDP_PAGE at a time (Keycloak returns at most 100
# without max). Exit 1 before any delete when one is bound, built in or not a top-level flow.
BROKER_FLOWS_IDP_PAGE=100
delete_unbound_broker_flows() {
  local alias flow_id flow_file realm_file idps_file page_file flows_file clients_file uses binding value first count
  local deletable=()
  for alias in "${BROKER_FLOWS_TO_DELETE[@]}"; do
    if flow_id=$(optional_lookup flow_id_by_alias "$alias"); then
      :
    else
      return $?
    fi
    if [[ -z $flow_id ]]; then
      log "authentication flow '$alias': unchanged (absent)"
      continue
    fi
    flow_file=$(mktemp "$WORK_DIR/flow-to-delete.XXXXXX")
    kcadm_json "authentication/flows/$flow_id" -r "$TARGET_REALM" >"$flow_file"
    if [[ $(json_tool field builtIn <"$flow_file") != false || $(json_tool field topLevel <"$flow_file") != true ]]; then
      printf "Authentication flow '%s' is built in or not a top-level flow; nothing was deleted\n" "$alias" >&2
      return 1
    fi
    uses=''
    realm_file=$(mktemp "$WORK_DIR/realm-bindings.XXXXXX")
    kcadm_json "realms/$TARGET_REALM" >"$realm_file"
    for binding in browserFlow registrationFlow directGrantFlow resetCredentialsFlow clientAuthenticationFlow \
      dockerAuthenticationFlow firstBrokerLoginFlow; do
      value=$(json_tool field "$binding" <"$realm_file")
      [[ $value != "$alias" ]] || uses="${uses:+$uses, }realm $binding"
    done
    idps_file=$(mktemp "$WORK_DIR/idp-bindings.XXXXXX")
    page_file=$(mktemp "$WORK_DIR/idp-page.XXXXXX")
    first=0
    while :; do
      if ! kcadm get identity-provider/instances -r "$TARGET_REALM" -q "first=$first" -q "max=$BROKER_FLOWS_IDP_PAGE" \
        --fields alias,firstBrokerLoginFlowAlias,postBrokerLoginFlowAlias >"$page_file"; then
        printf 'Identity providers are not readable with this session; nothing was deleted\n' >&2
        return 1
      fi
      cat "$page_file" >>"$idps_file"
      count=$(grep -Ec '^[[:space:]]*"alias"[[:space:]]*:' "$page_file" || true)
      ((count >= BROKER_FLOWS_IDP_PAGE)) || break
      first=$((first + BROKER_FLOWS_IDP_PAGE))
    done
    # A JSON string value: the alias is matched whole, its trailing space too.
    if grep -Fq "\"$alias\"" "$idps_file"; then
      uses="${uses:+$uses, }an identity provider's first or post broker login flow"
    fi
    # A subflow execution names its flow by alias (pretty JSON: key and value on one line).
    flows_file=$(mktemp "$WORK_DIR/flow-subflows.XXXXXX")
    kcadm_json authentication/flows -r "$TARGET_REALM" >"$flows_file"
    if grep -F "\"$alias\"" "$flows_file" | grep -Eq '"flowAlias"[[:space:]]*:'; then
      uses="${uses:+$uses, }a subflow of another flow"
    fi
    clients_file=$(mktemp "$WORK_DIR/client-bindings.XXXXXX")
    kcadm_json clients -r "$TARGET_REALM" --fields 'clientId,authenticationFlowBindingOverrides(*)' >"$clients_file"
    if grep -Fq "$flow_id" "$clients_file"; then
      uses="${uses:+$uses, }a client's flow override"
    fi
    if [[ -n $uses ]]; then
      printf "Authentication flow '%s' is bound (%s); nothing was deleted\n" "$alias" "$uses" >&2
      return 1
    fi
    deletable+=("$flow_id" "$alias")
  done
  set -- "${deletable[@]+"${deletable[@]}"}"
  while (($#)); do
    kcadm delete "authentication/flows/$1" -r "$TARGET_REALM" >/dev/null
    if [[ $CHECK_WRITES == true ]]; then
      log "authentication flow '$2': would be deleted (bound nowhere: no realm binding, identity provider, client override or parent flow)"
    else
      log "authentication flow '$2': deleted (bound nowhere: no realm binding, identity provider, client override or parent flow)"
    fi
    shift 2
  done
}

# The realm's required action sky-personal-email-offer (see
# PERSONAL_EMAIL_OFFER above).
reconcile_personal_email_offer() {
  reconcile_switched_required_action 'personal e-mail offer' "$PERSONAL_EMAIL_OFFER_ACTION" \
    "$PERSONAL_EMAIL_OFFER_NAME" KEYCLOAK_PERSONAL_EMAIL_OFFER "$PERSONAL_EMAIL_OFFER" 1.18.0
}

# "Bu cihazda oturumum açık kalsın mı?" after a YTÜ login: the realm's required action
# sky-stay-signed-in (see STAY_SIGNED_IN above). With on it also runs after every other required
# action of the realm (the last page before the application, as Microsoft asks); keep only reports
# when it does not. The question needs the realm's remember-me on (config/account-center-realm.json):
# without it the action never asks, and the run says so.
reconcile_stay_signed_in() {
  local actions_csv mine others last remember_me
  reconcile_switched_required_action 'stay signed in' "$STAY_SIGNED_IN_ACTION" \
    "$STAY_SIGNED_IN_NAME" KEYCLOAK_STAY_SIGNED_IN "$STAY_SIGNED_IN" 1.19.0
  actions_csv=$(kcadm get authentication/required-actions -r "$TARGET_REALM" \
    --fields alias,enabled,priority --format csv --noquotes)
  mine=$(grep -E "^$STAY_SIGNED_IN_ACTION,true," <<<"$actions_csv" | cut -d, -f3 || true)
  [[ -n $mine ]] || return 0
  others=$(grep -Ev "^$STAY_SIGNED_IN_ACTION," <<<"$actions_csv" | cut -d, -f3 | sort -n | tail -n 1 || true)
  last=${others:--1}
  if ((mine > last)); then
    log "stay signed in required action order: unchanged (priority $mine, after every other required action)"
  elif [[ $STAY_SIGNED_IN == on ]]; then
    kcadm update "authentication/required-actions/$STAY_SIGNED_IN_ACTION" -r "$TARGET_REALM" \
      -s "priority=$((last + 1))" >/dev/null
    mine=$(kcadm get authentication/required-actions -r "$TARGET_REALM" --fields alias,priority --format csv --noquotes \
      | grep -E "^$STAY_SIGNED_IN_ACTION," | cut -d, -f2 || true)
    if [[ $mine != "$((last + 1))" ]]; then
      printf 'Required action %s has priority "%s" after the change, not %s; inspect it in the Admin Console\n' \
        "$STAY_SIGNED_IN_ACTION" "$mine" "$((last + 1))" >&2
      return 1
    fi
    log "stay signed in required action order: updated (priority -> $mine, after every other required action)"
  else
    warn "the stay signed in question runs before another required action (priority $mine, the last is $last); KEYCLOAK_STAY_SIGNED_IN=on puts it last"
  fi
  remember_me=$(kcadm_json "realms/$TARGET_REALM" --fields rememberMe | json_tool field rememberMe)
  if [[ $remember_me != true ]]; then
    warn "the realm has remember-me off: the stay signed in question is never asked until rememberMe=true (config/account-center-realm.json)"
  fi
}

# The realm's required action sky-club-primary (see CLUB_PRIMARY above). With on it also
# runs before every other required action of the realm, enabled or not (Keycloak runs a sign-in's
# required actions by priority, the user's and the session's together): its priority goes below the
# lowest of the others and is read back. keep only reports when it does not come first.
reconcile_club_primary_change() {
  local actions_csv mine others first
  reconcile_switched_required_action 'club-domain Primary e-mail' "$CLUB_PRIMARY_ACTION" \
    "$CLUB_PRIMARY_NAME" KEYCLOAK_CLUB_PRIMARY_CHANGE "$CLUB_PRIMARY" 1.31.0
  actions_csv=$(kcadm get authentication/required-actions -r "$TARGET_REALM" \
    --fields alias,enabled,priority --format csv --noquotes)
  mine=$(grep -E "^$CLUB_PRIMARY_ACTION,true," <<<"$actions_csv" | cut -d, -f3 || true)
  [[ -n $mine ]] || return 0
  others=$(grep -Ev "^$CLUB_PRIMARY_ACTION," <<<"$actions_csv" | cut -d, -f3 | sort -n | head -n 1 || true)
  first=${others:-1}
  if ((mine < first)); then
    log "club-domain Primary e-mail required action order: unchanged (priority $mine, before every other required action)"
  elif [[ $CLUB_PRIMARY == on ]]; then
    kcadm update "authentication/required-actions/$CLUB_PRIMARY_ACTION" -r "$TARGET_REALM" \
      -s "priority=$((first - 1))" >/dev/null
    mine=$(kcadm get authentication/required-actions -r "$TARGET_REALM" --fields alias,priority --format csv --noquotes \
      | grep -E "^$CLUB_PRIMARY_ACTION," | cut -d, -f2 || true)
    if [[ $mine != "$((first - 1))" ]]; then
      printf 'Required action %s has priority "%s" after the change, not %s; inspect it in the Admin Console\n' \
        "$CLUB_PRIMARY_ACTION" "$mine" "$((first - 1))" >&2
      return 1
    fi
    log "club-domain Primary e-mail required action order: updated (priority -> $mine, before every other required action)"
  else
    warn "the club-domain Primary e-mail step does not run first (priority $mine, the first other is $first); KEYCLOAK_CLUB_PRIMARY_CHANGE=on puts it first"
  fi
}

# A required action of the SPI that a flag switches realm by realm (KEYCLOAK_PERSONAL_EMAIL_OFFER,
# KEYCLOAK_STAY_SIGNED_IN, KEYCLOAK_CLUB_PRIMARY_CHANGE): on registers it when the image offers it and Keycloak lists it as
# unregistered (Keycloak registers it enabled), then enables it and keeps defaultAction false; off
# disables a registered action and leaves an unregistered one alone; keep only reports, so a full
# reconciliation never turns it on or off. It is never a default action (that would put it on every
# new account). The state is read back after every write.
# reconcile_switched_required_action LABEL ACTION NAME FLAG_NAME FLAG_VALUE SPI_VERSION
reconcile_switched_required_action() {
  local label=$1 action=$2 name=$3 flag_name=$4 flag=$5 spi_version=$6
  local actions_csv current enabled default_action unregistered
  actions_csv=$(kcadm get authentication/required-actions -r "$TARGET_REALM" \
    --fields alias,enabled,defaultAction --format csv --noquotes)
  current=$(grep -E "^$action," <<<"$actions_csv" || true)
  IFS=, read -r _ enabled default_action <<<"${current:-,,}"
  if [[ $flag == keep ]]; then
    if [[ -z $current ]]; then
      log "$label required action: unchanged (not registered; $flag_name=on registers and enables it)"
    else
      log "$label required action: unchanged (enabled=$enabled; $flag_name=on or off changes it)"
    fi
    return 0
  fi
  if [[ $flag == off ]]; then
    if [[ -z $current ]]; then
      log "$label required action: unchanged (not registered; $flag_name=off)"
    elif [[ $enabled == false && $default_action == false ]]; then
      log "$label required action: unchanged (disabled)"
    else
      kcadm update "authentication/required-actions/$action" -r "$TARGET_REALM" \
        -s enabled=false -s defaultAction=false >/dev/null
      verify_switched_required_action "$action" false
      log "$label required action: updated (enabled=$enabled -> disabled)"
    fi
    return 0
  fi
  if [[ -z $current ]]; then
    unregistered=$(kcadm get authentication/unregistered-required-actions -r "$TARGET_REALM" --fields providerId \
      --format csv --noquotes)
    if ! grep -Fxq "$action" <<<"$unregistered"; then
      printf 'The image offers no %s required action (SPI %s or later); nothing was changed\n' \
        "$action" "$spi_version" >&2
      return 1
    fi
    kcadm create authentication/register-required-action -r "$TARGET_REALM" \
      -b "{\"providerId\":\"$action\",\"name\":\"$name\"}" >/dev/null
    kcadm update "authentication/required-actions/$action" -r "$TARGET_REALM" \
      -s enabled=true -s defaultAction=false >/dev/null
    verify_switched_required_action "$action" true
    log "$label required action: updated (registered and enabled)"
  elif [[ $enabled == true && $default_action == false ]]; then
    log "$label required action: unchanged (enabled)"
  else
    kcadm update "authentication/required-actions/$action" -r "$TARGET_REALM" \
      -s enabled=true -s defaultAction=false >/dev/null
    verify_switched_required_action "$action" true
    log "$label required action: updated (enabled=$enabled defaultAction=$default_action -> enabled)"
  fi
}

verify_switched_required_action() {
  local action=$1 wanted=$2 actual
  actual=$(kcadm get authentication/required-actions -r "$TARGET_REALM" --fields alias,enabled,defaultAction \
    --format csv --noquotes | grep -E "^$action," || true)
  if [[ $actual != "$action,$wanted,false" ]]; then
    printf 'Required action %s is "%s" after the change, not enabled=%s defaultAction=false; inspect it in the Admin Console\n' \
      "$action" "$actual" "$wanted" >&2
    return 1
  fi
}

# Reads ENDPOINT, compares the desired fields against it and writes only when at least one
# differs. Objects compare as subsets and arrays as multisets, so an unchanged realm, client
# or client scope produces no admin event. Extra arguments (for example "-r realm") are
# passed to both kcadm calls.
apply_fields_if_changed() {
  local label=$1
  local desired_file=$2
  local endpoint=$3
  shift 3
  local live_file changed
  live_file=$(mktemp "$WORK_DIR/live.XXXXXX")
  kcadm_json "$endpoint" "$@" >"$live_file"
  changed=$(json_tool diff-fields "$desired_file" <"$live_file")
  if [[ -z $changed ]]; then
    log "$label: unchanged"
    return 0
  fi
  kcadm update "$endpoint" "$@" -n -f "$desired_file" >/dev/null
  log "$label: updated ($(tr '\n' ' ' <<<"$changed" | sed 's/ $//'))"
}

reconcile_realm_settings() {
  apply_fields_if_changed 'realm session, login and theme settings' \
    "$CONFIG_DIR/account-center-realm.json" "realms/$TARGET_REALM"
}

reconcile_brute_force_and_password_policy() {
  local login_csv
  apply_fields_if_changed 'brute force protection and password policy' \
    "$CONFIG_DIR/account-center-realm-security.json" "realms/$TARGET_REALM"
  # Username changes go through the sky-account extension; Account REST must not be able to
  # edit the username, and both e-mail addresses of a person sign in through the SKY LAB
  # authenticator, which requires unique e-mails.
  login_csv=$(kcadm get "realms/$TARGET_REALM" \
    --fields editUsernameAllowed,loginWithEmailAllowed,duplicateEmailsAllowed \
    --format csv \
    --noquotes)
  if [[ $login_csv != 'false,true,false' ]]; then
    printf 'Realm login settings differ from editUsernameAllowed=false, loginWithEmailAllowed=true, duplicateEmailsAllowed=false: %s\n' "$login_csv" >&2
    return 1
  fi
  log 'login settings asserted: editUsernameAllowed=false loginWithEmailAllowed=true duplicateEmailsAllowed=false'
}

# User and admin event retention (EVENT_RETENTION_* above). The four settings are fields of the
# realm; the admin event expiration is a realm attribute and is sent with the complete live
# attribute map (Keycloak drops every attribute a PUT with "attributes" leaves out). Both go in one
# PUT, and only when one of them differs, so an unchanged realm produces no admin event. The
# realm PUT needs manage-realm, which the reconciler identity holds; Keycloak's events/config
# endpoint (manage-events) is not used. Listeners and enabled event types are never sent.
reconcile_event_retention() {
  local desired_file="$WORK_DIR/event-retention.json" live_file="$WORK_DIR/event-retention-live.json"
  local attribute_file="$WORK_DIR/event-retention-attribute.json" write_file="$WORK_DIR/event-retention-write.json"
  local label="realm event retention (user and admin events ${EVENT_RETENTION_SECONDS} s, admin event details on)"
  local changed
  printf '%s\n' "$EVENT_RETENTION_SETTINGS" >"$desired_file"
  printf '{"attributes":{"%s":"%s"}}\n' "$ADMIN_EVENTS_EXPIRATION_ATTRIBUTE" "$EVENT_RETENTION_SECONDS" \
    >"$attribute_file"
  kcadm_json "realms/$TARGET_REALM" >"$live_file"
  changed=$(json_tool diff-fields "$desired_file" <"$live_file")
  if [[ -n $(json_tool diff-fields "$attribute_file" <"$live_file") ]]; then
    json_tool realm-attribute "$ADMIN_EVENTS_EXPIRATION_ATTRIBUTE" "$EVENT_RETENTION_SECONDS" \
      <"$live_file" >"$attribute_file"
    json_tool merge "$desired_file" "$attribute_file" >"$write_file"
    changed=$(printf '%s\nattributes.%s' "$changed" "$ADMIN_EVENTS_EXPIRATION_ATTRIBUTE")
  elif [[ -n $changed ]]; then
    cp "$desired_file" "$write_file"
  else
    log "$label: unchanged"
    return 0
  fi
  kcadm update "realms/$TARGET_REALM" -n -f "$write_file" >/dev/null
  log "$label: updated ($(sed '/^$/d' <<<"$changed" | tr '\n' ' ' | sed 's/ $//'))"
}

# The realm's RabbitMQ event listener (KEYCLOAK_RABBITMQ_EVENTS above). Only its own entry of
# eventsListeners is written, with one realm PUT of that field alone (manage-realm) and only when it
# changes, so an unchanged realm produces no admin event.
reconcile_rabbitmq_event_listener() {
  local label="realm event listener $RABBITMQ_EVENT_LISTENER" live entry state=off
  local write_file="$WORK_DIR/event-listeners.json" listeners=() kept=()
  local shape='^\[("[A-Za-z0-9_.-]+"(,"[A-Za-z0-9_.-]+")*)?\]$'
  live=$(kcadm_json "realms/$TARGET_REALM" --fields eventsListeners | json_tool field eventsListeners)
  [[ -n $live ]] || live='[]'
  if [[ ! $live =~ $shape ]]; then
    printf '%s: the realm eventsListeners are not a list of provider ids: %s\n' "$label" "$live" >&2
    return 1
  fi
  live=${live#[}
  live=${live%]}
  [[ -z $live ]] || IFS=',' read -ra listeners <<<"$live"
  for entry in ${listeners[@]+"${listeners[@]}"}; do
    entry=${entry//\"/}
    if [[ $entry == "$RABBITMQ_EVENT_LISTENER" ]]; then
      state=on
    else
      kept+=("$entry")
    fi
  done
  if [[ $RABBITMQ_EVENTS == keep ]]; then
    log "$label: unchanged ($state; KEYCLOAK_RABBITMQ_EVENTS=on or off changes it)"
    return 0
  fi
  if [[ $RABBITMQ_EVENTS == "$state" ]]; then
    log "$label: unchanged ($state)"
    return 0
  fi
  [[ $RABBITMQ_EVENTS == off ]] || kept+=("$RABBITMQ_EVENT_LISTENER")
  {
    printf '{"eventsListeners":['
    for entry in "${!kept[@]}"; do
      ((entry == 0)) || printf ','
      printf '"%s"' "${kept[$entry]}"
    done
    printf ']}\n'
  } >"$write_file"
  kcadm update "realms/$TARGET_REALM" -n -f "$write_file" >/dev/null
  log "$label: updated ($state -> $RABBITMQ_EVENTS)"
}

validate_passkey_policy_inputs() {
  local origin host configured_origins
  if [[ ! $PASSKEY_RP_ID =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]]; then
    printf 'KEYCLOAK_PASSKEY_RP_ID must be a lowercase DNS name without scheme, port or path\n' >&2
    return 1
  fi
  if [[ $REQUIRE_PRODUCTION_HOST == true && $PASSKEY_RP_ID != yildizskylab.com ]]; then
    printf 'Production KEYCLOAK_PASSKEY_RP_ID must be exactly yildizskylab.com\n' >&2
    return 1
  fi
  PASSKEY_EXTRA_ORIGIN_LIST=()
  IFS=',' read -ra configured_origins <<<"$PASSKEY_EXTRA_ORIGINS"
  for origin in ${configured_origins[@]+"${configured_origins[@]}"}; do
    origin=${origin//[[:space:]]/}
    [[ -n $origin ]] || continue
    if [[ ! $origin =~ ^(https?)://([a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*)(:[0-9]{1,5})?$ ]]; then
      printf 'KEYCLOAK_PASSKEY_EXTRA_ORIGINS entries must be plain origins (scheme://host[:port]): %s\n' "$origin" >&2
      return 1
    fi
    host=${BASH_REMATCH[2]}
    if [[ $host != "$PASSKEY_RP_ID" && $host != *".$PASSKEY_RP_ID" ]]; then
      printf 'Passkey extra origin %s is not within the relying party id %s\n' "$origin" "$PASSKEY_RP_ID" >&2
      return 1
    fi
    if [[ $REQUIRE_PRODUCTION_HOST == true && ${BASH_REMATCH[1]} != https ]]; then
      printf 'Production passkey extra origins must use https: %s\n' "$origin" >&2
      return 1
    fi
    PASSKEY_EXTRA_ORIGIN_LIST+=("$origin")
  done
  if [[ ${#PASSKEY_EXTRA_ORIGIN_LIST[@]} == 0 ]]; then
    printf 'KEYCLOAK_PASSKEY_EXTRA_ORIGINS must name at least the Account Center origin\n' >&2
    return 1
  fi
}

# The relying party id makes one passkey valid on every SKY LAB origin (e., my., WebViews);
# the extra origins let Account Center run WebAuthn ceremonies against this realm policy.
# Keycloak rebuilds the whole passwordless policy from one realm update (defaults for every
# field the update leaves out), so the complete policy is declared in one document:
# account-center-passkey-policy.json plus the environment-derived rpId and extra origins.
# The two-factor WebAuthn policy (webAuthnPolicy*) is deliberately left unmanaged. Realm PUTs
# that carry no "attributes" map (this one and the realm settings above) make Keycloak reset
# the CIBA and PAR lifespans to their defaults; SKY LAB uses neither beyond the defaults.
#
# Every passkey registered before a relying party id change stops verifying, so the moment of
# a change is recorded in the realm attribute skylab.passkeyRpIdSwitchedAt before the policy
# is written: cleanup-legacy-passkeys.sh takes it as the cutover and refuses a later one. The
# attribute is written through the complete live "attributes" map because Keycloak drops every
# realm attribute that a PUT with "attributes" leaves out. Writing it first keeps a failed run
# repairable: the next run still sees the old relying party id and records the moment again.
reconcile_passkey_policy() {
  local desired_file="$WORK_DIR/passkey-policy.json" extra_file="$WORK_DIR/passkey-extra.json"
  local live_file="$WORK_DIR/passkey-live.json" switch_file="$WORK_DIR/passkey-switch.json"
  local origins_json='' origin live_rp_id switched_at
  validate_passkey_policy_inputs
  for origin in "${PASSKEY_EXTRA_ORIGIN_LIST[@]}"; do
    origins_json="$origins_json,\"$origin\""
  done
  origins_json="[${origins_json#,}]"
  printf '{"webAuthnPolicyPasswordlessRpId":"%s","webAuthnPolicyPasswordlessExtraOrigins":%s}\n' \
    "$PASSKEY_RP_ID" "$origins_json" >"$extra_file"
  json_tool merge "$CONFIG_DIR/account-center-passkey-policy.json" "$extra_file" >"$desired_file"
  kcadm_json "realms/$TARGET_REALM" >"$live_file"
  live_rp_id=$(json_tool field webAuthnPolicyPasswordlessRpId <"$live_file")
  if [[ $live_rp_id != "$PASSKEY_RP_ID" ]]; then
    switched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    json_tool realm-attribute "$PASSKEY_SWITCH_ATTRIBUTE" "$switched_at" <"$live_file" >"$switch_file"
    kcadm update "realms/$TARGET_REALM" -n -f "$switch_file" >/dev/null
    log "passkey relying party id switches from '${live_rp_id:-(empty)}' to '$PASSKEY_RP_ID': realm attribute $PASSKEY_SWITCH_ATTRIBUTE=$switched_at recorded; passkeys registered before it stop verifying (cleanup-legacy-passkeys.sh)"
  fi
  apply_fields_if_changed "passwordless passkey policy (rpId=$PASSKEY_RP_ID extraOrigins=$origins_json)" \
    "$desired_file" "realms/$TARGET_REALM"
}

reconcile_required_actions() {
  local actions_csv alias enabled default_action updated=''
  actions_csv=$(kcadm get authentication/required-actions -r "$TARGET_REALM" \
    --fields alias,enabled,defaultAction \
    --format csv \
    --noquotes)
  while IFS='|' read -r alias enabled default_action; do
    [[ -n $alias ]] || continue
    if grep -Fxq "$alias,$enabled,$default_action" <<<"$actions_csv"; then
      continue
    fi
    kcadm update "authentication/required-actions/$alias" \
      -r "$TARGET_REALM" \
      -s "enabled=$enabled" \
      -s "defaultAction=$default_action" >/dev/null
    updated="$updated $alias"
  done <"$CONFIG_DIR/account-center-required-actions.tsv"
  if [[ -z $updated ]]; then
    log 'required actions: unchanged'
  else
    log "required actions: updated (${updated# })"
  fi
}

# The User Profile keeps its live shape (groups, annotations, requirements, message keys).
# It only gains the SKY LAB attributes the sky-account extension writes at model level, makes
# firstName, lastName and email user:view-only and never leaves unmanaged attributes
# editable by the person.
reconcile_user_profile() {
  local live_file="$WORK_DIR/user-profile.json" desired_file="$WORK_DIR/user-profile.desired.json"
  local status policy
  kcadm_json users/profile -r "$TARGET_REALM" >"$live_file"
  if json_tool user-profile "$CONFIG_DIR/account-center-user-profile.json" \
    <"$live_file" >"$desired_file"; then
    log 'user profile: unchanged'
  else
    status=$?
    if [[ $status != 3 ]]; then
      printf 'User Profile merge failed with status %s\n' "$status" >&2
      return 1
    fi
    kcadm update users/profile -r "$TARGET_REALM" -n -f "$desired_file" >/dev/null
    log 'user profile: updated (SKY LAB attributes, user:view-only identity fields, unmanagedAttributePolicy=ADMIN_VIEW)'
  fi
  policy=$(kcadm get users/profile -r "$TARGET_REALM" \
    --fields unmanagedAttributePolicy \
    --format csv \
    --noquotes)
  if [[ $policy != ADMIN_VIEW ]]; then
    printf 'User Profile unmanagedAttributePolicy is %s instead of ADMIN_VIEW\n' "${policy:-unset}" >&2
    return 1
  fi
}

prune_protocol_mappers() {
  local scope_id=$1
  shift
  local mappers_csv id name allowed_name
  local seen_names='|'
  local keep pruned=''
  if ! mappers_csv=$(kcadm get "client-scopes/$scope_id/protocol-mappers/models" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes); then
    printf 'Failed to read protocol mappers for client scope %s\n' "$scope_id" >&2
    return 2
  fi
  while IFS=, read -r id name; do
    [[ -n $id ]] || continue
    keep=false
    for allowed_name in "$@"; do
      if [[ $name == "$allowed_name" && $seen_names != *"|$name|"* ]]; then
        seen_names="$seen_names$name|"
        keep=true
        break
      fi
    done
    if [[ $keep == true ]]; then
      continue
    fi
    kcadm delete "client-scopes/$scope_id/protocol-mappers/models/$id" \
      -r "$TARGET_REALM" >/dev/null
    pruned="$pruned $name"
  done <<<"$mappers_csv"
  if [[ -n $pruned ]]; then
    log "pruned protocol mappers from scope $scope_id:${pruned}"
  fi
}

# Creates missing mappers and rewrites drifted ones; mappers that already match the desired
# body are left alone so an unchanged scope produces no admin event.
ensure_protocol_mappers() {
  local scope_id=$1
  local desired_file=$2
  local live_file="$WORK_DIR/mappers-$scope_id.json" plan action mapper_id name body changed=''
  if ! kcadm_json "client-scopes/$scope_id/protocol-mappers/models" \
    -r "$TARGET_REALM" >"$live_file"; then
    printf 'Failed to read protocol mappers for client scope %s\n' "$scope_id" >&2
    return 2
  fi
  plan=$(json_tool mapper-diff "$desired_file" <"$live_file")
  [[ -n $plan ]] || return 0
  while IFS=$'\t' read -r action mapper_id name body; do
    [[ -n $action ]] || continue
    case $action in
      create)
        kcadm_quiet create "client-scopes/$scope_id/protocol-mappers/models" \
          -r "$TARGET_REALM" \
          -b "$body"
        changed="$changed +$name"
        ;;
      update)
        kcadm_quiet update "client-scopes/$scope_id/protocol-mappers/models/$mapper_id" \
          -r "$TARGET_REALM" \
          -n \
          -b "$body"
        changed="$changed ~$name"
        ;;
      *)
        printf 'Unexpected mapper plan entry: %s\n' "$action" >&2
        return 1
        ;;
    esac
  done <<<"$plan"
  log "protocol mappers of scope $scope_id: updated (${changed# })"
}

# Ensures one source-controlled client scope: attributes, allowlisted mappers, nothing else. Without a
# mappers file the scope carries no mapper at all (it only opens roles, reconcile_scope_mappings).
# Leaves the scope id in ENSURED_SCOPE_ID (stdout carries the log lines).
ensure_client_scope() {
  local scope_name=$1
  local mappers_file=${2:-}
  local scope_id desired_file="$WORK_DIR/scope-$scope_name.json" allowed_names
  printf '{"name":"%s","protocol":"openid-connect","attributes":{"include.in.token.scope":"false","display.on.consent.screen":"false"}}\n' \
    "$scope_name" >"$desired_file"
  scope_id=$(optional_lookup client_scope_id_by_name "$scope_name")
  if [[ -z $scope_id ]]; then
    scope_id=$(kcadm create client-scopes -r "$TARGET_REALM" -i -f "$desired_file")
    log "client scope $scope_name: created"
  fi
  apply_fields_if_changed "client scope $scope_name" "$desired_file" \
    "client-scopes/$scope_id" -r "$TARGET_REALM"
  ENSURED_SCOPE_ID=$scope_id
  if [[ -z $mappers_file ]]; then
    prune_protocol_mappers "$scope_id"
    return 0
  fi
  allowed_names=$(json_tool names <"$mappers_file")
  [[ -n $allowed_names ]] || {
    printf 'No protocol mappers are declared in %s\n' "$mappers_file" >&2
    return 1
  }
  # shellcheck disable=SC2086
  prune_protocol_mappers "$scope_id" $allowed_names
  ensure_protocol_mappers "$scope_id" "$mappers_file"
}

ensure_default_client_scope() {
  local client_uuid=$1
  local scope_id=$2
  local scope_name=$3
  local default_scopes
  default_scopes=$(kcadm get "clients/$client_uuid/default-client-scopes" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  if ! grep -Eq "^$scope_id," <<<"$default_scopes"; then
    kcadm update "clients/$client_uuid/default-client-scopes/$scope_id" \
      -r "$TARGET_REALM" \
      -n \
      -b '{}' >/dev/null
    log "default client scope $scope_name attached to client $client_uuid"
  fi
}

ensure_account_center_client() {
  ACCOUNT_CENTER_UUID=$(optional_lookup client_id_by_client_id "$CLIENT_ID")
  if [[ -z $ACCOUNT_CENTER_UUID ]]; then
    ACCOUNT_CENTER_UUID=$(kcadm create clients -r "$TARGET_REALM" -i \
      -s "clientId=$CLIENT_ID" \
      -s name='SKY LAB Account Center' \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=false \
      -s bearerOnly=false)
    log "client $CLIENT_ID: created"
  fi
}

# fullScopeAllowed stays false: Keycloak Admin REST authorizes a bearer token through
# AdminAuth.hasAppRole = user.hasRole(role) && client.hasScope(role), and client.hasScope is
# true for every role once full scope is on, so a my. token of a person holding
# realm-management roles would be a valid Admin REST credential. The sky_authorization
# permissions view is therefore produced by the sky-authorization-mapper of the SPI, which
# reads the person's effective client roles itself instead of going through the client scope.
# The integration harness proves that a token of a view-users holder gets 403 from Admin REST.
reconcile_account_center_client() {
  local desired_file="$WORK_DIR/client-$CLIENT_ID.json"
  local callback_uri="$BASE_URL/api/auth/callback"
  local logout_uri="$BASE_URL/api/auth/logout/callback"
  local backchannel_logout_uri="$BASE_URL/api/auth/backchannel-logout"
  cat >"$desired_file" <<EOF
{
  "clientId": "$CLIENT_ID",
  "name": "SKY LAB Account Center",
  "enabled": true,
  "protocol": "openid-connect",
  "clientAuthenticatorType": "client-secret",
  "publicClient": false,
  "bearerOnly": false,
  "standardFlowEnabled": true,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": false,
  "authorizationServicesEnabled": false,
  "consentRequired": false,
  "frontchannelLogout": false,
  "fullScopeAllowed": false,
  "rootUrl": "$BASE_URL",
  "baseUrl": "$BASE_URL/",
  "adminUrl": "$BASE_URL",
  "redirectUris": ["$callback_uri"],
  "webOrigins": [],
  "attributes": {
    "pkce.code.challenge.method": "S256",
    "require.pushed.authorization.requests": "true",
    "backchannel.logout.url": "$backchannel_logout_uri",
    "backchannel.logout.session.required": "true",
    "backchannel.logout.revoke.offline.tokens": "true",
    "post.logout.redirect.uris": "$logout_uri"
  }
}
EOF
  apply_fields_if_changed "client $CLIENT_ID" "$desired_file" \
    "clients/$ACCOUNT_CENTER_UUID" -r "$TARGET_REALM"
}

reconcile_account_center_client_scopes() {
  local scope_uuid=$1
  local core_scope_uuid=$2
  local default_scopes optional_scopes default_scope_id default_scope_name
  local optional_scope_id optional_scope_name required_default_scope_id
  default_scopes=$(kcadm get "clients/$ACCOUNT_CENTER_UUID/default-client-scopes" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  while IFS=, read -r default_scope_id default_scope_name; do
    [[ -n $default_scope_id ]] || continue
    if [[ $default_scope_id != "$scope_uuid" && $default_scope_id != "$core_scope_uuid" ]]; then
      kcadm delete "clients/$ACCOUNT_CENTER_UUID/default-client-scopes/$default_scope_id" \
        -r "$TARGET_REALM" >/dev/null
      log "client $CLIENT_ID: detached default scope $default_scope_name"
    fi
  done <<<"$default_scopes"
  for required_default_scope_id in "$scope_uuid" "$core_scope_uuid"; do
    if ! grep -Eq "^$required_default_scope_id," <<<"$default_scopes"; then
      kcadm update "clients/$ACCOUNT_CENTER_UUID/default-client-scopes/$required_default_scope_id" \
        -r "$TARGET_REALM" \
        -n \
        -b '{}' >/dev/null
      log "client $CLIENT_ID: attached default scope $required_default_scope_id"
    fi
  done

  optional_scopes=$(kcadm get "clients/$ACCOUNT_CENTER_UUID/optional-client-scopes" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  while IFS=, read -r optional_scope_id optional_scope_name; do
    [[ -n $optional_scope_id ]] || continue
    kcadm delete "clients/$ACCOUNT_CENTER_UUID/optional-client-scopes/$optional_scope_id" \
      -r "$TARGET_REALM" >/dev/null
    log "client $CLIENT_ID: detached optional scope $optional_scope_name"
  done <<<"$optional_scopes"
}

# Client scope mappings for the built-in account client. manage-account-links is required
# because the idp_link application-initiated action checks client.hasScope() in addition to
# the token roles; the hardcoded role mapper alone does not satisfy that check.
reconcile_account_scope_mappings() {
  local account_client_uuid assigned_account_roles assigned_role_id assigned_role_name
  local role_name role_uuid keep allowed changed=''
  account_client_uuid=$(optional_lookup client_id_by_client_id account)
  if [[ -z $account_client_uuid ]]; then
    printf 'Built-in account client was not found\n' >&2
    exit 1
  fi
  assigned_account_roles=$(kcadm get \
    "clients/$ACCOUNT_CENTER_UUID/scope-mappings/clients/$account_client_uuid" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  while IFS=, read -r assigned_role_id assigned_role_name; do
    [[ -n $assigned_role_id ]] || continue
    keep=false
    for allowed in "${ACCOUNT_ROLE_ALLOWLIST[@]}"; do
      [[ $assigned_role_name == "$allowed" ]] && keep=true
    done
    if [[ $keep == false ]]; then
      kcadm delete "clients/$ACCOUNT_CENTER_UUID/scope-mappings/clients/$account_client_uuid" \
        -r "$TARGET_REALM" \
        -b "[{\"id\":\"$assigned_role_id\",\"name\":\"$assigned_role_name\"}]" >/dev/null
      changed="$changed -$assigned_role_name"
    fi
  done <<<"$assigned_account_roles"
  for role_name in "${ACCOUNT_ROLE_ALLOWLIST[@]}"; do
    role_uuid=$(optional_lookup client_role_id_by_name "$account_client_uuid" "$role_name")
    if [[ -z $role_uuid ]]; then
      printf 'Built-in account role was not found: %s\n' "$role_name" >&2
      exit 1
    fi
    if ! grep -Eq "^[^,]+,$role_name$" <<<"$assigned_account_roles"; then
      kcadm create "clients/$ACCOUNT_CENTER_UUID/scope-mappings/clients/$account_client_uuid" \
        -r "$TARGET_REALM" \
        -b "[{\"id\":\"$role_uuid\",\"name\":\"$role_name\"}]" >/dev/null
      changed="$changed +$role_name"
    fi
  done
  if [[ -z $changed ]]; then
    log "account role scope mappings of $CLIENT_ID: unchanged (${ACCOUNT_ROLE_ALLOWLIST[*]})"
  else
    log "account role scope mappings of $CLIENT_ID: updated (${changed# })"
  fi
}

# reconcile_skyapp_audience [UUID [without-account-center]]: UUID is skyapp's id when the caller already
# holds it (the sandbox-skyapp step, whose dry run has only a placeholder for a client it would make);
# without-account-center leaves the account-center audience out (a realm without that client, the
# sandbox's).
reconcile_skyapp_audience() {
  local skyapp_client_uuid=${1:-} account_center=${2:-} skyapp_scope_uuid
  [[ -n $skyapp_client_uuid ]] || skyapp_client_uuid=$(optional_lookup client_id_by_client_id "$SKYAPP_CLIENT_ID")
  if [[ -z $skyapp_client_uuid ]]; then
    printf 'Required client was not found: %s\n' "$SKYAPP_CLIENT_ID" >&2
    exit 1
  fi
  if [[ $account_center != without-account-center ]]; then
    ensure_client_scope "$SKYAPP_SCOPE_NAME" \
      "$CONFIG_DIR/skyapp-account-center-audience-mappers.json"
    skyapp_scope_uuid=$ENSURED_SCOPE_ID
    ensure_default_client_scope "$skyapp_client_uuid" "$skyapp_scope_uuid" "$SKYAPP_SCOPE_NAME"
  fi
  # The person's own SkyNotify endpoints (the in-app inbox, GET /v1/me/inbox) take a person's token with aud skynotify and no role. sky-app's access token gets it from the
  # same scope the SkyNotify UI's does (skynotify-api-audience: one Audience mapper, access token and
  # introspection only), kept among sky-app's default scopes. The scope is shared by skynotify and
  # skyapp from here on: a mapper added to config/skynotify-api-audience-mappers.json reaches sky-app's
  # token too, so that file must stay the skynotify audience alone. The admin panel's
  # admin-panel-skynotify-audience scope takes its mapper from the same file.
  ensure_default_audience_scope "$SKYAPP_CLIENT_ID" "$skyapp_client_uuid" "$SKYNOTIFY_SCOPE_NAME" \
    "$CONFIG_DIR/skynotify-api-audience-mappers.json"
  # core: sky-app's own scope (SKYAPP_CORE_SCOPE_NAME), one Audience mapper, access token and
  # introspection only.
  ensure_default_audience_scope "$SKYAPP_CLIENT_ID" "$skyapp_client_uuid" "$SKYAPP_CORE_SCOPE_NAME" \
    "$CONFIG_DIR/skyapp-core-audience-mappers.json"
}

# A login client whose access token must carry the audience of the API it calls, for every
# person: Keycloak's audience-resolve adds an API only when the token carries that API's roles,
# and most people hold none. frontend-main (the site) needs core (core requires it on every
# Bearer, one resource server per API: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0019-one-resource-server-per-api.md; the site's upload bridge forwards the editor's token to core /v1/media, and
# without it every CMS image upload is 401); frontend-arge (arge) needs core for the same reason
# once its CMS uploads go through core with the move to inscribed (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md); skyforms needs forms
# (forms-backend requires it: without it members get 401). The scopes were made by hand in
# production with these exact names, so they are adopted by name (never recreated), repaired when
# they drift and kept among the client's default scopes. A realm without the client skips the item
# with a warning. Today it runs for skyforms; frontend-main and frontend-arge get their core scope in
# reconcile_login_clients together with the rest of their narrowed token.
reconcile_login_client_audience() {
  local client_id=$1 scope_name=$2 mappers_file=$3
  local client_uuid
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    warn "client $client_id does not exist in realm $TARGET_REALM; skipped client scope $scope_name"
    return 0
  fi
  ensure_default_audience_scope "$client_id" "$client_uuid" "$scope_name" "$mappers_file"
}

# The source-controlled audience scope of a login client, kept among its default scopes only.
ensure_default_audience_scope() {
  local client_id=$1 client_uuid=$2 scope_name=$3 mappers_file=$4
  local scope_uuid optional_scopes
  ensure_client_scope "$scope_name" "$mappers_file"
  scope_uuid=$ENSURED_SCOPE_ID
  # Keycloak keeps one link per client and scope, so an optional link would block the default one.
  optional_scopes=$(kcadm get "clients/$client_uuid/optional-client-scopes" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  if grep -Eq "^$scope_uuid," <<<"$optional_scopes"; then
    kcadm delete "clients/$client_uuid/optional-client-scopes/$scope_uuid" \
      -r "$TARGET_REALM" >/dev/null
    log "client $client_id: detached optional scope $scope_name (it must be a default scope)"
  fi
  ensure_default_client_scope "$client_uuid" "$scope_uuid" "$scope_name"
}

# ensure_optional_client_scope CLIENT UUID SCOPE_UUID SCOPE: the scope among the client's optional
# scopes only, so that a token carries it only when the request names it (scope=...).
ensure_optional_client_scope() {
  local client_id=$1 client_uuid=$2 scope_uuid=$3 scope_name=$4 linked
  linked=$(kcadm get "clients/$client_uuid/default-client-scopes" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  if grep -Eq "^$scope_uuid," <<<"$linked"; then
    kcadm delete "clients/$client_uuid/default-client-scopes/$scope_uuid" \
      -r "$TARGET_REALM" >/dev/null
    log "client $client_id: detached default scope $scope_name (it must be an optional scope)"
  fi
  linked=$(kcadm get "clients/$client_uuid/optional-client-scopes" \
    -r "$TARGET_REALM" \
    --fields id,name \
    --format csv \
    --noquotes)
  if ! grep -Eq "^$scope_uuid," <<<"$linked"; then
    kcadm update "clients/$client_uuid/optional-client-scopes/$scope_uuid" \
      -r "$TARGET_REALM" \
      -n \
      -b '{}' >/dev/null
    log "client $client_id: attached optional scope $scope_name"
  fi
}

# Login clients narrowed to the APIs their app calls, so a token holds only what the app needs
# (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md). They were made by hand in production with "Full scope allowed" on, so their
# tokens carried every audience, realm role and client role of the person, most of it read by no
# service. What each app sends its token to and what that API reads was measured on the apps'
# origin/main (2026-10-05; sky_lab_genel .scratch/admin-token-authz/issues/16-18):
#   frontend-main (the main site and its CMS editor) and frontend-arge (arge) call inscribed (aud
#     skycms, tenant azp, the flat roles claim of the client's own roles, collection rules on
#     full-path groups, the teams collection among them) and core POST /v1/media for images (aud
#     core, no core role); the sites' editor gate looks for cms:access in any client of
#     resource_access, so with full scope another site's cms:access opened this site's editor;
#   skynotify (the SkyNotify UI) calls SkyNotify only, which verifies the access token locally
#     against the realm's keys (no userinfo) and reads from it the client's own roles
#     (resource_access.skynotify), sub, name and e-mail, and no groups (mailing lists read groups
#     with SkyNotify's own service account); since 2026-12-06 the UI also calls core's
#     GET /v1/users/me/shell with the person's token (aud core, no core role:
#     skynotify-core-audience).
# The contract per client: the API audiences come from hardcoded Audience mappers in default scopes
# (a person without a role of the API keeps them; audience-resolve adds nothing once the full scope
# is off, and production's skycms reached the sites' tokens only through it), no realm role and no
# other client's role in the role scope (the client's own roles always pass Keycloak's filter, so
# cms:access, content:* and the skynotify:* roles stay), "Full scope allowed" off. The sites keep
# their full-path groups (inscribed reads them); SkyNotify's token carries none: every default or
# optional scope writing the claim groups is detached from skynotify only (the realm scope and every
# other client keep it) and a mapper of skynotify itself writing it is deleted. The order keeps the
# apps working during the run: audiences first, full scope off last. The client's secret, flags and
# other mappers are not touched; of the URIs only skynotify's are (reconcile_skynotify_client_addresses),
# the sites' are not. A missing client is skipped with a warning (the sandbox realm may lack one); the
# operator runs this step alone there (KEYCLOAK_RECONCILE_ONLY=login-clients, KEYCLOAK_RECONCILE_CHECK
# =true for its dry run).
reconcile_login_clients() {
  reconcile_narrowed_login_client "$FRONTEND_MAIN_CLIENT_ID" keep-groups \
    "$FRONTEND_MAIN_SCOPE_NAME=$CONFIG_DIR/frontend-main-core-audience-mappers.json" \
    "$SKYCMS_SCOPE_NAME=$CONFIG_DIR/skycms-audience-mappers.json"
  reconcile_narrowed_login_client "$FRONTEND_ARGE_CLIENT_ID" keep-groups \
    "$FRONTEND_ARGE_SCOPE_NAME=$CONFIG_DIR/frontend-arge-core-audience-mappers.json" \
    "$SKYCMS_SCOPE_NAME=$CONFIG_DIR/skycms-audience-mappers.json"
  reconcile_narrowed_login_client "$SKYNOTIFY_CLIENT_ID" drop-groups \
    "$SKYNOTIFY_SCOPE_NAME=$CONFIG_DIR/skynotify-api-audience-mappers.json" \
    "$SKYNOTIFY_CORE_SCOPE_NAME=$CONFIG_DIR/skynotify-core-audience-mappers.json"
  reconcile_skynotify_client_addresses
}

# The SkyNotify UI's addresses on its login client (product hostnames are English: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0090-product-hostnames-are-english-proper-names-stay-old-names-are-deleted.md).
# Until then
# they were kept by hand: production allowed iletisim. and mail., the sandbox realm sandbox-iletisim.
# and sandbox-mail. Now the client allows SKYNOTIFY_UI_ORIGINS alone (reconcile_ui_client_addresses).
# A missing client is skipped (reconcile_narrowed_login_client has warned).
reconcile_skynotify_client_addresses() {
  local client_uuid
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$SKYNOTIFY_CLIENT_ID"); then
    return 2
  fi
  [[ -n $client_uuid ]] || return 0
  reconcile_ui_client_addresses "$SKYNOTIFY_CLIENT_ID" "$client_uuid" SKYNOTIFY_UI_ORIGINS
}

# reconcile_ui_client_addresses CLIENT_ID CLIENT_UUID ORIGINS: the addresses of a UI's login client
# (SkyNotify's, SkyMail's), ORIGINS naming the array of its origins: per origin the Auth.js callback
# as a redirect URI, the origin as a web origin and as a post-logout redirect URI (the UI signs out to
# its own origin); rootUrl is the first origin, baseUrl that origin's root page. Every other entry is
# taken out; old names are not redirects either, so a login started there is refused. The run logs the
# values before and after, which the dry run shows too. adminUrl and the front-channel logout URL are
# not managed: an absolute one on another host is reported with a warning (a relative one, "/..."
# under rootUrl, is not).
#
# Logout (OpenID Connect Back-Channel Logout 1.0, as account-center's client): Keycloak POSTs a logout
# token to the UI's <rootUrl>/api/auth/backchannel-logout when the person's session ends anywhere
# (sign-out on another club site, an administrator, a disabled or deleted account), and the UI drops
# its Auth.js session cookie at once (skymail-frontend and skynotify-frontend
# src/lib/auth/backchannel-logout.ts) instead of keeping it until the access token runs out.
# backchannel.logout.session.required puts sid in the token, which names the session to end.
# frontchannelLogout=false: Keycloak's browser sign-out calls the back channel only for clients
# without front-channel logout (Auth.js has none). Its own line in the log ("back-channel logout"), so
# the address line keeps its shape.
reconcile_ui_client_addresses() {
  local client_id=$1 client_uuid=$2
  local -n ui_origins=$3
  local root=${ui_origins[0]} desired_file="$WORK_DIR/addresses-$1.json" live_file changed
  local attributes before after field value origin redirects='' origins='' logout='' label
  for origin in "${ui_origins[@]}"; do
    redirects="$redirects${redirects:+,}\"$origin/api/auth/callback/keycloak\""
    origins="$origins${origins:+,}\"$origin\""
    logout="$logout${logout:+##}$origin"
  done
  label="${ui_origins[*]}"
  cat >"$desired_file" <<EOF
{
  "rootUrl": "$root",
  "baseUrl": "$root/",
  "redirectUris": [$redirects],
  "webOrigins": [$origins],
  "attributes": {
    "post.logout.redirect.uris": "$logout"
  }
}
EOF
  live_file=$(mktemp "$WORK_DIR/live.XXXXXX")
  # The whole client: kcadm's --fields attributes returns the map empty.
  kcadm_json "clients/$client_uuid" -r "$TARGET_REALM" >"$live_file"
  attributes=$(json_tool field attributes <"$live_file")
  [[ -n $attributes ]] || attributes='{}'
  changed=$(json_tool diff-fields "$desired_file" <"$live_file")
  if [[ -z $changed ]]; then
    log "client $client_id addresses ($label): unchanged"
  else
    before="rootUrl $(json_tool field rootUrl <"$live_file") baseUrl $(json_tool field baseUrl <"$live_file")"
    before="$before redirectUris $(json_tool field redirectUris <"$live_file")"
    before="$before webOrigins $(json_tool field webOrigins <"$live_file")"
    before="$before post.logout.redirect.uris $(json_tool field post.logout.redirect.uris <<<"$attributes")"
    after="rootUrl $root baseUrl $root/ redirectUris [$redirects] webOrigins [$origins] post.logout.redirect.uris $logout"
    kcadm update "clients/$client_uuid" -r "$TARGET_REALM" -n -f "$desired_file" >/dev/null
    log "client $client_id addresses ($label): updated ($(tr '\n' ' ' <<<"$changed" | sed 's/ $//'); before: $before; after: $after)"
  fi
  value=$(json_tool field adminUrl <"$live_file")
  if [[ -n $value && $value != /* && $value != "$root" && $value != "$root/"* ]]; then
    warn "client $client_id: adminUrl is $value, not on $root (not managed here)"
  fi
  value=$(json_tool field frontchannel.logout.url <<<"$attributes")
  if [[ -n $value && $value != /* && $value != "$root/"* ]]; then
    warn "client $client_id: frontchannel.logout.url is $value, not on $root (not managed here)"
  fi
  cat >"$WORK_DIR/logout-$client_id.json" <<EOF
{
  "frontchannelLogout": false,
  "attributes": {
    "backchannel.logout.url": "$root/api/auth/backchannel-logout",
    "backchannel.logout.session.required": "true"
  }
}
EOF
  apply_fields_if_changed "client $client_id back-channel logout ($root/api/auth/backchannel-logout)" \
    "$WORK_DIR/logout-$client_id.json" "clients/$client_uuid" -r "$TARGET_REALM"
}

# reconcile_narrowed_login_client CLIENT keep-groups|drop-groups SCOPE=MAPPERS_FILE...
reconcile_narrowed_login_client() {
  local client_id=$1 groups=$2
  shift 2
  local client_uuid spec scopes=''
  for spec in "$@"; do
    scopes="$scopes${scopes:+, }${spec%%=*}"
  done
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    warn "client $client_id does not exist in realm $TARGET_REALM; skipped client scope $scopes and its token narrowing"
    return 0
  fi
  narrow_login_client "$client_id" "$client_uuid" "$groups" "$@"
}

# narrow_login_client CLIENT UUID keep-groups|drop-groups SCOPE=MAPPERS_FILE...: the narrowing itself,
# on a client already found (or, in a dry run, just "made": reconcile_skymail_client).
narrow_login_client() {
  local client_id=$1 client_uuid=$2 groups=$3
  shift 3
  local spec desired_file="$WORK_DIR/narrowed-$client_id.json"
  for spec in "$@"; do
    ensure_default_audience_scope "$client_id" "$client_uuid" "${spec%%=*}" "${spec#*=}"
  done
  reconcile_role_scope "$client_id" "$client_uuid"
  if [[ $groups == drop-groups ]]; then
    remove_groups_claim "$client_id" "$client_uuid"
  fi
  printf '{"fullScopeAllowed":false}\n' >"$desired_file"
  apply_fields_if_changed "client $client_id (no full scope)" "$desired_file" \
    "clients/$client_uuid" -r "$TARGET_REALM"
}

# writes_groups TYPE CLAIM: a mapper of TYPE writing CLAIM puts group data into a token: Keycloak's
# Group Membership mapper, SKY LAB's group overage mapper, or any mapper whose claim is groups
# (microprofile-jwt's "groups" writes the realm roles there).
writes_groups() {
  [[ $1 == oidc-group-membership-mapper || $1 == sky-group-overage-mapper || $2 == groups || $2 == groups.* ]]
}

# mappers_write_groups ENDPOINT: one of the protocol mappers at ENDPOINT writes group data.
mappers_write_groups() {
  local mappers_csv id type claim name
  mappers_csv=$(kcadm get "$1" -r "$TARGET_REALM" \
    --fields 'id,protocolMapper,config(claim.name),name' \
    --format csv \
    --noquotes)
  while IFS=, read -r id type claim name; do
    [[ -n $id ]] || continue
    if writes_groups "$type" "$claim"; then
      return 0
    fi
  done <<<"$mappers_csv"
  return 1
}

# The claim groups out of one client's tokens: an app whose APIs read no groups gets none, as in
# Entra's "groups assigned to the application" (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md): every default or optional scope with a mapper that
# writes group data is detached from this client only, and such a mapper of the client is deleted.
# KEEP_SCOPE, when given, is the client's own groups scope: it stays, and every other writer of the
# claim goes (api-docs: only its own bounded groups claim, see reconcile_api_docs_client).
remove_groups_claim() {
  local client_id=$1 client_uuid=$2 keep_scope=${3:-}
  local kind scopes_csv scope_id scope_name mappers_csv id type claim name changed='' label=none
  [[ -z $keep_scope ]] || label="only $keep_scope"
  for kind in default optional; do
    scopes_csv=$(kcadm get "clients/$client_uuid/$kind-client-scopes" -r "$TARGET_REALM" \
      --fields id,name \
      --format csv \
      --noquotes)
    while IFS=, read -r scope_id scope_name; do
      [[ -n $scope_id ]] || continue
      [[ -z $keep_scope || ${scope_name%$'\r'} != "$keep_scope" ]] || continue
      if mappers_write_groups "client-scopes/$scope_id/protocol-mappers/models"; then
        kcadm delete "clients/$client_uuid/$kind-client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
        changed="$changed -$kind scope $scope_name"
      fi
    done <<<"$scopes_csv"
  done
  mappers_csv=$(kcadm get "clients/$client_uuid/protocol-mappers/models" -r "$TARGET_REALM" \
    --fields 'id,protocolMapper,config(claim.name),name' \
    --format csv \
    --noquotes)
  while IFS=, read -r id type claim name; do
    [[ -n $id ]] || continue
    if writes_groups "$type" "$claim"; then
      kcadm delete "clients/$client_uuid/protocol-mappers/models/$id" -r "$TARGET_REALM" >/dev/null
      changed="$changed -mapper $name"
    fi
  done <<<"$mappers_csv"
  if [[ -z $changed ]]; then
    log "groups claim of $client_id ($label): unchanged"
  else
    log "groups claim of $client_id ($label): updated (${changed# })"
  fi
}

# The admin panel's login client, whose tokens stay on the panel's server (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md), made by hand and
# confidential in both realms. With full scope its token carried every audience and role of the
# person (11 audiences, 12 realm roles, 3.3 KB in production). Here the token is narrowed to the APIs
# the panel calls: every role of core and forms is in the client's role scope and nothing else,
# "Full scope allowed" is off (the panel's own roles, content:* for inscribed, always pass), and
# core, forms and skycms come from hardcoded audience mappers so a person without a role of that API
# is not refused (the reason of reconcile_login_client_audience). realm_access disappears; groups and
# the client's own mappers stay. Standard Token Exchange is on, so the panel's server can trade its
# token for a token of one of the three APIs (Keycloak lets a confidential client exchange a token
# issued to itself), or of SkyNotify (reconcile_admin_panel_skynotify_scopes). The order keeps the live panel working during the run: audiences and API roles
# first, full scope off last. A role made on core or forms outside the reconciler reaches the panel's
# token with the next run.
#
# The client session of the panel lasts at most 12 hours (client.session.max.lifespan, the realm's
# SSO max): Keycloak takes the client's own value before the realm's and before remember-me
# (SessionExpirationUtils), so a panel refresh token dies 12 hours after the panel's client session
# began, even in a 30-day remember-me session, whatever the panel's code checks. It asks for no
# credential: while the SSO session lives, a silent panel login starts a new client session (another
# 12 hours); re-authentication is the panel's max_age (43200 too). 43200 is the realm's
# ssoSessionMaxLifespan in config/account-center-realm.json, kept equal on purpose: Keycloak refuses
# a client max above the realm's SSO max (the remember-me max when remember-me is on), so lowering
# that one with remember-me off means lowering this one. A PUT that
# carries "attributes" writes only the attributes it names; the client's other attributes stay.
#
# A missing client is skipped with a warning. A public one fails the run before anything is written
# to it: token exchange needs a confidential client, and making it confidential changes how the panel
# signs in (it must then send the client secret), which is the panel's change. The step runs last, so every other step is done by then.
reconcile_admin_panel_client() {
  local client_uuid live_file public_client desired_file="$WORK_DIR/client-$ADMIN_PANEL_CLIENT_ID.json"
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$ADMIN_PANEL_CLIENT_ID"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    warn "client $ADMIN_PANEL_CLIENT_ID does not exist in realm $TARGET_REALM; skipped the admin panel token contract"
    return 0
  fi
  live_file=$(mktemp "$WORK_DIR/admin-panel.XXXXXX")
  kcadm_json "clients/$client_uuid" -r "$TARGET_REALM" >"$live_file"
  public_client=$(json_tool field publicClient <"$live_file")
  if [[ $public_client != true && $public_client != false ]]; then
    printf 'Client %s has no readable publicClient flag (%s); nothing was changed on it\n' \
      "$ADMIN_PANEL_CLIENT_ID" "${public_client:-empty}" >&2
    return 1
  fi
  if [[ $public_client == true ]]; then
    printf 'Client %s is public: Standard Token Exchange needs a confidential client, and making it confidential changes how the admin panel signs in (it must send the client secret). Nothing was changed on %s; make it confidential together with the panel, then run again\n' \
      "$ADMIN_PANEL_CLIENT_ID" "$ADMIN_PANEL_CLIENT_ID" >&2
    return 1
  fi
  ensure_default_audience_scope "$ADMIN_PANEL_CLIENT_ID" "$client_uuid" "$ADMIN_PANEL_SCOPE_NAME" \
    "$CONFIG_DIR/admin-panel-api-audience-mappers.json"
  reconcile_role_scope "$ADMIN_PANEL_CLIENT_ID" "$client_uuid" "${ADMIN_PANEL_API_CLIENTS[@]}"
  reconcile_admin_panel_skynotify_scopes "$client_uuid"
  printf '{"fullScopeAllowed":false,"attributes":{"standard.token.exchange.enabled":"true","client.session.max.lifespan":"%s"}}\n' \
    "$ADMIN_PANEL_CLIENT_SESSION_MAX_LIFESPAN" >"$desired_file"
  apply_fields_if_changed "client $ADMIN_PANEL_CLIENT_ID (no full scope, standard token exchange)" \
    "$desired_file" "clients/$client_uuid" -r "$TARGET_REALM"
}

# The panel's token for SkyNotify, whose admin screens the panel shows: the panel's server exchanges the
# person's panel token with audience=skynotify and
#   scope=openid profile email admin-panel-skynotify-audience admin-panel-skynotify-roles
# Standard Token Exchange cuts aud and resource_access to the audience asked for, but it builds the new
# token from the client's default scopes and the optional scopes the request names, so an optional scope
# can add an API that the panel's own token does not carry. Both scopes are optional on the panel's
# client: the panel's login asks for neither, so its own token (and the core, forms and skycms ones
# made from it) stays as it is and does not grow with SkyNotify's roles. In production no other client
# has them; in the sandbox realm admin-local, a copy of the panel's client, has them too. Keycloak
# gives a role only to a person who holds it, so the scopes grant nothing.
#   - admin-panel-skynotify-audience: aud skynotify (the same mapper as the SkyNotify UI's scope).
#     It has no role mapping on purpose: Keycloak drops a scope with role mappings for a person who
#     holds none of them, and a Leader without a SkyNotify role still calls SkyNotify's Team mail
#     routes, which ask for aud skynotify (SkyNotify asks core whether they lead a Team).
#   - admin-panel-skynotify-roles: every role of skynotify in its role scope, no mapper; the default
#     scope roles writes them into resource_access. Left out for a person without a SkyNotify role.
# A role made on skynotify outside the reconciler reaches the exchanged token with the next run.
reconcile_admin_panel_skynotify_scopes() {
  local client_uuid=$1 skynotify_uuid
  if ! skynotify_uuid=$(optional_lookup client_id_by_client_id "$SKYNOTIFY_CLIENT_ID"); then
    return 2
  fi
  if [[ -z $skynotify_uuid ]]; then
    warn "client $SKYNOTIFY_CLIENT_ID does not exist in realm $TARGET_REALM; skipped the SkyNotify scopes of $ADMIN_PANEL_CLIENT_ID"
    return 0
  fi
  ensure_client_scope "$ADMIN_PANEL_SKYNOTIFY_AUDIENCE_SCOPE_NAME" "$CONFIG_DIR/skynotify-api-audience-mappers.json"
  reconcile_scope_mappings "$ADMIN_PANEL_SKYNOTIFY_AUDIENCE_SCOPE_NAME" "client-scopes/$ENSURED_SCOPE_ID" none
  ensure_optional_client_scope "$ADMIN_PANEL_CLIENT_ID" "$client_uuid" "$ENSURED_SCOPE_ID" \
    "$ADMIN_PANEL_SKYNOTIFY_AUDIENCE_SCOPE_NAME"
  ensure_client_scope "$ADMIN_PANEL_SKYNOTIFY_ROLES_SCOPE_NAME"
  reconcile_scope_mappings "$ADMIN_PANEL_SKYNOTIFY_ROLES_SCOPE_NAME" "client-scopes/$ENSURED_SCOPE_ID" none \
    "$SKYNOTIFY_CLIENT_ID"
  ensure_optional_client_scope "$ADMIN_PANEL_CLIENT_ID" "$client_uuid" "$ENSURED_SCOPE_ID" \
    "$ADMIN_PANEL_SKYNOTIFY_ROLES_SCOPE_NAME"
}

# {"id":…,"name":…} of one role; role names are free text (a quote or backslash stays JSON).
role_reference() {
  local name=${2//\\/\\\\}
  name=${name//\"/\\\"}
  printf '{"id":"%s","name":"%s"}' "$1" "$name"
}

# The role scope of a login client whose full scope is turned off: every role of the API clients
# given after its id and uuid (the admin panel: core, forms; the sites and SkyNotify: none), no other
# client role and no realm role. The client's own roles always pass Keycloak's filter and need no
# mapping. A missing API client is reported; its roles are added once it exists.
reconcile_role_scope() {
  local client_id=$1 client_uuid=$2
  shift 2
  reconcile_scope_mappings "$client_id" "clients/$client_uuid" 'none: only its own roles' "$@"
}

# reconcile_scope_mappings NAME PATH NONE API...: the role scope mappings of the client or client scope
# NAME at PATH (clients/<uuid>, client-scopes/<uuid>) are exactly every role of the API clients; NONE
# is what the log says when no API is given.
reconcile_scope_mappings() {
  local owner_name=$1 owner_path=$2 none=$3
  shift 3
  local apis=("$@")
  local live_file mapped api api_uuid roles_csv role_id role_name body owner owner_uuid is_api
  local changed='' label
  if [[ ${#apis[@]} -gt 0 ]]; then
    label="role scope mappings of $owner_name (every role of $(printf '%s, ' "${apis[@]}" | sed 's/, $//'))"
  else
    label="role scope mappings of $owner_name ($none)"
  fi
  live_file=$(mktemp "$WORK_DIR/role-scope.XXXXXX")
  kcadm_json "$owner_path/scope-mappings" -r "$TARGET_REALM" >"$live_file"
  mapped=$(json_tool scope-mappings <"$live_file")
  for api in ${apis[@]+"${apis[@]}"}; do
    if ! api_uuid=$(optional_lookup client_id_by_client_id "$api"); then
      return 2
    fi
    if [[ -z $api_uuid ]]; then
      warn "client $api does not exist in realm $TARGET_REALM; no $api role is in the scope of $owner_name"
      continue
    fi
    roles_csv=$(kcadm get "clients/$api_uuid/roles" -r "$TARGET_REALM" \
      --fields id,name \
      --format csv \
      --noquotes)
    body=''
    while IFS=, read -r role_id role_name; do
      [[ -n $role_id ]] || continue
      if ! grep -Fq "$api"$'\t'"$api_uuid"$'\t'"$role_id"$'\t' <<<"$mapped"; then
        body="$body,$(role_reference "$role_id" "$role_name")"
        changed="$changed +$api/$role_name"
      fi
    done <<<"$roles_csv"
    if [[ -n $body ]]; then
      kcadm create "$owner_path/scope-mappings/clients/$api_uuid" \
        -r "$TARGET_REALM" \
        -b "[${body#,}]" >/dev/null
    fi
  done
  while IFS=$'\t' read -r owner owner_uuid role_id role_name; do
    [[ -n $owner ]] || continue
    is_api=false
    for api in ${apis[@]+"${apis[@]}"}; do
      [[ $owner == "$api" ]] && is_api=true
    done
    [[ $is_api == false ]] || continue
    body="[$(role_reference "$role_id" "$role_name")]"
    if [[ $owner == - ]]; then
      kcadm delete "$owner_path/scope-mappings/realm" -r "$TARGET_REALM" -b "$body" >/dev/null
      changed="$changed -realm/$role_name"
    else
      kcadm delete "$owner_path/scope-mappings/clients/$owner_uuid" -r "$TARGET_REALM" -b "$body" >/dev/null
      changed="$changed -$owner/$role_name"
    fi
  done <<<"$mapped"
  if [[ -z $changed ]]; then
    log "$label: unchanged"
  else
    log "$label: updated (${changed# })"
  fi
}

# core's per-resource client roles, following the Microsoft authorization model (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md): what the Privileged
# group check of core gave, one role per resource, so that it can be granted per resource from the
# SKY LAB admin panel. The list is the contract table in sky_lab_genel
# .scratch/admin-token-authz/spec.md ("Sözleşme: core'un kaynak rolleri"); core checks exactly
# these names. Every run creates a missing role (manage-clients). Each role is
# granted to the Privileged groups of its set (CORE_PRIVILEGED_NAMES, or its line in
# CORE_ROLE_SEED_GROUPS; each name at /<NAME> and /UYELER/<NAME>, whichever exist)
# ONCE: the role attribute CORE_ROLE_SEED_ATTRIBUTE records when and to which groups, and a role
# that carries it is never granted again, so a mapping changed or removed in the admin panel stays
# that way. Nothing here ever removes a mapping or a role. A role added to the list later is seeded
# on its own first run. Granting a client role to a group needs user permissions, which the
# reconciler identity deliberately lacks, for the same reason core was refused manage-clients in the
# Web handoff decision (it would let it rewrite every client: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md): its runs create
# the roles and warn about unseeded ones; an operator seeds them by running this step alone with
# their own kcadm session (KEYCLOAK_RECONCILE_ONLY=core-roles, runbook §19).
# The News roles; News is written and approved in core, which alone publishes it (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md):
# news:approve (YK's decision on a
# News version: approve, send back, reject, narrow, feature) and news:manage (write, archive and
# restore any team's and the club's News) are write roles like the others: seeded once to ADMIN and
# YK, never to DK, which reads everything and writes nothing (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md; config/dk-read-only.sh
# counts them as write roles) and never to a Leader
# group (a Leader's News rights come from core's leadership answer, not from a role).
# workspace:manage (every Team's workspace: meetings, attendance, tasks, as the Team's own Leaders manage
# theirs; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0096-team-workspace-runs-team-meetings-tasks-and-reports-in-core-apart-from-events.md) is a write role in the same way:
# ADMIN and YK, never DK (it reads through global:read) and never a Leader group.
# subject-request:manage (the record of the personal data requests the club gets) is one too: ADMIN and
# YK. core decides its reads as writes, so DK does not read that record through global:read either.
# The yearly club membership: membership:manage (cancel a record, set the year, and all of
# membership:record) is a write role like the others, ADMIN and YK. membership:record (record a
# payment, read the records) is seeded to no group: a person gets it only through the permission
# package /ROLLER/CORE-UYELIK-KAYIT (config/role-groups.json). DK reads the records through
# global:read. Both are for people, never for a service account.
# DK reads and does not write (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md; core-backend #244): the write roles go
# to ADMIN and YK only, DK gets global:read (Entra's Global Reader), audit:read (Reports Reader, with
# ADMIN and YK) and keeps url:access (its own short links, with ADMIN and YK). The write roles DK got before this change are marked as seeded, so no run takes
# them away: config/dk-read-only.sh does that once (runbook §28).
CORE_CLIENT_ID=${KEYCLOAK_CORE_CLIENT_ID:-core}
CORE_ROLE_SEED_ATTRIBUTE=skylab.seeded-group-mappings
# The Privileged groups the write roles (every role of CORE_ROLE_DEFINITIONS without a line in
# CORE_ROLE_SEED_GROUPS) are seeded to.
CORE_PRIVILEGED_NAMES=(ADMIN YK)
# name|description (the description is written only when the role is created)
CORE_ROLE_DEFINITIONS=(
  'event:manage|Her takımın etkinliklerini, etkinlik günlerini ve oturumlarını yönetir; kapı görevlisi atar (ADR-0059)'
  'season:manage|Sezonları oluşturur, değiştirir, siler (ADR-0059)'
  'ticket:manage|Her etkinliğin biletlerini görür ve atar (ADR-0059)'
  'ticket:validate|Her etkinlikte kapı girişi yapar (bilet doğrulama; ADR-0059)'
  'competitor:manage|Her yarışmacıyı görür ve yönetir (ADR-0059)'
  'competition:manage|Her ekibin yarışmalarını ve yarışmacılarını yönetir; competitor:manage rolünün yeni adı, geçişte core ikisini eşdeğer okur (ADR-0068)'
  'media:manage|Medyayı listeler ve siler (ADR-0059)'
  'media:private:read|core uygulamasının özel medyasını açar (sertifika varlıkları; ADR-0059)'
  'certificate:manage|Her takımın sertifikalarını ve sertifika şablonlarını yönetir (ADR-0059)'
  'users:manage|Kullanıcıları görür ve yönetir (ADR-0059)'
  'groups:manage|Grupları görür ve yönetir (ADR-0059)'
  'github:activity:read|Kulübün GitHub etkinliğini (özel depolar dahil) görür (ADR-0059)'
  'news:approve|Haber onayı: her ekibin ve kulübün haberini onaylar, geri gönderir, reddeder; yüzeyini daraltır, öne çıkarır (YK; ADR 0099)'
  'news:manage|Her ekibin ve kulübün haberini yazar, arşivler, arşivden geri getirir (YK; ADR 0099)'
  'subject-request:manage|Kişisel veri başvurularının kaydını görür ve yönetir (ADMIN ve YK)'
  'workspace:manage|Her ekibin çalışma alanını yönetir: toplantı, yoklama, görev ve değerlendirme (ADMIN ve YK)'
  'membership:record|Yıllık üyelik ücretini alır ve panelde işler, üyelik kayıtlarını okur; iptal edemez (yetki paketi)'
  'membership:manage|Yıllık üyeliği yönetir: kaydeder, iptal eder, yıl ayarını yapar (ADMIN ve YK)'
  'url:moderator|Her kısa linki ve form bağlantısını görür ve yönetir'
  'url:access|Kısa link oluşturur, kendi linklerini görür ve yönetir'
  'global:read|Privileged okumaların hepsini yapar, hiçbir şeyi değiştirmez (DK; Entra Global Reader, grup-yonetimi 08)'
  'audit:read|Ekip denetim kaydını okur (ADMIN, YK ve DK; Entra Reports Reader, ekip-yetki-devri 09)'
)
# name|Privileged groups (space separated names): a role seeded to other groups than
# CORE_PRIVILEGED_NAMES. global:read is DK's alone (core takes it for a reader only); audit:read is
# read by ADMIN, YK and DK (an earlier rule kept it from DK; DK now reads everything, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md);
# url:access is the holder's own
# short links, an app role DK keeps (Y1). An empty list: the role is created and seeded to no group
# (it is held only through its permission package in config/role-groups.json).
CORE_ROLE_SEED_GROUPS=(
  'global:read|DK'
  'audit:read|ADMIN YK DK'
  'url:access|ADMIN YK DK'
  'membership:record|'
)
# new|old: a role that renames another one is seeded once where the old one is held, not to the
# Privileged groups, so that the rename moves nobody's rights (core reads both names as one while
# both exist; core-backend docs/authz-roles.md; competitions and their roles: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0068-competitions-belong-to-an-event-and-score-through-strategies.md). Where = every holder the old role has
# at seeding time: groups and users (service accounts too) it is mapped to directly, composite
# roles (realm and client) that contain it, the role scope of clients and client scopes that map
# it. The old role stays; it is dropped in a later change, once core no longer reads it.
CORE_ROLE_RENAMES=(
  'competition:manage|competitor:manage'
)

# The Privileged groups that exist, one "path<TAB>id" per line: of the names given (ADMIN, YK, DK or
# fewer), CORE_PRIVILEGED_NAMES when none is given. Only Keycloak's answer that the path does not exist counts as a
# missing group; any other failed lookup (network, permission,
# server error) fails the function, so the caller never seeds and marks a role without a group
# that is in fact there.
core_privileged_groups() {
  local name path line id stderr_file
  local wanted=("$@")
  [[ ${#wanted[@]} -gt 0 ]] || wanted=("${CORE_PRIVILEGED_NAMES[@]}")
  stderr_file=$(mktemp "$WORK_DIR/stderr.XXXXXX")
  for name in "${wanted[@]}"; do
    for path in "/$name" "/UYELER/$name"; do
      if line=$(kcadm get "group-by-path$path" -r "$TARGET_REALM" --fields id,path --format csv --noquotes \
        2>"$stderr_file"); then
        line=$(tr -d '\r' <<<"$line" | sed '/^$/d')
      elif grep -Eqi 'not found|does not exist' "$stderr_file"; then
        continue
      else
        cat "$stderr_file" >&2
        printf 'The Privileged group %s could not be looked up in realm %s; nothing was granted\n' \
          "$path" "$TARGET_REALM" >&2
        return 1
      fi
      id=${line%%,*}
      [[ -n $line && ${line#*,} == "$path" && -n $id ]] || continue
      printf '%s\t%s\n' "$path" "$id"
    done
  done
}

reconcile_core_roles() {
  local core_uuid roles_csv definition name description created='' roles_file seeds
  local unseeded=() role_name role_seed_value seed
  if ! core_uuid=$(optional_lookup client_id_by_client_id "$CORE_CLIENT_ID"); then
    return 2
  fi
  if [[ -z $core_uuid ]]; then
    warn "client $CORE_CLIENT_ID does not exist in realm $TARGET_REALM; skipped core's resource roles"
    return 0
  fi
  roles_csv=$(kcadm get "clients/$core_uuid/roles" -r "$TARGET_REALM" --fields name --format csv --noquotes \
    | tr -d '\r')
  for definition in "${CORE_ROLE_DEFINITIONS[@]}"; do
    name=${definition%%|*}
    description=${definition#*|}
    if ! grep -Fxq -- "$name" <<<"$roles_csv"; then
      kcadm_quiet create "clients/$core_uuid/roles" -r "$TARGET_REALM" \
        -s "name=$name" -s "description=$description"
      created="$created, $name"
    fi
  done
  if [[ -z $created ]]; then
    log "client roles of $CORE_CLIENT_ID (${#CORE_ROLE_DEFINITIONS[@]} resource roles): unchanged"
  else
    log "client roles of $CORE_CLIENT_ID (${#CORE_ROLE_DEFINITIONS[@]} resource roles): created (${created#, })"
  fi

  roles_file=$(mktemp "$WORK_DIR/core-roles.XXXXXX")
  kcadm_json "clients/$core_uuid/roles" -r "$TARGET_REALM" -q briefRepresentation=false >"$roles_file"
  seeds=$(json_tool role-attribute "$CORE_ROLE_SEED_ATTRIBUTE" <"$roles_file")
  for definition in "${CORE_ROLE_DEFINITIONS[@]}"; do
    name=${definition%%|*}
    # Seeded to no group (a permission package's role): never waiting for the operator step.
    [[ -n $(core_role_seed_names "$name") ]] || continue
    seed=''
    while IFS=$'\t' read -r role_name role_seed_value; do
      [[ $role_name == "$name" ]] && seed=$role_seed_value
    done <<<"$seeds"
    [[ -n $seed ]] || unseeded+=("$name")
  done
  if [[ ${#unseeded[@]} == 0 ]]; then
    log "group mappings of the $CORE_CLIENT_ID resource roles: unchanged (each seeded once; the SKY LAB admin panel owns them)"
    return 0
  fi
  if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
    local waiting=() carried=()
    for name in "${unseeded[@]}"; do
      if [[ -n $(core_role_rename_source "$name") ]]; then
        carried+=("$name (from $(core_role_rename_source "$name"))")
      else
        waiting+=("$name")
      fi
    done
    [[ ${#carried[@]} == 0 ]] \
      || warn "core roles not yet carried over from their old names: ${carried[*]} (they go wherever the old role is held; granting needs user permissions the reconciler identity does not have); run this step alone with an operator session: KEYCLOAK_RECONCILE_ONLY=core-roles (runbook §19.1)"
    [[ ${#waiting[@]} == 0 ]] && return 0
    warn "core roles not yet granted to the Privileged groups: ${waiting[*]} (granting a role to a group needs user permissions the reconciler identity does not have); run this step alone with an operator session: KEYCLOAK_RECONCILE_ONLY=core-roles (runbook §19)"
    return 0
  fi

  # Operator session: seed. The Privileged roles first, so that a rename whose old role is seeded in
  # the same run (a new realm) finds the old role's group mappings.
  local privileged=() renamed=()
  for name in "${unseeded[@]}"; do
    if [[ -n $(core_role_rename_source "$name") ]]; then
      renamed+=("$name")
    else
      privileged+=("$name")
    fi
  done
  # One call per set of Privileged groups (as SkyNotify's roles), the write roles' set
  # (CORE_PRIVILEGED_NAMES) first, then the others in the order of the list.
  local group_names known set_names=() sets=("${CORE_PRIVILEGED_NAMES[*]}")
  for name in ${privileged[@]+"${privileged[@]}"}; do
    group_names=$(core_role_seed_names "$name")
    for known in "${sets[@]}"; do
      [[ $known != "$group_names" ]] || continue 2
    done
    sets+=("$group_names")
  done
  for group_names in "${sets[@]}"; do
    set_names=()
    for name in ${privileged[@]+"${privileged[@]}"}; do
      if [[ $(core_role_seed_names "$name") == "$group_names" ]]; then
        set_names+=("$name")
      fi
    done
    if [[ ${#set_names[@]} -gt 0 ]]; then
      seed_privileged_client_roles core "$core_uuid" "$group_names" "${set_names[@]}"
    fi
  done
  for name in ${renamed[@]+"${renamed[@]}"}; do
    core_role_seed_rename "$core_uuid" "$name" "$(core_role_rename_source "$name")"
  done
}

# The Privileged group names (space separated) a core role is seeded to: its line in
# CORE_ROLE_SEED_GROUPS (empty: no group), else CORE_PRIVILEGED_NAMES.
core_role_seed_names() {
  local line
  for line in "${CORE_ROLE_SEED_GROUPS[@]}"; do
    if [[ ${line%%|*} == "$1" ]]; then
      printf '%s\n' "${line#*|}"
      return 0
    fi
  done
  printf '%s\n' "${CORE_PRIVILEGED_NAMES[*]}"
}

# The old name of a renamed core role (CORE_ROLE_RENAMES), empty for any other role.
core_role_rename_source() {
  local rename
  for rename in "${CORE_ROLE_RENAMES[@]}"; do
    [[ ${rename%%|*} == "$1" ]] && printf '%s\n' "${rename#*|}"
  done
  return 0
}

# seed_privileged_client_roles LABEL CLIENT_UUID GROUP_NAMES NAME...: grants each client role to the
# Privileged groups named in GROUP_NAMES (space separated: ADMIN YK DK or fewer) once and marks it
# (operator session). Nothing is written unless every check passes. LABEL (core, skynotify, forms)
# names the roles in the messages ("<LABEL> role <name>: seeded once to ..."). core's resource roles
# (runbook §19), SkyNotify's Privileged roles (§25) and Forms' (§28) share it.
seed_privileged_client_roles() {
  local label=$1 client_uuid=$2 group_names=$3
  shift 3
  local names=("$@") kind
  if [[ $label == core ]]; then
    kind='core resource roles'
  else
    kind="$label Privileged roles"
  fi
  local name groups default path gid stamp granted held role_id paths role_ids body defaults
  # shellcheck disable=SC2086  # GROUP_NAMES is a space separated list of plain names
  if ! groups=$(core_privileged_groups $group_names); then
    return 1
  fi
  if [[ -z $groups ]]; then
    warn "no Privileged group ($group_names, at /<NAME> or under /UYELER) exists in realm $TARGET_REALM; nothing was granted, the $kind stay unseeded"
    return 0
  fi
  # Read into a variable first: a failed read inside a process substitution would pass as "no
  # default group" and seed anyway. This check is what keeps every new user from getting the roles.
  if ! defaults=$(kcadm get "realms/$TARGET_REALM/default-groups" --fields path --format csv --noquotes); then
    printf 'The default groups of realm %s could not be read; nothing was granted (a Privileged default group would give every new user the %s)\n' \
      "$TARGET_REALM" "$kind" >&2
    return 1
  fi
  while IFS= read -r default; do
    default=${default%$'\r'}
    [[ -n $default ]] || continue
    while IFS=$'\t' read -r path gid; do
      if [[ $default == "$path" || $default == "$path"/* ]]; then
        printf 'The default group %s is at or under the Privileged group %s: every new user would get the %s. Nothing was granted\n' \
          "$default" "$path" "$kind" >&2
        return 1
      fi
    done <<<"$groups"
  done <<<"$defaults"
  for name in $group_names; do
    grep -Eq "^(/UYELER)?/$name"$'\t' <<<"$groups" \
      || warn "no Privileged group $name (neither /$name nor /UYELER/$name) in realm $TARGET_REALM; it gets none of the $kind"
  done
  paths=$(cut -f1 <<<"$groups" | paste -sd, -)
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  role_ids=$(kcadm get "clients/$client_uuid/roles" -r "$TARGET_REALM" --fields id,name --format csv --noquotes \
    | tr -d '\r')
  declare -A granted_to=()
  # One read and at most one write per group.
  while IFS=$'\t' read -r path gid; do
    held=$(kcadm get "groups/$gid/role-mappings/clients/$client_uuid" -r "$TARGET_REALM" --fields name --format csv \
      --noquotes | tr -d '\r')
    body=''
    for name in "${names[@]}"; do
      grep -Fxq -- "$name" <<<"$held" && continue
      # By exact name: a role name like skyforms:* is no pattern.
      role_id=$(id_from_csv "$name" "$role_ids" || true)
      if [[ -z $role_id && $CHECK_WRITES == true ]]; then
        role_id="${CHECK_ID_PREFIX}role"
      fi
      [[ -n $role_id ]] || { printf '%s role %s could not be read back\n' "$label" "$name" >&2; return 1; }
      body="$body,$(role_reference "$role_id" "$name")"
      granted_to[$name]="${granted_to[$name]:-}, $path"
    done
    if [[ -n $body ]]; then
      kcadm_quiet create "groups/$gid/role-mappings/clients/$client_uuid" -r "$TARGET_REALM" \
        -b "[${body#,}]" || return 1
    fi
  done <<<"$groups"
  # The mark comes last: a run cut before it grants the same (idempotently) next time.
  for name in "${names[@]}"; do
    # By id: a role name like skyforms:* never goes into the admin path.
    role_id=$(id_from_csv "$name" "$role_ids" || true)
    if [[ -z $role_id && $CHECK_WRITES == true ]]; then
      role_id="${CHECK_ID_PREFIX}role"
    fi
    [[ -n $role_id ]] || { printf '%s role %s could not be read back\n' "$label" "$name" >&2; return 1; }
    # SEED_MARK_PREVIOUS (a seed addition, one role): the old mark stays in front.
    kcadm_quiet update "roles-by-id/$role_id" -r "$TARGET_REALM" \
      -s "attributes.\"$CORE_ROLE_SEED_ATTRIBUTE\"=[\"${SEED_MARK_PREVIOUS:+$SEED_MARK_PREVIOUS; }$stamp $paths\"]" || return 1
    granted=${granted_to[$name]:-, none (every group already held it)}
    if [[ -n ${SEED_MARK_PREVIOUS:-} ]]; then
      log "$label role $name: seed addition, once to $paths (granted to: ${granted#, })"
    else
      log "$label role $name: seeded once to $paths (granted to: ${granted#, })"
    fi
  done
}

# core_rename_read WHAT ARGS...: a kcadm read of the rename seeding as CSV lines; a failure names
# WHAT and stops the step before it writes anything (never taken for "no holder").
core_rename_read() {
  local what=$1 result
  shift
  if ! result=$(kcadm get "$@" -r "$TARGET_REALM" --format csv --noquotes); then
    printf '%s could not be read in realm %s; nothing was granted\n' "$what" "$TARGET_REALM" >&2
    return 1
  fi
  tr -d '\r' <<<"$result" | sed '/^$/d'
}

# The core roles a composite role contains, one name per line ($1: role id).
core_rename_composites() {
  core_rename_read "The composites of role $2" "roles-by-id/$1/composites/clients/$3" --fields name
}

# core_role_seed_rename CORE_UUID NEW OLD: grants NEW once to every holder of OLD that lacks it
# (CORE_ROLE_RENAMES) and marks NEW (operator session). Every holder is read before anything is
# written. A person (a user that is not a client's service account) who holds OLD directly is not
# given NEW: people get roles only through groups (rol-temizligi, no direct roles to people). They
# are counted and warned about, never named.
core_role_seed_rename() {
  local core_uuid=$1 name=$2 old=$3
  local role_ids new_id old_id new_ref old_groups new_groups old_users new_users line id rest
  local composite role_name realm_roles clients client_uuid client_id full_scope client_roles held scopes
  local scope_id scope_name stamp mark kind target label count=0 granted=0 people=0 username sa_client sa_id lookup
  local groups_text composites_text role_scopes_text client_scopes_text roles_file old_seed
  local plan=() group_paths=() composite_labels=() role_scope_labels=() client_scope_labels=()
  role_ids=$(core_rename_read "The roles of client $CORE_CLIENT_ID" "clients/$core_uuid/roles" --fields id,name) || return 1
  new_id=$(sed -n "s/^\([^,]*\),$name\$/\1/p" <<<"$role_ids")
  old_id=$(sed -n "s/^\([^,]*\),$old\$/\1/p" <<<"$role_ids")
  [[ -n $new_id ]] || { printf 'core role %s could not be read back\n' "$name" >&2; return 1; }
  if [[ -z $old_id ]]; then
    warn "core role $old (the old name of $name) does not exist in realm $TARGET_REALM; nothing to carry over, $name stays unseeded"
    return 0
  fi
  # The old role must be seeded first (in this run or before): marking the new one while the old one
  # is still to be granted (a realm without Privileged groups yet) would leave the new one out of the
  # places the old one gets later.
  roles_file=$(mktemp "$WORK_DIR/core-roles.XXXXXX")
  kcadm_json "clients/$core_uuid/roles" -r "$TARGET_REALM" -q briefRepresentation=false >"$roles_file" || {
    printf 'The roles of client %s could not be read in realm %s; nothing was granted\n' "$CORE_CLIENT_ID" "$TARGET_REALM" >&2
    return 1
  }
  old_seed=$(json_tool role-attribute "$CORE_ROLE_SEED_ATTRIBUTE" <"$roles_file" | sed -n "s/^$old"$'\t'"//p") || return 1
  if [[ -z $old_seed ]]; then
    warn "core role $name not carried over: its old name $old is not seeded yet (no Privileged group?); $name stays unseeded until $old is"
    return 0
  fi
  new_ref="[$(role_reference "$new_id" "$name")]"

  # Groups and users the old role is mapped to directly. Of the users only service accounts get the
  # new role; a person holding the old role directly is counted and left alone.
  old_groups=$(core_rename_read "The groups of core role $old" "clients/$core_uuid/roles/$old/groups" \
    -q first=0 -q max=100000 --fields id,path) || return 1
  new_groups=$(core_rename_read "The groups of core role $name" "clients/$core_uuid/roles/$name/groups" \
    -q first=0 -q max=100000 --fields id,path) || return 1
  while IFS=, read -r id rest; do
    [[ -n $id ]] || continue
    group_paths+=("$rest")
    grep -Eq "^$id," <<<"$new_groups" || plan+=("group"$'\t'"$id"$'\t'"$rest")
  done <<<"$old_groups"
  old_users=$(core_rename_read "The users of core role $old" "clients/$core_uuid/roles/$old/users" \
    -q first=0 -q max=100000 --fields id,username) || return 1
  new_users=$(core_rename_read "The users of core role $name" "clients/$core_uuid/roles/$name/users" \
    -q first=0 -q max=100000 --fields id) || return 1
  # A service account is the user named service-account-<clientId> that is that client's own
  # service-account-user; anyone else (the name alone proves nothing) is a person.
  while IFS=, read -r id username; do
    [[ -n $id ]] || continue
    count=$((count + 1))
    sa_id=''
    if [[ $username == service-account-* ]]; then
      # client_id_by_client_id: 0 found, 1 no such client (a person), 2 the clients could not be read.
      lookup=0
      sa_client=$(client_id_by_client_id "${username#service-account-}") || lookup=$?
      if ((lookup == 0)); then
        sa_id=$(core_rename_read "The service account of client ${username#service-account-}" \
          "clients/$sa_client/service-account-user" --fields id) || return 1
      elif ((lookup != 1)); then
        printf 'The clients could not be read in realm %s; nothing was granted\n' "$TARGET_REALM" >&2
        return 1
      fi
    fi
    if [[ $sa_id != "$id" ]]; then
      people=$((people + 1))
      continue
    fi
    grep -Fxq -- "$id" <<<"$new_users" || plan+=("user"$'\t'"$id"$'\t'"user")
  done <<<"$old_users"

  # Composite roles of the realm and of every client that contain the old role.
  realm_roles=$(core_rename_read 'The realm roles' roles -q first=0 -q max=100000 --fields id,name,composite) || return 1
  while IFS=, read -r id rest; do
    composite=${rest##*,}
    role_name=${rest%,*}
    [[ -n $id && $composite == true ]] || continue
    held=$(core_rename_composites "$id" "$role_name" "$core_uuid") || return 1
    grep -Fxq -- "$old" <<<"$held" || continue
    composite_labels+=("$role_name")
    grep -Fxq -- "$name" <<<"$held" || plan+=("composite"$'\t'"$id"$'\t'"$role_name")
  done <<<"$realm_roles"
  clients=$(core_rename_read 'The clients' clients --fields id,clientId,fullScopeAllowed) || return 1
  while IFS=, read -r client_uuid rest; do
    full_scope=${rest##*,}
    client_id=${rest%,*}
    [[ -n $client_uuid ]] || continue
    client_roles=$(core_rename_read "The roles of client $client_id" "clients/$client_uuid/roles" \
      -q first=0 -q max=100000 --fields id,name,composite) || return 1
    while IFS=, read -r id rest; do
      composite=${rest##*,}
      role_name=${rest%,*}
      [[ -n $id && $composite == true && $id != "$new_id" && $id != "$old_id" ]] || continue
      held=$(core_rename_composites "$id" "$client_id/$role_name" "$core_uuid") || return 1
      grep -Fxq -- "$old" <<<"$held" || continue
      composite_labels+=("$client_id/$role_name")
      grep -Fxq -- "$name" <<<"$held" || plan+=("composite"$'\t'"$id"$'\t'"$client_id/$role_name")
    done <<<"$client_roles"
    # A client with full scope gets every role anyway; only a narrowed one maps roles one by one.
    [[ $full_scope == false ]] || continue
    held=$(core_rename_read "The role scope of client $client_id" \
      "clients/$client_uuid/scope-mappings/clients/$core_uuid" --fields name) || return 1
    grep -Fxq -- "$old" <<<"$held" || continue
    role_scope_labels+=("$client_id")
    grep -Fxq -- "$name" <<<"$held" || plan+=("role-scope"$'\t'"$client_uuid"$'\t'"$client_id")
  done <<<"$clients"
  scopes=$(core_rename_read 'The client scopes' client-scopes --fields id,name) || return 1
  while IFS=, read -r scope_id scope_name; do
    [[ -n $scope_id ]] || continue
    held=$(core_rename_read "The role scope of client scope $scope_name" \
      "client-scopes/$scope_id/scope-mappings/clients/$core_uuid" --fields name) || return 1
    grep -Fxq -- "$old" <<<"$held" || continue
    client_scope_labels+=("$scope_name")
    grep -Fxq -- "$name" <<<"$held" || plan+=("client-scope"$'\t'"$scope_id"$'\t'"$scope_name")
  done <<<"$scopes"

  # Every read passed: write.
  for line in ${plan[@]+"${plan[@]}"}; do
    IFS=$'\t' read -r kind target label <<<"$line"
    case $kind in
      group) kcadm_quiet create "groups/$target/role-mappings/clients/$core_uuid" -r "$TARGET_REALM" -b "$new_ref" || return 1 ;;
      user) kcadm_quiet create "users/$target/role-mappings/clients/$core_uuid" -r "$TARGET_REALM" -b "$new_ref" || return 1 ;;
      composite) kcadm_quiet create "roles-by-id/$target/composites" -r "$TARGET_REALM" -b "$new_ref" || return 1 ;;
      role-scope) kcadm_quiet create "clients/$target/scope-mappings/clients/$core_uuid" -r "$TARGET_REALM" -b "$new_ref" || return 1 ;;
      client-scope) kcadm_quiet create "client-scopes/$target/scope-mappings/clients/$core_uuid" -r "$TARGET_REALM" -b "$new_ref" || return 1 ;;
    esac
    granted=$((granted + 1))
  done
  # The mark comes last, as for the Privileged roles. It holds counts only: a role attribute value is
  # at most 255 characters in Keycloak (VARCHAR(255)), and the names of many groups would not fit;
  # the names go to the log. User names stay out of both.
  mark="where $old is held: groups ${#group_paths[@]}; users $count (people $people not granted); composite roles ${#composite_labels[@]}; role scopes ${#role_scope_labels[@]}; client scopes ${#client_scope_labels[@]}"
  groups_text=$(core_rename_list ${group_paths[@]+"${group_paths[@]}"})
  composites_text=$(core_rename_list ${composite_labels[@]+"${composite_labels[@]}"})
  role_scopes_text=$(core_rename_list ${role_scope_labels[@]+"${role_scope_labels[@]}"})
  client_scopes_text=$(core_rename_list ${client_scope_labels[@]+"${client_scope_labels[@]}"})
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kcadm_quiet update "clients/$core_uuid/roles/$name" -r "$TARGET_REALM" \
    -s "attributes.\"$CORE_ROLE_SEED_ATTRIBUTE\"=[\"$stamp $mark\"]" || return 1
  if ((people > 0)); then
    warn "core role $name not granted to $people people holding $old directly (people get roles only through groups); move them to a /ROLLER or Privileged group that holds $name"
  fi
  log "core role $name: seeded once where $old is held: groups $groups_text; users $count (people $people not granted); composite roles $composites_text; role scopes $role_scopes_text; client scopes $client_scopes_text (granted to $granted of them; the rest already held it)"
}

# Comma separated arguments, or "none".
core_rename_list() {
  if [[ $# == 0 ]]; then
    printf 'none'
  else
    local IFS=,
    printf '%s' "$*"
  fi
}

# core's service roles (runbook §20): the client roles of core that a product's service account
# (client credentials) holds and core reads from resource_access.core.roles; aud must contain core.
#   media:attach        POST/DELETE /v1/media/{id}/attachments and the anonymous form upload rule
#                       (media declares a purpose and its owner decides reads: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0052-media-declares-a-purpose-and-the-owner-decides-reads.md);
#                       core also requires azp and client_id
#                       to be a client of its MEDIA_SERVICE_CLIENTS.
#   ticket:forms        POST /v1/forms/{formId}/responses: forms reports its answers and core writes
#                       the Tickets an accepted answer to an Event's form earns (core's
#                       docs/form-response-tickets.md); core accepts it only from the forms
#                       product's service account.
#   url:forms           form-bound short links, /v1/urls/forms/{formId} and GET /v1/urls/availability.
#   users:read          GET /v1/users/{id}; for Forms also GET /v1/users/{sub}/teams (a public /v1
#                       route guarded by an application permission, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md;
#                       core takes it there from a service account's token only).
#   audience:read       POST /v1/audiences/resolve: who a News send goes to (core #242,
#                       docs/news-audience.md); also POST /v1/audiences/recipients/resolve and
#                       GET /v1/users/{sub}/teams (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md); SkyNotify's service account (client skynotify-backend,
#                       skynotify-backend's KEYCLOAK_SERVICE_CLIENT_ID) only.
#   communication-preferences:read
#                       POST /v1/communication-preferences/tracking/resolve (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md):
#                       whom SkyNotify may track (core #256, docs/communication-preferences.md); SkyNotify's service
#                       account (skynotify-backend) only, core refuses a person's token whatever it
#                       carries.
#   consent:record      POST /v1/consents, /v1/consents/withdrawals and /v1/consents/lookup: a
#                       product records the contact consent (Davet onayı; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0062-retention-periods-and-periodic-destruction.md) a person gave in
#                       it (core docs/contact-consents.md); core also requires azp to be a client of
#                       its CONTACT_CONSENT_SERVICE_CLIENTS (source:client pairs, unset
#                       forms:forms,place:place,guessr:guessr). forms, and place-service: Place's
#                       own service client (PLACE_SERVICE_CLIENT_ID below; its login client place has
#                       no service account, config/create-place-client.sh). Place has no consent box
#                       yet, so core's list stays without place:place-service until it has one (then
#                       place:place-service, not the default place:place). Guessr has no client; it is
#                       added here once it has a service account.
#   consent:audience:read
#                       GET /v1/consents/audience and POST /v1/consents/renewal-requests: who SkyNotify
#                       may send an invitation or a promotional mail to (core docs/contact-consents.md,
#                       the KVKK contact-consent work); SkyNotify's service account (skynotify-backend) only.
#   members:read        POST /v1/members/resolve, GET /v1/members/yk and GET /v1/members?q=
#                       (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md): who is a Member, in YK and enabled, YK's list, and which Members a
#                       name finds (core docs/club-members.md); SkyMail's
#                       service account (skymail-service), and SkyNotify's (skynotify-backend): its
#                       erasure command asks core whether a person it has no erasure row for was
#                       erased (POST /v1/members/resolve, skynotify-backend #180). core refuses a
#                       person's token whatever it carries.
#   account-erasures:read
#                       GET /v1/account-erasures/{request_id} lets SkyNotify and Forms read the
#                       addresses they need for a pending erasure without putting them in the event.
# core refuses a person's token on both consent routes whatever it carries.
# url:forms and users:read were granted to the forms service account by hand before (forms-url-role
# wizard, Java era); they are codified here with the other two.
# The same step grants SkyNotify's client roles to core's own service account (client core), which
# calls SkyNotify: SKYNOTIFY_SERVICE_ROLE_DEFINITIONS below, granted by hand until 2026-10-13.
#
# Every run creates a missing role (manage-clients; the description is written only then) and, for
# a listed client whose fullScopeAllowed is false, maps the role in the client's role scope, or it
# never reaches the token. Granting a role to a service account needs user permissions the
# reconciler identity deliberately lacks (as for core-roles), so an operator runs this step alone
# with their own kcadm session (KEYCLOAK_RECONCILE_ONLY=service-roles; media-attach, its older name,
# still works). KEYCLOAK_RECONCILE_CHECK=true makes the operator step a dry run: it reads
# everything, prints "would ..." for each change and writes nothing. The operator step reads
# everything first and writes only when every read succeeded; a failed read is never taken for
# "absent" (one exception: a missing default client scope roles is attached during the reads, by
# the full run too; runbook §20.1). It then grants each role to each listed service account that
# lacks it, records on the role (attribute CORE_SERVICE_ROLE_GRANT_ATTRIBUTE) when and to which
# service accounts, and reports, never removes: another holder (a user, a group or the realm's
# default role) of a role meant for service accounts only, and a core role a listed service account
# holds beyond this list (a NOTE).
# aud core is not added here: Keycloak's audience resolve mapper (default scope roles) puts core in
# aud once resource_access.core is in the token; the step verifies that scope instead of adding a
# second audience mapper.
#
# name|clients (space separated)|holders|description. holders: services (only the listed clients'
# service accounts may hold it; any other holder is reported) or shared (people may hold it too:
# users:read predates the service accounts). Keep the clients of media:attach in step with core's
# MEDIA_SERVICE_CLIENTS (product:client pairs; unset it is forms:forms): a CMS client is added in
# both places together, once its service account exists. ticket:forms and url:forms are forms only.
CORE_SERVICE_ROLE_DEFINITIONS=(
  "media:attach|forms|services|Service attach API (media redesign ticket 03, ADR-0052): a product's service account links Media to its own records. Service accounts only; never a person or a group."
  "ticket:forms|forms|services|Forms reports its answers (POST /v1/forms/{formId}/responses, core docs/form-response-tickets.md); core writes the Tickets an accepted answer to an Event's form earns. Service accounts only; never a person or a group."
  "url:forms|forms|services|Forms service account: form-bound short links (/v1/urls/forms/{formId}) and GET /v1/urls/availability only. Grants nothing on the generic /v1/urls endpoints."
  "users:read|forms|shared|Reads a person's profile (GET /v1/users/{id}); held by the Forms service account."
  "audience:read|skynotify-backend|services|SkyNotify asks who a News send goes to (POST /v1/audiences/resolve), whether picked recipients may get it (POST /v1/audiences/recipients/resolve) and a person's teams (GET /v1/users/{sub}/teams). SkyNotify's service account only."
  "communication-preferences:read|skynotify-backend|services|SkyNotify asks whom it may track (POST /v1/communication-preferences/tracking/resolve, core docs/communication-preferences.md; ADR 0101). SkyNotify's service account only; never a person or a group."
  "consent:record|forms place-service|services|A product records, withdraws and looks up the contact consents its users gave (POST /v1/consents, /v1/consents/withdrawals, /v1/consents/lookup; core docs/contact-consents.md). Service accounts only; never a person or a group."
  "consent:audience:read|skynotify-backend|services|SkyNotify reads who consented to invitations and promotional mail (GET /v1/consents/audience, POST /v1/consents/renewal-requests; core docs/contact-consents.md). SkyNotify's service account only; never a person or a group."
  "members:read|$SKYMAIL_SERVICE_CLIENT_ID skynotify-backend|services|SkyMail asks who is a Member, in YK and enabled, lists YK and searches Members by name (POST /v1/members/resolve, GET /v1/members/yk, GET /v1/members); SkyNotify's erasure asks the first. skymail-service and skynotify-backend only; never a person."
  "account-erasures:read|skynotify-backend forms|services|SkyNotify ve Forms, hesap silme isteğine ait e-posta adreslerini core'dan okur (GET /v1/account-erasures/{request_id}). Yalnızca bu iki servis hesabına verilir."
)
# SkyNotify's client roles that core's service account (client core) holds: core sends single mails
# (POST /v1/mail_tasks/single: skynotify:access and skynotify:mails:send, core internal/mail/mail.go) and
# keeps the event mailing lists (POST/DELETE /v1/mailing_lists... need skynotify:lists:write, GET
# skynotify:lists:read; core internal/mail/lists.go, SkyNotify main.go route table). People hold these
# roles too (shared). The roles are SkyNotify's own: a missing one is reported, never created here.
# skynotify:mails:write also allows the single send; a core service account that holds it is reported
# in a NOTE and keeps it.
# skynotify:tracking:withdraw: core withdraws a person's mail tracking
# when they turn it off (PUT /v1/tracking-withdrawals/{sub}, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md; skynotify-backend #75,
# core #256). SkyNotify checks azp core, aud skynotify and this role, and on the /v1 route also
# that the token is a service account's (client_id = azp); the role is core's service account's
# only (services): a person, a group, a composite role or the default role holding it is reported
# (a condition of the review). The lines with a description are the roles nothing else makes, so the
# step creates them like core's roles.
# skynotify:notifications:send: core posts a Notification, what happened and to whom, and SkyNotify
# picks the channels (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0070-communication-is-one-service-core-says-what-and-to-whom-the-service-picks-the-channel.md; POST /v1/notifications, skynotify-backend #79;
# for example core's new Ticket's Notification). SkyNotify takes it from a service account's
# token only (client_id = azp), so the role is the listed service accounts' only (services), made by
# the step like tracking:withdraw (its line has a description): core's, and SkyMail's skymail-service
# (SkyMail's new mail notification goes through SkyNotify: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md, decision 8).
# Forms and keycloak-mailer keep /v1/mail_tasks/single and do not get it.
# skymail-service also holds skynotify:access: the gate of SkyNotify's /v1 routes under protectedAPI
# (skynotify-backend main.go), POST /v1/notifications included, so without it SkyMail's
# notification is refused with 403 before the route's own role is read.
# People hold it too (shared); skymail-service gets no other SkyNotify role.
# place-service (Place's service account, reconcile_place_service_client below) holds skynotify:access and
# skynotify:mails:send: Place sends its login link through SkyNotify (POST /v1/mail_tasks/single,
# yildizplace-backend PLACE_MAIL_SENDER=skynotify). Those two only: never skynotify:mails:write, which also
# opens the bulk sends, the schedules and the cancellations.
# skynotify:news:send: core sends the mail of a News approved in the panel (POST
# /v1/news_sends/approved, skynotify-backend docs/gonderim-kaynaklari.md) and reads how its own went
# (GET /v1/news_sends/{id}); the mail does not wait for SkyNotify's own approval. SkyNotify takes it
# only from the service account of the client core, so the
# role is core's service account's only (services), made by the step like tracking:withdraw.
# skynotify:templates:system: the Template seed (skynotify-frontend seed-templates.yml, client
# skynotify-seed) marks a template as a system template or takes the mark away (PUT
# /v1/templates/by-key/{key}, skynotify-backend README "Keycloak"). An account.* or keycloak.* system
# template goes past SkyNotify's suppression list, so skynotify:templates:write no longer changes the
# mark: the role is skynotify-seed's service account's only (services).
# skynotify-seed itself, and its other three skynotify roles, are made by sky_lab_genel
# ops/wizards/skynotify-seed-github-wizard.sh.
SKYNOTIFY_SERVICE_ROLE_DEFINITIONS=(
  "skynotify:access|core place-service $SKYMAIL_SERVICE_CLIENT_ID|shared|"
  "skynotify:mails:send|core place-service|shared|"
  "skynotify:lists:read|core|shared|"
  "skynotify:lists:write|core|shared|"
  "skynotify:notifications:send|core $SKYMAIL_SERVICE_CLIENT_ID|services|core tells SkyNotify what happened and to whom (POST /v1/notifications, skynotify-backend docs/notifications.md); SkyMail too. The service accounts of core and skymail-service only; never a person, a group, a composite or the default role."
  "skynotify:tracking:withdraw|core|services|core withdraws a person's mail tracking (PUT /v1/tracking-withdrawals/{sub}, skynotify-backend README; ADR 0101). core's service account only; never a person, a group, a composite or the default role."
  "skynotify:news:send|core|services|core sends the mail of a News approved in the panel (POST /v1/news_sends/approved) and reads how its own went (GET /v1/news_sends/{id}). core's service account only; never a person, a group, a composite or the default role."
  "skynotify:templates:system|skynotify-seed|services|The Template seed marks a template as a system template or takes the mark away (PUT /v1/templates/by-key/{key}, skynotify-backend README). skynotify-seed's service account only; never a person, a group, a composite or the default role."
)
# Forms' client roles that core's service account (client core) holds:
# skyforms:responses:read-service (an internal read role: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md,
#                     https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0075-domain-services-do-not-know-each-other-core-decides-notifications-and-forms-mail-moves-to-core.md): core reads Forms' internal endpoints (GET /internal/v1/forms/{id}, its
#                     responses, a response, the overdue reviews and the respondents with the
#                     sender's role), which Forms serves from the internal network only (Forms keeps
#                     them under /internal; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md leaves them to Forms' owner). The line has
#                     a description: Forms does not make the role, so the step creates it on forms
#                     like skynotify:tracking:withdraw. core's service account only (services): a person,
#                     a group, a composite role or the default role holding it is reported. aud forms
#                     comes from the default scope roles (audience resolve), verified by the step, no
#                     new audience mapper. core reads a person's effective forms roles (skyforms:*,
#                     https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0075-domain-services-do-not-know-each-other-core-decides-notifications-and-forms-mail-moves-to-core.md, decision 6) with the view-users and view-clients it already holds, as
#                     for the site clients (core docs/keycloak-admin-permissions.md): nothing more here.
FORMS_SERVICE_ROLE_DEFINITIONS=(
  "skyforms:responses:read-service|core|services|core reads Forms' internal endpoints: a form, its responses and respondents, the overdue reviews (internal network only; ADR 0071, ADR 0075). core's service account only; never a person, a group, a composite or the default role."
)
# The News publisher's own client roles (core alone publishes News to inscribed: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md): core's News
# publisher (client NEWS_PUBLISHER_CLIENT_ID, reconcile_news_publisher_client) writes an approved News
# version to inscribed's news collection with its client-credentials token. inscribed 2.1.0 takes the
# capability from the flat roles claim (Auth:RolesClaim roles, CapabilityCatalog content:read and
# content:write), which the client's inscribed-roles mapper fills from these roles; the collection's
# write rule narrows writing to azp = this client. Its own roles, so no role
# scope mapping is needed (a client's own roles always pass Keycloak's scope filter) and no default
# scope roles (the token carries no resource_access). Service accounts only (services): a person, a
# group, a composite or the default role holding one is reported. Made by
# reconcile_news_publisher_client (the full run) and again here when missing.
NEWS_PUBLISHER_CLIENT_ID=core-news-publisher
NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS=(
  "content:read|$NEWS_PUBLISHER_CLIENT_ID|services|inscribed: koleksiyonları okur (core'un haber yayıncısı; arşivliler dahil tutarlılık denetimi, ADR 0099). Yalnız core-news-publisher servis hesabı; kişiye, gruba, bileşik ya da varsayılan role verilmez."
  "content:write|$NEWS_PUBLISHER_CLIENT_ID|services|inscribed: news koleksiyonuna yazar, arşivler, geri getirir (core'un haber yayıncısı, ADR 0099). Yalnız core-news-publisher servis hesabı; kişiye, gruba, bileşik ya da varsayılan role verilmez."
)
# skymail-service's own client role (an Application permission, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md): club-email:write lets SkyMail write, remove and list the Club e-mail of an account
# through this image's sky-club-email provider (PUT and DELETE
# /realms/{realm}/sky-club-email/v1/users/{sub}, GET .../v1/users; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md, addendum of
# 2026-12-03; docs/sky-club-email-api.md). The provider takes only a client-credentials token of skymail-service
# (azp = client_id) whose resource_access.skymail-service carries the role and whose service account
# still holds it; a person's token is refused whatever it carries. The resource is Keycloak itself,
# which has no API client of its own to hold the role, so it is the caller's own role, as the News
# publisher's: it always reaches its token (no role scope mapping), and its default scope roles puts it
# in resource_access. Never a realm-management role: SkyMail gets no Keycloak administration right.
# Service accounts only (services): a person, a group, a composite or the default role holding it is
# reported. Created by every run (the full run after reconcile_skymail_service_client made the client)
# and granted by the operator's service-roles step, or by the skymail step in one call.
SKYMAIL_SERVICE_ROLE_DEFINITIONS=(
  "club-email:write|$SKYMAIL_SERVICE_CLIENT_ID|services|SkyMail writes, removes and lists the Club e-mail of an account (PUT/DELETE /realms/{realm}/sky-club-email/v1/users/{sub}; ADR 0100, ADR 0101). skymail-service's service account only; never a person or a group."
)
# SkyMail's own API roles that a service account holds (an Application permission, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md;
# the core-erasure pattern: the role is the API's, on its client skymail, never the caller's):
#   skymail:exchange  SkyMail's Exchange worker (client skymail-exchange-worker; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md) reads a live
#                     Exchange command's record (GET /v1/exchange-commands/{id}): the RabbitMQ command
#                     carries no address (claim check), the record does. skymail-backend's check:
#                     azp = client_id = the worker, aud names skymail, resource_access.skymail.roles
#                     holds the role and the user is the client's own service account.
# Made by every run on skymail (the full run after reconcile_skymail_client made it), mapped into the
# worker's role scope (fullScopeAllowed=false), so the token carries it in resource_access.skymail, and
# aud skymail comes from the worker's default scope roles (audience resolve), as aud core and aud
# skynotify reach skymail-service: no second audience mapper. Granted by the operator's service-roles
# step, or by the skymail step in one call. Service accounts only (services): a person, a group, a
# composite or the default role holding it is reported. Never a Privileged role: no group seeding, no
# panel assignment (SKYMAIL_PRIVILEGED_ROLE_DEFINITIONS stays the people's roles). Left alone,
# like every SkyMail step, while SkyNotify's old names are in the realm (skymail_name_free).
SKYMAIL_API_SERVICE_ROLE_DEFINITIONS=(
  "skymail:exchange|$SKYMAIL_EXCHANGE_WORKER_CLIENT_ID|services|SkyMail: Exchange işçisi canlı bir Exchange komutunun kaydını okur (GET /v1/exchange-commands/{id}; uygulama izni, ADR 0101, ADR 0104). Yalnız skymail-exchange-worker servis hesabı; kişi ya da grup almaz."
)
# realm-management roles of SkyNotify's service account (client skynotify-backend): SkyNotify reads
# people through the Admin REST API: group members and the holders of its approver roles, and the
# one Keycloak account of a single mail's address for tracking (GET /users?email=…&exact=true,
# skynotify-backend #85); that needs view-users (query-users alone does not
# return the users) and view-clients (the client and its roles). Granted by hand in production on
# 2026-09-23 (skynotify-frontend-prod-release-wizard.sh checks it); codified here, so the operator
# step only reports them held. Keycloak's own roles, never created here (existing); people and
# groups hold them too (shared). Keycloak refuses to update a realm-management role (403), so the
# grant record is not on the role as for the others but on each listed client
# (REALM_MANAGEMENT_GRANT_ATTRIBUTE = "<timestamp> <role>,<role>"); without it the reconciler
# identity, which cannot read a service account's roles, would warn on every run.
# core's service account also gets view-events (core docs/user-accounts.md; Keycloak console changes
# reach core's audit, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0079-the-keycloak-console-is-for-settings-and-emergencies-and-its-changes-reach-cores-audit.md, decision 6): the
# admin panel's person card shows a person's recent sign-ins from GET /events?user=…; without it core
# says the events cannot be read and nothing fails. It reads; it changes nothing.
REALM_MANAGEMENT_SERVICE_ROLE_DEFINITIONS=(
  "view-users|skynotify-backend|shared|"
  "view-clients|skynotify-backend|shared|"
  "view-events|core|shared|"
)
CORE_SERVICE_ROLE_GRANT_ATTRIBUTE=skylab.granted-service-accounts
REALM_MANAGEMENT_GRANT_ATTRIBUTE=skylab.granted-realm-management-roles
# Listed clients that must be service account only: no browser login (standard or implicit flow) and
# no password grant (direct access grants). core reads the product from client_id == azp, so a token
# of forms must always be its service account's; Forms signs people in through skyforms. The
# reconciler identity verifies and warns; the operator step sets the flags that are not false
# (KEYCLOAK_RECONCILE_CHECK=true: "would set ..."). No other client is touched.
CORE_SERVICE_ONLY_CLIENTS=(forms place-service core-news-publisher "$SKYMAIL_SERVICE_CLIENT_ID"
  "$SKYMAIL_EXCHANGE_WORKER_CLIENT_ID")
CORE_SERVICE_ONLY_FLAGS=(standardFlowEnabled implicitFlowEnabled directAccessGrantsEnabled)
CORE_SERVICE_ROLE_OPERATOR_STEP='run this step alone with an operator session: KEYCLOAK_RECONCILE_ONLY=service-roles (runbook §20)'
SERVICE_ROLE_CHANGES=0

# service_role_read WHAT ARGS...: a kcadm read for the service-roles step; a failure names WHAT and
# stops the step before it writes anything.
service_role_read() {
  local what=$1 result
  shift
  if ! result=$(kcadm get "$@" -r "$TARGET_REALM" --format csv --noquotes); then
    printf '%s could not be read in realm %s; nothing was granted\n' "$what" "$TARGET_REALM" >&2
    return 1
  fi
  tr -d '\r' <<<"$result" | sed '/^$/d'
}

# service_role_change TEXT: one change of the step. With KEYCLOAK_RECONCILE_CHECK=true it is logged
# as "would TEXT" and the caller writes nothing (the function then returns 1).
service_role_change() {
  SERVICE_ROLE_CHANGES=$((SERVICE_ROLE_CHANGES + 1))
  if [[ $RECONCILE_CHECK == true ]]; then
    log "would $1"
    return 1
  fi
  return 0
}

# The composite roles of the realm, read once per operator step for both resources: the role id of
# each child -> ",<container>/<name>" of every composite role that holds it directly (container is
# realm or a clientId). The default role default-roles-<realm> is left out: its own check names it.
# A role of the services class must sit in none (review condition B2 of skynotify-backend #75): every
# holder of such a composite holds the role. A failed read stops the step before it writes anything.
declare -A SERVICE_ROLE_PARENTS=()
SERVICE_ROLE_PARENTS_READ=false
service_role_composite_parents() {
  local clients roles children line entry container role_id role_name child client_uuid client_id
  local default_role="default-roles-${TARGET_REALM,,}"
  local containers=('realm|roles')
  [[ $SERVICE_ROLE_PARENTS_READ == false ]] || return 0
  clients=$(service_role_read 'The clients' clients --fields id,clientId) || return 1
  while IFS=, read -r client_uuid client_id; do
    [[ -z $client_uuid ]] || containers+=("$client_id|clients/$client_uuid/roles")
  done <<<"$clients"
  for entry in "${containers[@]}"; do
    container=${entry%%|*}
    # id first and composite last, whatever the name holds.
    roles=$(service_role_read "The roles of $container" "${entry#*|}" --fields id,name,composite) || return 1
    while IFS= read -r line; do
      [[ $line == *,true ]] || continue
      role_id=${line%%,*}
      role_name=${line#*,}
      role_name=${role_name%,true}
      [[ $container != realm || $role_name != "$default_role" ]] || continue
      children=$(service_role_read "The composites of $container/$role_name" "roles-by-id/$role_id/composites" --fields id) || return 1
      while IFS= read -r child; do
        [[ -z $child ]] || SERVICE_ROLE_PARENTS[$child]+=",$container/$role_name"
      done <<<"$children"
    done <<<"$roles"
  done
  SERVICE_ROLE_PARENTS_READ=true
}

# reconcile_service_roles RESOURCE DEFINITIONS CREATE: the service roles of one resource client
# (core's, SkyNotify's): DEFINITIONS names the array of name|clients|holders|description lines; CREATE
# is create (a missing role is created) or existing (a missing role without a description is reported
# and skipped: SkyNotify's roles are SkyNotify's catalogue, made with the client skynotify; a line with a
# description is a role nothing else makes, created as with create). Changes add up in
# SERVICE_ROLE_CHANGES; the caller resets it and logs the total.
reconcile_service_roles() {
  local resource=$1 create=$3
  local -n definitions=$2
  local resource_uuid roles_file marks role_name value definition name clients holders description
  local role_id client client_uuid flags full_scope scopes mapped sa_line sa_id sa_name held
  local stderr_file line accounts stamp label others account users groups defaults extra parents
  local flag flag_value open roles_scope_id attributes list
  local operator=false on_client=false
  local names=() all_clients=() plan=() sets=()
  local -A role_ids=() role_clients=() role_holders=() markers=() granted=() client_lines=() person_logins=()
  local -A client_markers=() client_roles=()
  [[ -z $OPERATOR_KCADM_CONFIG ]] || operator=true
  # realm-management's roles cannot be updated: their grant record is on the listed client.
  [[ $resource != realm-management ]] || on_client=true
  if ! resource_uuid=$(optional_lookup client_id_by_client_id "$resource"); then
    return 2
  fi
  if [[ -z $resource_uuid ]]; then
    warn "client $resource does not exist in realm $TARGET_REALM; skipped its service roles"
    return 0
  fi

  # The roles: created when missing (harmless, they grant nothing), before every read; with CREATE
  # existing a missing role without a description is reported and left out of the step.
  for definition in "${definitions[@]}"; do
    IFS='|' read -r name clients holders description <<<"$definition"
    label="client role $name of $resource"
    if ! role_id=$(optional_lookup client_role_id_by_name "$resource_uuid" "$name"); then
      return 2
    fi
    if [[ -z $role_id && $create != create && -z $description ]]; then
      warn "$label does not exist in realm $TARGET_REALM (it is made with the client $resource, not here); it is not granted to ${clients// /, }"
      continue
    fi
    names+=("$name")
    role_clients[$name]=$clients
    role_holders[$name]=$holders
    for client in $clients; do
      [[ " ${all_clients[*]} " == *" $client "* ]] || all_clients+=("$client")
    done
    if [[ -n $role_id ]]; then
      log "$label: unchanged"
    elif service_role_change "create $label"; then
      kcadm_quiet create "clients/$resource_uuid/roles" -r "$TARGET_REALM" \
        -s "name=$name" -s "description=$description"
      role_id=$(client_role_id_by_name "$resource_uuid" "$name")
      log "$label: created"
    fi
    role_ids[$name]=$role_id
  done
  roles_file=$(mktemp "$WORK_DIR/service-roles.XXXXXX")
  kcadm_json "clients/$resource_uuid/roles" -r "$TARGET_REALM" -q briefRepresentation=false >"$roles_file"
  # Into a variable first: a failure inside a process substitution would pass as "no record".
  marks=$(json_tool role-attribute "$CORE_SERVICE_ROLE_GRANT_ATTRIBUTE" <"$roles_file")
  # "<timestamp> <service account>,<service account>"
  while IFS=$'\t' read -r role_name value; do
    if [[ -n $role_name ]]; then markers[$role_name]=$value; fi
  done <<<"$marks"

  # Reads: one plan line per listed client that has a service account.
  for client in "${all_clients[@]}"; do
    if ! client_uuid=$(optional_lookup client_id_by_client_id "$client"); then
      return 2
    fi
    if [[ -z $client_uuid ]]; then
      warn "client $client does not exist in realm $TARGET_REALM; its $resource service roles are not granted to its service account"
      continue
    fi
    flags=$(service_role_read "Client $client" "clients/$client_uuid" --fields serviceAccountsEnabled,fullScopeAllowed)
    if [[ ${flags%%,*} != true ]]; then
      warn "client $client has no service account (serviceAccountsEnabled=${flags%%,*}); its $resource service roles are not granted and nothing was changed on the client"
      continue
    fi
    full_scope=${flags#*,}
    if [[ " ${CORE_SERVICE_ONLY_CLIENTS[*]} " == *" $client "* ]]; then
      # One field per read: nothing depends on the order of the csv columns.
      open=''
      for flag in "${CORE_SERVICE_ONLY_FLAGS[@]}"; do
        flag_value=$(service_role_read "Client $client" "clients/$client_uuid" --fields "$flag")
        [[ $flag_value == false ]] || open+=" $flag"
      done
      person_logins[$client]=${open# }
    fi
    # A client that holds its own roles (the News publisher) carries them through its own mapper:
    # no default scope roles (no resource_access in its token) and no role scope mapping.
    scopes=roles
    if [[ $client != "$resource" ]]; then
      scopes=$(service_role_read "The default client scopes of $client" "clients/$client_uuid/default-client-scopes" --fields name)
    fi
    if [[ $client == "$resource" ]]; then
      :
    elif grep -Fxq roles <<<"$scopes"; then
      log "default client scope roles of $client: verified (it puts resource_access and, through audience resolve, aud $resource in the token)"
    else
      # Without it the service token carries neither resource_access.<resource> nor aud <resource>,
      # and the roles granted below would not reach it (core requires aud core). Attaching a default
      # client scope is client configuration (manage-clients): both identities do it.
      if ! roles_scope_id=$(optional_lookup client_scope_id_by_name roles); then
        return 2
      fi
      if [[ -z $roles_scope_id ]]; then
        warn "client $client has no default client scope roles and realm $TARGET_REALM has no client scope roles: its token carries neither resource_access.$resource nor aud $resource"
      elif service_role_change "add the default client scope roles to client $client (its token lacks resource_access.$resource and aud $resource without it)"; then
        kcadm_quiet update "clients/$client_uuid/default-client-scopes/$roles_scope_id" -r "$TARGET_REALM"
        log "default client scope roles of $client: added (it puts resource_access and, through audience resolve, aud $resource in the token)"
      fi
    fi
    mapped=-
    if [[ $client == "$resource" ]]; then
      mapped=own
    elif [[ $full_scope == false ]]; then
      mapped=$(service_role_read "The role scope of $client" "clients/$client_uuid/scope-mappings/clients/$resource_uuid" --fields name)
      mapped=",$(paste -sd, - <<<"$mapped"),"
    fi
    sa_line=$(service_role_read "The service account of $client" "clients/$client_uuid/service-account-user" --fields id,username)
    sa_id=${sa_line%%,*}
    sa_name=${sa_line#*,}
    if [[ -z $sa_id || -z $sa_name || $sa_line != *,* || $sa_line == *$'\n'* ]]; then
      printf 'The service account of %s could not be resolved in realm %s; nothing was granted\n' "$client" "$TARGET_REALM" >&2
      return 1
    fi
    stderr_file=$(mktemp "$WORK_DIR/stderr.XXXXXX")
    if held=$(kcadm get "users/$sa_id/role-mappings/clients/$resource_uuid/composite" -r "$TARGET_REALM" \
      --fields name --format csv --noquotes 2>"$stderr_file"); then
      held=",$(tr -d '\r' <<<"$held" | sed '/^$/d' | paste -sd, -),"
    elif [[ $operator == true ]]; then
      cat "$stderr_file" >&2
      printf 'The %s roles of %s could not be read in realm %s; nothing was granted\n' "$resource" "$sa_name" "$TARGET_REALM" >&2
      return 1
    else
      # The reconciler identity has no user permissions: expected, the operator step checks.
      held=-
    fi
    client_lines[$client]="$client_uuid|$full_scope|$mapped|$sa_id|$sa_name|$held"
    if [[ $on_client == true ]]; then
      # Into a variable first: a failed read must not pass as "no record".
      # The whole client: kcadm's --fields attributes returns the map empty.
      attributes=$(kcadm_json "clients/$client_uuid" -r "$TARGET_REALM" | json_tool field attributes)
      client_markers[$client]=''
      if [[ -n $attributes ]]; then
        client_markers[$client]=$(json_tool field "$REALM_MANAGEMENT_GRANT_ATTRIBUTE" <<<"$attributes")
      fi
    fi
  done

  if [[ $operator == true ]]; then
    defaults=$(service_role_read "The default role default-roles-${TARGET_REALM,,}" "roles/default-roles-${TARGET_REALM,,}/composites/clients/$resource_uuid" --fields name)
    for name in "${names[@]}"; do
      [[ ${role_holders[$name]} == services && -n ${role_ids[$name]} ]] || continue
      users=$(service_role_read "The users holding $name" "clients/$resource_uuid/roles/$name/users" --fields username)
      groups=$(service_role_read "The groups holding $name" "clients/$resource_uuid/roles/$name/groups" --fields path)
      plan+=("$name"$'\037'"$(paste -sd, - <<<"$users")"$'\037'"$(paste -sd, - <<<"$groups")")
    done
    # After the reads above, so that each of them still fails first when it fails.
    if [[ ${#plan[@]} -gt 0 ]]; then
      service_role_composite_parents || return 1
    fi
  fi

  # Writes: the service-only clients' flags first, then role by role.
  for client in "${all_clients[@]}"; do
    [[ -n ${client_lines[$client]:-} && -n ${person_logins[$client]+set} ]] || continue
    client_uuid=${client_lines[$client]%%|*}
    open=${person_logins[$client]}
    if [[ -z $open ]]; then
      log "client $client: service account only, verified (${CORE_SERVICE_ONLY_FLAGS[*]} false)"
      continue
    fi
    if [[ $operator != true ]]; then
      warn "client $client lets a person sign in ($open not false): core reads the product from client_id == azp, so it must be service account only; nothing was changed on the client; $CORE_SERVICE_ROLE_OPERATOR_STEP"
      continue
    fi
    if service_role_change "set ${open// /=false, }=false on client $client (service account only: no browser login, no password grant)"; then
      sets=()
      for flag in $open; do sets+=(-s "$flag=false"); done
      kcadm_quiet update "clients/$client_uuid" -r "$TARGET_REALM" "${sets[@]}"
      log "client $client: updated (${open// /=false, }=false; service account only)"
    fi
  done
  for name in "${names[@]}"; do
    role_id=${role_ids[$name]}
    value=${markers[$name]:-}
    accounts=''
    for client in ${role_clients[$name]}; do
      [[ -n ${client_lines[$client]:-} ]] || continue
      IFS='|' read -r client_uuid full_scope mapped sa_id sa_name held <<<"${client_lines[$client]}"
      if [[ $mapped == - ]]; then
        log "role scope of $client: unchanged (full scope: the roles of its service account reach its token)"
      elif [[ $mapped == own ]]; then
        log "role scope of $client: unchanged ($name is its own role: it always reaches its token)"
      elif [[ $mapped == *",$name,"* ]]; then
        log "role scope of $client: unchanged ($resource/$name is mapped)"
      elif service_role_change "map $resource/$name in the role scope of $client (fullScopeAllowed is false)"; then
        kcadm_quiet create "clients/$client_uuid/scope-mappings/clients/$resource_uuid" -r "$TARGET_REALM" \
          -b "[$(role_reference "$role_id" "$name")]"
        log "role scope of $client: updated (+$resource/$name; fullScopeAllowed is false)"
      fi
      if [[ $held == - ]]; then
        if [[ $on_client == true ]]; then
          value=${client_markers[$client]:-}
          [[ -n $value && ,${value#* }, == *",$name,"* ]] || value=''
        fi
        if [[ -n $value && ( $on_client == true || ,${value#* }, == *",$sa_name,"* ) ]]; then
          log "service account $sa_name: $name unchanged (granted by the operator step at ${value%% *}; the reconciler identity cannot read service-account roles, the operator step re-checks them)"
        else
          warn "$name is not yet granted to service account $sa_name by the operator step (the reconciler identity cannot read or grant service-account roles); $CORE_SERVICE_ROLE_OPERATOR_STEP"
        fi
        continue
      fi
      if [[ $held == *",$name,"* ]]; then
        log "service account $sa_name: $name unchanged (held)"
      elif [[ $operator != true ]]; then
        warn "service account $sa_name lacks $name; $CORE_SERVICE_ROLE_OPERATOR_STEP"
        continue
      elif service_role_change "grant $name to service account $sa_name"; then
        kcadm_quiet create "users/$sa_id/role-mappings/clients/$resource_uuid" -r "$TARGET_REALM" \
          -b "[$(role_reference "$role_id" "$name")]"
        log "service account $sa_name: $name granted"
      fi
      accounts+=",$sa_name"
      client_roles[$client]+=",$name"
    done
    [[ $operator == true && $on_client == false ]] || continue

    accounts=$(tr ',' '\n' <<<"${accounts#,}" | sed '/^$/d' | sort | paste -sd, -)
    granted[$name]=$accounts
    if [[ -n $accounts && $accounts != "${value#* }" ]]; then
      stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      if service_role_change "record the grant of $name ($CORE_SERVICE_ROLE_GRANT_ATTRIBUTE=<now> $accounts)"; then
        kcadm_quiet update "clients/$resource_uuid/roles/$name" -r "$TARGET_REALM" \
          -s "attributes.\"$CORE_SERVICE_ROLE_GRANT_ATTRIBUTE\"=[\"$stamp $accounts\"]"
        log "client role $name of $resource: grant recorded ($CORE_SERVICE_ROLE_GRANT_ATTRIBUTE=$stamp $accounts)"
      fi
    fi
  done
  [[ $operator == true ]] || return 0
  if [[ $on_client == true ]]; then
    for client in "${all_clients[@]}"; do
      [[ -n ${client_roles[$client]:-} ]] || continue
      list=$(tr ',' '\n' <<<"${client_roles[$client]#,}" | sed '/^$/d' | sort | paste -sd, -)
      value=${client_markers[$client]:-}
      [[ $list != "${value#* }" ]] || continue
      stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      if service_role_change "record the grant of $resource roles $list on client $client ($REALM_MANAGEMENT_GRANT_ATTRIBUTE=<now> $list)"; then
        kcadm_quiet update "clients/${client_lines[$client]%%|*}" -r "$TARGET_REALM" \
          -s "attributes.\"$REALM_MANAGEMENT_GRANT_ATTRIBUTE\"=$stamp $list"
        log "client $client: $resource grants recorded ($REALM_MANAGEMENT_GRANT_ATTRIBUTE=$stamp $list)"
      fi
    done
  fi

  # Reports: nothing is removed.
  for line in ${plan[@]+"${plan[@]}"}; do
    IFS=$'\037' read -r name users groups <<<"$line"
    parents=${SERVICE_ROLE_PARENTS[${role_ids[$name]}]:-}
    others=''
    for account in ${users//,/ }; do
      [[ ,${granted[$name]}, == *",$account,"* ]] || others+=", $account"
    done
    [[ -z $others ]] \
      || warn "$name is also held by the users ${others#, } (nothing was removed; it is for the service accounts of ${role_clients[$name]} only, remove it in the Admin Console)"
    [[ -z $groups ]] \
      || warn "$name is held by the groups $groups (nothing was removed; every member holds it, remove it in the Admin Console)"
    ! grep -Fxq -- "$name" <<<"$defaults" \
      || warn "$name is in the default role default-roles-${TARGET_REALM,,} (nothing was removed; every user holds it, remove it in the Admin Console)"
    [[ -z $parents ]] \
      || warn "$name is in the composite roles ${parents#,} (nothing was removed; every holder of them holds it, remove it in the Admin Console)"
  done
  # No NOTE for realm-management: the held roles are the effective (composite) ones, and view-users
  # and view-clients themselves hold query-users, query-groups and query-clients.
  [[ $resource != realm-management ]] || return 0
  for client in "${all_clients[@]}"; do
    [[ -n ${client_lines[$client]:-} ]] || continue
    IFS='|' read -r client_uuid full_scope mapped sa_id sa_name held <<<"${client_lines[$client]}"
    extra=''
    for role_name in ${held//,/ }; do
      for name in "${names[@]}"; do
        [[ $role_name != "$name" || " ${role_clients[$name]} " != *" $client "* ]] || continue 2
      done
      extra+=", $role_name"
    done
    [[ -z $extra ]] \
      || log "NOTE: service account $sa_name also holds the $resource roles ${extra#, }, which this step does not manage (nothing was removed)"
  done
}

# The service-roles step: core's service roles, then SkyNotify's and Forms' roles of core's service
# account, then the realm-management roles of SkyNotify's service account, the News publisher's and
# skymail-service's own roles, SkyMail's API roles of its Exchange worker, and for the operator one
# total of the changes.
reconcile_core_service_roles() {
  SERVICE_ROLE_CHANGES=0
  reconcile_service_roles "$CORE_CLIENT_ID" CORE_SERVICE_ROLE_DEFINITIONS create
  reconcile_service_roles "$SKYNOTIFY_CLIENT_ID" SKYNOTIFY_SERVICE_ROLE_DEFINITIONS existing
  reconcile_service_roles "$FORMS_CLIENT_ID" FORMS_SERVICE_ROLE_DEFINITIONS existing
  reconcile_service_roles realm-management REALM_MANAGEMENT_SERVICE_ROLE_DEFINITIONS existing
  # The News publisher's own roles (its client comes from reconcile_news_publisher_client).
  reconcile_service_roles "$NEWS_PUBLISHER_CLIENT_ID" NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS create
  # skymail-service's own club-email:write (its client comes from reconcile_skymail_service_client).
  reconcile_service_roles "$SKYMAIL_SERVICE_CLIENT_ID" SKYMAIL_SERVICE_ROLE_DEFINITIONS create
  # Last: skymail's skymail:exchange for the Exchange worker (reconcile_skymail_exchange_worker_client).
  reconcile_skymail_api_service_roles
  [[ -n $OPERATOR_KCADM_CONFIG ]] || return 0
  if [[ $RECONCILE_CHECK == true ]]; then
    log "check: $SERVICE_ROLE_CHANGES change(s) pending; nothing was written"
  else
    log "applied $SERVICE_ROLE_CHANGES change(s)"
  fi
}

# SkyNotify's Privileged roles (runbook §25): client roles of skynotify that go to the Privileged groups,
# with the same one-time seeding as core's resource roles (CORE_ROLE_SEED_ATTRIBUTE,
# core_privileged_groups, the default-group refusal). This is the code area of SkyNotify's roles
# (YETKI-MATRISI §6.1 and §6.2): what the Privileged roots hold. Where else
# skynotify:access and skynotify:templates:read (app roles) are held is the panel's (config/app-assignments.json,
# core's Uygulamalar page) and never touched here. A role with a description is made by this step when
# it is missing (manage-clients; the description is written only then); a role whose description is
# "-" is SkyNotify's own (SkyNotify's M1 makes it): never created here, seeded once it exists, and a realm
# without it says so in the "unchanged" line. The operator's core-roles step (KEYCLOAK_RECONCILE_ONLY=
# core-roles) grants an unmarked role to its Privileged groups once and marks it
# (seed_privileged_client_roles, shared with core); a mapping changed later in the SKY LAB admin panel
# or the Keycloak Admin Console stays that way (the code area's check, KEYCLOAK_RECONCILE_ONLY=
# app-assignments, reports it). Nothing here removes a mapping or a role. skynotify is SkyNotify's login
# client too, and its own roles always pass its role scope, so a Privileged person's SkyNotify token
# carries them.
# name|Privileged groups (space separated names, each at /<NAME> and/or /UYELER/<NAME>)|description
# (written only when the role is created; "-": SkyNotify's own role, never created here).
#   skynotify:system-mails:read      ADMIN, YK, DK: reading is for all three (skynotify-backend #61).
#   skynotify:audit:read             DK only: who opened a masked mail's content, the record SkyNotify
#                                  writes on every opening (sent_content_views; GET
#                                  /v1/mail_tasks/{id}/content-views). A role of its own,
#                                  apart from the roles that open the content (system-mails:read,
#                                  mails:write), as Microsoft Purview's Audit Reader, Google
#                                  Workspace's Reports privilege and NIST SP 800-53 AU-9(4)
#                                  (separation of duties: those audited do not read their own audit
#                                  trail). A reading role, so DK keeps it (config/dk-read-only.sh).
#   skynotify:suppressions:manage    ADMIN and YK: the suppression list (addresses), removing a
#                                  permanent failure (bounce) from it and the bounce rate
#                                  (skynotify-backend internal/handlers/suppressions.go,
#                                  SuppressionsManageRole; one permanent failure suppresses
#                                  the address: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0073-skymail-reads-bounces-from-its-own-sender-mailboxes-and-one-permanent-failure-suppresses.md).
#                                  A write role: DK none of it.
#   skynotify:unsubscribes:reactivate
#                                  ADMIN and YK: reverses an address's own unsubscribe, only when the
#                                  person asks or after a mistake, with a recorded reason
#                                  (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0072-every-bulk-mail-honours-the-central-preference-and-skymail-keeps-a-per-stream-block-list.md,
#                                  decision 7; UnsubscribesReactivateRole). A write role. Both have a description: SkyNotify checks them and
#                                  nothing else makes them. Until they exist and are seeded, nobody
#                                  reads the list or reverses an unsubscribe in production.
#   skynotify:templates:read, skynotify:lists:read, skynotify:mails:send, skynotify:mails:write
#                                  ADMIN and YK (YK sends directly, everyone else through Mail approval:
#                                  https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0067-news-and-announcements-are-mailed-through-skymail-and-core-picks-the-audience.md).
#                                  DK reads and does not write (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md): none of them. Sub-groups inherit the mapping.
#   skynotify:access, skynotify:mails:read
#                                  ADMIN, YK and DK: SkyNotify's seat and the sends (their recipients and
#                                  delivery). DK got them on 2026-11-22 (DK reads everything;
#                                  SKYNOTIFY_PRIVILEGED_SEED_ADDITIONS gives them to a realm seeded
#                                  before). Neither opens a send's content.
#   skynotify:mails:approve          YK only (the approver of Mail approval is the
#                                  YK root, so it follows the term's handover; until then one named
#                                  person in /ROLLER/SKYNOTIFY-MAILS-APPROVE approved).
# skynotify:announcements:send left the list (YETKI-MATRISI §3): no service reads it (YK
# sends directly with mails:write and mails:send), so it only misled. Taken off the list, a new realm
# never gets it; the role and its mappings stay where they are (nothing here removes anything): the
# code area's check reports them as not in code, and the one-time permission reset takes them away.
# skynotify:mails:tracking:read left the list the same way when skynotify-backend #157 removed it (no
# service reads it any more): a new realm never gets it, and the role and its mappings in a realm that
# has them stay until they are removed by hand or by the one-time permission reset.
SKYNOTIFY_PRIVILEGED_ROLE_DEFINITIONS=(
  'skynotify:system-mails:read|ADMIN YK DK|Tekil sistem postalarının (doğrulama, bildirim) içeriğini görür (skynotify-backend #61)'
  'skynotify:audit:read|DK|Maskeli içeriği kimin açtığını görür (gönderim başına açılış kaydı; denetim, içeriği açan rollerden ayrı)'
  'skynotify:suppressions:manage|ADMIN YK|SkyNotify: bastırma listesini görür, kalıcı ret (bounce) kaydını kaldırır, bounce oranını okur (ADR 0073)'
  'skynotify:unsubscribes:reactivate|ADMIN YK|SkyNotify: kimliği olmayan adresin kendi çıkışını, kişi isteyince ya da hata olunca, gerekçeyle geri alır (ADR 0072)'
  'skynotify:access|ADMIN YK DK|-'
  'skynotify:templates:read|ADMIN YK|-'
  'skynotify:lists:read|ADMIN YK|-'
  'skynotify:mails:read|ADMIN YK DK|-'
  'skynotify:mails:send|ADMIN YK|-'
  'skynotify:mails:write|ADMIN YK|-'
  'skynotify:mails:approve|YK|-'
)
# Seed additions (role|Privileged names): a Privileged name added to a role's set after the role was
# seeded. The one-time seed (the mark) never runs again, so a marked role whose mark names no path of
# such a name gets it once now: the groups of the name (/<NAME>, /UYELER/<NAME>) are granted the role
# and the mark keeps its old value with "; <time> <paths>" after it. A mark that already names one of
# its paths (a realm seeded with the name in its set, or the addition already made) is left alone, and
# a mapping the panel removes after the addition stays removed. An unmarked role is seeded with its
# whole set as before.
#   skynotify:access, skynotify:mails:read  DK: it reads everything and changes
#       nothing (Microsoft Entra's Global Reader with the Reports/Audit Reader of
#       skynotify:audit:read): SkyNotify's seat and the sends, their recipients and delivery. Neither opens
#       a send's content (skynotify-backend mayRead: the sender, skynotify:system-mails:read, or
#       skynotify:mails:write for a send to many) nor writes anything; config/dk-read-only.sh counts
#       both as reading roles.
SKYNOTIFY_PRIVILEGED_SEED_ADDITIONS=(
  'skynotify:access|DK'
  'skynotify:mails:read|DK'
)

# Forms' Privileged roles (runbook §28), the same way as SkyNotify's (same list format):
#   skyforms:read-all  DK: DK reads every form, its answers and workflows in Forms and writes nothing
#                      (as Entra's Global Reader, https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md). An
#                      admin role (club-wide personal data). Nothing reads it yet: forms-backend opens
#                      the reads to it and no write route (a Forms
#                      change).
#                      Until then DK keeps the skyforms:* it holds (config/dk-read-only.sh --forms takes
#                      it away once forms-backend reads this role).
#   skyforms:access    ADMIN, YK, DK: the Forms seat of the Privileged roots (DK's own forms, a known deviation: PLAN §1.10 row 13). Forms' own role ("-"):
#                      never created here. Where else the seat is held is the panel's (an app role).
#   skyforms:*         YK only (YK as well; a deviation from Microsoft, where
#                      an admin does not see other people's forms by default: YK reads every answer,
#                      personal data, so the privacy notice names YK). The two named people of
#                      /ROLLER/FORMS-ALL keep it there (config/role-groups.json). Forms' own role.
# forms is a service account client (Forms signs people in through skyforms); the admin panel's role
# scope carries every forms role (ADMIN_PANEL_API_CLIENTS), these too.
FORMS_CLIENT_ID=forms
FORMS_PRIVILEGED_ROLE_DEFINITIONS=(
  'skyforms:read-all|DK|Her formu, cevaplarını ve iş akışlarını okur, hiçbir şeyi değiştirmez (DK; grup-yonetimi 08)'
  'skyforms:access|ADMIN YK DK|-'
  'skyforms:*|YK|-'
)

# SkyCloud's Privileged role (runbook §33.6), the same way as SkyNotify's own roles (same list format):
#   admin    ADMIN and YK (the SkyCloud, Nextcloud, administrators are /ADMIN and
#            /UYELER/YK). An admin role, so the code area's (YETKI-MATRISI §6.2); the named people of
#            /ROLLER/SKYCLOUD-ADMIN keep it there (config/role-groups.json). Seeded once before the
#            one-time permission reset, which takes away the admin the Java era's realm
#            role composites gave.
# The client skycloud is made by hand in production and is not in this repository (the sandbox has
# none): neither it nor its role ("-") is ever created here. A realm without the client skips the
# role with a WARNING; a client without the role says so in the "unchanged" line. skycloud:access is
# not in the list: the top teams' Leader groups hold it (config/leader-app-roles.sh), the Privileged
# roots do not (YETKI-MATRISI §6.2). Only the operator's core-roles step runs this: the full
# reconciliation has nothing to make for a hand-made client, and a realm without it would warn on
# every run.
SKYCLOUD_CLIENT_ID=skycloud
SKYCLOUD_PRIVILEGED_ROLE_DEFINITIONS=(
  'admin|ADMIN YK|-'
)

# The admin panel's Privileged roles (runbook §33.7), the same way as SkyCloud's (same list format):
# inscribed's roles on the panel's own client (ADMIN_PANEL_CLIENT_ID: admin, superadmin in the
# sandbox), which the panel's News page writes inscribed with (News is written in the panel by the
# Privileged roots; the CMS is stock inscribed: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md;
# core-frontend src/lib/api/cms.ts):
#   content:read   ADMIN, YK and DK: reading is for all three.
#   content:write  ADMIN and YK: DK reads and does not write (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md; config/dk-read-only.sh
#                  turned DK's content:write into content:read in production).
# Both are admin roles on this client (no app role of config/app-assignments.json: its content:read is
# a Site client's), so the code area's. Production has held exactly these mappings since 2026-09-28,
# granted by hand in the SKY LAB admin panel (runbook "Admin panelinden verilecek roller"); with no
# expectation the one-time permission reset would take them away. The roles are
# config/inscribed-cms-roles.sh's ("-"): never created here; a realm without them says so in the
# "unchanged" line, a realm without the client skips them with a WARNING. Only the operator's
# core-roles step runs this, as SkyCloud's: the full reconciliation does not make the roles, and the
# seeding needs an operator session anyway.
ADMIN_PANEL_PRIVILEGED_ROLE_DEFINITIONS=(
  'content:read|ADMIN YK DK|-'
  'content:write|ADMIN YK|-'
)

# SkyMail's Privileged roles (runbook §37; https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md, decision 6;
# permissions come from groups only: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0076-permissions-come-only-from-groups-and-the-console-uses-separate-master-accounts.md;
# https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md), the same
# way as SkyNotify's (same list format), on SkyMail's own login client skymail (reconcile_skymail_client),
# which skymail-backend reads them from (resource_access.skymail):
#   skymail:use     YK: "Benim postalarım", the posts of a YK member's own club address (with an
#                   active address in SkyMail's own table). A write role.
#   skymail:manage  YK: "info@ / Sahipsiz", the Team inbox (read, reply, assign, send as info@) and the
#                   club addresses: every YK member. A write role.
#   skymail:read    DK: reads everything and writes nothing (DK's general rule, no exception:
#                   https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md):
#                   every YK member's own view and the Team inbox; skymail-backend refuses DK on every
#                   write route and records each opening. config/dk-read-only.sh counts it a reading
#                   role, the others write roles.
#   skymail:addresses  ADMIN and YK: the club addresses alone (Adres ver, take back, release, the
#                   release question, the Exchange steps, a leaver's mail to a successor), no mail: not
#                   the Team inbox, nobody's own view (as Exchange Online's recipient
#                   management and mailbox access are separate permissions). A write role.
# ADMIN gets no mail role: the mailbox is the club's, run by YK (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md); ADMIN is the platform's
# administrator and manages the addresses alone. No /ROLLER leaf either: the holders are the roots
# (permissions come from groups only: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0076-permissions-come-only-from-groups-and-the-console-uses-separate-master-accounts.md), as for core's News roles; a person outside them would get a leaf only by a decision of
# its own. SkyMail's roles,
# made here (their descriptions) whenever the client exists; skymail_name_free keeps SkyNotify's old
# client of the same name out of it.
SKYMAIL_PRIVILEGED_ROLE_DEFINITIONS=(
  'skymail:use|YK|SkyMail: kendi kulüp adresinin postaları, Benim postalarım (ADR 0100)'
  'skymail:manage|YK|SkyMail: info@ ve sahipsiz posta (ekip kutusu), kulüp adresleri (ADR 0100)'
  'skymail:read|DK|SkyMail: her şeyi salt okur görür, hiçbir şey yazmaz (DK; ADR 0100, ADR-0077)'
  'skymail:addresses|ADMIN YK|SkyMail: kulüp adreslerini yönetir (Adres ver, geri al, bırak, devret); posta okumaz (ADR 0100)'
)

# reconcile_privileged_app_roles CLIENT_ID LABEL OWNER DEFINITIONS SECTION [ADDITIONS]: the Privileged
# roles of one application client (DEFINITIONS names its list, "name|Privileged groups|description";
# ADDITIONS, when given, its seed additions, "name|Privileged names"). LABEL names
# the roles in the messages ("<LABEL> roles not yet granted", "<LABEL> role <name>: seeded once"),
# OWNER is the possessive in "skipped <OWNER> Privileged roles", SECTION the runbook section.
reconcile_privileged_app_roles() {
  local client_id=$1 label=$2 owner=$3 section=$5
  local -n definitions=$4
  local no_additions=()
  if [[ -n ${6:-} ]]; then
    local -n additions=$6
  else
    local -n additions=no_additions
  fi
  local client_uuid roles_csv definition name description created='' seeds role_name role_seed_value seed
  local unseeded=()
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    warn "client $client_id does not exist in realm $TARGET_REALM; skipped $owner Privileged roles"
    return 0
  fi
  roles_csv=$(kcadm get "clients/$client_uuid/roles" -r "$TARGET_REALM" --fields name --format csv --noquotes \
    | tr -d '\r')
  # absent: the application's own roles ("-") the realm does not have; never created, never seeded.
  local absent=''
  for definition in "${definitions[@]}"; do
    name=${definition%%|*}
    description=${definition##*|}
    if ! grep -Fxq -- "$name" <<<"$roles_csv"; then
      if [[ $description == - ]]; then
        absent="$absent $name"
        continue
      fi
      kcadm_quiet create "clients/$client_uuid/roles" -r "$TARGET_REALM" \
        -s "name=$name" -s "description=$description"
      created="$created, $name"
    fi
  done
  local not_here=''
  [[ -z $absent ]] || not_here="; not in the realm, the application makes them, seeded once they exist:$absent"
  if [[ -z $created ]]; then
    log "Privileged roles of $client_id (${#definitions[@]}): unchanged$not_here"
  else
    log "Privileged roles of $client_id (${#definitions[@]}): created (${created#, })$not_here"
  fi

  seeds=$(kcadm_json "clients/$client_uuid/roles" -r "$TARGET_REALM" -q briefRepresentation=false \
    | json_tool role-attribute "$CORE_ROLE_SEED_ATTRIBUTE")
  for definition in "${definitions[@]}"; do
    name=${definition%%|*}
    [[ " $absent " != *" $name "* ]] || continue
    seed=''
    while IFS=$'\t' read -r role_name role_seed_value; do
      [[ $role_name == "$name" ]] && seed=$role_seed_value
    done <<<"$seeds"
    [[ -n $seed ]] || unseeded+=("$name")
  done
  # Seed additions due: a marked role whose mark names no path of the added name (/<NAME>,
  # /UYELER/<NAME>). An absent or unmarked role is not one (its seed above gives it the whole set).
  local addition added_names added_name named_path due_additions=()
  for addition in ${additions[@]+"${additions[@]}"}; do
    name=${addition%%|*}
    added_names=${addition#*|}
    seed=''
    while IFS=$'\t' read -r role_name role_seed_value; do
      [[ $role_name == "$name" ]] && seed=$role_seed_value
    done <<<"$seeds"
    [[ -n $seed ]] || continue
    for added_name in $added_names; do
      # A path of the name in the mark: after its start, a space or a comma; before a comma, a
      # semicolon (an addition after it) or its end. /UYELER/DKX is no path of DK.
      named_path="(^|[ ,])(/UYELER)?/$added_name(,|;|\$)"
      if ! [[ $seed =~ $named_path ]]; then
        due_additions+=("$name|$added_name|$seed")
      fi
    done
  done
  if [[ ${#unseeded[@]} == 0 && ${#due_additions[@]} == 0 ]]; then
    log "group mappings of the $client_id Privileged roles: unchanged (each seeded once; the SKY LAB admin panel owns them)"
    return 0
  fi
  if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
    local pending=("${unseeded[@]}")
    for addition in ${due_additions[@]+"${due_additions[@]}"}; do
      IFS='|' read -r name added_name _ <<<"$addition"
      pending+=("$name($added_name)")
    done
    warn "$label roles not yet granted to the Privileged groups: ${pending[*]} (granting a role to a group needs user permissions the reconciler identity does not have); run this step alone with an operator session: KEYCLOAK_RECONCILE_ONLY=core-roles (runbook $section)"
    return 0
  fi

  # Operator session: seed, with the same checks and mark as core's resource roles, one call per set
  # of Privileged groups (in the order of the list).
  local group_names known set_names=() sets=()
  for definition in "${definitions[@]}"; do
    group_names=${definition#*|}
    group_names=${group_names%%|*}
    for known in ${sets[@]+"${sets[@]}"}; do
      [[ $known != "$group_names" ]] || continue 2
    done
    sets+=("$group_names")
  done
  for group_names in "${sets[@]}"; do
    set_names=()
    for definition in "${definitions[@]}"; do
      name=${definition%%|*}
      if [[ ${definition#*|} == "$group_names|"* && " ${unseeded[*]} " == *" $name "* ]]; then
        set_names+=("$name")
      fi
    done
    if [[ ${#set_names[@]} -gt 0 ]]; then
      seed_privileged_client_roles "$label" "$client_uuid" "$group_names" "${set_names[@]}"
    fi
  done
  # The seed additions, one call per role and name; the mark keeps its old value in front.
  local old_mark
  for addition in ${due_additions[@]+"${due_additions[@]}"}; do
    IFS='|' read -r name added_name old_mark <<<"$addition"
    SEED_MARK_PREVIOUS=$old_mark seed_privileged_client_roles "$label" "$client_uuid" "$added_name" "$name" \
      || return 1
  done
}

# write_privileged_expectations FILE: the code area's Privileged expectations that only this file
# holds, for config/app-assignments.sh (KEYCLOAK_RECONCILE_ONLY=app-assignments and tohum-atamalar):
# "privileged<TAB>NAMES<TAB>client<TAB>role" per role of CORE_ROLE_DEFINITIONS (its seed groups; a
# role seeded to no group has no line, so on a Privileged root it is drift),
# SKYNOTIFY_PRIVILEGED_ROLE_DEFINITIONS, FORMS_PRIVILEGED_ROLE_DEFINITIONS,
# SKYCLOUD_PRIVILEGED_ROLE_DEFINITIONS, ADMIN_PANEL_PRIVILEGED_ROLE_DEFINITIONS (on this realm's
# ADMIN_PANEL_CLIENT_ID) and SKYMAIL_PRIVILEGED_ROLE_DEFINITIONS; NAMES is the space
# separated Privileged names (ADMIN, YK, DK), each at /<NAME> and /UYELER/<NAME>.
write_privileged_expectations() {
  local file=$1 definition name groups
  : >"$file"
  for definition in "${CORE_ROLE_DEFINITIONS[@]}"; do
    name=${definition%%|*}
    groups=$(core_role_seed_names "$name")
    [[ -n $groups ]] || continue
    printf 'privileged\t%s\t%s\t%s\n' "$groups" "$CORE_CLIENT_ID" "$name" >>"$file"
  done
  for definition in "${SKYNOTIFY_PRIVILEGED_ROLE_DEFINITIONS[@]}"; do
    groups=${definition#*|}
    printf 'privileged\t%s\t%s\t%s\n' "${groups%%|*}" "$SKYNOTIFY_CLIENT_ID" "${definition%%|*}" >>"$file"
  done
  for definition in "${FORMS_PRIVILEGED_ROLE_DEFINITIONS[@]}"; do
    groups=${definition#*|}
    printf 'privileged\t%s\t%s\t%s\n' "${groups%%|*}" "$FORMS_CLIENT_ID" "${definition%%|*}" >>"$file"
  done
  for definition in "${SKYCLOUD_PRIVILEGED_ROLE_DEFINITIONS[@]}"; do
    groups=${definition#*|}
    printf 'privileged\t%s\t%s\t%s\n' "${groups%%|*}" "$SKYCLOUD_CLIENT_ID" "${definition%%|*}" >>"$file"
  done
  for definition in "${ADMIN_PANEL_PRIVILEGED_ROLE_DEFINITIONS[@]}"; do
    groups=${definition#*|}
    printf 'privileged\t%s\t%s\t%s\n' "${groups%%|*}" "$ADMIN_PANEL_CLIENT_ID" "${definition%%|*}" >>"$file"
  done
  for definition in "${SKYMAIL_PRIVILEGED_ROLE_DEFINITIONS[@]}"; do
    groups=${definition#*|}
    printf 'privileged\t%s\t%s\t%s\n' "${groups%%|*}" "$SKYMAIL_CLIENT_ID" "${definition%%|*}" >>"$file"
  done
}

# The realm's default role (YETKI-MATRISI §6.2 and §6.4): every account holds it, so it carries Keycloak's own roles only. DEFAULT_ROLE_EXPECTED is that
# set (Keycloak's own default for a new realm); a role of it that is missing is a NOTE and is not
# added. The account console's other roles (account/*: one's own account only) are Keycloak's own
# too and stay without a word. DEFAULT_ROLE_REMOVALS are taken away (KEYCLOAK_RECONCILE_ONLY=
# default-roles, an operator step: a dry run with KEYCLOAK_RECONCILE_CHECK=true, then the same without
# it, then a dry run with 0 changes): broker/read-token lets its holder read the token Keycloak stored
# from their YTÜ/Microsoft login (GET /realms/<realm>/broker/<alias>/token); no app reads it
# (2026-10-23 origin/main sweep) and neither Keycloak's own default nor Entra hands it out. It is taken
# away where the default role holds it: directly, or inside a composite role the default role holds
# (production, 2026-10-23 precheck: the Java era's realm role USER carries it; the composite stays in
# the default role with its other roles). Any other role in the default role is a WARNING and stays (a
# decision of its own; the one-time permission reset takes it).
# The identity providers' token settings: Keycloak gives broker/read-token to every account a first
# login of an identity provider opens while its "Stored tokens readable" (addReadTokenRoleOnCreate) is
# on, so the step turns it off; "Store tokens" (storeToken) is reported, not changed (it is turned
# off once a sandbox test shows the department still arrives). The reconciler identity cannot read identity
# providers, hence an operator step. The people who already hold broker/read-token directly (given
# at a first login) and the groups and composite roles that hold it are reported, never taken away:
# the one-time permission reset does. Lines "KOD|<holder>|<client>|<role or setting>|<expected>|<live>"
# (holder default-roles-<realm> or idp:<alias>; expected evet or hayır for a role, false for a
# setting), counts only, never a person.
DEFAULT_ROLE_EXPECTED=(realm/offline_access realm/uma_authorization account/view-profile account/manage-account)
DEFAULT_ROLE_REMOVALS=(broker/read-token)
DEFAULT_ROLE_CHANGES=0

default_role_change() {
  DEFAULT_ROLE_CHANGES=$((DEFAULT_ROLE_CHANGES + 1))
  if [[ $RECONCILE_CHECK == true ]]; then
    log "would $1"
    return 1
  fi
  log "$1"
  return 0
}

reconcile_default_roles() {
  local realm_file default_json default_name default_id composites clients line id rest name client_role
  local container owner key wanted found removal idps alias store readable broker_uuid holders people groups
  local queue next parent parent_key nested composite depth=0 parents parent_list
  local -A client_of=() key_of=() seen_parent=() removed_from=()
  DEFAULT_ROLE_CHANGES=0
  realm_file=$(mktemp "$WORK_DIR/realm.XXXXXX")
  kcadm_json "realms/$TARGET_REALM" >"$realm_file"
  default_json=$(json_tool field defaultRole <"$realm_file")
  default_name=$(json_tool field name <<<"$default_json")
  default_id=$(json_tool field id <<<"$default_json")
  [[ -n $default_name && -n $default_id ]] || { printf 'The default role of realm %s could not be read\n' "$TARGET_REALM" >&2; return 1; }
  clients=$(service_role_read 'The clients' clients --fields id,clientId) || return 1
  while IFS=, read -r id rest; do
    [[ -z $id ]] || client_of[$id]=$rest
  done <<<"$clients"
  # id first, containerId last: a role name holds no comma.
  composites=$(service_role_read "The composites of $default_name" "roles-by-id/$default_id/composites" \
    --fields id,name,clientRole,containerId) || return 1
  found=' '
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    id=${line%%,*}
    rest=${line#*,}
    container=${rest##*,}
    rest=${rest%,*}
    client_role=${rest##*,}
    name=${rest%,*}
    if [[ $client_role == true ]]; then
      owner=${client_of[$container]:-?}
    else
      owner=realm
    fi
    key="$owner/$name"
    key_of[$id]=$key
    found="$found$key "
    if [[ " ${DEFAULT_ROLE_EXPECTED[*]} " == *" $key "* || $owner == account ]]; then
      log "KOD|$default_name|$owner|$name|evet|var"
      continue
    fi
    log "KOD|$default_name|$owner|$name|hayır|var"
    removal=false
    for wanted in "${DEFAULT_ROLE_REMOVALS[@]}"; do
      [[ $wanted != "$key" ]] || removal=true
    done
    if [[ $removal == true ]]; then
      if default_role_change "remove $key from the default role $default_name (every account holds it; no app reads it)"; then
        kcadm delete "roles-by-id/$default_id/composites" -r "$TARGET_REALM" -b "[{\"id\":\"$id\"}]" >/dev/null
      fi
    else
      warn "$key is in the default role $default_name: every account holds it, and it is not one of Keycloak's own (${DEFAULT_ROLE_EXPECTED[*]} or an account console role); not taken away here (the one-time permission reset takes it)"
    fi
  done <<<"$composites"
  # The roles the default role reaches through its composite roles: every account holds them as well. A
  # DEFAULT_ROLE_REMOVALS role there is taken away from the composite that holds it; the rest is left
  # (Keycloak's own nesting such as account/manage-account -> manage-account-links). Three levels, each
  # composite read once. kcadm's CSV keeps the representation's field order (id, name, composite,
  # clientRole, containerId), so "composite" is read on its own, next to the id.
  queue=$(service_role_read "The composite roles in $default_name" "roles-by-id/$default_id/composites" --fields id,composite) || return 1
  queue=$(sed -n 's/^\([^,]*\),true$/\1/p' <<<"$queue")
  while [[ -n $queue ]] && ((depth < 3)); do
    depth=$((depth + 1))
    next=''
    for parent in $queue; do
      [[ -z ${seen_parent[$parent]:-} ]] || continue
      seen_parent[$parent]=1
      parent_key=${key_of[$parent]:-?}
      nested=$(service_role_read "The composites of $parent_key" "roles-by-id/$parent/composites" \
        --fields id,name,clientRole,containerId) || return 1
      composite=$(service_role_read "The composites of $parent_key" "roles-by-id/$parent/composites" --fields id,composite) || return 1
      next="$next $(sed -n 's/^\([^,]*\),true$/\1/p' <<<"$composite" | paste -sd' ' -)"
      while IFS= read -r line; do
        [[ -n $line ]] || continue
        id=${line%%,*}
        rest=${line#*,}
        container=${rest##*,}
        rest=${rest%,*}
        client_role=${rest##*,}
        name=${rest%,*}
        if [[ $client_role == true ]]; then
          owner=${client_of[$container]:-?}
        else
          owner=realm
        fi
        key="$owner/$name"
        [[ -n ${key_of[$id]:-} ]] || key_of[$id]=$key
        removal=false
        for wanted in "${DEFAULT_ROLE_REMOVALS[@]}"; do
          [[ $wanted != "$key" ]] || removal=true
        done
        [[ $removal == true ]] || continue
        log "KOD|$default_name>$parent_key|$owner|$name|hayır|var"
        removed_from[$parent_key]=1
        if default_role_change "remove $key from the composite role $parent_key, which is in the default role $default_name (every account holds it through $parent_key; no app reads it; $parent_key itself stays)"; then
          kcadm delete "roles-by-id/$parent/composites" -r "$TARGET_REALM" -b "[{\"id\":\"$id\"}]" >/dev/null
        fi
      done <<<"$nested"
    done
    queue=$next
  done
  for wanted in "${DEFAULT_ROLE_EXPECTED[@]}"; do
    [[ $found == *" $wanted "* ]] && continue
    log "KOD|$default_name|${wanted%%/*}|${wanted#*/}|evet|yok"
    log "NOTE: $wanted, one of Keycloak's own default roles, is not in $default_name; not added"
  done

  # The identity providers' token settings. Booleans Keycloak leaves out are false.
  idps=$(service_role_read 'The identity providers' identity-provider/instances \
    --fields alias,storeToken,addReadTokenRoleOnCreate) || return 1
  while IFS=, read -r alias store readable; do
    [[ -n $alias ]] || continue
    store=${store:-false}
    readable=${readable:-false}
    log "KOD|idp:$alias|-|storeToken|false|$store"
    log "KOD|idp:$alias|-|addReadTokenRoleOnCreate|false|$readable"
    if [[ $readable == true ]]; then
      if default_role_change "turn off Stored tokens readable of identity provider $alias (addReadTokenRoleOnCreate: Keycloak would give broker/read-token to every account its first login opens)"; then
        kcadm update "identity-provider/instances/$alias" -r "$TARGET_REALM" -s addReadTokenRoleOnCreate=false >/dev/null
      fi
    fi
    if [[ $store == true ]]; then
      warn "identity provider $alias stores the tokens of its logins (Store tokens on): turn it off once a sandbox test shows that the department still arrives; not changed here"
    fi
  done <<<"$idps"

  # Other holders of broker/read-token: counts and group paths only.
  if ! broker_uuid=$(optional_lookup client_id_by_client_id broker); then
    return 2
  fi
  if [[ -n $broker_uuid ]]; then
    holders=$(service_role_read 'The holders of broker/read-token' "clients/$broker_uuid/roles/read-token/users" \
      --fields username -q first=0 -q max=100000) || return 1
    people=$(grep -vc '^service-account-' <<<"$holders" || true)
    [[ -z $holders ]] && people=0
    [[ $people == 0 ]] \
      || log "NOTE: broker/read-token is held directly by $people person(s) (given at a first login while Stored tokens readable was on); not taken away here: the one-time permission reset does"
    groups=$(service_role_read 'The groups holding broker/read-token' "clients/$broker_uuid/roles/read-token/groups" \
      --fields path -q first=0 -q max=100000) || return 1
    [[ -z $groups ]] \
      || warn "broker/read-token is held by the group(s) $(paste -sd, - <<<"$groups" | sed 's/,/, /g') (every member holds it); not taken away here"
    id=$(service_role_read 'The roles of broker' "clients/$broker_uuid/roles" --fields id,name) || return 1
    id=$(id_from_csv read-token "$id" || true)
    if [[ -n $id ]]; then
      service_role_composite_parents || return 1
      # The composites this step takes it away from (above) are not reported again.
      parents=''
      IFS=, read -r -a parent_list <<<"${SERVICE_ROLE_PARENTS[$id]:-}"
      for parent in ${parent_list[@]+"${parent_list[@]}"}; do
        [[ -z $parent || -n ${removed_from[$parent]:-} ]] || parents="$parents,$parent"
      done
      [[ -z $parents ]] \
        || warn "broker/read-token is in the composite role(s) ${parents#,} (every holder holds it; the Java era's realm roles leave in rol-temizligi F3); not taken away here"
    fi
  fi
  if [[ $RECONCILE_CHECK == true ]]; then
    log "check: $DEFAULT_ROLE_CHANGES change(s) pending; nothing was written"
  else
    log "applied $DEFAULT_ROLE_CHANGES change(s)"
  fi
}

reconcile_skynotify_privileged_roles() {
  reconcile_privileged_app_roles "$SKYNOTIFY_CLIENT_ID" skynotify "SkyNotify's" SKYNOTIFY_PRIVILEGED_ROLE_DEFINITIONS '§25' \
    SKYNOTIFY_PRIVILEGED_SEED_ADDITIONS
}

reconcile_forms_privileged_roles() {
  reconcile_privileged_app_roles "$FORMS_CLIENT_ID" forms "Forms'" FORMS_PRIVILEGED_ROLE_DEFINITIONS '§28'
}

reconcile_skycloud_privileged_roles() {
  reconcile_privileged_app_roles "$SKYCLOUD_CLIENT_ID" skycloud "SkyCloud's" SKYCLOUD_PRIVILEGED_ROLE_DEFINITIONS '§33.6'
}

reconcile_admin_panel_privileged_roles() {
  reconcile_privileged_app_roles "$ADMIN_PANEL_CLIENT_ID" "$ADMIN_PANEL_CLIENT_ID" "the admin panel's" \
    ADMIN_PANEL_PRIVILEGED_ROLE_DEFINITIONS '§33.7'
}

# place-service: Place's service account, for core's contact consents (consent:record above) and for its
# login mail through SkyNotify (skynotify:access and skynotify:mails:send above).
# A confidential client with the client-credentials grant only: no browser login, no
# implicit flow, no password grant, no redirect URI, no web origin, no device grant, no CIBA, no token
# exchange, and fullScopeAllowed=false, so its token carries only the roles the service-roles step maps
# into its role scope (core/consent:record and the two SkyNotify roles; aud core and aud skynotify come with
# them through the default scope roles).
# Place's login client place stays as config/create-place-client.sh keeps it (no service account):
# core reads the product from azp, and a person never signs in through place-service. Made by the
# reconciler identity (manage-clients) in every realm it runs in (sandbox and production); every run
# puts the fields below back. Keycloak generates the client secret when it creates the client; it is
# never read or printed here. Moving it to Place (OpenBao, a Dokploy reference) is an operator's step
# (runbook §20.2). The role itself is granted by the operator's service-roles step.
PLACE_SERVICE_CLIENT_ID=place-service
PLACE_SERVICE_CLIENT_NAME='Place service account'
PLACE_SERVICE_CLIENT_DESCRIPTION="Place backend's service account (client credentials only) for core's contact consents (consent:record) and its login mail through SkyNotify (skynotify:access, skynotify:mails:send). Made by config/reconcile-account-center.sh; never a login client."

reconcile_place_service_client() {
  reconcile_service_only_client "$PLACE_SERVICE_CLIENT_ID" "$PLACE_SERVICE_CLIENT_NAME" "$PLACE_SERVICE_CLIENT_DESCRIPTION"
}

# reconcile_service_only_client CLIENT_ID NAME DESCRIPTION: a confidential client with the
# client-credentials grant only (place-service, skymail-service, skymail-exchange-worker): made when
# missing, its fields put back on every run; the secret Keycloak generates is never read here.
reconcile_service_only_client() {
  local client_id=$1 client_name=$2 client_description=$3
  local desired_file="$WORK_DIR/client-$1.json" client_uuid
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    # The flags that matter are set when it is made, so that no moment has a login client.
    client_uuid=$(kcadm create clients -r "$TARGET_REALM" -i \
      -s "clientId=$client_id" \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=false \
      -s bearerOnly=false \
      -s serviceAccountsEnabled=true \
      -s standardFlowEnabled=false \
      -s implicitFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s fullScopeAllowed=false)
    log "client $client_id: created"
  fi
  cat >"$desired_file" <<EOF
{
  "clientId": "$client_id",
  "name": "$client_name",
  "description": "$client_description",
  "enabled": true,
  "protocol": "openid-connect",
  "clientAuthenticatorType": "client-secret",
  "publicClient": false,
  "bearerOnly": false,
  "standardFlowEnabled": false,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": true,
  "authorizationServicesEnabled": false,
  "consentRequired": false,
  "frontchannelLogout": false,
  "fullScopeAllowed": false,
  "redirectUris": [],
  "webOrigins": [],
  "attributes": {
    "oauth2.device.authorization.grant.enabled": "false",
    "oidc.ciba.grant.enabled": "false",
    "standard.token.exchange.enabled": "false"
  }
}
EOF
  apply_fields_if_changed "client $client_id" "$desired_file" \
    "clients/$client_uuid" -r "$TARGET_REALM"
}

# core-news-publisher: core's News publisher (core alone publishes News to inscribed: https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md). People
# write and approve News in core; on approval (or at its scheduled time, or on archive and restore)
# core writes the published version to inscribed's news collection with this client's
# client-credentials token, and inscribed's write rule for news lets only azp = this client write
# A client of its own, apart from core's general service account (client core):
# its secret writes News and nothing else, and core's Keycloak and SkyNotify rights stay off it.
# The contract (inscribed 2.1.0: Auth:Audience skycms, Auth:RolesClaim roles, content:write in roles
# for ContentWrite, Auth:TenantClaim azp):
#   - confidential, client credentials only: no browser login, no implicit flow, no password grant,
#     no redirect URI, no web origin, no device grant, no CIBA, no token exchange;
#   - fullScopeAllowed=false: its token carries only its own roles (content:read, content:write,
#     NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS; created here when missing, granted to its service
#     account by the operator's service-roles step);
#   - one protocol mapper, inscribed-roles: its own roles as the flat multivalued claim roles, in the
#     access token and introspection only (config/news-publisher-roles-mappers.json; the same mapper
#     skyapp and the sites carry, config/inscribed-cms-roles.sh);
#   - default client scopes exactly basic (sub, which inscribed records as UpdatedBy) and
#     skycms-audience (aud skycms), plus service_account, which Keycloak attaches to every client
#     with a service account and again on every update of it (tolerated; core-erasure requires it); no
#     optional client scope. No roles scope, so no resource_access and no realm_access.
# skycms-audience is the shared realm scope of the site clients (reconcile_login_clients and
# site-clients.sh make it); it is not made here: in a realm without it the client is left without
# aud skycms and the run warns. A missing basic is a warning too. Made by the reconciler identity
# (manage-clients) in every realm it runs in; every run puts the fields, the mapper and the scopes
# back. Keycloak generates the client secret when it creates the client; it is never read or printed
# here. Moving it to core (OpenBao, a Dokploy reference: NEWS_PUBLISHER_CLIENT_ID and
# NEWS_PUBLISHER_CLIENT_SECRET) and the rotator's entry are an operator's step (runbook §20.3).
NEWS_PUBLISHER_CLIENT_NAME='core haber yayıncısı'
NEWS_PUBLISHER_CLIENT_DESCRIPTION="core'un haber yayıncısı: onaylanan haberi inscribed news koleksiyonuna yazar (yalnız client credentials; ADR 0099). config/reconcile-account-center.sh yapar; kişi girişi yok."
NEWS_PUBLISHER_DEFAULT_SCOPES=(basic "$SKYCMS_SCOPE_NAME")
NEWS_PUBLISHER_TOLERATED_SCOPE=service_account
NEWS_PUBLISHER_ROLES_MAPPER=inscribed-roles

reconcile_news_publisher_client() {
  local client_id=$NEWS_PUBLISHER_CLIENT_ID
  local desired_file="$WORK_DIR/client-$client_id.json" mappers_file="$CONFIG_DIR/news-publisher-roles-mappers.json"
  local client_uuid definition name description role_id created='' live_file plan action
  local mapper_id mapper_name body changed='' id scope_name scope_id wanted wanted_id scopes mappers lacks
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    # The flags that matter are set when it is made, so that no moment has a login client.
    client_uuid=$(kcadm create clients -r "$TARGET_REALM" -i \
      -s "clientId=$client_id" \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=false \
      -s bearerOnly=false \
      -s serviceAccountsEnabled=true \
      -s standardFlowEnabled=false \
      -s implicitFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s fullScopeAllowed=false)
    log "client $client_id: created"
  fi
  cat >"$desired_file" <<JSON
{
  "clientId": "$client_id",
  "name": "$NEWS_PUBLISHER_CLIENT_NAME",
  "description": "$NEWS_PUBLISHER_CLIENT_DESCRIPTION",
  "enabled": true,
  "protocol": "openid-connect",
  "clientAuthenticatorType": "client-secret",
  "publicClient": false,
  "bearerOnly": false,
  "standardFlowEnabled": false,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": true,
  "authorizationServicesEnabled": false,
  "consentRequired": false,
  "frontchannelLogout": false,
  "fullScopeAllowed": false,
  "redirectUris": [],
  "webOrigins": [],
  "attributes": {
    "oauth2.device.authorization.grant.enabled": "false",
    "oidc.ciba.grant.enabled": "false",
    "standard.token.exchange.enabled": "false"
  }
}
JSON
  apply_fields_if_changed "client $client_id" "$desired_file" "clients/$client_uuid" -r "$TARGET_REALM"

  # Its own roles (the service-roles step grants them to its service account).
  for definition in "${NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS[@]}"; do
    IFS='|' read -r name _ _ description <<<"$definition"
    if ! role_id=$(optional_lookup client_role_id_by_name "$client_uuid" "$name"); then
      return 2
    fi
    if [[ -z $role_id ]]; then
      kcadm_quiet create "clients/$client_uuid/roles" -r "$TARGET_REALM" \
        -s "name=$name" -s "description=$description"
      created="$created, $name"
    fi
  done
  if [[ -z $created ]]; then
    log "client roles of $client_id (${#NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS[@]}): unchanged"
  else
    log "client roles of $client_id (${#NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS[@]}): created (${created#, })"
  fi

  # Exactly one protocol mapper on the client: inscribed-roles. Another one is deleted (it could put
  # another claim, or a second roles claim, into the token inscribed reads).
  live_file=$(mktemp "$WORK_DIR/mappers.XXXXXX")
  kcadm_json "clients/$client_uuid/protocol-mappers/models" -r "$TARGET_REALM" >"$live_file"
  mappers=$(kcadm get "clients/$client_uuid/protocol-mappers/models" -r "$TARGET_REALM" \
    --fields id,name --format csv --noquotes | tr -d '\r')
  while IFS=, read -r id mapper_name; do
    [[ -n $id && $mapper_name != "$NEWS_PUBLISHER_ROLES_MAPPER" ]] || continue
    kcadm delete "clients/$client_uuid/protocol-mappers/models/$id" -r "$TARGET_REALM" >/dev/null
    changed="$changed -$mapper_name"
  done <<<"$mappers"
  plan=$(json_tool mapper-diff "$mappers_file" <"$live_file")
  while IFS=$'\t' read -r action mapper_id mapper_name body; do
    [[ -n $action ]] || continue
    case $action in
      create)
        kcadm_quiet create "clients/$client_uuid/protocol-mappers/models" -r "$TARGET_REALM" -b "$body"
        changed="$changed +$mapper_name"
        ;;
      update)
        kcadm_quiet update "clients/$client_uuid/protocol-mappers/models/$mapper_id" -r "$TARGET_REALM" -n -b "$body"
        changed="$changed ~$mapper_name"
        ;;
      *)
        printf 'Unexpected mapper plan entry: %s\n' "$action" >&2
        return 1
        ;;
    esac
  done <<<"$plan"
  if [[ -z $changed ]]; then
    log "protocol mappers of client $client_id: unchanged ($NEWS_PUBLISHER_ROLES_MAPPER)"
  else
    log "protocol mappers of client $client_id: updated (${changed# })"
  fi

  # Default client scopes exactly NEWS_PUBLISHER_DEFAULT_SCOPES (and the tolerated service_account),
  # no optional client scope.
  changed=''
  scopes=$(kcadm get "clients/$client_uuid/default-client-scopes" -r "$TARGET_REALM" \
    --fields id,name --format csv --noquotes | tr -d '\r')
  while IFS=, read -r scope_id scope_name; do
    [[ -n $scope_id ]] || continue
    [[ $scope_name != "$NEWS_PUBLISHER_TOLERATED_SCOPE" ]] || continue
    for wanted in "${NEWS_PUBLISHER_DEFAULT_SCOPES[@]}"; do
      [[ $scope_name != "$wanted" ]] || continue 2
    done
    kcadm delete "clients/$client_uuid/default-client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
    changed="$changed -$scope_name"
  done <<<"$scopes"
  for wanted in "${NEWS_PUBLISHER_DEFAULT_SCOPES[@]}"; do
    if grep -Eq ",$wanted\$" <<<"$scopes"; then
      continue
    fi
    if ! wanted_id=$(optional_lookup client_scope_id_by_name "$wanted"); then
      return 2
    fi
    if [[ -z $wanted_id ]]; then
      lacks='aud skycms'
      [[ $wanted != basic ]] || lacks=sub
      warn "client scope $wanted does not exist in realm $TARGET_REALM; client $client_id is left without it (its token lacks $lacks)"
      continue
    fi
    kcadm update "clients/$client_uuid/default-client-scopes/$wanted_id" -r "$TARGET_REALM" -n -b '{}' >/dev/null
    changed="$changed +$wanted"
  done
  scopes=$(kcadm get "clients/$client_uuid/optional-client-scopes" -r "$TARGET_REALM" \
    --fields id,name --format csv --noquotes | tr -d '\r')
  while IFS=, read -r scope_id scope_name; do
    [[ -n $scope_id ]] || continue
    kcadm delete "clients/$client_uuid/optional-client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
    changed="$changed -optional:$scope_name"
  done <<<"$scopes"
  if [[ -z $changed ]]; then
    log "client scopes of $client_id: unchanged (default ${NEWS_PUBLISHER_DEFAULT_SCOPES[*]}; no optional scope)"
  else
    log "client scopes of $client_id: updated (${changed# })"
  fi
}

# SkyMail (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md; runbook §37). The name skymail was SkyNotify's until its rename
# (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md, config/skynotify-rename.sh): a realm that still holds one of SkyNotify's old clients
# (SKYMAIL_OLD_CLIENT_IDS) or a client skymail with a role that is not SkyMail's (SKYMAIL_ROLE_NAMES) has
# not been renamed, and SkyMail's steps leave everything there alone (a WARNING, once a run) rather
# than turn SkyNotify's old login client into SkyMail's. skymail_name_free: 0 free, 1 taken (warned),
# 2 a read failed.
SKYMAIL_OLD_CLIENT_IDS=(skymail-backend skymail-seed)
# Every role made on skymail belongs here, or the next run takes the realm for an unrenamed one: the four
# Privileged roles, skymail:exchange (SKYMAIL_API_SERVICE_ROLE_DEFINITIONS) and SkyMail's erase role
# skymail:account:erase (core-erasure's; made by create-erasure-client.sh).
SKYMAIL_ROLE_NAMES=(skymail:use skymail:manage skymail:read skymail:addresses skymail:exchange skymail:account:erase)
SKYMAIL_NAME_STATE=''
skymail_name_free() {
  local old uuid roles role taken=''
  if [[ -n $SKYMAIL_NAME_STATE ]]; then
    [[ $SKYMAIL_NAME_STATE == free ]]
    return
  fi
  for old in "${SKYMAIL_OLD_CLIENT_IDS[@]}"; do
    if ! uuid=$(optional_lookup client_id_by_client_id "$old"); then
      return 2
    fi
    if [[ -n $uuid ]]; then
      taken="$taken, client $old"
    fi
  done
  if ! uuid=$(optional_lookup client_id_by_client_id "$SKYMAIL_CLIENT_ID"); then
    return 2
  fi
  if [[ -n $uuid ]]; then
    if ! roles=$(kcadm get "clients/$uuid/roles" -r "$TARGET_REALM" --fields name --format csv --noquotes); then
      printf 'Failed to read the roles of client %s\n' "$SKYMAIL_CLIENT_ID" >&2
      return 2
    fi
    while IFS= read -r role; do
      role=${role%$'\r'}
      [[ -n $role ]] || continue
      if [[ " ${SKYMAIL_ROLE_NAMES[*]} " != *" $role "* ]]; then
        taken="$taken, role $role of $SKYMAIL_CLIENT_ID"
      fi
    done <<<"$roles"
  fi
  if [[ -n $taken ]]; then
    SKYMAIL_NAME_STATE=taken
    warn "SkyNotify's old names are still in realm $TARGET_REALM (${taken#, }): SkyMail's clients $SKYMAIL_CLIENT_ID, $SKYMAIL_SERVICE_CLIENT_ID and $SKYMAIL_EXCHANGE_WORKER_CLIENT_ID and its roles were not touched; rename SkyNotify first (its rename script, runbook §36)"
    return 1
  fi
  SKYMAIL_NAME_STATE=free
  log "SkyNotify's old client names in realm $TARGET_REALM: none (verified)"
}

# skymail: SkyMail's login client, a confidential BFF (skymail-frontend: Auth.js, PKCE, the
# __Host- session cookie; the tokens stay on its server) and skymail-backend's API audience. The
# contract:
#   - confidential (client secret), the authorization code flow alone with PKCE S256 required: no
#     implicit flow, no password grant, no service account, no device grant, no CIBA, no token
#     exchange, no front-channel logout (Auth.js has none), no consent screen;
#   - fullScopeAllowed=false and no role scope mapping: the token carries SkyMail's own roles alone
#     (a client's own roles always pass Keycloak's scope filter), in resource_access.skymail, which
#     skymail-backend reads; no realm_access, no other client's roles;
#   - aud skymail for everyone from its own default scope skymail-api-audience (one Audience mapper,
#     access token and introspection only; config/skymail-api-audience-mappers.json): skymail-backend
#     refuses any token whose aud does not name skymail;
#   - aud core for everyone from its default scope skymail-core-audience (the same shape;
#     config/skymail-core-audience-mappers.json): the BFF calls core's GET /v1/users/me/shell with the
#     person's token; skymail-backend checks that aud names skymail, not that it names skymail alone;
#   - no groups claim (skymail-backend reads none; YK's members come from core): every scope writing
#     it is detached from skymail alone and a mapper of skymail writing it is deleted;
#   - the default scopes SKYMAIL_LOGIN_SCOPES kept: basic (sub), roles (resource_access) and profile
#     (the name, which skymail-backend reads from the access token it verifies locally against the
#     realm's keys; it asks no userinfo);
#   - the addresses of SKYMAIL_UI_ORIGINS (reconcile_ui_client_addresses).
# Made by the reconciler identity (manage-clients) in every realm it runs in, and by the operator's
# skymail step (the sandbox realm has no reconciler identity); every run puts the contract back.
# Keycloak generates the client secret when it creates the client; it is never read or printed here.
# Moving it to skymail-frontend (OpenBao, a Dokploy reference: KEYCLOAK_CLIENT_SECRET) is an
# operator's step (runbook §37).
SKYMAIL_CLIENT_NAME=SkyMail
SKYMAIL_CLIENT_DESCRIPTION="SkyMail: YK'nın kulüp adresleri ve ortak info@ kutusu (ADR 0100). Gizli BFF istemcisi ve skymail-backend'in audience'ı; config/reconcile-account-center.sh yapar."
SKYMAIL_LOGIN_SCOPES=(basic roles profile)

reconcile_skymail_client() {
  local client_id=$SKYMAIL_CLIENT_ID status=0
  local desired_file="$WORK_DIR/client-$SKYMAIL_CLIENT_ID.json" client_uuid
  skymail_name_free || status=$?
  [[ $status != 2 ]] || return 2
  [[ $status == 0 ]] || return 0
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    # The flags that matter are set when it is made: no moment with a public client or a full scope.
    client_uuid=$(kcadm create clients -r "$TARGET_REALM" -i \
      -s "clientId=$client_id" \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=false \
      -s bearerOnly=false \
      -s standardFlowEnabled=true \
      -s implicitFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s serviceAccountsEnabled=false \
      -s fullScopeAllowed=false)
    log "client $client_id: created"
  fi
  cat >"$desired_file" <<JSON
{
  "clientId": "$client_id",
  "name": "$SKYMAIL_CLIENT_NAME",
  "description": "$SKYMAIL_CLIENT_DESCRIPTION",
  "enabled": true,
  "protocol": "openid-connect",
  "clientAuthenticatorType": "client-secret",
  "publicClient": false,
  "bearerOnly": false,
  "standardFlowEnabled": true,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": false,
  "authorizationServicesEnabled": false,
  "consentRequired": false,
  "frontchannelLogout": false,
  "fullScopeAllowed": false,
  "attributes": {
    "pkce.code.challenge.method": "S256",
    "oauth2.device.authorization.grant.enabled": "false",
    "oidc.ciba.grant.enabled": "false",
    "standard.token.exchange.enabled": "false"
  }
}
JSON
  apply_fields_if_changed "client $client_id" "$desired_file" "clients/$client_uuid" -r "$TARGET_REALM"
  narrow_login_client "$client_id" "$client_uuid" drop-groups \
    "$SKYMAIL_SCOPE_NAME=$CONFIG_DIR/skymail-api-audience-mappers.json" \
    "$SKYMAIL_CORE_SCOPE_NAME=$CONFIG_DIR/skymail-core-audience-mappers.json"
  ensure_login_client_default_scopes "$client_id" "$client_uuid" "${SKYMAIL_LOGIN_SCOPES[@]}"
  reconcile_ui_client_addresses "$client_id" "$client_uuid" SKYMAIL_UI_ORIGINS
}

# ensure_login_client_default_scopes CLIENT UUID SCOPE...: each of the realm's scopes SCOPE among the
# client's default scopes (an optional link of it is dropped first: Keycloak keeps one link per client
# and scope). Other scopes are not touched. A scope the realm lacks is a WARNING.
ensure_login_client_default_scopes() {
  local client_id=$1 client_uuid=$2
  shift 2
  local scope scope_id defaults optionals changed=''
  defaults=$(kcadm get "clients/$client_uuid/default-client-scopes" -r "$TARGET_REALM" \
    --fields id,name --format csv --noquotes | tr -d '\r')
  optionals=$(kcadm get "clients/$client_uuid/optional-client-scopes" -r "$TARGET_REALM" \
    --fields id,name --format csv --noquotes | tr -d '\r')
  for scope in "$@"; do
    if grep -Eq ",$scope\$" <<<"$defaults"; then
      continue
    fi
    if ! scope_id=$(optional_lookup client_scope_id_by_name "$scope"); then
      return 2
    fi
    if [[ -z $scope_id ]]; then
      warn "client scope $scope does not exist in realm $TARGET_REALM; client $client_id is left without it"
      continue
    fi
    if grep -Eq "^$scope_id," <<<"$optionals"; then
      kcadm delete "clients/$client_uuid/optional-client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
      changed="$changed -optional:$scope"
    fi
    kcadm update "clients/$client_uuid/default-client-scopes/$scope_id" -r "$TARGET_REALM" -n -b '{}' >/dev/null
    changed="$changed +$scope"
  done
  if [[ -z $changed ]]; then
    log "default client scopes of $client_id ($*): unchanged"
  else
    log "default client scopes of $client_id ($*): updated (${changed# })"
  fi
}

reconcile_skymail_privileged_roles() {
  local status=0
  skymail_name_free || status=$?
  [[ $status != 2 ]] || return 2
  [[ $status == 0 ]] || return 0
  reconcile_privileged_app_roles "$SKYMAIL_CLIENT_ID" skymail "SkyMail's" SKYMAIL_PRIVILEGED_ROLE_DEFINITIONS '§37'
}

# skymail-service: SkyMail's service account (client credentials only), the place-service contract
# (reconcile_service_only_client): no browser login, no password grant, no redirect URI, no web
# origin, fullScopeAllowed=false, so its token carries only the roles mapped into its role scope by
# the service-roles step: skynotify:notifications:send and skynotify:access, the gate of SkyNotify's
# /v1 (SKYNOTIFY_SERVICE_ROLE_DEFINITIONS; aud skynotify through the default scope roles) and core's
# members:read (CORE_SERVICE_ROLE_DEFINITIONS: who is a Member, in YK and
# enabled; aud core the same way), and its own club-email:write (SKYMAIL_SERVICE_ROLE_DEFINITIONS,
# the sky-club-email provider; a client's own roles need no role scope mapping).
# It never signs a person in: skymail-backend checks people's tokens of the login client skymail. Made
# by the reconciler identity and by the operator's skymail step; its secret is moved to skymail-backend
# by an operator.
SKYMAIL_SERVICE_CLIENT_NAME='SkyMail servis hesabı'
SKYMAIL_SERVICE_CLIENT_DESCRIPTION="skymail-backend'in servis hesabı (yalnız client credentials): SkyNotify'a yeni posta bildirimi (ADR 0100). config/reconcile-account-center.sh yapar; kişi girişi yok."

reconcile_skymail_service_client() {
  local status=0
  skymail_name_free || status=$?
  [[ $status != 2 ]] || return 2
  [[ $status == 0 ]] || return 0
  reconcile_service_only_client "$SKYMAIL_SERVICE_CLIENT_ID" "$SKYMAIL_SERVICE_CLIENT_NAME" \
    "$SKYMAIL_SERVICE_CLIENT_DESCRIPTION"
}

# skymail-exchange-worker: SkyMail's Exchange worker (skymail-backend's second image;
# https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md), the skymail-service contract (reconcile_service_only_client): confidential, client
# credentials only (no browser login, no implicit flow, no password grant, no device grant), no
# redirect URI, no web origin, fullScopeAllowed=false, no realm-management role. Its token carries only
# skymail's skymail:exchange (SKYMAIL_API_SERVICE_ROLE_DEFINITIONS), mapped into its role scope by the
# service-roles step, with aud skymail from the default scope roles (audience resolve): azp =
# client_id = skymail-exchange-worker, resource_access exactly {"skymail":{"roles":["skymail:exchange"]}}.
# A client of its own, apart from skymail-service: the worker holds the Exchange credentials, and its
# secret reads Exchange commands and nothing else. Made by the reconciler identity and by the operator's
# skymail step; Keycloak generates its secret, never read or printed here; moving it to the worker
# (OpenBao, a Dokploy reference) is an operator's step (runbook §37).
SKYMAIL_EXCHANGE_WORKER_CLIENT_NAME='SkyMail Exchange işçisi'
SKYMAIL_EXCHANGE_WORKER_CLIENT_DESCRIPTION="SkyMail'in Exchange işçisi (yalnız client credentials): canlı Exchange komutunun kaydını SkyMail'in /v1 ucundan okur (skymail:exchange; ADR 0104). config/reconcile-account-center.sh yapar; kişi girişi yok."

reconcile_skymail_exchange_worker_client() {
  local status=0
  skymail_name_free || status=$?
  [[ $status != 2 ]] || return 2
  [[ $status == 0 ]] || return 0
  reconcile_service_only_client "$SKYMAIL_EXCHANGE_WORKER_CLIENT_ID" "$SKYMAIL_EXCHANGE_WORKER_CLIENT_NAME" \
    "$SKYMAIL_EXCHANGE_WORKER_CLIENT_DESCRIPTION"
}

# reconcile_skymail_api_service_roles: skymail's own roles of service accounts
# (SKYMAIL_API_SERVICE_ROLE_DEFINITIONS) through the service-roles body; nothing while SkyNotify's old
# names are in the realm (the client skymail may still be SkyNotify's old login client).
reconcile_skymail_api_service_roles() {
  local status=0
  skymail_name_free || status=$?
  [[ $status != 2 ]] || return 2
  [[ $status == 0 ]] || return 0
  reconcile_service_roles "$SKYMAIL_CLIENT_ID" SKYMAIL_API_SERVICE_ROLE_DEFINITIONS create
}

# The keycloak-mailer service-account client (Keycloak's system mail is sent through SkyNotify:
# https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0045-keycloak-system-mail-is-templated-and-sent-by-skymail.md) is provisioned by the operator with
# create-mailer-client.sh because assigning its SkyNotify roles needs user permissions the
# reconciler identity deliberately lacks. Here the client is verified only: a missing client
# or roles the reconciler cannot read produce a warning with the command to run, wrong flags
# or a missing roles scope fail the run (the fix is the same command).
verify_mailer_client() {
  local mailer_uuid live_flags skynotify_uuid service_user_id assigned expected scope_roles
  if ! mailer_uuid=$(optional_lookup client_id_by_client_id "$MAILER_CLIENT_ID"); then
    return 2
  fi
  if [[ -z $mailer_uuid ]]; then
    warn "client $MAILER_CLIENT_ID does not exist; run: $MAILER_CREATE_COMMAND"
    return 0
  fi
  live_flags=$(mailer_client_flags "$mailer_uuid")
  if [[ $live_flags != "$MAILER_FLAG_VALUES" ]]; then
    printf 'Client %s drifted (%s: %s, expected %s); run: %s\n' \
      "$MAILER_CLIENT_ID" "$MAILER_FLAG_FIELDS" "$live_flags" "$MAILER_FLAG_VALUES" \
      "$MAILER_CREATE_COMMAND" >&2
    return 1
  fi
  if [[ -z $(mailer_roles_scope_attached "$mailer_uuid") ]]; then
    printf 'Client %s lacks the roles default scope; run: %s\n' \
      "$MAILER_CLIENT_ID" "$MAILER_CREATE_COMMAND" >&2
    return 1
  fi
  log "client $MAILER_CLIENT_ID: verified (confidential service account, $MAILER_FLAG_FIELDS=$MAILER_FLAG_VALUES, roles scope attached)"
  skynotify_uuid=$(optional_lookup client_id_by_client_id "$SKYNOTIFY_CLIENT_ID")
  if [[ -z $skynotify_uuid ]]; then
    warn "client $SKYNOTIFY_CLIENT_ID does not exist; $MAILER_CLIENT_ID cannot hold SkyNotify roles yet; run after SkyNotify exists: $MAILER_CREATE_COMMAND"
    return 0
  fi
  expected=$(mailer_expected_roles)
  scope_roles=$(mailer_scope_mapping_roles "$mailer_uuid" "$skynotify_uuid")
  if [[ $scope_roles != "$expected" ]]; then
    warn "scope mappings of $MAILER_CLIENT_ID are '${scope_roles:-none}' instead of '$expected'; run: $MAILER_CREATE_COMMAND"
  fi
  service_user_id=$(kcadm get "clients/$mailer_uuid/service-account-user" \
    -r "$TARGET_REALM" \
    --fields id \
    --format csv \
    --noquotes)
  if [[ -z $service_user_id || $service_user_id == *,* ]]; then
    warn "the $MAILER_CLIENT_ID service-account user could not be resolved; run: $MAILER_CREATE_COMMAND"
    return 0
  fi
  if ! assigned=$(mailer_service_account_roles "$service_user_id" "$skynotify_uuid" 2>/dev/null); then
    warn "service-account roles of $MAILER_CLIENT_ID are not readable with the reconciler identity (no user permissions); expected '$expected', verify with an administrator: $MAILER_CREATE_COMMAND"
    return 0
  fi
  if [[ $assigned == "$expected" ]]; then
    log "service-account roles of $MAILER_CLIENT_ID: verified ($expected)"
  else
    warn "service-account roles of $MAILER_CLIENT_ID are '${assigned:-none}' instead of '$expected'; run: $MAILER_CREATE_COMMAND"
  fi
}

# The core-erasure service-account client (core orchestrates account erasure across services:
# https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md) is provisioned by the
# operator with create-erasure-client.sh, for the same reason as keycloak-mailer: its service
# account holds the erase roles, and assigning them needs user permissions. Here it is verified
# only, and everything that keeps one service's erase role out of another service's token is
# security state: wrong flags, a scope list other than the contract, a direct scope mapping, an
# erase scope with another mapper or another role, or a missing resource client fail the run
# (the fix is the operator command). A missing client and roles the reconciler cannot read are
# warnings.
verify_erasure_client() {
  local client_uuid live expected drift='' i scope_uuid resource_uuid service_user_id assigned
  local resource_arguments=() mismatched=''
  if ! client_uuid=$(optional_lookup erasure_client_uuid "$ERASURE_CLIENT_ID"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    warn "client $ERASURE_CLIENT_ID does not exist; run: $ERASURE_CREATE_COMMAND"
    return 0
  fi
  live=$(erasure_client_flags "$client_uuid")
  [[ $live == "$ERASURE_FLAG_VALUES" ]] \
    || drift+="; $ERASURE_FLAG_FIELDS: $live, expected $ERASURE_FLAG_VALUES"
  live=$(erasure_client_scopes "$client_uuid" default)
  expected=$(erasure_expected_default_scopes)
  [[ $live == "$expected" ]] || drift+="; default scopes: ${live:-none}, expected $expected"
  live=$(erasure_client_scopes "$client_uuid" optional)
  expected=$(erasure_expected_optional_scopes)
  [[ $live == "$expected" ]] || drift+="; optional scopes: ${live:-none}, expected $expected"
  for i in "${!ERASURE_SERVICES[@]}"; do
    if ! resource_uuid=$(optional_lookup erasure_client_uuid "${ERASURE_RESOURCE_CLIENTS[$i]}"); then
      return 2
    fi
    if [[ -z $resource_uuid ]]; then
      drift+="; resource client ${ERASURE_RESOURCE_CLIENTS[$i]} does not exist"
      continue
    fi
    resource_arguments+=("$resource_uuid" "${ERASURE_RESOURCE_CLIENTS[$i]}")
  done
  live=$(erasure_role_mappings "clients/$client_uuid/scope-mappings" "${resource_arguments[@]}")
  [[ -z $live ]] || drift+="; direct scope mappings $(paste -sd, - <<<"$live") (every token would carry them)"
  for i in "${!ERASURE_SERVICES[@]}"; do
    if ! scope_uuid=$(optional_lookup erasure_scope_uuid "${ERASURE_SCOPES[$i]}"); then
      return 2
    fi
    if [[ -z $scope_uuid ]]; then
      drift+="; scope ${ERASURE_SCOPES[$i]} does not exist"
      continue
    fi
    [[ $(erasure_scope_protocol "$scope_uuid") == openid-connect ]] \
      || drift+="; scope ${ERASURE_SCOPES[$i]} is not openid-connect"
    live=$(erasure_scope_mappers "$scope_uuid")
    [[ $live == "$(erasure_expected_mapper "$i")" ]] \
      || drift+="; mappers of ${ERASURE_SCOPES[$i]}: $(paste -sd' ' - <<<"${live:-none}"), expected $(erasure_expected_mapper "$i")"
    live=$(erasure_role_mappings "client-scopes/$scope_uuid/scope-mappings" "${resource_arguments[@]}")
    expected="${ERASURE_RESOURCE_CLIENTS[$i]}:${ERASURE_ROLES[$i]}"
    [[ $live == "$expected" ]] \
      || drift+="; roles of ${ERASURE_SCOPES[$i]}: $(paste -sd, - <<<"${live:-none}"), expected $expected"
  done
  if [[ -n $drift ]]; then
    printf 'Client %s drifted (%s); run: %s\n' "$ERASURE_CLIENT_ID" "${drift#; }" "$ERASURE_CREATE_COMMAND" >&2
    return 1
  fi
  log "client $ERASURE_CLIENT_ID: verified (confidential service account, $ERASURE_FLAG_FIELDS=$ERASURE_FLAG_VALUES, default scopes $(erasure_expected_default_scopes), optional scopes $(erasure_expected_optional_scopes), no direct scope mappings)"
  for i in "${!ERASURE_SERVICES[@]}"; do
    log "erase scope ${ERASURE_SCOPES[$i]}: verified (aud ${ERASURE_RESOURCE_CLIENTS[$i]}, role ${ERASURE_RESOURCE_CLIENTS[$i]}/${ERASURE_ROLES[$i]})"
  done
  service_user_id=$(kcadm get "clients/$client_uuid/service-account-user" \
    -r "$TARGET_REALM" \
    --fields id \
    --format csv \
    --noquotes)
  if [[ -z $service_user_id || $service_user_id == *,* ]]; then
    warn "the $ERASURE_CLIENT_ID service-account user could not be resolved; run: $ERASURE_CREATE_COMMAND"
    return 0
  fi
  for i in "${!ERASURE_SERVICES[@]}"; do
    resource_uuid=${resource_arguments[$((i * 2))]}
    if ! assigned=$(kcadm get "users/$service_user_id/role-mappings/clients/$resource_uuid" \
      -r "$TARGET_REALM" --fields name --format csv --noquotes 2>/dev/null); then
      warn "service-account roles of $ERASURE_CLIENT_ID are not readable with the reconciler identity (no user permissions); expected exactly one erase role per resource client, verify with an administrator: $ERASURE_CREATE_COMMAND (without --apply)"
      return 0
    fi
    [[ $(sed '/^$/d' <<<"$assigned" | paste -sd, -) == "${ERASURE_ROLES[$i]}" ]] \
      || mismatched+=" ${ERASURE_RESOURCE_CLIENTS[$i]}"
  done
  if [[ -z $mismatched ]]; then
    log "service-account roles of $ERASURE_CLIENT_ID: verified (one erase role per resource client)"
  else
    warn "service-account roles of $ERASURE_CLIENT_ID differ on${mismatched}; run: $ERASURE_CREATE_COMMAND"
  fi
}

# api-docs: the login client of the API reference page (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0102-the-api-reference-lives-at-the-api-root-and-each-service-serves-its-own-openapi-document.md, decision 9), the page at
# the root of api.yildizskylab.com (sandbox-api. in the sandbox realm) whose "Dene" (try it) button
# calls core and SkyNotify with the person's own token. The page is static and keeps no secret, so the
# client is public (OAuth 2.0 for browser-based apps; RFC 9700). The contract:
#   - public, the authorization code flow alone with PKCE S256 required: no implicit flow, no password
#     grant, no service account, no device grant, no CIBA, no token exchange, no front-channel logout,
#     no consent screen (a first-party page);
#   - the addresses: the page's root as the only redirect URI (exact match) and post-logout redirect
#     URI, its origin as the only web origin (not "+"), rootUrl the origin, baseUrl its root page;
#   - fullScopeAllowed=false; the role scope is every role of core and skynotify and nothing else
#     (reconcile_role_scope): the token carries the person's own roles of the two APIs, so the page
#     tries an endpoint with exactly the rights the person has elsewhere and opens none; no realm
#     role, no other client's role. An Application permission (a service account's role) is in the
#     scope too but no person holds one: those endpoints answer 403 to a person's token (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md);
#   - aud core and skynotify for everyone from its own default scope api-docs-api-audience (two
#     Audience mappers, access token and introspection only; config/api-docs-api-audience-mappers.json):
#     both APIs refuse a token whose aud does not name them, and a person without a role of one keeps
#     its aud (audience-resolve adds nothing once the full scope is off);
#   - the person's groups as full paths from its own default scope api-docs-groups: the SPI's group
#     overage mapper (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md) with core's threshold 30, access token and introspection only
#     (config/api-docs-groups-mappers.json). core reads team rights from the groups claim; past 30
#     groups the token carries the overage marker instead and core reads the groups from Keycloak, so
#     the token stays under the 4 KiB limit of https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md. Every other default or optional scope writing groups
#     (microprofile-jwt among Keycloak's) is detached from api-docs alone (remove_groups_claim);
#   - the default scopes API_DOCS_LOGIN_SCOPES kept: basic (sub), roles (resource_access), profile and
#     email (core's just-in-time account reads the name and the address);
#   - no offline_access, neither default nor optional: the page gets no offline token. The token
#     lifespans are the realm's (no client override).
# Made by the reconciler identity (manage-clients) in every realm it runs in, and by the operator's
# api-docs step (the sandbox realm has no reconciler identity); every run puts the contract back.
# Forms and inscribed are not in it: their owners decide whether the page lists them.
API_DOCS_CLIENT_ID=api-docs
API_DOCS_CLIENT_NAME='API belge sayfası'
API_DOCS_CLIENT_DESCRIPTION="API belge sayfasında deneme girişi (ADR 0102): kişi core ve SkyNotify uçlarını kendi token'ıyla dener, yeni hak doğmaz. Public, PKCE S256; config/reconcile-account-center.sh yapar."
API_DOCS_SCOPE_NAME=api-docs-api-audience
API_DOCS_GROUPS_SCOPE_NAME=api-docs-groups
API_DOCS_API_CLIENTS=("$CORE_CLIENT_ID" "$SKYNOTIFY_CLIENT_ID")
API_DOCS_LOGIN_SCOPES=(basic roles profile email)
API_DOCS_DETACHED_SCOPES=(offline_access)
if [[ $TARGET_REALM == e-skylab-sandbox ]]; then
  API_DOCS_ORIGIN=https://sandbox-api.yildizskylab.com
else
  API_DOCS_ORIGIN=https://api.yildizskylab.com
fi

reconcile_api_docs_client() {
  local client_id=$API_DOCS_CLIENT_ID client_uuid desired_file="$WORK_DIR/client-$API_DOCS_CLIENT_ID.json"
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    # Made without a redirect URI, so no login can start until the contract below is written; the
    # flags that matter are set at once: no moment with a full scope or a grant besides the code.
    client_uuid=$(kcadm create clients -r "$TARGET_REALM" -i \
      -s "clientId=$client_id" \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=true \
      -s bearerOnly=false \
      -s standardFlowEnabled=true \
      -s implicitFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s serviceAccountsEnabled=false \
      -s fullScopeAllowed=false)
    log "client $client_id: created"
  fi
  cat >"$desired_file" <<JSON
{
  "clientId": "$client_id",
  "name": "$API_DOCS_CLIENT_NAME",
  "description": "$API_DOCS_CLIENT_DESCRIPTION",
  "enabled": true,
  "protocol": "openid-connect",
  "publicClient": true,
  "bearerOnly": false,
  "standardFlowEnabled": true,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": false,
  "authorizationServicesEnabled": false,
  "consentRequired": false,
  "frontchannelLogout": false,
  "fullScopeAllowed": false,
  "rootUrl": "$API_DOCS_ORIGIN",
  "baseUrl": "$API_DOCS_ORIGIN/",
  "redirectUris": ["$API_DOCS_ORIGIN/"],
  "webOrigins": ["$API_DOCS_ORIGIN"],
  "attributes": {
    "pkce.code.challenge.method": "S256",
    "post.logout.redirect.uris": "$API_DOCS_ORIGIN/",
    "oauth2.device.authorization.grant.enabled": "false",
    "oidc.ciba.grant.enabled": "false",
    "standard.token.exchange.enabled": "false"
  }
}
JSON
  apply_fields_if_changed "client $client_id ($API_DOCS_ORIGIN/)" "$desired_file" "clients/$client_uuid" -r "$TARGET_REALM"
  ensure_default_audience_scope "$client_id" "$client_uuid" "$API_DOCS_SCOPE_NAME" \
    "$CONFIG_DIR/api-docs-api-audience-mappers.json"
  remove_groups_claim "$client_id" "$client_uuid" "$API_DOCS_GROUPS_SCOPE_NAME"
  ensure_default_audience_scope "$client_id" "$client_uuid" "$API_DOCS_GROUPS_SCOPE_NAME" \
    "$CONFIG_DIR/api-docs-groups-mappers.json"
  reconcile_role_scope "$client_id" "$client_uuid" "${API_DOCS_API_CLIENTS[@]}"
  ensure_login_client_default_scopes "$client_id" "$client_uuid" "${API_DOCS_LOGIN_SCOPES[@]}"
  detach_client_scopes "$client_id" "$client_uuid" "${API_DOCS_DETACHED_SCOPES[@]}"
}

# sandbox-skyapp: SkyApp's login client skyapp in the sandbox realm, for local development of the
# app's web build against the sandbox (flutter run on http://localhost:8080 signs in to
# e-skylab-sandbox and calls sandbox-api.). Production's skyapp is not made or changed here, and
# the step refuses every other realm before anything is read: localhost never reaches production.
# The contract, as production's skyapp is shaped (public, full scope, the realm's default and optional
# scopes, so the app may ask for offline_access) with local addresses only:
#   - public, the authorization code flow alone with PKCE S256 required: no implicit flow, no password
#     grant, no service account, no device grant, no CIBA, no token exchange, no front-channel logout,
#     no consent screen;
#   - http://localhost:8080/ as the only redirect URI (exact match; the web build returns to its root
#     with ?code=) and post-logout redirect URI, http://localhost:8080 as the only web origin (Keycloak
#     answers the token and refresh calls' CORS from it), rootUrl the origin, baseUrl its root page;
#   - the audiences production's skyapp gets from reconcile_skyapp_audience in its default scopes: core
#     and skynotify, and account-center only when the realm has that client. The sandbox has no Account
#     Center (no account-center client), and an audience must not name a client the realm lacks
#     (Keycloak 26.8 leaves it out of aud anyway): there skyapp does not get skyapp-account-center-audience,
#     and the scope, which earlier runs of this step made, is taken off skyapp and deleted once no other
#     client and no realm default uses it (retire_skyapp_account_center_scope).
# The port is fixed: the developer starts the dev server on it (flutter run -d chrome --web-port 8080).
# The sandbox realm has no reconciler identity: an operator runs the step with their own kcadm session;
# every run puts the contract back.
SANDBOX_SKYAPP_ORIGIN=http://localhost:8080
SANDBOX_SKYAPP_CLIENT_NAME='SkyApp (yerel geliştirme)'
SANDBOX_SKYAPP_CLIENT_DESCRIPTION="SkyApp'in web sürümü yerelde (http://localhost:8080) sandbox'a karşı geliştirilirken giriş. Yalnız sandbox realm'inde; production'daki skyapp ayrı. config/reconcile-account-center.sh yapar."

reconcile_sandbox_skyapp_client() {
  local client_id=$SKYAPP_CLIENT_ID client_uuid account_center_uuid desired_file="$WORK_DIR/client-sandbox-$SKYAPP_CLIENT_ID.json"
  if [[ $TARGET_REALM != e-skylab-sandbox ]]; then
    printf 'reconcile_sandbox_skyapp_client runs in e-skylab-sandbox only, not %s\n' "$TARGET_REALM" >&2
    return 2
  fi
  if ! client_uuid=$(optional_lookup client_id_by_client_id "$client_id"); then
    return 2
  fi
  if [[ -z $client_uuid ]]; then
    # Made without a redirect URI, so no login can start until the contract below is written.
    client_uuid=$(kcadm create clients -r "$TARGET_REALM" -i \
      -s "clientId=$client_id" \
      -s enabled=true \
      -s protocol=openid-connect \
      -s publicClient=true \
      -s bearerOnly=false \
      -s standardFlowEnabled=true \
      -s implicitFlowEnabled=false \
      -s directAccessGrantsEnabled=false \
      -s serviceAccountsEnabled=false)
    log "client $client_id: created"
  fi
  cat >"$desired_file" <<JSON
{
  "clientId": "$client_id",
  "name": "$SANDBOX_SKYAPP_CLIENT_NAME",
  "description": "$SANDBOX_SKYAPP_CLIENT_DESCRIPTION",
  "enabled": true,
  "protocol": "openid-connect",
  "publicClient": true,
  "bearerOnly": false,
  "standardFlowEnabled": true,
  "implicitFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": false,
  "authorizationServicesEnabled": false,
  "consentRequired": false,
  "frontchannelLogout": false,
  "fullScopeAllowed": true,
  "rootUrl": "$SANDBOX_SKYAPP_ORIGIN",
  "baseUrl": "$SANDBOX_SKYAPP_ORIGIN/",
  "redirectUris": ["$SANDBOX_SKYAPP_ORIGIN/"],
  "webOrigins": ["$SANDBOX_SKYAPP_ORIGIN"],
  "attributes": {
    "pkce.code.challenge.method": "S256",
    "post.logout.redirect.uris": "$SANDBOX_SKYAPP_ORIGIN/",
    "oauth2.device.authorization.grant.enabled": "false",
    "oidc.ciba.grant.enabled": "false",
    "standard.token.exchange.enabled": "false"
  }
}
JSON
  apply_fields_if_changed "client $client_id ($SANDBOX_SKYAPP_ORIGIN/, local development)" "$desired_file" \
    "clients/$client_uuid" -r "$TARGET_REALM"
  if ! account_center_uuid=$(optional_lookup client_id_by_client_id "$CLIENT_ID"); then
    return 2
  fi
  if [[ -n $account_center_uuid ]]; then
    reconcile_skyapp_audience "$client_uuid"
  else
    reconcile_skyapp_audience "$client_uuid" without-account-center
    retire_skyapp_account_center_scope "$client_uuid"
  fi
}

# retire_skyapp_account_center_scope UUID: skyapp-account-center-audience out of skyapp's (UUID)
# scopes, then the realm scope itself deleted when no other client has it among its default or
# optional scopes and it is no realm default scope. Keycloak deletes a scope that is still in use
# without asking (it drops the links), so the use is read first; a scope another client still uses
# is kept with a WARNING naming it. For the sandbox realm, which has no account-center client.
retire_skyapp_account_center_scope() {
  local skyapp_client_uuid=$1 scope_id clients_csv id other kind linked users=''
  detach_client_scopes "$SKYAPP_CLIENT_ID" "$skyapp_client_uuid" "$SKYAPP_SCOPE_NAME"
  if ! scope_id=$(optional_lookup client_scope_id_by_name "$SKYAPP_SCOPE_NAME"); then
    return 2
  fi
  if [[ -z $scope_id ]]; then
    log "client scope $SKYAPP_SCOPE_NAME: unchanged (absent; the realm has no $CLIENT_ID client)"
    return 0
  fi
  for kind in default optional; do
    linked=$(kcadm get "default-$kind-client-scopes" -r "$TARGET_REALM" --fields id --format csv --noquotes | tr -d '\r')
    if grep -Fxq "$scope_id" <<<"$linked"; then
      users="$users realm-default-$kind"
    fi
  done
  clients_csv=$(kcadm get clients -r "$TARGET_REALM" --fields id,clientId --format csv --noquotes | tr -d '\r')
  while IFS=, read -r id other; do
    [[ -n $id && $other != "$SKYAPP_CLIENT_ID" ]] || continue
    for kind in default optional; do
      linked=$(kcadm get "clients/$id/$kind-client-scopes" -r "$TARGET_REALM" --fields id --format csv --noquotes | tr -d '\r')
      if grep -Fxq "$scope_id" <<<"$linked"; then
        users="$users $other"
      fi
    done
  done <<<"$clients_csv"
  if [[ -n $users ]]; then
    warn "client scope $SKYAPP_SCOPE_NAME names $CLIENT_ID, which is not in realm $TARGET_REALM, but is still used by:$users; kept"
    return 0
  fi
  kcadm delete "client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
  log "client scope $SKYAPP_SCOPE_NAME: updated (deleted; the realm has no $CLIENT_ID client and no other client uses it)"
}

# detach_client_scopes CLIENT UUID SCOPE...: each realm scope SCOPE out of the client's default and
# optional scopes. The realm scope itself and every other client keep it.
detach_client_scopes() {
  local client_id=$1 client_uuid=$2
  shift 2
  local kind scopes_csv scope_id scope_name scope changed=''
  for kind in default optional; do
    scopes_csv=$(kcadm get "clients/$client_uuid/$kind-client-scopes" -r "$TARGET_REALM" \
      --fields id,name \
      --format csv \
      --noquotes | tr -d '\r')
    while IFS=, read -r scope_id scope_name; do
      [[ -n $scope_id ]] || continue
      for scope in "$@"; do
        if [[ $scope_name == "$scope" ]]; then
          kcadm delete "clients/$client_uuid/$kind-client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
          changed="$changed -$kind:$scope_name"
        fi
      done
    done <<<"$scopes_csv"
  done
  if [[ -z $changed ]]; then
    log "client scopes of $client_id without $*: unchanged"
  else
    log "client scopes of $client_id without $*: updated (${changed# })"
  fi
}

# Keycloak 26.8.2's Admin REST API takes only a token issued for it (upgrading guide, "Admin REST API
# now enforces an audience check"; RFC 9700): aud names the realm's Admin API URL and scope holds
# kc-admin-api, both from the built-in client scope kc-admin-api. Keycloak's migration gives that scope
# to admin-cli and security-admin-console only (kcadm with a user, the Admin Console). The clients below
# call the Admin REST API with their own client-credentials token and ask for no scope, so the scope is
# one of their default client scopes: the reconciler identity (config/bootstrap-reconciler.sh gives it
# too), core (users, groups, events; gocloak), SkyNotify's service account (people and roles),
# OpenBao's secret-rotator (client secrets; the hub's rotator wizard makes it in each realm) and the
# nightly drift alarm's sapma-okuyucu (config/app-assignments-alarm.sh reads with it; view roles only;
# the hub's alarm wizard makes it). A client that is not in the realm is skipped. Their tokens carry
# the Admin API audience on every call, as any token was taken before 26.8.2; an optional scope asked
# for only on Admin REST calls needs core and SkyNotify to ask for it first. No other client is
# touched: one outside this list that reads the Admin REST API gets 401 from 26.8.2 on until it is
# added here.
ADMIN_API_SCOPE_NAME=kc-admin-api
ADMIN_API_CALLER_CLIENTS=("$CONFIG_CLIENT_ID" "$CORE_CLIENT_ID" skynotify-backend
  "${KEYCLOAK_SECRET_ROTATOR_CLIENT_ID:-secret-rotator}" sapma-okuyucu)

reconcile_admin_api_audience() {
  local scope_id client client_uuid scope_ids
  scope_id=$(optional_lookup client_scope_id_by_name "$ADMIN_API_SCOPE_NAME")
  if [[ -z $scope_id ]]; then
    warn "client scope $ADMIN_API_SCOPE_NAME is not in realm $TARGET_REALM (Keycloak before 26.8.2 has none): no Admin REST API caller gets it"
    return 0
  fi
  for client in "${ADMIN_API_CALLER_CLIENTS[@]}"; do
    client_uuid=$(optional_lookup client_id_by_client_id "$client")
    if [[ -z $client_uuid ]]; then
      log "Admin API audience of $client: unchanged (absent)"
      continue
    fi
    scope_ids=$(kcadm get "clients/$client_uuid/default-client-scopes" -r "$TARGET_REALM" \
      --fields id --format csv --noquotes | tr -d '\r')
    if grep -Fxq "$scope_id" <<<"$scope_ids"; then
      log "Admin API audience of $client: unchanged (default client scope $ADMIN_API_SCOPE_NAME)"
      continue
    fi
    # A scope is either default or optional on a client: an optional one leaves the token without it.
    scope_ids=$(kcadm get "clients/$client_uuid/optional-client-scopes" -r "$TARGET_REALM" \
      --fields id --format csv --noquotes | tr -d '\r')
    if grep -Fxq "$scope_id" <<<"$scope_ids"; then
      kcadm delete "clients/$client_uuid/optional-client-scopes/$scope_id" -r "$TARGET_REALM" >/dev/null
    fi
    kcadm update "clients/$client_uuid/default-client-scopes/$scope_id" -r "$TARGET_REALM" -n -b '{}' >/dev/null
    log "Admin API audience of $client: updated (default client scope $ADMIN_API_SCOPE_NAME)"
  done
}

# retired-clients: an operator step that cleans up what unused clients leave behind, each record named
# here so that nothing else is touched (KEYCLOAK_RECONCILE_ONLY=retired-clients with
# KEYCLOAK_RECONCILE_KCADM_CONFIG: the reconciler identity may not change a service account's admin
# roles). KEYCLOAK_RECONCILE_CHECK=true: a dry run (every kcadm write withheld); a second real run:
# every line unchanged. Absent clients are skipped, so the step runs in either realm.
#   - RETIRED_AUDIENCE_MAPPERS ("CLIENT MAPPER AUDIENCE"): an Audience mapper whose audience is no
#     client of the realm; Keycloak 26.8 leaves such an audience out of aud, so it adds nothing. It is
#     deleted only while it is that Audience mapper and the audience client is missing; otherwise it
#     is kept with a WARNING.
#   - RETIRED_ADMIN_CLIENTS: unused service clients. The realm-management roles mapped straight to the
#     service account of a disabled one are removed; the client, its secret and its service account
#     stay. An enabled one is not touched: something may use it.
# What the step may not clean up (an enabled client; a realm-management role that reaches the service
# account through a group or a composite role) is named in a WARNING and in the last line, and the step
# ends with exit 3, dry run or not (RETIRED_LEFT), so that its exit status alone says it is unfinished.
RETIRED_AUDIENCE_MAPPERS=('cms-example skylab-cms-audience skylab-cms')
RETIRED_ADMIN_CLIENTS=(gateway-skylab super-skylab)
RETIRED_LEFT=''

# other_realm_management_roles ACCOUNT_ID REALM_MANAGEMENT_UUID: the realm-management roles the account
# holds by anything but a direct mapping, one a line: what is left once the direct ones are removed. A
# dry run cannot read that from the account's effective roles, where a direct role hides the same role
# from a group. So the other sources are read: its groups (with their parents and composite roles) and
# every composite role mapped to it outside realm-management, followed down.
other_realm_management_roles() {
  local account=$1 realm_management=$2
  local mappings_file mapped owner id name rest rows group_ids queue='' next seen=' ' names=''
  mappings_file=$(mktemp "$WORK_DIR/retired-mappings.XXXXXX") || return 1
  kcadm_json "users/$account/role-mappings" -r "$TARGET_REALM" >"$mappings_file" || return 1
  mapped=$(json_tool scope-mappings <"$mappings_file") || return 1
  while IFS=$'\t' read -r owner _ id _; do
    [[ -z $id || $owner == realm-management ]] || queue="$queue $id"
  done <<<"$mapped"
  while [[ -n ${queue// /} ]]; do
    next=''
    for id in $queue; do
      [[ $seen != *" $id "* ]] || continue
      seen="$seen$id "
      # id first, containerId last: a role name holds no comma.
      rows=$(kcadm get "roles-by-id/$id/composites" -r "$TARGET_REALM" \
        --fields id,name,containerId --format csv --noquotes) || return 1
      while IFS=, read -r id name rest; do
        [[ -n $id ]] || continue
        next="$next $id"
        [[ $rest != "$realm_management" ]] || names="$names$name"$'\n'
      done <<<"$(tr -d '\r' <<<"$rows")"
    done
    queue=$next
  done
  group_ids=$(kcadm get "users/$account/groups" -r "$TARGET_REALM" --fields id --format csv --noquotes) || return 1
  for id in $(tr -d '\r' <<<"$group_ids"); do
    rows=$(kcadm get "groups/$id/role-mappings/clients/$realm_management/composite" -r "$TARGET_REALM" \
      --fields name --format csv --noquotes) || return 1
    names="$names$(tr -d '\r' <<<"$rows")"$'\n'
  done
  printf '%s' "$names"
}

retire_audience_mappers() {
  local entry client mapper audience client_uuid audience_uuid mappers_csv mapper_id id name mapper_file type same
  for entry in "${RETIRED_AUDIENCE_MAPPERS[@]}"; do
    read -r client mapper audience <<<"$entry"
    if ! client_uuid=$(optional_lookup client_id_by_client_id "$client"); then
      return 2
    fi
    if [[ -z $client_uuid ]]; then
      log "audience mapper $client/$mapper: unchanged (absent; no client $client)"
      continue
    fi
    mappers_csv=$(kcadm get "clients/$client_uuid/protocol-mappers/models" -r "$TARGET_REALM" \
      --fields id,name --format csv --noquotes | tr -d '\r')
    mapper_id=''
    while IFS=, read -r id name; do
      if [[ $name == "$mapper" ]]; then
        mapper_id=$id
      fi
    done <<<"$mappers_csv"
    if [[ -z $mapper_id ]]; then
      log "audience mapper $client/$mapper: unchanged (absent)"
      continue
    fi
    mapper_file=$(mktemp "$WORK_DIR/retired-mapper.XXXXXX")
    kcadm_json "clients/$client_uuid/protocol-mappers/models/$mapper_id" -r "$TARGET_REALM" >"$mapper_file"
    type=$(json_tool field protocolMapper <"$mapper_file")
    same=no
    if json_tool config-value included.client.audience "$audience" <"$mapper_file" >/dev/null; then
      same=yes
    fi
    if [[ $type != oidc-audience-mapper || $same != yes ]]; then
      warn "mapper $client/$mapper is not the Audience mapper of $audience ($type); kept"
      continue
    fi
    if ! audience_uuid=$(optional_lookup client_id_by_client_id "$audience"); then
      return 2
    fi
    if [[ -n $audience_uuid ]]; then
      warn "audience mapper $client/$mapper names $audience, which is a client of realm $TARGET_REALM; kept"
      continue
    fi
    kcadm delete "clients/$client_uuid/protocol-mappers/models/$mapper_id" -r "$TARGET_REALM" >/dev/null
    log "audience mapper $client/$mapper: updated (deleted; $audience is no client of the realm)"
  done
}

retire_admin_roles_of_disabled_clients() {
  local client client_uuid realm_management_uuid client_file enabled service_accounts account_file account_id
  local roles_csv id name body names left verb
  if ! realm_management_uuid=$(optional_lookup client_id_by_client_id realm-management); then
    return 2
  fi
  if [[ -z $realm_management_uuid ]]; then
    printf 'Required client was not found: realm-management\n' >&2
    return 1
  fi
  for client in "${RETIRED_ADMIN_CLIENTS[@]}"; do
    if ! client_uuid=$(optional_lookup client_id_by_client_id "$client"); then
      return 2
    fi
    if [[ -z $client_uuid ]]; then
      log "realm-management roles of $client: unchanged (absent)"
      continue
    fi
    client_file=$(mktemp "$WORK_DIR/retired-client.XXXXXX")
    kcadm_json "clients/$client_uuid" -r "$TARGET_REALM" --fields enabled,serviceAccountsEnabled >"$client_file"
    enabled=$(json_tool field enabled <"$client_file")
    service_accounts=$(json_tool field serviceAccountsEnabled <"$client_file")
    if [[ $enabled != false ]]; then
      warn "client $client is enabled: the realm-management roles of its service account are kept (disable it first if nothing uses it)"
      RETIRED_LEFT="$RETIRED_LEFT; client $client is enabled"
      continue
    fi
    if [[ $service_accounts != true ]]; then
      log "realm-management roles of $client: unchanged (disabled, no service account)"
      continue
    fi
    account_file=$(mktemp "$WORK_DIR/retired-account.XXXXXX")
    kcadm_json "clients/$client_uuid/service-account-user" -r "$TARGET_REALM" --fields id >"$account_file"
    account_id=$(json_tool field id <"$account_file")
    if [[ -z $account_id ]]; then
      printf 'The service account of %s could not be read\n' "$client" >&2
      return 1
    fi
    roles_csv=$(kcadm get "users/$account_id/role-mappings/clients/$realm_management_uuid" -r "$TARGET_REALM" \
      --fields id,name --format csv --noquotes | tr -d '\r')
    body='' names=''
    while IFS=, read -r id name; do
      [[ -n $id && -n $name ]] || continue
      body="$body,{\"id\":\"$id\",\"name\":\"$name\"}"
      names="$names, $name"
    done <<<"$roles_csv"
    if [[ -n $body ]]; then
      kcadm delete "users/$account_id/role-mappings/clients/$realm_management_uuid" -r "$TARGET_REALM" \
        -b "[${body#,}]" >/dev/null
      log "realm-management roles of $client (disabled): updated (removed from its service account: ${names#, })"
    else
      log "realm-management roles of $client (disabled): unchanged (none)"
    fi
    if [[ $CHECK_WRITES == true && -n $body ]]; then
      verb='would still hold'
      if ! left=$(other_realm_management_roles "$account_id" "$realm_management_uuid"); then
        printf 'The roles of the service account of %s could not be read\n' "$client" >&2
        return 1
      fi
    else
      verb='still holds'
      left=$(kcadm get "users/$account_id/role-mappings/clients/$realm_management_uuid/composite" -r "$TARGET_REALM" \
        --fields name --format csv --noquotes | tr -d '\r')
    fi
    left=$(sed '/^$/d' <<<"$left" | LC_ALL=C sort -u | paste -sd, - | sed 's/,/, /g')
    if [[ -n $left ]]; then
      warn "the service account of $client $verb realm-management roles through a group or a composite role: $left"
      RETIRED_LEFT="$RETIRED_LEFT; $client $verb $left through a group or a composite role"
    fi
  done
}

if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
  authenticate
fi
if ! kcadm_json "realms/$TARGET_REALM" >/dev/null; then
  if [[ -z $OPERATOR_KCADM_CONFIG ]]; then
    printf 'The reconciler identity %s could not read realm %s. On Keycloak 26.8.2 its token needs the client scope %s: run KEYCLOAK_RECONCILE_ONLY=admin-api once with an operator session (KEYCLOAK_RECONCILE_KCADM_CONFIG), or config/bootstrap-reconciler.sh\n' \
      "$CONFIG_CLIENT_ID" "$TARGET_REALM" "$ADMIN_API_SCOPE_NAME" >&2
  fi
  exit 1
fi
compile_json_tool
start_session

if [[ $RECONCILE_ONLY == admin-panel-client ]]; then
  reconcile_admin_panel_client
  printf 'Admin panel client configuration is reconciled.\n'
  exit 0
fi
if [[ $CHECK_WRITES == true ]]; then
  log "CHECK: a dry run; no write is sent (each is a \"would kcadm\" line); the other lines say what a real run would log"
fi
# The Admin REST API audience alone (Keycloak 26.8.2, reconcile_admin_api_audience): the first run after
# the upgrade, with an operator session, since the reconciler identity's own token is refused until its
# client has kc-admin-api; the sandbox realm (no reconciler identity) gets it this way every time.
# KEYCLOAK_RECONCILE_CHECK=true: a dry run (every kcadm write withheld); a second real run: unchanged.
if [[ $RECONCILE_ONLY == admin-api ]]; then
  reconcile_admin_api_audience
  if [[ $CHECK_WRITES == true ]]; then
    printf 'Admin API audience is checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    printf 'Admin API audience is reconciled.\n'
  fi
  exit 0
fi
# Leftovers on retired clients (retire_audience_mappers, retire_admin_roles_of_disabled_clients): an
# operator step, once per realm; a second run is unchanged. Exit 3: something is left (RETIRED_LEFT).
if [[ $RECONCILE_ONLY == retired-clients ]]; then
  retire_audience_mappers
  retire_admin_roles_of_disabled_clients
  if [[ $CHECK_WRITES == true ]]; then
    printf 'Retired clients are checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  elif [[ -z $RETIRED_LEFT ]]; then
    printf 'Retired clients are reconciled.\n'
  fi
  if [[ -n $RETIRED_LEFT ]]; then
    printf 'Retired clients are NOT fully cleaned up: %s. Fix that and run the step again.\n' "${RETIRED_LEFT#; }" >&2
    exit 3
  fi
  exit 0
fi
if [[ $RECONCILE_ONLY == login-clients ]]; then
  reconcile_login_clients
  if [[ $CHECK_WRITES == true ]]; then
    printf 'Login client configuration is checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    printf 'Login client configuration is reconciled.\n'
  fi
  exit 0
fi
if [[ $RECONCILE_ONLY == core-roles ]]; then
  reconcile_core_roles
  # SkyNotify's, Forms', SkyCloud's and the admin panel's Privileged roles have the same operator step
  # (runbook §25, §28, §33.6, §33.7); SkyCloud's and the admin panel's have this step alone (see
  # SKYCLOUD_PRIVILEGED_ROLE_DEFINITIONS and ADMIN_PANEL_PRIVILEGED_ROLE_DEFINITIONS).
  reconcile_skynotify_privileged_roles
  reconcile_forms_privileged_roles
  reconcile_skycloud_privileged_roles
  reconcile_admin_panel_privileged_roles
  # SkyMail's (§37): a realm without its client skips them with a WARNING.
  reconcile_skymail_privileged_roles
  if [[ $CHECK_WRITES == true ]]; then
    printf 'Core resource roles are checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    printf 'Core resource roles are reconciled.\n'
  fi
  exit 0
fi
if [[ $RECONCILE_ONLY == default-roles ]]; then
  reconcile_default_roles
  if [[ $RECONCILE_CHECK == true ]]; then
    printf 'Default roles and identity provider token settings are checked; nothing was written.\n'
  else
    printf 'Default roles and identity provider token settings are reconciled.\n'
  fi
  exit 0
fi
if [[ $RECONCILE_ONLY == app-assignments || $RECONCILE_ONLY == tohum-atamalar ]]; then
  # config/app-assignments.sh with the Privileged expectations of this file (core's resource roles,
  # SkyNotify's, Forms', SkyCloud's, the admin panel's and SkyMail's Privileged roles), which only the
  # reconciler knows.
  write_privileged_expectations "$WORK_DIR/privileged-expected.tsv"
  app_arguments=(--kcadm-config "$OPERATOR_KCADM_CONFIG" --privileged-file "$WORK_DIR/privileged-expected.tsv")
  if [[ $RECONCILE_ONLY == tohum-atamalar ]]; then
    app_arguments+=(--seed)
    [[ $RECONCILE_CHECK == true ]] || app_arguments+=(--apply)
  else
    app_arguments+=(--check)
  fi
  app_status=0
  # By name, as role-groups and leader-app-roles above: tests/role-groups.sh runs these steps
  # (tests/affected-jobs.sh EXTRA_EDGES), no reconciliation of the integration harness does.
  app_script=app-assignments
  # The script starts a session of its own (the same KEYCLOAK_RECONCILE_SESSION); this one has no
  # call left. CHECK_FD is not passed on (8>&-): neither the script nor its JVMs keep a copy.
  stop_session
  KEYCLOAK_REALM=$TARGET_REALM KEYCLOAK_ADMIN_URL=$ADMIN_URL \
    bash "$CONFIG_DIR/$app_script.sh" "${app_arguments[@]}" 8>&- || app_status=$?
  exit "$app_status"
fi
if [[ $RECONCILE_ONLY == first-broker-login ]]; then
  reconcile_first_broker_login
  reconcile_existing_account_prompt
  reconcile_personal_email_offer
  reconcile_stay_signed_in
  printf 'First broker login flow is reconciled.\n'
  exit 0
fi
if [[ $RECONCILE_ONLY == broker-flows ]]; then
  reconcile_obs_post_broker_flow
  delete_unbound_broker_flows
  if [[ $CHECK_WRITES == true ]]; then
    printf 'Broker flows are checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    printf 'Broker flows are reconciled.\n'
  fi
  exit 0
fi
# The club-domain Primary e-mail step alone (sandbox first, runbook §38).
if [[ $RECONCILE_ONLY == club-primary ]]; then
  reconcile_club_primary_change
  printf 'Club-domain Primary e-mail step is reconciled.\n'
  exit 0
fi
if [[ $RECONCILE_ONLY == email-code-login ]]; then
  reconcile_email_code_login
  reconcile_email_code_sign_up
  reconcile_after_sign_up
  if [[ -n $EMAIL_CODE_UNGUARDED ]]; then
    printf 'E-mail code sign-in is reconciled except the OTP after the code (%s); run again with KEYCLOAK_EMAIL_CODE_LOGIN=on (or off), or fix the subflow in the Admin Console\n' \
      "$EMAIL_CODE_UNGUARDED" >&2
    exit 3
  fi
  printf 'E-mail code sign-in is reconciled.\n'
  exit 0
fi
# The News publisher alone: its client, its own roles, mapper and scopes,
# then the grant of its roles to its service account, with an operator's kcadm session. The sandbox
# realm has no reconciler identity, so this is how the client gets there; in production the full
# reconciliation makes the client and the service-roles step grants the roles, and this step is the
# same in one call. KEYCLOAK_RECONCILE_CHECK=true: a dry run (every kcadm write withheld, the grants
# "would ..."); a second real run: every line unchanged, 0 changes.
if [[ $RECONCILE_ONLY == news-publisher ]]; then
  reconcile_news_publisher_client
  SERVICE_ROLE_CHANGES=0
  reconcile_service_roles "$NEWS_PUBLISHER_CLIENT_ID" NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS create
  if [[ $CHECK_WRITES == true ]]; then
    log "check: $SERVICE_ROLE_CHANGES grant change(s) pending"
    printf 'News publisher client is checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    log "applied $SERVICE_ROLE_CHANGES grant change(s)"
    printf 'News publisher client is reconciled.\n'
  fi
  exit 0
fi
# SkyMail alone (runbook §37): its login client, its Privileged roles (seeded to YK
# and DK with an operator's session), its service client skymail-service and the grant of its service
# roles: core's members:read and its SkyNotify roles (the lines of
# CORE_SERVICE_ROLE_DEFINITIONS and SKYNOTIFY_SERVICE_ROLE_DEFINITIONS that name it, whole: their other
# clients too, so members:read reaches skynotify-backend here as well), its own club-email:write (SKYMAIL_SERVICE_ROLE_DEFINITIONS), and
# its Exchange worker skymail-exchange-worker with skymail's skymail:exchange (https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md,
# SKYMAIL_API_SERVICE_ROLE_DEFINITIONS). The sandbox realm has no reconciler identity, so this is how
# SkyMail gets there; in production the full reconciliation makes the clients and roles, and the
# core-roles and service-roles steps seed and grant. KEYCLOAK_RECONCILE_CHECK=true: a dry run; a second real run: every line unchanged, 0 changes.
# A realm that still holds SkyNotify's old names (skymail_name_free) gets nothing from this step: it
# ends with its own last line and exit 3, so that the operator does not read it as done. The full
# reconciliation only warns there (see its end): its other steps are applied by then.
if [[ $RECONCILE_ONLY == skymail ]]; then
  reconcile_skymail_client
  reconcile_skymail_privileged_roles
  reconcile_skymail_service_client
  reconcile_skymail_exchange_worker_client
  SERVICE_ROLE_CHANGES=0
  skymail_status=0
  skymail_name_free || skymail_status=$?
  [[ $skymail_status != 2 ]] || exit 1
  if [[ $skymail_status == 0 ]]; then
    SKYMAIL_CORE_SERVICE_ROLE_DEFINITIONS=()
    for definition in "${CORE_SERVICE_ROLE_DEFINITIONS[@]}"; do
      IFS='|' read -r _ skymail_clients _ <<<"$definition"
      if [[ " $skymail_clients " == *" $SKYMAIL_SERVICE_CLIENT_ID "* ]]; then
        SKYMAIL_CORE_SERVICE_ROLE_DEFINITIONS+=("$definition")
      fi
    done
    reconcile_service_roles "$CORE_CLIENT_ID" SKYMAIL_CORE_SERVICE_ROLE_DEFINITIONS create
    SKYMAIL_SKYNOTIFY_SERVICE_ROLE_DEFINITIONS=()
    for definition in "${SKYNOTIFY_SERVICE_ROLE_DEFINITIONS[@]}"; do
      IFS='|' read -r _ skymail_clients _ <<<"$definition"
      if [[ " $skymail_clients " == *" $SKYMAIL_SERVICE_CLIENT_ID "* ]]; then
        SKYMAIL_SKYNOTIFY_SERVICE_ROLE_DEFINITIONS+=("$definition")
      fi
    done
    reconcile_service_roles "$SKYNOTIFY_CLIENT_ID" SKYMAIL_SKYNOTIFY_SERVICE_ROLE_DEFINITIONS existing
    reconcile_service_roles "$SKYMAIL_SERVICE_CLIENT_ID" SKYMAIL_SERVICE_ROLE_DEFINITIONS create
    reconcile_skymail_api_service_roles
  fi
  if [[ $skymail_status == 1 ]]; then
    printf "SkyMail not touched: SkyNotify's old names are still in realm %s; rename SkyNotify first (runbook §36)\n" \
      "$TARGET_REALM" >&2
    exit 3
  fi
  if [[ $CHECK_WRITES == true ]]; then
    log "check: $SERVICE_ROLE_CHANGES grant change(s) pending"
    printf 'SkyMail clients and roles are checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    log "applied $SERVICE_ROLE_CHANGES grant change(s)"
    printf 'SkyMail clients and roles are reconciled.\n'
  fi
  exit 0
fi
# The API reference page's client alone (§39): the sandbox realm has no reconciler identity, so this is
# how api-docs gets there; in production the full reconciliation makes it. KEYCLOAK_RECONCILE_CHECK=true:
# a dry run (every kcadm write withheld); a second real run: every line unchanged.
if [[ $RECONCILE_ONLY == api-docs ]]; then
  reconcile_api_docs_client
  if [[ $CHECK_WRITES == true ]]; then
    printf 'API docs client is checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    printf 'API docs client is reconciled.\n'
  fi
  exit 0
fi
# SkyApp's local development client in the sandbox realm (refused in every other realm, above).
# KEYCLOAK_RECONCILE_CHECK=true: a dry run (every kcadm write withheld); a second real run: every line
# unchanged.
if [[ $RECONCILE_ONLY == sandbox-skyapp ]]; then
  reconcile_sandbox_skyapp_client
  if [[ $CHECK_WRITES == true ]]; then
    printf 'SkyApp local development client is checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  else
    printf 'SkyApp local development client is reconciled.\n'
  fi
  exit 0
fi
if [[ $RECONCILE_ONLY == service-roles ]]; then
  reconcile_core_service_roles
  if [[ $RECONCILE_CHECK == true ]]; then
    printf 'Core service roles are checked; nothing was written.\n'
  else
    printf 'Core service roles are reconciled.\n'
  fi
  exit 0
fi

reconcile_realm_settings
reconcile_brute_force_and_password_policy
reconcile_event_retention
reconcile_rabbitmq_event_listener
reconcile_passkey_policy
reconcile_required_actions
reconcile_user_profile

ensure_account_center_client
retire_account_center_browser_flow
# account-center-browser, the other flow that held a username/password form, is retired and
# deleted just above; the realm browser flow is the only one left to swap.
reconcile_password_form "$BROWSER_FLOW_ALIAS"
reconcile_email_code_login
reconcile_email_code_sign_up
reconcile_after_sign_up
reconcile_reset_choose_user
reconcile_reset_otp_step
reconcile_first_broker_login
reconcile_existing_account_prompt
reconcile_personal_email_offer
reconcile_stay_signed_in
# After every step that moves a required action (after-sign-up, stay signed in): it must come first.
reconcile_club_primary_change
reconcile_account_center_client

ensure_client_scope "$SCOPE_NAME" \
  "$CONFIG_DIR/account-center-account-api-mappers.json"
scope_uuid=$ENSURED_SCOPE_ID
ensure_client_scope "$CORE_SCOPE_NAME" \
  "$CONFIG_DIR/account-center-core-claims-mappers.json"
core_scope_uuid=$ENSURED_SCOPE_ID
reconcile_skyapp_audience
# frontend-main and frontend-arge get their core audience scopes here as well (the scopes of
# reconcile_login_client_audience), together with the narrowing.
reconcile_login_clients
# SkyMail's login client (§37), after the other login clients and before its roles below.
reconcile_skymail_client
reconcile_login_client_audience "$SKYFORMS_CLIENT_ID" "$SKYFORMS_SCOPE_NAME" \
  "$CONFIG_DIR/skyforms-forms-audience-mappers.json"
# Forms' sidebar label reads the person's groups from the skyforms access token
# (realm roles go with the role clean-up): full paths, as core and inscribed read them, in the access
# token and introspection only (not the ID token Auth.js keeps in its cookie, not userinfo). Its own
# source-controlled default scope, kept like the audience scope above; a realm scope "groups" that
# also reaches skyforms adds nothing (Keycloak merges a multivalued claim without repeating a path).
reconcile_login_client_audience "$SKYFORMS_CLIENT_ID" "$SKYFORMS_GROUPS_SCOPE_NAME" \
  "$CONFIG_DIR/skyforms-groups-mappers.json"
reconcile_login_client_audience "$SKYFORMS_CLIENT_ID" "$SKYFORMS_CORE_SCOPE_NAME" \
  "$CONFIG_DIR/skyforms-core-audience-mappers.json"
reconcile_account_center_client_scopes "$scope_uuid" "$core_scope_uuid"
reconcile_account_scope_mappings
verify_mailer_client
verify_erasure_client
# Before the admin panel's step, so that a core role created here enters its scope in this run.
reconcile_core_roles
reconcile_skynotify_privileged_roles
reconcile_skymail_privileged_roles
# Before the admin panel's step too: a forms role created here enters its scope in this run.
reconcile_forms_privileged_roles
# Place's service client first, so that the service-roles step below maps consent:record into its
# role scope in this run.
reconcile_place_service_client
# The News publisher's client, its own roles, mapper and scopes; the service-roles step below then
# finds its roles (and, as the operator, grants them to its service account).
reconcile_news_publisher_client
# SkyMail's service client, before the service-roles step that maps its SkyNotify role into its scope.
reconcile_skymail_service_client
# SkyMail's Exchange worker, before the service-roles step that makes skymail:exchange and maps it.
reconcile_skymail_exchange_worker_client
# Also before the admin panel's step: a core service role created here enters its scope in this run.
reconcile_core_service_roles
# The Admin REST API audience (Keycloak 26.8.2) of the clients that call it, after every step that makes
# one of them; before the admin panel's step, which may stop the run.
reconcile_admin_api_audience
# The API reference page's client (§39), after every step that creates a core or SkyNotify role, so
# that each enters its role scope in this run; before the admin panel's step, which may stop the run.
reconcile_api_docs_client
# Last: a public admin panel client stops the run, and every other step is done by then; core and
# forms roles made by earlier steps are already in place to enter the panel's scope.
reconcile_admin_panel_client

# SkyNotify's old names (skymail_name_free): SkyMail's steps wrote nothing; said again at the end so
# that the WARNING is not lost in the run's output. The exit status stays as it is: every other step is
# applied, and a release's full reconciliation must not stop over a realm SkyMail cannot use yet.
if [[ $SKYMAIL_NAME_STATE == taken ]]; then
  printf "SkyMail not touched: SkyNotify's old names are still in realm %s; rename SkyNotify first (runbook §36)\n" \
    "$TARGET_REALM" >&2
fi
if [[ -n $RESET_OTP_UNGUARDED ]]; then
  printf 'Account Center Keycloak configuration is reconciled except the reset OTP step (%s); fix the subflow in the Admin Console and run again\n' \
    "$RESET_OTP_UNGUARDED" >&2
fi
if [[ -n $EMAIL_CODE_UNGUARDED ]]; then
  printf 'Account Center Keycloak configuration is reconciled except the OTP after the e-mail code (%s); run again with KEYCLOAK_EMAIL_CODE_LOGIN=on (or off), or fix the subflow in the Admin Console\n' \
    "$EMAIL_CODE_UNGUARDED" >&2
fi
if [[ -n $RESET_OTP_UNGUARDED || -n $EMAIL_CODE_UNGUARDED ]]; then
  exit 3
fi
if [[ $CHECK_WRITES == true ]]; then
  printf 'Account Center Keycloak configuration is checked; nothing was written (%s write(s) withheld).\n' "$(check_writes_withheld)"
  exit 0
fi
printf 'Account Center Keycloak configuration is reconciled.\n'
