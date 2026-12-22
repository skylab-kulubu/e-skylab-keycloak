# The contract of a token that Standard Token Exchange gives the admin panel's server for ONE API
# (ADR-0058; admin-token-authz K1). Input: the payload of the exchanged access token. Arguments:
# $aud (core, forms, skycms or skynotify), $subject (the payload of the panel's own access token, the
# subject_token of the exchange) and, for skynotify only, $skynotify_roles (the person's effective
# roles of skynotify, a JSON array). Output: the list of violations; empty when the token keeps the
# contract. Messages name claims, never values (no token or personal data in CI logs).
#
# The exchange may only narrow: the token is the panel's token with aud cut to the one API and
# resource_access cut to that API's roles. Every other claim of the panel's token stays with the
# same value (sub, azp, sid, groups, the flat roles, the profile, scope, acr, ...), none is added,
# and the token lives no longer than the panel's own.
#
# skynotify is the one API the panel's own token does not carry: the exchange names two optional client
# scopes for it. Its resource_access is exactly the person's own skynotify roles (absent when there are
# none); every other rule above holds for it too.
#
# What each API reads from the token (origin/main, 2026-10-05):
#   core    core-backend a6cec45 internal/authn/jwt.go: iss, aud contains core, sub (UUID), azp,
#           email, given_name, family_name, preferred_username, school_email, sky_number,
#           university, department (when the realm writes them), groups (full paths; or the
#           Group overage marker _claim_names.groups), resource_access.core.roles; client_id equal
#           to azp marks a service account, so a person's token must not carry it.
#   forms   forms-backend b72ef63 src/Forms.Api/Auth/FormsJwtAuthenticationExtensions.cs,
#           src/Forms.Infrastructure/Auth/JwtCurrentUserService.cs: iss, aud contains forms, sub
#           (GUID), resource_access.forms.roles (skyforms:*).
#   skycms  inscribed-dotnet 2ecc548 (v2.0.1; Audience skycms, TenantClaim azp, RolesClaim roles):
#           aud contains skycms, azp (the tenant), sub, the flat roles (content:*), groups (full
#           paths, collection rules), email (the client and service admin routes).
#   skynotify  skynotify-backend 4976d4c internal/oidc, internal/middlewares/auth.go: iss, typ, exp, sub,
#           aud contains skynotify (Team mail's routes for a Leader without a role ask for it whatever
#           V1_TOKEN_AUDIENCE_MODE says), resource_access.skynotify.roles, name, email, email_verified,
#           school_email; client_id marks a service account; azp is only logged.
def as_list: if . == null then [] elif type == "array" then . else [.] end;
# Claims the API reads that every person's token must carry. groups and the flat roles are kept by
# the equality below whenever the panel's token has them; a person without groups or panel roles
# has neither, and the APIs then refuse what needs them.
def needed:
  {
    core: ["iss", "sub", "azp", "email", "given_name", "family_name", "preferred_username"],
    forms: ["iss", "sub"],
    skycms: ["iss", "sub", "azp", "email"],
    skynotify: ["iss", "sub", "azp", "email", "name"]
  }[$aud] // error("unknown audience \($aud)");
# Claims that differ between the two tokens by construction.
def per_token: ["aud", "resource_access", "exp", "iat", "jti"];
. as $token
| (if $aud == "skynotify"
    then ($ARGS.named.skynotify_roles // error("skynotify_roles is not given")
      | if . == [] then {} else {skynotify: {roles: sort}} end)
    else ($subject.resource_access // {} | with_entries(select(.key == $aud)))
    end) as $resource_access
| ($token.resource_access // {}
    | if $aud == "skynotify" and has("skynotify") then .skynotify.roles |= sort else . end) as $token_access
| [
    (if ($token.aud | as_list) != [$aud] then "aud is not exactly \($aud)" else empty end),
    (if $token_access != $resource_access
      then "resource_access is not exactly the person's \($aud) roles (it has \($token.resource_access // {} | keys | tojson))"
      else empty end),
    (if $token | has("realm_access") then "realm_access is present" else empty end),
    (if $token | has("client_id") then "client_id is present (core would take the person for a service account)" else empty end),
    ((($token | keys) - ($subject | keys))[] | "claim \(.) is not in the panel token"),
    (($subject | keys)[] as $claim
      | select(per_token | index($claim) | not)
      | select(($token | has($claim) | not) or $token[$claim] != $subject[$claim])
      | "claim \($claim) is not the panel token's"),
    (needed[] as $claim | select(($token[$claim] // "") == "") | "claim \($claim), which \($aud) reads, is missing"),
    (if $token.typ != "Bearer" then "typ is not Bearer" else empty end),
    (if ($token.exp | type) != "number" or ($token.iat | type) != "number" or $token.exp <= $token.iat
      then "exp is not after iat"
      elif ($token.exp - $token.iat) > ($subject.exp - $subject.iat)
      then "the token lives longer than the panel token"
      else empty end)
  ]
