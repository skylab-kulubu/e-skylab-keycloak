# Hesap Merkezi istemcisi ve realm ayarları

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

## `account-center` istemcisi

Uzlaştırıcı, gizli `account-center` istemcisini şu sözleşmeyle yönetir:

- Yalnız Authorization Code akışı açıktır; implicit, Direct Access Grants ve
  service account kapalıdır.
- Yönlendirme adresi tam olarak
  `https://my.yildizskylab.com/api/auth/callback` değeridir ve web origin
  tanımlanmaz.
- S256 PKCE ve Pushed Authorization Requests zorunludur.
- Backchannel logout ve çıkış sonrası dönüş adresleri birebir sabitlenir.
- İstemciye özel tarayıcı akışı yoktur: `account-center` realm'in etkin
  tarayıcı akışıyla giriş yapar. SkyApp'ten oturum açık geçiş `sky-handoff`
  ile olur ([ADR 0048](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md)); eski native handoff köprüsü (`sky-native-handoff`,
  mTLS/HMAC redeem istemcisi) kaldırıldı.
- Özel varsayılan istemci kapsamı (`account-center-account-api`,
  mapper'ları `config/account-center-account-api-mappers.json`) `account` ve
  `core` audience değerlerini, sabit `manage-account` / `view-profile` /
  `manage-account-links` rollerini (`resource_access.account.roles`) ve kişinin
  uygulama (istemci) rollerini `sky_authorization.<istemci>.roles` altında
  (yalnız access token ve introspection; ID token ve userinfo'da yok) taşır.
  Audience-resolve mapper yoktur; `aud` tam olarak `["account","core"]` olur
  ve token `core` rolü taşımaz (`resource_access` altında yalnız `account`
  bulunur). Roller yalnız bu izole kapsamda sabitlenir; realm kullanıcılarına
  veya diğer istemcilere genel rol verilmez.
- `fullScopeAllowed` **kapalı kalır**: Keycloak Admin REST bir bearer token'ı
  `AdminAuth.hasAppRole = user.hasRole(rol) && client.hasScope(rol)` ile
  yetkilendirir ve tam kapsam açıkken `client.hasScope` her rol için doğrudur;
  `realm-management` rolü taşıyan bir kişinin `my.` token'ı Admin REST'te
  geçerli olurdu. Bu yüzden `sky_authorization` claim'ini Keycloak'ın kapsama
  bağlı rol mapper'ı değil, SPI'daki `sky-authorization-mapper`
  (`com.skylab.account.SkyAuthorizationMapper`) üretir: kişinin etkin rol
  eşlemelerini (doğrudan, grup, bileşik) kendisi okur, yalnız istemci
  rollerini alır, `realm-management`, `broker`, `account`, `account-console`,
  `security-admin-console`, `admin-cli` ve `*-realm` istemcilerini dışarıda
  bırakır, istemci ve rol adlarını sıralar, 64 istemci / istemci başına 256
  rol sınırını aşanı tek bir `WARN` ile atar, rol yoksa claim'i hiç yazmaz.
  Claim salt okunur bir yetki görünümüdür; token'ın yapabileceklerini
  genişletmez. Entegrasyon testi `realm-management/view-users` sahibi bir
  kişinin `account-center` token'ıyla `GET /admin/realms/{realm}/users`
  isteğinin 403 aldığını (tam kapsamla 200 alırdı) ve claim'de
  `realm-management` bulunmadığını doğrular. `manage-account-links` ayrıca
  `account` istemcisinin scope mapping izin listesindedir; AIA `idp_link`
  eylemi `client.hasScope` denetimi yapar. Eylem Hesap Merkezi'ne
  `kc_action=idp_link` ve `kc_action_status` ile döner: Keycloak'ın `success`,
  `cancelled` değerleri ve SPI'ın `school_email_in_use` değeri (okul adresi
  başka bir hesapta kanıtlı; bağlanmadı, oturum sürüyor).
- Core claim kapsamı yalnız gerekli `sub` ve `auth_time` alanlarını, bir de
  Hesap Merkezi'nin oturum sınırı ve gömülü görünümü için `sky_session_started`,
  `sky_session_expires` (SPI'daki `sky-session-lifetime-mapper`) ve `sky_embed`
  (yalnız Web handoff oturumunda `"skyapp"`) claim'lerini üretir; ayrıntı
  [`docs/sky-handoff-api.md`](sky-handoff-api.md). Ayrıca kişinin
  `university` ve `department` özniteliklerini aynı adlı düz metin claim'ler
  olarak yalnız access token'a ve introspection'a yazar (ID token ve userinfo'da
  yok, öznitelik yoksa claim yok). core bunlarla YTÜ bağlantılı kişinin
  üniversite, bölüm ve fakültesini yeniler; ayrıntı
  [`docs/v2-identity-reconcile-runbook.md`](v2-identity-reconcile-runbook.md) §9.
- BFF'nin en küçük `openid` isteğine uygun biçimde isteğe bağlı kapsam yoktur.

## Group overage mapper'ı

**Group overage mapper'ı** ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md); SPI'daki `sky-group-overage-mapper`,
`com.skylab.mapper.SkyGroupOverageMapper`): Keycloak'ın Group Membership mapper'ının Microsoft Entra
sınırlı hâli. Kişinin grup yolu sayısı eşiğe (`overage.threshold`, varsayılan 30) eşit ya da
altındaysa claim'i (`claim.name`, varsayılan `groups`; `full.path`, varsayılan açık) Group Membership
mapper'ı nasıl yazıyorsa öyle yazar (grubu yoksa claim yok). Üstündeyse liste yazılmaz, yerine
Entra'nın işareti gelir: `"_claim_names": {"groups": "src1"}`,
`"_claim_sources": {"src1": {"endpoint": "<kök>/admin/realms/<realm>/users/<id>/groups"}}`. Liste hiçbir
zaman kısaltılmaz (eksik liste "o grupta değil" diye okunurdu). Servisler yalnız işaretin varlığına
bakar (core `_claim_names.groups`; uç noktayı çağırmaz) ve grupları Keycloak'tan sorar; core
`groups` adını okuduğu için `claim.name` varsayılanda kalmalı. Access token, ID token, userinfo ve
introspection aynı kuralla, mapper'ın açık olduğu her yerde. Eşik tam sayı değilse Admin REST mapper'ı
kaydetmez; çalışma anında okunamazsa 30 kullanılır.

Yerleşik Group Membership mapper'ından iki bilinçli sapma (eşiğin altında bile):
`full.path` ayarı **yoksa** tam yollar yazılır (yerleşik mapper ayar yokken yalnız grup adını
yazar; kısa ad isteyen `full.path=false` verir) ve `claim.name` **yoksa** claim `groups` adıyla
yazılır (yerleşik mapper claim adı yokken hiçbir şey yazmaz). Mapper bir istemcide yerleşik grup
mapper'ının **yerini alır**, yanında çalışmaz: ikisi birden açıksa eşiğin üstünde yerleşik mapper
tam listeyi yine yazar ve işaretin anlamı (liste yok) bozulur; açarken aynı claim'i yazan Group
Membership mapper'ı (istemcide ya da varsayılan kapsamlarında) kaldırılır. Uç nokta yalnız bilgidir:
tüketiciler işaretteki `endpoint`'e **hiçbir zaman kimlik bilgisi göndermez** (token, cookie,
istemci secret'ı); grupları kendi yapılandırılmış Keycloak adreslerinden ve kendi yetkileriyle
sorarlar.

**Açık olduğu tek istemci `api-docs`** (API belge sayfası, runbook §39): core ekip haklarını token'daki
`groups`'tan okur, grup aşımı (30) Microsoft Entra kalıbıyla ([ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md), [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md)) token'ı 4 KiB altında tutar. `admin`'de
Group Membership mapper'ının yerini alması admin-token-authz 14'ün işi (core'un yedeği, panelin
token'dan grup okumayı bırakması ve News rolünden sonra); site istemcilerinde inscribed işareti
anlayana kadar açılmaz. Harness: JUnit (`SkyGroupOverageMapperTest`) ve `tests/group-overage-mapper.sh`
(gerçek imajda atılabilir bir realm: 30 grupta liste, 31'de işaret, grupsuz kişide ikisi de yok).

## Realm oturumu, güvenlik ve passkey politikası

Realm oturumu, giriş ayarları ve tema `config/account-center-realm.json`
(`editUsernameAllowed=false`, `loginWithEmailAllowed=true`,
`duplicateEmailsAllowed=false`; SSO oturumu 30 dakika hareketsizlikte, en geç 12 saatte
biter (NIST SP 800-63B-3 AAL2 süreleri): `ssoSessionIdleTimeout=1800`, `ssoSessionMaxLifespan=43200`; "Beni hatırla"
açık, o oturum 7 gün hareketsizlikte, en geç 30 günde biter:
`rememberMe=true`, `ssoSessionIdleTimeoutRememberMe=604800`,
`ssoSessionMaxLifespanRememberMe=2592000`; istemci oturumu SSO oturumundan miras
alır, `clientSessionIdleTimeout=0` ve `clientSessionMaxLifespan=0`, yani refresh
token SSO oturumu yaşadıkça yaşar, ayrı bir 30 dakika ya da 10 saat sınırı yoktur;
erişim tokenı 5 dakika yaşar, `accessTokenLifespan=300`: rol ya da grup değişikliği
yeniden giriş olmadan en geç bir token ömründe gelir),
brute-force koruması ve parola politikası
`config/account-center-realm-security.json` (10 deneme, 60 sn artan bekleme,
en çok 15 dk, 12 saat sıfırlama, kalıcı kilit yok;
`length(8) and notUsername and notEmail`), şifresiz passkey politikası
`config/account-center-passkey-policy.json` içinde kaynak kontrolündedir.
Keycloak passwordless politikayı her yazımda bütünüyle yeniden kurduğundan
politika tek belgede eksiksiz tanımlanır; relying party id ve ek origin'ler
ortamdan gelir (`KEYCLOAK_PASSKEY_RP_ID`, varsayılan `yildizskylab.com`;
`KEYCLOAK_PASSKEY_EXTRA_ORIGINS`, virgülle ayrılmış, varsayılan
`https://my.yildizskylab.com`). Üretim modunda
(`ACCOUNT_CENTER_REQUIRE_PRODUCTION_HOST=true`) yalnız üretim değerleri kabul
edilir; entegrasyon fixture'ı `localhost` ve `http://localhost:18080` kullanır.
Relying party id gerçekten değiştiğinde uzlaştırıcı, politikayı yazmadan önce
realm özniteliği `skylab.passkeyRpIdSwitchedAt` değerine o anı (ISO-8601 UTC)
kaydeder; öznitelik haritası canlı halinin üstüne birleştirilerek yazılır
(Keycloak, `attributes` taşıyan bir PUT'ta eksik bırakılan her realm
özniteliğini siler). İki faktörlü WebAuthn politikası (`webAuthnPolicy*`)
yönetilmez. `attributes` taşımayan realm PUT'larında Keycloak CIBA ve PAR
sürelerini varsayılana sıfırlar (önceden de böyleydi; SKY LAB ikisini de
varsayılan dışında kullanmaz).

## User Profile

User Profile (`config/account-center-user-profile.json`) canlı yapısını
koruyarak uzlaştırılır: `firstName`, `lastName`, `email` kişi için salt
okunur olur, `username` izinlerine dokunulmaz, `schoolEmail`, `personalEmail`
(`email` doğrulayıcısı), `skyNumber`, `department`, `university`, `skyMail`,
`usernameChangedAt` (ISO-8601 UTC `pattern` doğrulayıcısı) öznitelikleri
`view=[admin,user]`, `edit=[admin]` olarak eklenir, mevcut görünen adlar,
gruplar, açıklamalar ve tanımlanmamış öznitelikler korunur,
`unmanagedAttributePolicy=ADMIN_VIEW` olur (asla `ENABLED`; sky-account API
`ENABLED` iken değişiklikleri kapatır).

## Tarayıcı akışı

`account-center` realm'in etkin tarayıcı akışını kullanır; böylece
production'a özel parola, OTP ve passkey davranışı olduğu gibi geçerlidir ve
uzlaştırıcı o akışa hiç yazmaz. Native handoff döneminden kalan kurulumda
uzlaştırıcı istemcinin `browser` akış bağlamasını kaldırır ve eski
`account-center-browser` akışını alt akışıyla birlikte siler; ikisi de yoksa
hiçbir şey yazmaz (`unchanged`). Bilinmeyen mapper, rol ve kapsamlar izin
listeleriyle temizlenir.
