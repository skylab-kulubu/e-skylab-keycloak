# Hesap Merkezi v2 kimlik uzlaştırması — üretim runbook'u

Bu runbook `config/reconcile-account-center.sh` içindeki v2 kimlik adımlarının
(passkey relying party id, realm giriş ve brute-force ayarları, olay saklama süresi, User Profile,
`account-center-account-api` ve `account-center-core-claims` kapsamları,
`keycloak-mailer` ve `core-erasure` istemcileri, admin panelinin istemcisi) üretime
alınma sırasını, ön kontrolleri, duyuru metnini ve geçiş sonrası eski passkey
temizliğini tanımlar. `docs/keycloak-26.7.4-upgrade-runbook.md` içindeki yedek,
klon provası ve geri dönüş adımları geçerliliğini korur; burada yalnız bu
sürüme özgü adımlar vardır.

## 0. Uzlaştırıcının uyguladığı realm durumu

Uzlaştırıcı her koşuda önce canlı durumu okur, yalnız farklı olan alanları
yazar ve her adım için `[reconcile] <adım>: unchanged|updated (...)` satırı
basar. Değişiklik gerektirmeyen ikinci koşu hiçbir admin olayı üretmez;
entegrasyon testi bunu doğrular.

| Adım | Uygulanan durum |
| --- | --- |
| Realm oturum/giriş/tema (`account-center-realm.json`) | `editUsernameAllowed=false`, `loginWithEmailAllowed=true`, `duplicateEmailsAllowed=false`, `e-skylab-theme`; oturum süreleri: `ssoSessionIdleTimeout=1800` (30 dk hareketsizlik), `ssoSessionMaxLifespan=43200` (en çok 12 saat; NIST SP 800-63B-3 AAL2 süreleri; beni-hatırla oturumu bu sınıfta değildir), `rememberMe=true`, `ssoSessionIdleTimeoutRememberMe=604800` (7 gün), `ssoSessionMaxLifespanRememberMe=2592000` (30 gün), `clientSessionIdleTimeout=0` ve `clientSessionMaxLifespan=0` (istemci oturumu SSO oturumundan miras alır; refresh token SSO oturumu yaşadıkça yaşar), `accessTokenLifespan=300` (erişim tokenı 5 dk; rol/grup değişikliği yeniden giriş olmadan en geç bu sürede gelir; istemci düzeyi `access.token.lifespan` ezmesi yönetilmez). Bu alanlar elle değiştirilirse sonraki uzlaştırma geri yazar. Offline oturum ayarları (`offlineSession*`, SkyApp) yönetilmez. |
| Brute force ve parola politikası (`account-center-realm-security.json`) | `bruteForceProtected=true`, `permanentLockout=false`, `failureFactor=10`, `waitIncrementSeconds=60`, `maxFailureWaitSeconds=900`, `maxDeltaTimeSeconds=43200`, `quickLoginCheckMilliSeconds=1000`, `minimumQuickLoginWaitSeconds=60`, `passwordPolicy="length(8) and notUsername and notEmail and passwordBlacklist(skylab-yaygin-parolalar.txt)"`. Kara liste imajın içindedir (`/opt/keycloak/password-blacklists/`, kaynak ve lisans `password-blacklists/README.md`): yaygın ve sızmış parolalar (NCSC 100k), Türkçe yaygın parolalar ve kulübe özgü kelimeler; büyük/küçük harf fark etmez. Listeyi taşımayan bir imajda Keycloak bu politikayı kabul etmez (uzlaştırma hata verir), politikası olan bir realm'i de okuyamaz: listeden önceki bir imaja dönmeden önce realm'in politikası `length(8) and notUsername and notEmail` yapılır (iki realm). |
| Olay saklama süresi (değerler betiğin başındaki `EVENT_RETENTION_*` sabitlerinde) | `eventsEnabled=true`, `eventsExpiration=2592000`, `adminEventsEnabled=true`, `adminEventsDetailsEnabled=true` ve realm özniteliği `adminEventsExpiration=2592000`: kullanıcı ve admin olayları 30 gün sonra silinir, admin olay ayrıntıları denetim için açık kalır (bilinçli seçim). Neden: Keycloak silinen kişinin olaylarını silmez. `CREATE`/`UPDATE` admin olayları kişinin tam temsilini (e-posta, ad, okul ve kişisel e-posta), `DELETE` kullanıcı adını, `LOGIN`/`LOGIN_ERROR` yazılan adresi tutar. Süre kapatılırsa bunlar süresiz kalır. Öznitelik, canlı öznitelik haritasının üstüne birleştirilerek yazılır. Dinleyiciler ve kaydedilen olay türleri yönetilmez. Yetki: realm PUT'u `manage-realm` ister, uzlaştırıcı kimliğinde var; `events/config` uç noktası (`manage-events`) kullanılmaz. Üretimde bu değerler 2026-09-26'dan önce elle kurulmuştu; ilk koşuda `[reconcile] realm event retention (…): unchanged` beklenir, `updated (…)` görülürse biri ayarı değiştirmiştir, not edin. Harness: `tests/event-retention.sh`. |
| Şifresiz passkey politikası (`account-center-passkey-policy.json` + ortam) | `webAuthnPolicyPasswordlessRpId=yildizskylab.com`, `webAuthnPolicyPasswordlessExtraOrigins=["https://my.yildizskylab.com"]`; entity name `SKY LAB`, ES256/RS256, resident key ve kullanıcı doğrulaması zorunlu, passkeys açık, conditional mediation; diğer alanlar Keycloak varsayılanları. Relying party id gerçekten değişiyorsa politika yazılmadan önce realm özniteliği `skylab.passkeyRpIdSwitchedAt=<ISO-8601 UTC>` kaydedilir (öznitelik haritası canlı halinin üstüne birleştirilir, başka öznitelik silinmez) ve `[reconcile] passkey relying party id switches from '…' to '…'` satırı basılır; §5'teki temizlik bu anı cutover alır. İki faktörlü (`webAuthnPolicy*`) politika yönetilmez. `attributes` taşımayan realm PUT'ları CIBA/PAR sürelerini ve cihaz kodu ömrünü (`oauth2DeviceCodeLifespan`) Keycloak varsayılanına sıfırlar (önceden de böyleydi). |
| User Profile (`account-center-user-profile.json`) | Canlı yapı korunur (gruplar, açıklamalar, mesaj anahtarları, ek öznitelikler); `firstName`, `lastName`, `email` kişi için salt okunur (`edit=[admin]`, `view=[admin,user]`); `username` izinleri olduğu gibi; `schoolEmail`, `personalEmail`, `skyNumber`, `department`, `university`, `skyMail`, `usernameChangedAt` `view=[admin,user]`, `edit=[admin]`; `clubEmail` `view=[admin,user]`, `edit=[]` (kimse düzenlemez, yalnız eklentinin `sky-club-email` ucu yazar; `email` ve kulüp alan adı `pattern` doğrulayıcısı); e-posta özniteliklerinde `email`, `usernameChangedAt` için ISO-8601 UTC `pattern` doğrulayıcısı; eksik Türkçe görünen adlar eklenir, mevcutlar korunur; `unmanagedAttributePolicy=ADMIN_VIEW` (asla `ENABLED`) |
| `account-center-account-api` kapsamı | `account-api-audience` (`account`), `account-api-core-audience` (`core`), `account-api-skynotify-audience` (`skynotify`; kişinin kendi SkyNotify uçları, uygulama içi kutu `GET /v1/me/inbox`: SkyNotify bu uçlarda rol değil `aud ∋ skynotify` ve kişi token'ı ister), `account-api-manage-account`, `account-api-view-profile`, `account-api-manage-account-links` (sabit roller), `account-api-roles` (`resource_access.account.roles`), `account-api-sky-authorization` (SPI mapper'ı `sky-authorization-mapper`: `sky_authorization.<istemci>.roles`, yalnız access token ve introspection; ID token/userinfo'da yok; `realm-management`, `broker`, `account`, `account-console`, `security-admin-console`, `admin-cli`, `*-realm` hariç; sıralı; 64 istemci / 256 rol sınırı; rol yoksa claim yok). Audience-resolve mapper yoktur; `aud` tam olarak `["account","core","skynotify"]` kalır. |
| `account-center-core-claims` kapsamı (`account-center-core-claims-mappers.json`) | `sub`, `auth_time`, `sky_session_lifetime` (`sky_session_started`/`sky_session_expires`), `sky_embed` (ayrıntı `docs/sky-handoff-api.md`) ve YTÜ üniversite/bölüm claim'leri eklendiğinden beri (§9) `university`, `department` (`oidc-usermodel-attribute-mapper`, aynı adlı kullanıcı özniteliğinden, `jsonType.label=String`, `multivalued=false`: realm'in `department_ve_university_to_jwt` kapsamıyla aynı biçim, düz metin; yalnız access token ve introspection; ID token/userinfo'da yok; öznitelik yoksa claim yok). core bu iki claim'i taşıyan her token'da kişinin üniversite, bölüm ve fakültesini yeniler ve `ytu_linked` yapar (§9). Kapsamdaki diğer mapper'lar silinir. |
| `frontend-main-core-audience`, `frontend-arge-core-audience` ve `skyforms-forms-audience` kapsamları | `frontend-main`, `frontend-arge` ve `skyforms` giriş istemcilerinin varsayılan kapsamları; access token'ın `aud`'una `core`, `core` ve `forms` ekler. Üretimde elle kuruldular, uzlaştırıcı adlarıyla devralır. İstemci realm'de yoksa uyarı yazılır ve o kalem atlanır (§0.1). |
| `skyforms-groups` kapsamı (`config/skyforms-groups-mappers.json`) | `skyforms`'un varsayılan kapsamı; tek mapper `groups` (Group Membership, `claim.name=groups`, `full.path=true`, `multivalued=true`; yalnız access token ve introspection, ID token/userinfo'da yok). Forms kenar çubuğundaki rol etiketi kişinin tam yollu gruplarını (`/UYELER/YK` gibi; core ve inscribed'ın okuduğu biçim) access token'dan okur. Realm'in `groups` kapsamı da `skyforms`'a ulaşıyorsa Keycloak çok değerli claim'i birleştirir, yol tekrarlanmaz. İstemci yoksa uyarı yazılır ve atlanır. |
| `skyapp`'te `skynotify-api-audience` kapsamı (`config/skynotify-api-audience-mappers.json`) | SkyNotify arayüzünün (`skynotify`) kendi audience kapsamı `skyapp`'in de varsayılan kapsamıdır (`reconcile_skyapp_audience`; opsiyonel kapsamlardaysa oradan çıkarılır): sky-app'in access token'ı `aud ∋ skynotify` taşır, kişinin uygulama içi kutusu (`GET /v1/me/inbox`) rol istemez. Tek mapper `skynotify-audience`; ID token'da yok |
| `skyapp-core-audience` kapsamı (`config/skyapp-core-audience-mappers.json`) | `skyapp`'in varsayılan kapsamı (`reconcile_skyapp_audience`; opsiyonel kapsamlardaysa oradan çıkarılır); tek mapper `core-audience` (`included.client.audience=core`; access token ve introspection, ID token'da yok). sky-app core'u kişinin kendi token'ıyla çağırır (`/v1/users/me`, biletler, SkyPass, yoklama, ekip sayfaları) ve core her Bearer'da `aud ∋ core` ister. `skyapp` tam kapsamlıdır; bu kapsamdan önce kodda `aud: core` yalnız bir core rolü taşıyana (Privileged gruplar) audience-resolve'dan geliyordu; rolsüz üyede ancak elle eklenmiş bir mapper verebilirdi. Aynı adlı elle kurulmuş kapsam varsa adıyla devralınır. |
| Giriş istemcilerinin dar token'ı (`frontend-main`, `frontend-arge`, `skynotify`; [ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md), [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md); §21) | Elle kurulmuş istemciler yerinde daraltılır: audience'lar varsayılan kapsamlardaki sabit mapper'lardan (sitelerde kendi `core` kapsamı ve ortak `skycms-audience`, SkyNotify'da `skynotify-api-audience` ve `skynotify-core-audience`), rol kapsamında realm rolü ve başka istemcinin rolü yok, `fullScopeAllowed=false`. Siteler tam yollu `groups`'u tutar; `groups` yazan kapsamlar yalnız `skynotify`'dan ayrılır, `skynotify`'ın grup mapper'ı silinir. İstemci yoksa uyarı yazılır ve atlanır. |
| Admin panelinin istemcisi (`admin`, sandbox'ta `superadmin`; [ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md)) | Elle kurulmuş gizli istemci yerinde daraltılır: `fullScopeAllowed=false`, `standard.token.exchange.enabled=true`, `client.session.max.lifespan=43200` (panelin istemci oturumu beni-hatırla olsa da başladığından en çok 12 saat sonra biter; istemci değeri realm'in ve beni-hatırlanın önüne geçer), rol kapsamında yalnız `core` ve `forms`'un her rolü, varsayılan kapsam `admin-panel-api-audience` (sabit `core`, `forms`, `skycms` audience'ı), yalnız SkyNotify'a token exchange için iki isteğe bağlı kapsam (`admin-panel-skynotify-audience`, `admin-panel-skynotify-roles`). Adım en son koşar. İstemci yoksa uyarı; public ise koşu ona yazmadan hata verir (§16). |
| core'un kaynak rolleri ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md), §19) | `core` istemcisinde listedeki her rol (`CORE_ROLE_DEFINITIONS`) her koşuda var edilir (yoksa açıklamasıyla oluşturulur; varsa dokunulmaz). Yazma rolleri `ADMIN` ve `YK`'ya, `global:read` `DK`'ya, `audit:read` üçüne (`/<AD>` ya da `/UYELER/<AD>`, hangileri varsa, §28) **bir kez** verilir ve rol özniteliği `skylab.seeded-group-mappings` bunu kaydeder; işaretli role sonraki koşular eşleme eklemez, hiçbir koşu eşleme ya da rol silmez. Gruba rol vermek kullanıcı yetkisi ister: uzlaştırıcı kimliği yalnız rolleri oluşturur ve işaretsiz rolleri uyarıyla bildirir; tohumlamayı operatör `KEYCLOAK_RECONCILE_ONLY=core-roles` ile yapar. `competition:manage` (`competitor:manage`'ın yeni adı, [ADR 0068](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0068-competitions-belong-to-an-event-and-score-through-strategies.md)) Privileged gruplara değil, eski rolün bulunduğu her yere bir kez verilir (§19.1). Adım admin panelinin adımından önce koşar. |
| `account-center` istemcisi | v1 sözleşmesi, `fullScopeAllowed=false` **kalır**: Keycloak Admin REST `AdminAuth.hasAppRole = user.hasRole && client.hasScope` ile yetkilendirir ve tam kapsam açıkken `client.hasScope` her rol için doğrudur; `realm-management` rolü olan bir kişinin `my.` token'ı Admin REST'te geçerli olurdu. `sky_authorization` bu yüzden kapsamdan bağımsız SPI mapper'ından gelir ve token'ın yetkisini genişletmez (harness: `view-users` sahibinin `account-center` token'ı ile `GET /admin/realms/{realm}/users` → 403; tam kapsamla 200 alırdı). Token'daki `resource_access` yalnız `account` rollerini içerir, `core` rolü taşımaz (test edilir). `account` istemci rolü scope mapping izin listesi: `manage-account`, `view-profile`, `manage-account-links` (AIA `idp_link` `client.hasScope` denetimi için). |
| `keycloak-mailer` istemcisi (Keycloak postaları SkyNotify'dan çıkar, §6) | Uzlaştırıcı **yalnız doğrular**: istemci yoksa uyarı ve çalıştırılacak komut; bayraklar (gizli, yalnız service account, standard flow / direct grant / implicit kapalı, `fullScopeAllowed=false`, `roles` varsayılan kapsamı) yanlışsa koşu hata ile durur; service account rolleri uzlaştırıcı kimliğiyle okunamadığından (kullanıcı yetkisi yok) uyarı olarak raporlanır. İstemciyi ve rolleri operatör `config/create-mailer-client.sh` ile oluşturur (§6). Gizli anahtarı Keycloak üretir, hiçbir betik yazdırmaz. |
| `core-erasure` istemcisi (hesap silme, [ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md)) | Uzlaştırıcı **yalnız doğrular** (`keycloak-mailer` gibi): istemci yoksa uyarı ve çalıştırılacak komut. Şunlardan biri sözleşmeden farklıysa koşu hata ile durur ve operatör komutunu yazar: bayraklar (gizli, yalnız service account, standard flow / direct grant / implicit kapalı, `fullScopeAllowed=false`), varsayılan kapsamlar (tam olarak `basic` ve `roles`; Keycloak'ın eklediği `service_account` hoş görülür), isteğe bağlı kapsamlar (tam olarak dört `account-erase-*`), doğrudan scope mapping (olmamalı), her erase kapsamının tek audience mapper'ı ve tek rolü, servis istemcilerinin (`skynotify`, `skycms`, `forms`, `skymail`) varlığı. Service account rolleri uzlaştırıcı kimliğiyle okunamadığından uyarı olarak raporlanır. İstemciyi, kapsamları ve rolleri operatör `config/create-erasure-client.sh` ile kurar (§11). |
| Parola formu (okul ya da kişisel e-postayla giriş, §15) | Realm tarayıcı akışı `browser plus passkey`'deki `auth-username-password-form`'un yerine aynı alt akışta, aynı öncelik ve `REQUIRED` ile `sky-username-password-form` konur; akışın geri kalanına dokunulmaz. İki formdan tam olarak biri yoksa, form `REQUIRED` değilse ya da yanındaki bir yürütmeyle aynı önceliği paylaşıyorsa koşu hiçbir şey yazmadan durur. `KEYCLOAK_PASSWORD_FORM=auth-username-password-form` Keycloak'ın formunu geri koyar. |
| Parola sıfırlamanın kişi seçme adımı (§17) | Realm'in `reset credentials` akışındaki `reset-credentials-choose-user`'ın yerine aynı öncelik ve `REQUIRED` ile `sky-reset-credentials-choose-user` konur. Keycloak'ın yerleşik akışı değiştirilemediği için realm yerleşik bir akışa bağlıysa akış bir kez `sky reset credentials` adıyla kopyalanır, adım kopyada değiştirilir, realm ancak ondan sonra kopyaya bağlanır. Durdurma kuralları parola formununkiyle aynıdır. `KEYCLOAK_RESET_CHOOSE_USER=reset-credentials-choose-user` Keycloak'ın adımını bağlı akışa geri koyar. |
| Parola sıfırlamanın OTP adımı (§17.1) | Bağlı (düzenlenebilir) sıfırlama akışının "Reset - Conditional OTP" alt akışında `reset-otp`'nin yerine aynı öncelik ve `REQUIRED` ile `auth-otp-form` konur; koşul `conditional-user-configured` aynen kalır. Durdurma kuralları parola formununkiyle aynıdır; yarıda kalmış değişim ve Admin Console'un acil yolunun bıraktığı hâl (DISABLED `reset-otp` yanında REQUIRED `auth-otp-form`) tamamlanır. Keycloak'ın yerleşik akışına dokunulmaz. `KEYCLOAK_RESET_OTP_STEP=reset` Keycloak'ın adımını geri koyar. |
| Kimlik korumaları: core sertifika rolleri, OBS `department mapper`, core'un `manage-clients` rolü | Uzlaştırıcı **dokunmaz**: kimliğinin kullanıcı ve kimlik sağlayıcısı yetkisi yoktur. Operatör `config/identity-guardrails.sh` ile uygular (§8). |
| Forms'un Privileged rolü (§28) | `forms` istemcisinde `skyforms:read-all` (DK'nın Forms okuması; forms-backend henüz okumuyor) her koşuda var edilir; SkyNotify'ınkiler gibi yalnız `DK`'ya **bir kez** verilir (operatörün `core-roles` koşusu). |
| SkyNotify'ın Privileged rolleri (§25) | `skynotify` istemcisinde `skynotify:system-mails:read` (ADMIN, YK, DK) ile `skynotify:audit:read` (yalnız DK; maskeli içeriği kimin açtığı, skymail-frontend-rewrite 32) her koşuda var edilir; `skynotify:access` ve `skynotify:mails:read` 2026-11-22'den beri DK'ya da gider (önceden tohumlanmış realm'de bir kezlik tohum eki) (yoksa açıklamasıyla oluşturulur); SkyNotify'ın kendi rolleri `skynotify:access`, `templates:read`, `lists:read`, `mails:read`, `mails:send`, `mails:write` (ADMIN, YK) ve `mails:approve` (yalnız YK) oluşturulmaz, varsa tohumlanır (`announcements:send` ve `mails:tracking:read` listeden çıktı). core'un kaynak rolleri gibi kendi Privileged gruplarına **bir kez** verilir ve `skylab.seeded-group-mappings` ile işaretlenir; tohumlamayı operatörün `KEYCLOAK_RECONCILE_ONLY=core-roles` koşusu yapar. Kişilerin diğer `skynotify:*` rolleri `/ROLLER` rol gruplarına taşınır (§26). |
| Servis hesaplarının rolleri (§20, §20.1, §20.2) | `place-service` istemcisini oluşturur (gizli, yalnız client credentials, §20.2); `forms`'a core'un beş servis rolü (`consent:record` dahil), `place-service`'e yalnız `consent:record` ile SkyNotify'ın `skynotify:access`'i ve `skynotify:mails:send`'i, `skymail-service`'e core'un `members:read`'i ile SkyNotify'ın `skynotify:access`'i ve `skynotify:notifications:send`'i, `skymail-exchange-worker`'a SkyMail'in `skymail:exchange`'i (§37), `skynotify-backend`'e core'un `audience:read`'i, `communication-preferences:read`'i, `consent:audience:read`'i ve `members:read`'i ile `realm-management`'ın `view-users` ve `view-clients`'ı, `core`'un servis hesabına SkyNotify'ın `skynotify:access`, `skynotify:mails:send`, `skynotify:lists:read`, `skynotify:lists:write`, `skynotify:tracking:withdraw`, `skynotify:news:send` rolleri ile Forms'un `skyforms:responses:read-service`'i, `skynotify-seed`'in servis hesabına `skynotify:templates:system`. Uzlaştırıcı kimliği core rollerini, `skynotify:tracking:withdraw`'u, `skynotify:news:send`'i, `skynotify:templates:system`'ı, `skyforms:responses:read-service`'i ve `skymail:exchange`'i oluşturur ve raporlar; vermeyi operatör `KEYCLOAK_RECONCILE_ONLY=service-roles` ile yapar. SkyNotify'ın öbür rolleri oluşturulmaz. Yalnız servis hesaplarının rolünü taşıyan kişi, grup, varsayılan rol ve bileşik rol bildirilir. |
| Rol grupları `/ROLLER/<UYGULAMA>-<ROL>` (§26) ve Leader gruplarının uygulama rolleri (§27) | Uzlaştırıcı **dokunmaz** (gruba rol eşlemek kullanıcı yetkisi ister). Operatör `config/role-groups.sh` ve `config/leader-app-roles.sh` (ya da `KEYCLOAK_RECONCILE_ONLY=role-groups` / `leader-app-roles`) ile kurar; kuru koşu varsayılandır, `--apply` yazar; üye hiç eklenmez. |

Ortam değişkenleri: `KEYCLOAK_PASSKEY_RP_ID` (varsayılan `yildizskylab.com`) ve
`KEYCLOAK_PASSKEY_EXTRA_ORIGINS` (virgülle ayrılmış, varsayılan
`https://my.yildizskylab.com`). Üretim Compose dosyası bunları geçmez;
`ACCOUNT_CENTER_REQUIRE_PRODUCTION_HOST=true` iken uzlaştırıcı yalnız üretim
değerlerini kabul eder. Entegrasyon fixture'ı `localhost` +
`http://localhost:18080` kullanır.

### 0.1 Giriş istemcilerinin audience kapsamları (`frontend-main`, `frontend-arge`, `skyforms`)

Keycloak'ın audience-resolve mapper'ı bir API'yi `aud`'a yalnız token o API'nin
rollerini taşıyorsa ekler. Kişilerin çoğunun API rolü yoktur; token'larında API
bulunmaz ve API 401 döner. Bu giriş istemcileri API'yi kendi varsayılan kapsamıyla
`aud`'a ekler. Kapsamlar önce üretimde (`e-skylab`) elle kuruldu.

| İstemci | Kapsam / mapper | `aud`'a eklenen | Önlediği olay |
| --- | --- | --- | --- |
| `frontend-main` (skylab-site girişi) | `frontend-main-core-audience` / `core-audience` | `core` | core her Bearer token'da `aud` içinde `core` ister ([ADR 0019](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0019-one-resource-server-per-api.md)). Site editörlerinin (ADMIN dahil) `core` rolü yoktur. Site, CMS görsel yüklemesinde (`/api/cms-media` → core `POST /v1/media`) editörün token'ını iletir; her yükleme 401 aldı. Elle kuruldu: 2026-09-25. |
| `frontend-arge` (arge girişi) | `frontend-arge-core-audience` / `core-audience` | `core` | `frontend-main` ile aynı gerekçe: CMS inscribed'a geçerken ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md)) arge'nin CMS yüklemeleri de editörün token'ıyla core `POST /v1/media`'ya gider. Elle kurulum: operatör sihirbazı (§12), bu uzlaştırıcının kuracağı biçimin aynısıyla. |
| `skyforms` (SkyForms girişi) | `skyforms-forms-audience` / `forms-audience` | `forms` | forms-backend `aud` içinde `forms` ister. Yöneticilerin `forms` rolü vardır, üyelerin yoktur: üyeler 401 aldı, SkyForms "Oturumunuzun süresi doldu" döngüsüne girdi. Elle kuruldu: 2026-09-21. |
| `skyapp` (sky-app girişi) | `skyapp-core-audience` / `core-audience` | `core` | sky-app core'u kişinin token'ıyla çağırır; `skyapp` tam kapsamlı olduğundan `core` yalnız core rolü olanın token'ına audience-resolve'dan giriyordu. Uzlaştırıcı oluşturur (`skyforms-core-audience` gibi); aynı adlı elle kurulmuş kapsam varsa adıyla devralır. |
| `skymail` (SkyMail girişi), `skynotify` (Notify girişi) | `skymail-core-audience`, `skynotify-core-audience` / `core-audience` | `core` | İki ürünün arayüzü core'un `GET /v1/users/me/shell` ucunu (uygulama başlatıcı ve profil fotoğrafı) kişinin token'ıyla çağırır (SkyMail gizli BFF'ten; `skynotify` public istemci, token tarayıcıda: `core` audience'ıyla sky-app'le aynı risk sınıfı); tam kapsamları kapalı olduğundan `core` audience-resolve'dan hiç gelmez. Uzlaştırıcı oluşturur (`skymail` adımı ve giriş istemcilerinin daraltma adımı, §21, §37). `skynotify-api-audience`'a eklenmez: o kapsamı `skyapp` da taşır. skymail-backend ve skynotify-backend `aud` içinde kendi adlarını arar, yalnız kendileri olmasını istemez. |

`frontend-main` ve `frontend-arge`'ın kapsamları 2026-10-05'ten beri giriş istemcilerinin
daraltma adımında (§21) kurulur; aynı ad, aynı mapper, aynı devralma.

Uzlaştırıcı hepsini `skyapp-account-center-audience` gibi yönetir: kapsam
`include.in.token.scope=false`, `display.on.consent.screen=false`; tek mapper
`oidc-audience-mapper`, access token ve introspection'da açık, ID token'da kapalı
(`config/frontend-main-core-audience-mappers.json`,
`config/frontend-arge-core-audience-mappers.json`,
`config/skyforms-forms-audience-mappers.json`); başka mapper silinir; kapsam istemcinin
varsayılan kapsamıdır (isteğe bağlı listedeyse oradan alınır). Kapsam ve mapper adla
bulunur, yeniden oluşturulmaz, yerinde onarılır. İstemci realm'de yoksa (sandbox'ta iki
site istemcisi de yok) uzlaştırıcı `WARNING: client <istemci> does not exist in realm <realm>;
skipped client scope <kapsam>` yazar, kapsamı kurmaz ve devam eder; istemci eklenince
sonraki koşu kurar.

`frontend-arge-core-audience` wizard'la uzlaştırıcının biçiminde kurulduğu için onu
içeren ilk üretim koşusunda beklenen satır `client scope frontend-arge-core-audience:
unchanged`'dır (Keycloak'ın mapper'a eklediği `userinfo.token.claim=false` fark sayılmaz:
karşılaştırma istenen alanların alt kümesidir).

İlk üretim koşusunda beklenen: iki `client scope ...: updated (attributes)` satırı
(Admin Console yeni kapsamı büyük olasılıkla `include.in.token.scope=true` ile kurar;
tek etkisi token'ın `scope` claim'inden bu iki adın düşmesidir). `created`, mapper
`updated` ya da `default client scope ... attached` görürseniz elle kurulan durum
beklenenden farklıymış; uzlaştırıcı düzeltmiştir, nedenini not edin. İkinci koşuda iki
satır da `unchanged` olmalıdır. Doğrulama: Admin Console → Clients → `frontend-main`
(ya da `skyforms`) → Client scopes → Evaluate, rolü olmayan bir kullanıcıyla: access
token'ın `aud`'u `core` (ya da `forms`) içerir, ID token içermez. Harness
(`tests/login-client-audiences.sh`) devralmayı, eksik istemcide atlamayı, kayma
onarımını, rolsüz bir kişinin iki token'ını ve no-op koşuyu doğrular.

## 1. Ön koşullar

1. Hesap Merkezi'nin A0b imajı (hem `["account"]` hem `["account","core"]`
   audience kümesini kabul eden doğrulayıcı) üretimde çalışıyor olmalıdır.
   Aksi halde uzlaştırma anında bütün Hesap Merkezi oturumları düşer.
2. `keycloak-mailer` istemcisi uzlaştırıcı tarafından değil, operatör
   tarafından `config/create-mailer-client.sh` ile oluşturulur (§6);
   uzlaştırıcı istemci yokken yalnız `WARNING: client keycloak-mailer does not
   exist; run: ...` yazar ve sürümü engellemez. SkyNotify'ın
   `skynotify:mails:send` istemci rolü (M1) henüz yoksa betik
   `WARNING: client skynotify lacks the roles skynotify:mails:send` yazar; rol
   oluşturulduktan sonra betik yeniden koşulur (idempotent).
3. Yedek + geri yükleme provası (`keycloak-26.7.4-upgrade-runbook.md` §1 ve
   §8) bu sürüm için yeniden yapılır; RP ID değişikliği geri alınabilir
   olmalıdır.
4. Passkey sahipleri için ön kontrol (aşağıda §2) çalıştırılır ve duyuru (§3)
   sürümden en az bir hafta önce gönderilir.

## 2. Salt okunur ön kontrol SQL'i (üretim veritabanı)

Yalnız `SELECT` içerir; `psql` ile Keycloak veritabanında (`keycloak`, şema
`public`) çalıştırılır. Çıktı kişisel veri içerdiği için yalnız operatörde
kalır; bilete, sohbete veya depoya yapıştırılmaz.

Yalnız passkey ile giren, OBS (YTÜ Microsoft) bağlantısı ve parolası olmayan
kişilerin sayısı (RP ID değişince tek giriş yolları kapanır; önce onlara
ulaşılmalıdır):

```sql
SELECT count(*) AS passkey_only_users
FROM user_entity u
JOIN realm r ON r.id = u.realm_id AND r.name = 'e-skylab'
WHERE u.enabled = true
  AND u.service_account_client_link IS NULL
  AND EXISTS (
    SELECT 1 FROM credential c
    WHERE c.user_id = u.id AND c.type = 'webauthn-passwordless')
  AND NOT EXISTS (
    SELECT 1 FROM credential c
    WHERE c.user_id = u.id AND c.type = 'password')
  AND NOT EXISTS (
    SELECT 1 FROM federated_identity f
    WHERE f.user_id = u.id AND f.identity_provider = 'OBS');
```

Aynı kişilerin iletişim listesi (yalnız operatör için):

```sql
SELECT u.username, u.email,
       count(c.id) AS passkeys,
       to_timestamp(max(c.created_date) / 1000.0) AS last_passkey_at
FROM user_entity u
JOIN realm r ON r.id = u.realm_id AND r.name = 'e-skylab'
JOIN credential c ON c.user_id = u.id AND c.type = 'webauthn-passwordless'
WHERE u.enabled = true
  AND u.service_account_client_link IS NULL
  AND NOT EXISTS (
    SELECT 1 FROM credential p
    WHERE p.user_id = u.id AND p.type = 'password')
  AND NOT EXISTS (
    SELECT 1 FROM federated_identity f
    WHERE f.user_id = u.id AND f.identity_provider = 'OBS')
GROUP BY u.username, u.email
ORDER BY u.username;
```

Geçişten etkilenecek toplam passkey sayısı (duyuru ve temizlik için):

```sql
SELECT count(*) AS passkeys_before_switch,
       count(DISTINCT c.user_id) AS passkey_holders
FROM credential c
JOIN user_entity u ON u.id = c.user_id
JOIN realm r ON r.id = u.realm_id AND r.name = 'e-skylab'
WHERE c.type = 'webauthn-passwordless';
```

Beklenen üretim değerleri (2026-09-21 tespiti): 35 passkey, `password`
kimlik bilgisi 1, OBS bağlantısı 115 kişi. Yalnız passkey ile giren kişi
sayısı sıfır değilse bu kişilere e-posta ile ulaşılır ve YTÜ hesabını
bağlamaları ya da sürümden önce parola tanımlamaları istenir.

### A6 ön kontrolü: realm varsayılan rolünün `account` bileşenleri

`kc_action=idp_link` (YTÜ hesabını `my.` üzerinden bağlama, A6) Keycloak'ın
`IdpLinkAction` denetiminden geçer: `account-center` istemcisinin
`manage-account` / `manage-account-links` scope mapping'i yetmez, **kişinin
kendisi** `account.manage-account` ya da `account.manage-account-links` rolünü
taşımalıdır (`user.hasRole`). Uzlaştırıcı bilerek realm geneline rol vermez;
token'daki roller sabit mapper'lardan gelir. Bu nedenle sürümden önce
`default-roles-e-skylab` bileşik rolünün bu rolleri içerip içermediği salt
okunur olarak yazdırılır (Keycloak konteyneri içinde, geçici yönetici
oturumuyla, önceki yayın sihirbazlarındaki gibi parola kcadm'ın kendi prompt'una):

```bash
/opt/keycloak/bin/kcadm.sh config credentials --server http://localhost:8080 \
  --realm master --user <geçici-yönetici>
/opt/keycloak/bin/kcadm.sh get roles/default-roles-e-skylab/composites -r e-skylab \
  --fields name,clientRole,containerId --format csv --noquotes
account_uuid=$(/opt/keycloak/bin/kcadm.sh get clients -r e-skylab -q clientId=account \
  --fields id --format csv --noquotes)
/opt/keycloak/bin/kcadm.sh get "roles/default-roles-e-skylab/composites/clients/$account_uuid" \
  -r e-skylab --fields name --format csv --noquotes
```

İkinci komutun çıktısında `manage-account` (Keycloak varsayılanı; bileşik
olarak `manage-account-links` içerir) ya da `manage-account-links` yoksa A6
üretimde `NOT_ALLOWED` ile durur: bu durumda ya `default-roles-e-skylab`
bileşimine `account.manage-account-links` eklenir (realm geneline yalnız
bağlantı yönetme yetkisi verir; superadmin/yönetim kararı, uzlaştırıcı
dışında) ya da A6 ertelenir. Sonuç değişiklik kaydına yazılır. Uyarı: Hesap
REST'in 403 verdiği eski üretim sapması tam olarak bu bileşenlerin eksik
olmasıydı; entegrasyon fixture'ı aynı sapmayı bilerek üretir.

## 3. Duyuru metni

Konu: SKY LAB hesabınızdaki passkey'i yeniden kaydetmeniz gerekiyor

> Merhaba,
>
> SKY LAB kimlik sistemi <tarih> tarihinde tek bir passkey'in hem
> `e.yildizskylab.com` hem `my.yildizskylab.com` üzerinde çalışmasını sağlayan
> yeni güvenlik ayarına geçiyor. Bu geçişle birlikte <tarih> öncesinde
> kaydettiğiniz passkey'ler teknik olarak geçersiz kalacak; cihazınızda
> görünmeye devam etseler bile giriş için kullanılamayacaklar.
>
> Yapmanız gereken: geçişten sonra <https://my.yildizskylab.com> adresine YTÜ
> Microsoft hesabınız ya da parolanızla girin, **Güvenlik** sayfasından yeni bir
> passkey ekleyin ve eski passkey'i cihazınızın parola yöneticisinden silin.
> Eski passkey kayıtlarını biz de sistemden kaldıracağız.
>
> YTÜ hesabınız bağlı değilse ve parolanız yoksa geçişten önce
> <https://my.yildizskylab.com> üzerinden YTÜ hesabınızı bağlayın; aksi halde
> geçiş sonrasında giriş yapamazsınız. Sorunuz için <destek adresi>.
>
> SKY LAB WebLab

## 4. Üretim sırası

1. Yedek alın, geri yükleme provasını kaydedin (§1.3).
2. Yeni imaj digest'i ile `keycloak` servisini dağıtın; `/health/ready`
   yeşil olduktan sonra `keycloak-config` işini bir kez çalıştırın:

   ```bash
   docker compose -f docker-compose.yml run --rm --no-deps keycloak-config
   ```

   Günlükte ilk koşuda beklenen satırlar: `passkey relying party id switches
   from '(empty)' to 'yildizskylab.com': realm attribute
   skylab.passkeyRpIdSwitchedAt=<an> recorded` (bu an §5'teki temizliğin
   cutover'ıdır; değişiklik kaydına yazın), ardından `updated`: passwordless
   passkey policy (rpId, extraOrigins), brute force protection and password
   policy, user profile, protocol mappers
   of scope account-center-account-api (`+account-api-core-audience`,
   `+account-api-manage-account-links`, `+account-api-sky-authorization`,
   `~account-api-audience`; canlı audience mapper'larda `userinfo.token.claim`
   anahtarı yoktur, bir kez tamamlanır), protocol mappers of scope
   skyapp-account-center-audience (`~account-center-audience`, aynı neden),
   account role scope mappings (`+manage-account-links`). `client
   account-center` satırı `unchanged` olmalıdır (`fullScopeAllowed=false` v1'den
   beri böyledir; `updated (fullScopeAllowed)` görürseniz biri istemciyi elle
   açmıştır, nedenini bulun). `keycloak-mailer`
   için `WARNING: client keycloak-mailer does not exist; run: ...` beklenir
   (§6'daki betik çalıştırılana kadar). Realm oturum/giriş/tema ve required
   action satırları `unchanged` olmalıdır. Günlüğü (gizli anahtar içermez)
   değişiklik kaydına ekleyin.
3. Aynı işi ikinci kez çalıştırın; her `[reconcile]` satırı `unchanged`,
   `asserted` ya da `verified` olmalıdır (tek kabul edilen uyarı, uzlaştırıcı
   kimliğinin `keycloak-mailer` service account rollerini okuyamadığını
   söyleyen satırdır). Bir satır hâlâ `updated` diyorsa durun ve nedenini
   bulun; bu, dış bir aracın aynı alanı yazdığı anlamına gelir.
4. Token sözleşmesini gerçek bir token üretmeden doğrulayın: Admin Console →
   Clients → `account-center` → Client scopes → Evaluate → bir kullanıcı seçin
   → Generated access token. Beklenen: `aud` tam olarak `account` ve `core`,
   `sky_authorization.<istemci>.roles` altında kişinin uygulama rolleri
   (`realm-management` gibi yönetim istemcileri asla), `resource_access`
   altında yalnız `account`, `realm_access` yok; Clients → `account-center` →
   Client scopes sekmesinde "Full scope allowed" kapalı. Ardından
   `my.yildizskylab.com` üzerinde yeni bir giriş yapın; Hesap Merkezi
   günlüğünde `token_audience_legacy` olayı görülmemelidir (A0b).
5. Passkey doğrulaması: Touch ID ile `e.yildizskylab.com` üzerinde yeni bir
   passkey kaydedin, çıkış yapıp passkey ile girin; aynı passkey'in
   `my.yildizskylab.com` girişinde de çalıştığını doğrulayın (sürüm kanıtı,
   `keycloak-26.7.4-upgrade-runbook.md` "Known gates").
6. Brute force ve parola politikasını doğrulayın: Realm settings → Security
   defenses → Brute force detection (10 deneme, 1 dk artan bekleme, en çok 15
   dk, 12 saat sıfırlama) ve Authentication → Policies → Password policy.
7. User Profile'ı doğrulayın: Realm settings → User profile; `email`
   kişi tarafından düzenlenemez, yedi SKY LAB özniteliği görünür,
   Unmanaged attributes = "Only administrators can view".
8. `keycloak-mailer` istemcisini `config/create-mailer-client.sh` ile
   oluşturun, uzlaştırıcıyı bir kez daha çalıştırıp `client keycloak-mailer:
   verified` satırını görün ve gizli anahtarı SkyNotify sağlayıcısı için teslim edin (§6).

## 5. Geçiş sonrası eski passkey temizliği

Eski RP ID'ye bağlı passkey'ler hiçbir zaman doğrulanamaz; giriş sayfasında
ölü passkey teklif edilmemesi için duyuru süresi dolduktan sonra silinir.
`config/cleanup-legacy-passkeys.sh` imajın içindedir, varsayılanı kuru
koşudur (`--dry-run`), yalnız sayı basar (kullanıcı adı, kimlik bilgisi
kimliği, gizli anahtar yazmaz) ve `--apply` verilmeden hiçbir şeyi silmez.
Cutover, uzlaştırıcının geçiş anında yazdığı realm özniteliği
`skylab.passkeyRpIdSwitchedAt` değeridir ve varsayılan olarak oradan okunur
(`cutoverSource=realmAttribute`). `--cutover` yalnız bu ana eşit ya da daha
erken bir zaman olabilir; daha geç bir değer açık bir hata ile reddedilir
(geçişten sonra kaydedilen passkey'ler geçerlidir, silinmemelidir), gelecek
zaman damgası reddedilir, öznitelik yoksa (geçiş bu sürümden önce yapılmışsa)
`--cutover` zorunludur ve RP ID hâlâ boşsa betik durur. Silme hataları
sayılır (`passkeysDeleteFailed`), özet yine basılır ve betik sonda sıfır dışı
çıkar; yeniden `--apply` yalnız kalanları siler.

Silmeden önce core-backend'de hesap güvenliği bildirimleri kapatılır. core,
Keycloak'ın yönetici olaylarını okur ve bir yönetici birinin passkey'ini
silince o kişiye haber verir; kapatılmazsa silinen her passkey için sahibine
ayrı bir bildirim gider, üst sınır yoktur. `SECURITY_NOTIFICATION=off` yapılır,
`KEYCLOAK_CONSOLE_AUDIT` açık kalır: o da kapatılırsa ya da yalnız o
kapatılırsa core son 24 saatin olaylarını sonradan okuyup haber verir. Betik
core'un ayarını göremez; `--apply` yalnız bildirimlerin kapatıldığını bildiren
`--notices-off` ile birlikte siler, tek başına reddedilir. Betik bittikten sonra
core'un okuma aralığı kadar, en az iki dakika beklenir, sonra bildirimler
yeniden açılır. Aralık core-backend'in `KEYCLOAK_CONSOLE_AUDIT_INTERVAL`
ayarıdır (yazılı değilse 1 dakika, en çok 10 dakika). core silmeleri bildirim
kapalıyken okumadan açılırsa her silme yine tek tek bildirilir. Arada yapılan
hesap değişiklikleri sonradan bildirilmez.

Uzlaştırıcı istemcisinin kullanıcı yetkisi yoktur; betik geçici bir yönetici
hesabıyla (bootstrap adımındaki gibi, `KEYCLOAK_ADMIN_REALM=master`) çalışır.
Parola kcadm'ın kendi terminalinde sorulur; `KEYCLOAK_CLEANUP_ADMIN_PASSWORD`
yalnız entegrasyon harness'inde (`SKY_HARNESS=1`) kabul edilir, üretimde
parola argv'den geçmez.

```bash
# 1) Yeni bir veritabanı yedeği + geri yükleme provası (§1.3)
# 2) Kuru koşu: cutover=<skylab.passkeyRpIdSwitchedAt> satırını ve sayıları değişiklik kaydına ekleyin
docker compose -f docker-compose.yml run --rm --no-deps -it \
  -e KEYCLOAK_ADMIN_REALM=master \
  -e KEYCLOAK_CLEANUP_ADMIN_USERNAME=<geçici-yönetici> \
  --entrypoint /opt/keycloak/config/cleanup-legacy-passkeys.sh \
  keycloak-config

# 3) core-backend'de SECURITY_NOTIFICATION=off (KEYCLOAK_CONSOLE_AUDIT açık kalır), yeni ayarla çalıştığını görün
# 4) Uygulama: passkeysDeleted sayısı kuru koşudaki passkeysBeforeCutover ile aynı, passkeysDeleteFailed=0 olmalıdır
docker compose -f docker-compose.yml run --rm --no-deps -it \
  -e KEYCLOAK_ADMIN_REALM=master \
  -e KEYCLOAK_CLEANUP_ADMIN_USERNAME=<geçici-yönetici> \
  --entrypoint /opt/keycloak/config/cleanup-legacy-passkeys.sh \
  keycloak-config --apply --notices-off

# 5) KEYCLOAK_CONSOLE_AUDIT_INTERVAL kadar (en az iki dakika) bekleyip SECURITY_NOTIFICATION=on
# 6) Geçici yöneticiyi kaldırın (bootstrap runbook'undaki gibi)
```

Çıktı satırları: `realm=… relyingPartyId=… cutover=… cutoverSource=…
mode=…`, `usersScanned`, `usersWithPasskeys`, `usersWithLegacyPasskeys`,
`usersLeftWithoutPasskeys` (bütün passkey'leri eski olan kişiler; yeniden
kayıt duyurusunun hedef kitlesi), `passkeysTotal`, `passkeysBeforeCutover`,
`passkeysDeleted`, `passkeysDeleteFailed`. Silme Admin REST
`DELETE users/{id}/credentials/{credentialId}` ile yapılır ve her silme
`REMOVE_CREDENTIAL` yönetici olayı bırakır. Entegrasyon harness'i aynı akışı
gerçek bir geçiş etrafında çalıştırır: geçişten önce kaydedilen passkey
silinir, geçişten sonra kaydedilen kalır, geç `--cutover` reddedilir, silme
hatası sıfır dışı çıkışla raporlanır.

## 6. `keycloak-mailer` istemcisinin oluşturulması ve gizli anahtarın teslimi

Uzlaştırıcı kimliğinin kullanıcı yetkisi yoktur (`manage-users` bilerek
verilmez: parola sıfırlama ve kullanıcı silme gücü, gizli anahtarı sunucuda
duran bir istemciye ait olmamalıdır). Bu yüzden `keycloak-mailer` istemcisini,
`roles` varsayılan kapsamını ve service account'un `skynotify:access` +
`skynotify:mails:send` rollerini operatör, imajdaki idempotent
`config/create-mailer-client.sh` betiğiyle oluşturur. Betik varsayılan olarak
kuru koşudur (istemci henüz yokken de istemci, `roles` kapsamı ve rol
adımlarının tamamını sayar), `--apply` ile uygular; yönetici parolası kcadm'ın
kendi prompt'una yazılır (önceki yayın sihirbazlarındaki gibi), betikten geçmez
(`KEYCLOAK_MAILER_ADMIN_PASSWORD` yalnız `SKY_HARNESS=1` ile kabul edilir,
aksi halde betik durur); gizli anahtarı yazdırmaz; `skynotify` rolleri yoksa
uyarır, asla oluşturmaz; rol listesi dışındaki atamaları kaldırır.

```bash
# Kuru koşu: planı gösterir, hiçbir şey yazmaz
docker compose -f docker-compose.yml run --rm --no-deps -it \
  --entrypoint /opt/keycloak/config/create-mailer-client.sh \
  keycloak-config --admin-user <geçici-yönetici>

# Uygulama
docker compose -f docker-compose.yml run --rm --no-deps -it \
  --entrypoint /opt/keycloak/config/create-mailer-client.sh \
  keycloak-config --admin-user <geçici-yönetici> --apply

# Doğrulama: uzlaştırıcı "client keycloak-mailer: verified" yazmalı
docker compose -f docker-compose.yml run --rm --no-deps keycloak-config
```

Keycloak gizli anahtarı üretir; hiçbir betik bu değeri yazdırmaz. Yetkili
operatör değeri bir kez, kabuk geçmişi ve terminal kaydı kapalıyken okur ve
SkyNotify sağlayıcısının okuyacağı gizli dosyaya (`SKYNOTIFY_CLIENT_SECRET` dosya
bağı) yazar:

```bash
# Keycloak konteyneri içinde, geçici yönetici oturumuyla
/opt/keycloak/bin/kcadm.sh config credentials --server http://localhost:8080 \
  --realm master --user <geçici-yönetici>
client_id=$(/opt/keycloak/bin/kcadm.sh get clients -r e-skylab -q clientId=keycloak-mailer \
  --fields id --format csv --noquotes)
/opt/keycloak/bin/kcadm.sh get "clients/$client_id/client-secret" -r e-skylab
```

Döndürme: Admin Console'dan yeni anahtar üretilir, SkyNotify sağlayıcısının
gizli dosyası güncellenir, Keycloak yeniden başlatılır; eski değer geçersiz
kalır. `keycloak-mailer` service account'ının yalnız `skynotify:access` ve
`skynotify:mails:send` rollerini taşıdığı token'ın `resource_access` alanından
doğrulanır (entegrasyon testi aynı kontrolü yapar).

## 7. Geri dönüş

SKY LAB parola formunun geri dönüşü imajdan **önce** yapılır: §15'teki
`KEYCLOAK_PASSWORD_FORM=auth-username-password-form` koşusu. Akış
`sky-username-password-form`'u gösterirken 1.14.0'dan eski bir imaja dönülürse realm'in
bütün parolalı girişleri durur.

Parola sıfırlamadaki kişi seçme adımının geri dönüşü de imajdan **önce** yapılır: §17'deki
`KEYCLOAK_RESET_CHOOSE_USER=reset-credentials-choose-user` koşusu. Bağlı akış
`sky-reset-credentials-choose-user`'ı gösterirken 1.15.0'dan eski bir imaja dönülürse
"Şifremi unuttum" isteklerinin hepsi hata verir. 1.14.0'a dönülecekse yalnız bu bayrak,
1.14.0'dan da eskiye dönülecekse iki bayrak aynı koşuda verilir. Her imajda çalışan acil yol:
Admin Console'dan realm'in Reset credentials flow bağlantısını yerleşik `reset credentials`'a
geri almak (§17).

Sıfırlamanın OTP adımının (§17.1) geri dönüşü imaja bağlı değildir: `auth-otp-form` ve
`reset-otp` Keycloak'ın kendi adımlarıdır, her imajda vardır. `KEYCLOAK_RESET_OTP_STEP=reset`
koşusu istendiği zaman yapılır.

Group overage mapper'ı (`sky-group-overage-mapper`, SPI 1.16.0, [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md)) da imajdan **önce** geri
alınır: 1.16.0'dan eski bir imaja dönmeden önce, onu kullanan her istemcide
`sky-group-overage-mapper` yerleşik Group Membership mapper'ına geri çevrilir; yoksa Keycloak eksik
mapper'ı sessizce atlar ve token'lar `groups` claim'ini kaybeder.

Uzlaştırma oturumunun (tek JVM'de kcadm okumaları, yazmaları ve ReconcileJson, README) geri dönüşü imaj
gerektirmez: aynı imajla koşuya `KEYCLOAK_RECONCILE_SESSION=off` verilir; her kcadm ve ReconcileJson
çağrısı yine kendi JVM'ini açar (eski davranış, yalnız yavaş). Oturum koşu ortasında ölürse koşu
yeni bir istek göndermeden exit 1 ile durur (o anki yazmanın Keycloak'a ulaşıp ulaşmadığı bilinmez;
yazmalar yakınsar); aynı koşu `KEYCLOAK_RECONCILE_SESSION=off` ile yeniden yapılır. Aynı oturumu kullanan operatör betikleri (`config/app-assignments.sh`, `role-groups.sh`,
`dk-read-only.sh`, `master-console.sh`, `leader-app-roles.sh`, site ve CMS betikleri, README;
uzlaştırıcının `app-assignments`, `tohum-atamalar`, `role-groups` ve `leader-app-roles` adımlarında
betik değişkeni ortamdan alır) için de geri dönüş aynıdır:
`docker exec -e KEYCLOAK_RECONCILE_SESSION=off …`.

Realm ayarları için ayrı bir geri dönüş yolu yoktur; önceki imaj digest'i ile
eski uzlaştırıcı çalıştırıldığında RP ID yeniden boşalır (Keycloak passwordless
politikayı her yazımda bütünüyle yeniden kurar) ve `account-center` istemcisi
v1 sözleşmesine döner (`sky-authorization-mapper` eski imajda bulunmadığından
`account-api-sky-authorization` mapper'ı silinir), ancak brute force, parola
politikası, User Profile, `skylab.passkeyRpIdSwitchedAt` özniteliği ve
`keycloak-mailer` eski uzlaştırıcı tarafından yönetilmediği için olduğu gibi
kalır. Tam geri dönüş §1.3'teki veritabanı yedeğinin geri yüklenmesidir; geri
yüklemeden sonra yeni RP ID ile kaydedilmiş passkey'ler kaybolur. `keycloak-mailer`
istemcisi uzlaştırıcıya bağlı değildir; gerekirse Admin Console'dan silinir.

## 8. Kimlik korumaları: core sertifika rolleri, OBS bölüm eşlemesi, core'un en az yetkisi

`config/identity-guardrails.sh` imajın içindedir ve uzlaştırıcının yapamadığı
üç işi bu sırayla yapar. Uzlaştırıcı kimliğinin kullanıcı yetkisi
(`manage-users`) ve kimlik sağlayıcısı yetkisi (`manage-identity-providers`,
okumak için bile `view-identity-providers`) yoktur; bu yüzden betik
`create-mailer-client.sh` gibi geçici bir yöneticiyle çalışır. Varsayılanı
kuru koşudur (planı `would ...` satırlarıyla basar, hiçbir şey yazmaz);
`--apply` uygular; ikinci koşu hiçbir şey yazmaz ve hiçbir admin olayı
üretmez. Yönetici parolası kcadm'ın kendi prompt'una yazılır
(`KEYCLOAK_GUARDRAILS_ADMIN_PASSWORD` yalnız `SKY_HARNESS=1` ile kabul
edilir). core'un istemci kimliği `--core-client` ya da
`KEYCLOAK_CORE_CLIENT_ID` ile değişir (varsayılan `core`).

1. **core'un sertifika rolleri.** `core` istemcisinde
   `certificate:template:manage`, `certificate:binding:manage`,
   `certificate:issue` ve `certificate:revoke` yoksa oluşturulur (core'un
   kendisinin oluşturduğu gibi açıklamasız). Var olanlara dokunulmaz. core
   artık bu rolleri kendisi oluşturmaz; açılışta yalnız okur ve eksik rol varsa
   bu betiği adıyla gösteren bir uyarı basar.
2. **OBS `department mapper` → `syncMode=FORCE`.** Kişiler bölüm
   değiştirdiği için bölüm her YTÜ Microsoft girişinde Microsoft Graph'tan
   yeniden okunur. SPI 1.13.1'deki `microsoft-department-mapper` `FORCE`'da
   her girişte günceller; `LEGACY`'de (IdP'nin `LEGACY` modunu izleyen
   `INHERIT` dahil) eskisi gibi yalnız boş bölümü doldurur. Graph'a
   ulaşılamazsa, token yoksa ya da Graph boş dönerse kayıtlı bölüm silinmez.
   IdP yoksa adım atlanır (`identity provider OBS does not exist ...
   skipped`); o adla eşleme yoksa uyarı basılır. Aynı adla birden fazla eşleme
   ya da farklı türde bir eşleme varsa hiçbir şey yazılmaz, betik sonda sıfır
   dışı çıkar. IdP'nin kendisine ve diğer eşlemelere (`school-email-importer`,
   `university`) dokunulmaz.
3. **`service-account-core`'dan `manage-clients` kaldırılır**, diğer
   `realm-management` rolleri (`view-clients`, `query-clients`,
   `manage-users` ...) kalır. [ADR 0048](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md) core'a `manage-clients` vermeyi
   reddetti: bu rol core'un her istemcinin yönlendirme adreslerini ve gizli
   anahtarlarını yeniden yazabilmesi demektir. core bu rolü yalnız 1. adımdaki
   rolleri oluşturmak için kullanıyordu (`POST /clients/{id}/roles`); rolleri,
   rol sahiplerini ve istemcileri okumak `view-clients`/`query-clients` ile
   çalışır. Bu adım yalnız 1. adım dört rolün de var olduğunu doğruladıktan
   sonra çalışır. Rol bir bileşik rol (ör. `realm-admin`) ya da grup üzerinden
   hâlâ geliyorsa betik bunu yazar ve sıfır dışı çıkar; o kaynak elle
   kaldırılır.

### Üretim sırası

1. Bu betiği ve SPI 1.13.1'i taşıyan Keycloak sürümü yayımlanır (production
   dalı, Dokploy yeniden dağıtımı; `/health/ready` yeşil).
2. Sunucuda, geçici bir master yöneticisiyle önce
   kuru koşu, çıktı kontrol edildikten sonra uygulama. Üretim Keycloak'ı bir
   Dokploy Application'ıdır; betik çalışan konteynerin içinde koşar:

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab "$kc" \
     /opt/keycloak/config/identity-guardrails.sh --admin-user <geçici-yönetici>
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab "$kc" \
     /opt/keycloak/config/identity-guardrails.sh --admin-user <geçici-yönetici> --apply
   ```

   Compose ile çalışan bir ortamda aynı iş:
   `docker compose -f docker-compose.yml run --rm --no-deps -it --entrypoint
   /opt/keycloak/config/identity-guardrails.sh keycloak-config --admin-user
   <geçici-yönetici> [--apply]`.

   Kuru koşuda beklenen: eksik sertifika rolleri için `would create client
   role ... on core`, `would set sync mode of identity provider OBS mapper
   'department mapper' from INHERIT to FORCE`, `would remove realm-management
   role manage-clients from service-account-core`, kalan rollerin listesi
   (`view-clients` ve `query-clients` içinde olmalı). Uygulamadan sonra kuru
   koşu `dry run: 0 change(s) pending` demelidir. Üç adım tek koşuda
   uygulanır: `manage-clients`'ın kaldırılması hâlâ eski core çalışırken de
   güvenlidir, çünkü eski core yalnız eksik rolü oluşturmaya çalışır ve betik
   rolü ancak dört rolün var olduğunu doğruladıktan sonra kaldırır; eski core
   yeniden başlarsa rolleri yalnız okur. Ayrı bir ikinci koşu gerekmez.
3. core'un salt okunur rol denetimini taşıyan sürümü yayımlanır.
4. core'un açılış günlüğünde `certificate client roles` ile başlayan bir
   uyarı olmamalıdır. Bir YTÜ hesabıyla giriş yapıldıktan sonra Admin Console
   → Users → kişi → Attributes'ta `department` Graph'taki değeri gösterir.
5. Geçici yönetici kaldırılır.

Geri dönüş: `department mapper` Admin Console'dan `INHERIT`'e alınır
(bölüm yalnız boşsa doldurulur). `manage-clients` geri verilmez; core'un
yeni sürümü ona ihtiyaç duymaz. Oluşturulan roller zararsızdır ve kalır.

## 9. Hesap Merkezi token'ında YTÜ üniversite ve bölüm claim'leri

Üniversite ve bölüm YTÜ Microsoft girişini izler. OBS `department mapper`
her girişte bölümü yeniler (§8); core, `university` ve `department`
claim'lerini taşıyan her token'da kişinin üniversite, bölüm ve fakültesini
yeniler ve `ytu_linked` yapar. Diğer istemciler bu claim'leri realm'in
`department_ve_university_to_jwt` kapsamından alır. `account-center`'ın
varsayılan kapsamları ise bilerek yalnız `account-center-account-api` ve
`account-center-core-claims`'tir (`fullScopeAllowed=false`, en az claim).
Bu yüzden yalnız `my.yildizskylab.com` kullanan bir kişi core'daki kaydını
hiç yenilemiyordu.

Uzlaştırıcı artık `account-center-core-claims` kapsamına iki mapper ekler
(`config/account-center-core-claims-mappers.json`): `university` ve
`department`. İkisi de `oidc-usermodel-attribute-mapper`'dır ve aynı adlı
kullanıcı özniteliğini aynı adlı claim'e yazar.

- **Biçim:** `jsonType.label=String`, `multivalued=false`. Bu, realm'deki
  `department_ve_university_to_jwt` kapsamıyla aynıdır (2026-09-21
  gerçekleri): claim düz bir metindir. core hem metni hem diziyi okur.
- **Yüzeyler:** yalnız access token ve introspection cevabı. core kişiyi
  Hesap Merkezi'nin access token'ından okur. ID token ve userinfo'da yoktur:
  Hesap Merkezi bu alanları token'dan değil core'un `ytuLinked` görünümünden
  okur, oturumunda sakladığı ID token da küçük kalır. Kapsamdaki diğer
  mapper'lar da introspection'a yazar.
- **Öznitelik yoksa claim yoktur.** core boş bir değeri değişiklik diye
  okumaz ve YTÜ bağlantısı olmayan kişiyi bağlı saymaz.
- `department_ve_university_to_jwt` kapsamının kendisi `account-center`'a
  eklenmez. Uzlaştırıcı varsayılan kapsamları tam bir küme olarak uygular;
  o kapsamın ID token ve userinfo ayarları uzlaştırıcının dışında elle
  değişebilir.

Uzlaştırıcı mapper'ları ada göre eşler. Eksik olanı oluşturur, farklı olanı
yeniden yazar, kapsamda listede olmayan mapper'ı siler. Değişmeyen koşu
hiçbir şey yazmaz. Entegrasyon testi şunları kanıtlar:

- mapper sözleşmesini;
- silinen `university` mapper'ının yeniden oluşturulmasını ve çok değerli ID
  token claim'ine kaymış `department` mapper'ının onarılmasını;
- boş koşunun hiçbir admin olayı üretmemesini;
- öznitelikleri olan bir kişinin `account-center` access token'ında ve core'un
  introspection cevabında iki düz metin claim'i, ID token ve userinfo'da
  hiçbirini;
- özniteliği olmayan kişinin token'ında hiçbir claim olmamasını.

### Üretim sırası

1. Bu mapper'ları taşıyan Keycloak sürümü yayımlanır. `main` tek squash
   commit'le `production`'a alınır, `keycloak-production` ortamındaki Touch ID
   onay değişkenleri o commit'e bağlanır, release iş akışı imajı yayımlar, yayın
   betiği digest'le dağıtır. `/health/ready` yeşil olmalıdır. Uzlaştırıcı imajın
   içindedir; imaj değişmeden `reconcile-account-center.sh` eski mapper
   listesini uygular.
2. Sunucuda uzlaştırıcı, Hesap Merkezi sürüm
   sihirbazlarındaki gibi çalışan üretim Keycloak konteynerinin içinde bir kez
   koşar. Kapsamlı uzlaştırıcı istemcisinin gizli anahtarı yalnız stdin'den
   geçer, ekrana basılmaz:

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   sudo cat <config-client.secret dosyası> | docker exec -i "$kc" sh -eu -c '
     IFS= read -r KEYCLOAK_CONFIG_CLIENT_SECRET; export KEYCLOAK_CONFIG_CLIENT_SECRET
     export KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 KEYCLOAK_REALM=e-skylab
     export ACCOUNT_CENTER_BASE_URL=https://my.yildizskylab.com ACCOUNT_CENTER_REQUIRE_PRODUCTION_HOST=true
     export KEYCLOAK_PASSKEY_RP_ID=yildizskylab.com KEYCLOAK_PASSKEY_EXTRA_ORIGINS=https://my.yildizskylab.com
     exec /opt/keycloak/config/reconcile-account-center.sh'
   ```

   Beklenen tek değişiklik satırı
   `[reconcile] protocol mappers of scope <id>: updated (+university +department)`.
   Diğer satırlar `unchanged`, `asserted` ya da `verified` olmalıdır;
   `keycloak-mailer` rol uyarısı beklenir.
3. Aynı komutu ikinci kez çalıştırın. Hiçbir `[reconcile]` satırı `updated`
   dememelidir.
4. Admin Console → Clients → `account-center` → Client scopes → Evaluate'te
   YTÜ bağlantılı bir kişi seçin. Generated access token `university` ve
   `department`'ı düz metin olarak taşımalıdır; Generated ID token ve
   Generated user info taşımamalıdır. YTÜ bağlantısı olmayan bir kişinin
   token'ında ikisi de olmamalıdır. Ardından o YTÜ bağlantılı kişi yalnız
   `my.yildizskylab.com`'a girdiğinde core'daki kaydında `ytu_linked=true`
   olur, üniversite/bölüm/fakülte güncellenir.

Geri dönüş: bir önceki imaj yeniden dağıtılır ve uzlaştırıcı yeniden
çalıştırılır. Eski mapper listesi `university` ve `department`'ı kapsamdan
siler. core'daki kayıtlar kalır; kişi başka bir istemciyle girdiğinde yine
yenilenir.

## 10. Eski birincil adresin kişisel e-posta olarak devralınması (A1c)

v2'den önce konmuş bir Keycloak `email`'i okul adresi değilse ve kişinin hiç
`personalEmail`'i yoksa (**eski birincil**) `my./email` sayfası "henüz kişisel
e-posta eklemedin" derken hemen altında o adresi birincil olarak gösteriyordu.
Üretimde (2026-09-25, salt okunur sayım) 48 kişi böyle: 44 gmail.com, 1 hotmail,
3 başka alan adı, hiçbiri okul alan adında değil; 45'inde `emailVerified=true`
(Keycloak'ın kayıttaki doğrulama linki), 47'si OBS'ye bağlı, 1'inin okul adresi
yok. Karar: link ile doğrulanmış olanlar doğrudan kişisel e-posta olarak
devralınır; doğrulanmamış olanlar mevcut e-postaya kodla doğrulama akışıyla kanıtlar (Hesap
Merkezi o adres için "kodla doğrula" sunar).

`config/adopt-legacy-personal-email.sh` imajın içindedir ve §8'deki betiklerin
düzenindedir: varsayılanı kuru koşudur (yalnız sayılar, hiçbir şey yazmaz),
`--apply` yazar, ikinci koşu hiçbir şey yazmaz ve hiçbir admin olayı üretmez.
Yönetici parolası kcadm'ın kendi prompt'una yazılır
(`KEYCLOAK_LEGACY_EMAIL_ADMIN_PASSWORD` yalnız `SKY_HARNESS=1` ile kabul edilir).
**Çıktı yalnız sayıdır**: hiçbir adres, kullanıcı adı ya da kimlik basılmaz; adres
ve kimlikler yalnız konteynerin içindeki özel geçici dizinde durur ve çıkışta
silinir.

Seçilen kişi: service account değil; `email` dolu; `emailVerified=true`;
`email` okul adresine (`schoolEmail`, büyük/küçük harf duyarsız) eşit değil;
`personalEmail` yok; adres `yildiz.edu.tr` ya da herhangi bir alt alan adında
(`std.yildiz.edu.tr` dahil) değil. Böyle bir kişiye sky-account'un
`email/confirm`'ünün yazdığının aynısı yazılır, üstelik aynı Java koduyla
(`com.skylab.account.PersonalEmailProof`, imajdaki SPI jar'ından çağrılır):

- `personalEmail` = adres, kırpılmış ve `Locale.ROOT` ile küçük harf;
- `personalEmailVerifiedAt` = yazma anı, ISO-8601 UTC, tam saniye
  (ör. `2026-09-25T10:15:30Z`).

`email` ve `emailVerified`'a dokunulmaz: adres birincil kalır, `GET identity`
`primary: "personal"` ve `personalEmailVerified: true` okur. Hesabın diğer
alanları ve öznitelikleri olduğu gibi geri yazılır (yazmadan hemen önce hesap
yeniden okunur; o arada değişmişse atlanır ve `changedSinceScan` sayılır).

Devralınmayan, yalnız sayılanlar:

- `unverified`: Keycloak'ın doğrulamadığı eski birincil. Kişi `my./email`'de
  "kodla doğrula" ile kanıtlar; kod doğrulanınca adres kişisel e-posta olur,
  birincil kalır ve Keycloak onu doğrulanmış işaretler.
- `schoolDomain`: okul alan adındaki adres; okul adresi kişisel e-posta olamaz.
- `clubDomain`: kulüp alan adındaki (`yildizskylab.com` ve alt alan adları) adres; kulüp adresi
  kişisel e-posta olamaz ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md) 2026-12-03 eki). Satırın sonunda; SPI 1.30.0'dan önceki imajlar
  basmaz.
- `taken`: adres başka bir kişide (`email`, `schoolEmail`, `personalEmail` ya da
  `clubEmail`, büyük/küçük harf duyarsız).
- `duplicate`: aynı adres iki kişinin kişisel e-postası olacaktı; ikisi de
  atlanır. (`duplicateEmailsAllowed=false` olan realm'de pratikte oluşmaz.)

`taken` ve `duplicate` elle karar ister; betik bunları sayar ama sıfır dışı
çıkmaz. Yazma hatası olursa ya da uygulamadan sonraki yeniden taramada hâlâ
devralınacak kişi kalırsa betik sıfır dışı çıkar; `--apply` yeniden
çalıştırılabilir, devralınmış hesaplar yeniden yazılmaz. Yazma, Keycloak'ın
hesabın tamamını User Profile kurallarıyla yeniden doğrulaması demektir; bir
hesap bu yüzden reddedilirse (ör. v2'den önce kalmış ve artık izin verilmeyen
bir karakter taşıyan ad) yeniden koşu onu da reddeder. Betik kimlik basmadığı
için o hesap `failed` sayısıyla görünür; kişi "Kodla doğrula" ile aynı sonuca
kendisi ulaşabilir.

### Üretim sırası

1. Bu betiği ve SPI 1.13.2'yi taşıyan Keycloak sürümü yayımlanır (production
   dalı, Dokploy yeniden dağıtımı; `/health/ready` yeşil). 1.13.2 aynı zamanda
   `email/change-request`'in eski birincili kabul etmesini getirir.
2. Sunucuda, §8'deki gibi geçici bir master
   yöneticisiyle önce kuru koşu, sayılar kontrol edildikten sonra uygulama:

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab "$kc" \
     /opt/keycloak/config/adopt-legacy-personal-email.sh --admin-user <geçici-yönetici>
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab "$kc" \
     /opt/keycloak/config/adopt-legacy-personal-email.sh --admin-user <geçici-yönetici> --apply
   ```

   Kuru koşuda beklenen (2026-09-25 sayımına göre): `legacyPrimaries=48`,
   `adopt=45 unverified=3 schoolDomain=0`, `duplicate=0 taken=0` ve
   `dry run: 45 adoption(s) pending`. Sayılar o günden bu yana değişmiş
   olabilir; `taken` ya da `duplicate` sıfırdan büyükse önce onlara bakılır.
   Uygulamada beklenen: `applied 45 adoption(s); failed=0 changedSinceScan=0`
   ve `after: legacy primaries still to adopt=0`. Ardından kuru koşu
   `dry run: 0 adoption(s) pending` demelidir.
3. Hesap Merkezi'nin eski birincil için "kodla doğrula"yı sunan sürümü
   yayımlanır (doğrulanmamış 3 kişi için).
4. Geçici yönetici kaldırılır.

Geri dönüş: devralma yalnız iki öznitelik ekler; bir kişi için geri almak
gerekirse Admin Console'da `personalEmail` ve `personalEmailVerifiedAt`
silinir (`email` zaten değişmemiştir). Toplu geri dönüş §1.3'teki veritabanı
yedeğidir.

## 11. Hesap silme: `core-erasure` istemcisi ve servislerin erase rolleri ([ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md))

core bir hesabı silerken SkyNotify, CMS, Forms ve SkyMail'e birer silme komutu gönderir
([ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md); komut sözleşmesi core-backend `docs/account-erasure-command.md`). Her
komutun token'ı ayrı bir Keycloak istemcisinden, `core-erasure`'dan gelir. Kural:
bir servise giden token başka bir servisin erase rolünü taşımaz. Taşısaydı token'ı
alan servis onu öbür servise gönderip silme yaptırabilirdi. core'un kendi istemcisi
(`core`) bu iş için kullanılmaz: onda `fullScopeAllowed` açıktır ve kapatmak core'un
bugünkü token'larını (SkyNotify gönderimi, Admin REST) etkiler.

Sözleşme `config/erasure-client-contract.sh`'tadır; operatör betiği ve uzlaştırıcı
aynı dosyayı okur.

| Parça | Durum |
| --- | --- |
| `core-erasure` istemcisi | Gizli (`client-secret`), yalnız service account (standard flow, implicit ve direct grant kapalı), `fullScopeAllowed=false`, doğrudan scope mapping yok, `redirectUris` ve `webOrigins` boş |
| Varsayılan kapsamlar | Tam olarak `basic`, `roles` ve `service_account`. `basic` `sub`'ı verir: servislerin hesap erişim kapısı çağıranın kendi `sub`'ını okur, `sub`'sız token 401 alır (cms-backend #13). `roles` `resource_access`'i verir. `service_account` `client_id`'yi verir: SkyNotify'ın `/v1` silme ve geri alma uçları `client_id` = `azp` ister ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)), bu yüzden zorunludur; eksikse uzlaştırma istemciyi kaymış sayar ve operatör komutu ekler. Keycloak 26 bu kapsamı her service account istemcisine ve istemcinin her güncellemesinde yeniden ekler. Yalnız `client_id`, `clientHost` ve `clientAddress` verir. |
| İsteğe bağlı kapsamlar | Tam olarak `account-erase-skynotify`, `account-erase-cms`, `account-erase-forms`, `account-erase-skymail` |
| Her erase kapsamı | `openid-connect`. Tek mapper: `<kapsam>-audience` (`oidc-audience-mapper`, `included.client.audience=<servis istemcisi>`, access token ve introspection'da; ID token ve userinfo'da yok). Tek rol scope mapping'i: o servisin erase rolü. |
| Erase rolleri | `skynotify` üzerinde `skynotify:account:erase`, `skycms` üzerinde `cms:account:erase`, `forms` üzerinde `skyforms:account:erase`, `skymail` üzerinde `skymail:account:erase`. Yalnız `service-account-core-erasure` taşır. |

Token isteği `grant_type=client_credentials`, `scope=openid account-erase-<servis>`
biçimindedir. Örneğin `account-erase-cms` token'ında `azp=core-erasure`,
`aud=["skycms"]`, `resource_access={"skycms":{"roles":["cms:account:erase"]}}` ve
`sub` (service account'un kimliği) vardır; öbür üç rol ve `realm_access` yoktur.
Erase kapsamı istenmeyen token hiçbir erase rolü taşımaz. Service account dört rolü de
taşır, ama `fullScopeAllowed=false` olduğundan bir rol token'a yalnız onu eşleyen
kapsam istendiğinde girer. core istemcisi bir erase kapsamı isteyemez
(`invalid_scope`).

`config/create-erasure-client.sh` imajın içindedir ve §8'deki betiklerin
düzenindedir: varsayılanı kuru koşudur, `--apply` yazar, ikinci koşu hiçbir şey
yazmaz ve hiçbir admin olayı üretmez; yönetici parolası kcadm'ın kendi prompt'una
yazılır (`KEYCLOAK_ERASURE_ADMIN_PASSWORD` yalnız `SKY_HARNESS=1` ile kabul edilir).
Sırası:

1. `skynotify`, `skycms`, `forms` ve `skymail` istemcileri ile `basic` ve `roles` kapsamları var
   olmalıdır. Biri yoksa betik hiçbir şey yazmadan durur ve eksikleri adıyla yazar;
   servis istemcilerini servisler kurar.
2. Eksik erase rollerini oluşturur.
3. Erase kapsamlarını oluşturur ya da onarır: fazla ya da sapmış mapper'ı siler,
   audience mapper'ı ekler; kapsamdaki realm rollerini ve öbür servislerin rollerini
   kaldırır, kendi rolünü eşler.
4. İstemciyi oluşturur ya da bayraklarını düzeltir. Secret'ı Keycloak üretir; hiçbir
   betik basmaz.
5. Varsayılan ve isteğe bağlı kapsam listelerini tam olarak sözleşmeye getirir (bir
   kapsam listeler arasında önce ayrılır, sonra eklenir).
6. İstemcinin doğrudan scope mapping'lerini kaldırır.
7. Service account'a tam olarak dört erase rolünü verir; bu dört istemcideki başka
   rollerini kaldırır.
8. Bir erase rolünü service account'tan başka biri (kişi ya da grup) taşıyorsa bunu
   yazar ve sıfır dışı çıkar. O atamayı silmez; elle kaldırılır.

Uzlaştırıcı `core-erasure`'ı yalnız doğrular (§0; §6'daki `keycloak-mailer` ile aynı
gerekçe: service account'a rol atamak kullanıcı yetkisi ister). Başarılı doğrulama
`[reconcile] client core-erasure: verified (...)` ve her kapsam için
`[reconcile] erase scope <kapsam>: verified (aud ..., role ...)` satırlarıdır.

### Secret'ın core'a ulaşması

Secret hiçbir insanın elinden geçmez ([ADR 0049](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0049-secrets-live-in-openbao-and-services-hold-references.md)). Operatör sihirbazı
sunucuda root olarak koşar ve her taraf
için, önce sandbox (`e-skylab-sandbox`), sonra production (`e-skylab`):

1. `create-erasure-client.sh`'ı çalışan Keycloak konteynerinde koşar: kuru koşu,
   onay, `--apply`.
2. Secret'ı Keycloak admin API'sinden belleğe okur (iki realm'deki `secret-rotator`
   istemcisiyle, o yoksa master yöneticisiyle) ve
   OpenBao'ya yazar. Ardından her
   erase kapsamının her biriyle ve kapsamsız birer token ister; yukarıdaki claim'leri
   denetler.
3. core'un Dokploy ortamına iki satır ekler, öbür satırlara dokunmaz ve deploy
   etmez: `ACCOUNT_ERASURE_CLIENT_ID=core-erasure` ve
   `ACCOUNT_ERASURE_CLIENT_SECRET` (değer değil, OpenBao referansı).
   Referansın Dokploy'un kendi fetch'iyle çözüldüğünü ve değerin Keycloak'takiyle
   aynı olduğunu dener.
4. Rotator kuruluysa kuru çalışmasında `istemci core-erasure: eşleşti` satırını
   arar; sızıntı taraması yapar (OpenBao logları ve audit, Dokploy ortamları,
   operatör çıktısı).

Gece rotasyonu ([ADR 0050](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0050-secrets-rotate-nightly-and-database-logins-alternate.md))
`ACCOUNT_ERASURE_CLIENT_SECRET`'ı eşi `ACCOUNT_ERASURE_CLIENT_ID` ile tanır. core'un
iki Keycloak kalemi (`core` ve `core-erasure`) aynı birimde döner ve core bir kez
deploy edilir. core secret'ın kopyasını tutmaz; her token isteğinde ortamdan yeniden
okur.

### Üretim sırası

1. Bu betiği taşıyan Keycloak sürümü yayımlanır (production dalı, Dokploy yeniden
   dağıtımı; `/health/ready` yeşil). Uzlaştırıcı o andan itibaren
   `WARNING: client core-erasure does not exist; run: ...` yazar; bu sürümü
   engellemez.
2. `skynotify`, `skycms`, `forms` ve `skymail` istemcilerinin iki realm'de de var olduğu
   doğrulanır. Betik eksik olanı adıyla yazar ve durur.
3. Sunucuda operatör sihirbazı root olarak koşulur. Geçici bir
   master yöneticisi gerekir; parolası yalnız kcadm'ın prompt'una yazılır. Betiği
   elle koşmak gerekirse (secret'ın taşınması yine wizard'ındır):

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox "$kc" \
     /opt/keycloak/config/create-erasure-client.sh --admin-user <geçici-yönetici>
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox "$kc" \
     /opt/keycloak/config/create-erasure-client.sh --admin-user <geçici-yönetici> --apply
   # sonra aynısı KEYCLOAK_REALM=e-skylab ile
   ```

   Hiç kurulmamış bir realm'de kuru koşuda beklenen: dörder `would create client
   role`, `would create optional client scope`, `would add audience mapper`,
   `would map role` ve `would assign role` satırı, bir `would create confidential
   service-account client core-erasure` satırı ve `dry run: 21 change(s) pending`.
   Uygulamadan sonra kuru koşu `dry run: 0 change(s) pending` demelidir.
4. Uzlaştırıcı bir kez daha koşar; `client core-erasure: verified` ve dört
   `erase scope ...: verified` satırı beklenir.
5. Geçici yönetici kaldırılır. core değişkenleri bir sonraki deploy'unda alır;
   `ACCOUNT_ERASURE_WORKER_ENABLED=false` iken okumaz bile.

Geri dönüş: istemci, kapsamlar ve roller başka hiçbir istemcinin token'ını
değiştirmez (entegrasyon testi core'un SkyNotify gönderim token'ının ve Admin REST
erişiminin aynı kaldığını doğrular). Gerekirse Admin Console'dan `core-erasure`
istemcisi, dört `account-erase-*` kapsamı ve dört erase rolü silinir; core'un
ortamındaki iki satır ve OpenBao'daki yol kaldırılır. Uzlaştırıcı istemci yokken
yalnız uyarır.

### SkyMail'in eklenmesi (dördüncü servis, 2026-12)

SkyMail ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md)) `POST /v1/account-erasures`'ı `azp` = `client_id` =
`core-erasure`, `aud` ∋ `skymail` ve `skymail` istemcisinin `skymail:account:erase` rolüyle
kabul eder. Sözleşmeye dördüncü servis olarak `account-erase-skymail` kapsamı ve
`skymail:account:erase` rolü girdi. `core-erasure`'ı zaten kurulu bir realm'de bu sürümün
uzlaştırıcısı operatör betiği koşulana dek **hata ile durur** (isteğe bağlı kapsamlar ve
`account-erase-skymail` sözleşmeden farklı). Sıra, her realm için (önce sandbox, sonra
production):

1. Bu sürüm yayımlanır (imaj); uzlaştırma bu adımdan **sonra** koşar.
2. `create-erasure-client.sh` kuru koşusu tam olarak altı değişiklik planlar: `create client
   role skymail:account:erase on skymail`, `create optional client scope account-erase-skymail`,
   `add audience mapper account-erase-skymail-audience (aud skymail)`, `map role
   skymail/skymail:account:erase in scope account-erase-skymail`, `attach optional scope
   account-erase-skymail to core-erasure`, `assign role skymail/skymail:account:erase to
   service-account-core-erasure`; sonra `--apply` (`applied 6 change(s)`). Secret değişmez,
   core'un ortamına dokunulmaz.
3. Uzlaştırma koşar; dört `erase scope ...: verified` satırı beklenir.
4. Ancak bundan sonra core'a `ACCOUNT_ERASURE_SKYMAIL_URL` verilir ve SkyMail silme adımını
   taşıyan core sürümü yayımlanır (o sürüm işçi açıkken bu değişken yoksa başlamaz).

Geri dönüş: `account-erase-skymail` kapsamı ve `skymail:account:erase` rolü Admin Console'dan
silinir ve önceki Keycloak imajına dönülür; öbür üç servisin token'ı değişmez.

## 12. inscribed: site istemcilerinde roller ve düz `roles` claim'i ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md))

CMS, Fatih'in inscribed'ına geçer. inscribed External modda token'ı `aud=skycms` ile
doğrular, kiracıyı `azp`'den, yetkileri **tek, sabit, düz** bir claim'den okur:
`roles`. Eski CMS `cms:access`'i `resource_access[azp].roles`'tan okuyordu; bu yol
istemciye göre değiştiği için inscribed onu okuyamaz. inscribed'ın yetenekleri
`content:read`, `content:write`, `schema:sync` ve `client:admin`'dir. Koleksiyon
kuralları `groups`'u (tam yol) okur.

`config/inscribed-cms-roles.sh` imajın içindedir ve §8'deki betiklerin düzenindedir:
varsayılanı `--check`'tir (durumu, planı ve raporu basar, hiçbir şey yazmaz), `--apply`
yazar, ikinci koşu hiçbir şey yazmaz ve hiçbir admin olayı üretmez; yönetici parolası
kcadm'ın kendi prompt'una yazılır ya da `--kcadm-config <dosya>` ile oturum açmış bir
kcadm yapılandırması yeniden kullanılır (betik o zaman giriş yapmaz, dosyayı silmez).

**Betik rol ve bileşik rol yaratır, claim'leri kurar; hiçbir gruba ya da kişiye rol
vermez.** Grup → istemci rolü eşlemeleri SKY LAB admin panelinden yapılır (Gruplar →
client rolleri; CONTEXT.md "Client role"), Keycloak konsolundan ya da betikle değil.
Betiğin verdiği tek roller istemcilerin kendi service account'larınadır.

Varsayılan istemciler `frontend-main`, `frontend-arge` ve admin panelinin istemcisidir
(`e-skylab`'da `admin`, `e-skylab-sandbox`'ta `superadmin`); `--client` ile
değiştirilebilir. Realm'de olmayan istemci `NOTE` ile atlanır. Her istemci için sırası:

1. `content:read`, `content:write`, `schema:sync` istemci rollerini oluşturur (yoksa).
   Site editörlerinde (`frontend-main`, `frontend-arge`) ayrıca:
   - `cms:access`: sitelerin editör arayüzü buna bakar
     (`@skylab-kulubu/inscribed-auth` 0.3.1, access token'ın `resource_access`'indeki
     herhangi bir istemcide `cms:access`). `frontend-arge` `fullScopeAllowed=false`
     olduğundan arge token'ı yalnız arge'nin rollerini taşır; her site kendi
     `cms:access`'ini ister.
   - `client:admin`: inscribed'da (2.0.1) koleksiyonlarda her `ClaimDerived` kaydı
     düzenleme ve yeni kayıt açma (yeni takım, ayrılan liderin takım sayfası), bir de
     yalnız o tenant'ın ayarları (`GET`/`PUT /admin/clients/<istemci>`: `isActive`,
     `allowAnonymousContentRead`). External modda üyelik ve servis anahtarı uçları yok.
     Koleksiyon yazma rotası yine `content:write` ister. `email` claim'i olmayan
     (makine) token'la `/admin/*` açılmaz.
2. İstemcinin `cms:access`'ini aynı istemcinin `content:read` ve `content:write`'ını
   içeren bileşik rol yapar: `cms:access` alan grup ikisini de `roles`'ta taşır. Site
   editörü olmayan istemcide (`admin`) `cms:access` yaratılmaz; varsa eskisi gibi
   bileşik yapılır.
3. `inscribed-roles` mapper'ını ekler (`oidc-usermodel-client-role-mapper`,
   `usermodel.clientRoleMapping.clientId=<istemcinin kendisi>`, `claim.name=roles`,
   çok değerli, yalnız access token ve introspection; ID token ve userinfo'da yok).
   Keycloak bileşik rolleri açar; `fullScopeAllowed=false` olan istemcide de
   istemcinin kendi rolleri token'a girer (harness'te kanıtlı). İstemcide ya da
   varsayılan kapsamlarından birinde access token'a `roles` yazan başka bir mapper
   varsa `PROBLEM` yazar, mapper'ı eklemez, o mapper'a dokunmaz ve 1 ile çıkar.
4. Access token'a tam yollu `groups` yazan bir Group Membership mapper'ı (istemcide ya
   da varsayılan kapsamlarında, örneğin realm'in `groups` kapsamı) varsa bir şey yapmaz;
   yoksa `inscribed-groups` mapper'ını ekler (tam yol, yalnız access token ve
   introspection). `groups`'u tam yolsuz ya da başka biçimde yazan bir mapper varsa
   `PROBLEM` yazar ve dokunmaz (başka tüketiciler o biçimi okuyor olabilir).
5. Service account'u olan istemcide service account'a `content:read` ve
   `schema:sync` verir (siteler sunucu tarafında içerik okur ve `cms-sync` ile
   koleksiyon şemalarını gönderir). Service account açmaz. `frontend-main`'in service
   account'u bugün `cms:access` da taşır, yani bileşik rol üzerinden `content:write`:
   eski CMS siteyi bu yetkiyle okur. Betik bunu yalnız `--post-cutover` ile alır
   (aşağıda); varsayılan koşu ona dokunmaz.
6. Rapor (salt okuma): istemcide `cms:access`, `content:read`, `content:write`,
   `schema:sync`, `client:admin`'i hangi grupların taşıdığını, doğrudan ya da bir
   bileşik rol (istemcinin kendi ya da bir realm rolü) üzerinden listeler; bir grubun
   rolü alt gruplarına da geçer. Satır biçimi:
   `frontend-main:   content:write <- group(s): /ADMIN (via cms:access), …`. Rolün bir
   kişiye doğrudan verilmesi (service account'lar hariç) `WARNING`'dir: CMS rolleri
   yalnız gruplara verilir. Bir CMS rolü realm'in varsayılan rollerindeyse ya da bir
   varsayılan gruba ulaşıyorsa `PROBLEM`'dir (her yeni kullanıcı alır). Başka
   istemcilerin bileşik rolleri izlenmez.

Eski CMS etkilenmez: cms-backend `resource_access[azp].roles`'u `roles` claim'lerine
kopyalar ve yalnız `cms:access`'e bakar; düz `roles` claim'i ona aynı değerlerin bir
kopyasını ekler. core, forms-backend, skynotify-backend, account-center, core-frontend
ve siteler düz `roles`'u okumaz (2026-09-27 taraması, origin/main).

Uzlaştırıcı bu kalemleri doğrulamaz (service account'a rol atamak kullanıcı yetkisi
ister, §6). Realm yeniden kurulursa betik yeniden koşulur.

### Admin panelinden verilecek roller

| İstemci | Rol | Gruplar |
|---|---|---|
| `frontend-main` | `cms:access` | `/ADMIN`, `/UYELER/YK`, `/UYELER/DK`, yalnız en üst takımların (`/UYELER/<alan>/<ekip>`) `LIDERLER` ve `KOORDINATORLER` grupları |
| `frontend-main` | `client:admin` | `/ADMIN`, `/UYELER/YK` |
| `frontend-arge` | `cms:access` | `/ADMIN`, `/UYELER/YK`, yalnız en üst takımların (`/UYELER/<alan>/<ekip>`) `LIDERLER` ve `KOORDINATORLER` grupları |
| `frontend-arge` | `client:admin` | `/ADMIN`, `/UYELER/YK` |
| `admin` | `content:read` | `/ADMIN`, `/UYELER/YK`, `/UYELER/DK` (`core-roles` adımı bir kez tohumlar, §33.7) |
| `admin` | `content:write` | `/ADMIN`, `/UYELER/YK` (DK okur, yazmaz: [ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md); `core-roles` adımı bir kez tohumlar, §33.7) |

- Hiçbir CMS rolü `/UYELER`'e, bir kişiye, varsayılan rollere ya da varsayılan gruplara
  verilmez. `client:admin` yalnız `ADMIN` ve `YK`'dadır: liderlere ve `DK`'ya
  verilmez (`DK` okur, yazmaz). Etkinlik sitelerinde de böyledir (`site-editor-grants.sh`).
- Bilinen sınır: inscribed'da `content:write` tenant geneli. `frontend-main`'de
  `cms:access` alan lider ana sitenin bütün sayfa bloklarını da düzenleyebilir. inscribed
  yalnız koleksiyona yazma yeteneğini getirene kadar kabul edildi. Hangi takımı
  düzenleyeceğini `teams` koleksiyonunun `ClaimDerived` kuralı sınırlar.
- Yeni bir en üst takım (`/UYELER/<alan>/<ekip>`) açılınca `LIDERLER` ve
  `KOORDINATORLER` gruplarına iki sitede de `cms:access` verilir. Alt ekiplerin
  (`/UYELER/<alan>/<ekip>/<alt ekip>` ve daha derin) Leader gruplarına, takım ya da alan
  gruplarının kendisine `cms:access` verilmez ([ADR 0065](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0065-team-leaders-manage-their-subtree-through-core.md)'in 2026-10-12 eki). Site editörlüğü
  (`content:write`, `cms:access` dahil) taşıyan grup ve altı ekip yetki devrinde yalnız
  Privileged'ca yönetilir. Alt ekip Leader grubuna verilseydi üst ekibin Leader'ı oraya üye
  ekleyerek site geneli yazmayı dağıtabilirdi. Bu kural inscribed'a koleksiyon ya da kayıt bazında
  yazma gelene kadar geçerlidir.

### Geçiş gecesi: `--post-cutover`

`--post-cutover`, `cms:access`'i service account'lardan alır (üretimde yalnız
`frontend-main`'inki); service account'ta `content:read` + `schema:sync` kalır ve betik
bunu etkin rollerden doğrular (`holds exactly: content:read schema:sync`). Varsayılan
koşuda hiç çalışmaz. **Yalnız geçiş gecesi, inscribed `/api/cms`'i devraldıktan sonra**
koşulur: eski CMS SSR okumalarını bu yetkiyle yapar, önce alınırsa ana site içeriksiz
kalır. Operatör sihirbazının `--post-cutover` kipi
bunu yazılı onayla koşar, sonra gerçek service account token'ıyla
`https://api.yildizskylab.com/api/cms/content?slug=/`'yi okur (200 beklenir) ve okuyamazsa
`cms:access`'i geri vermeyi önerir. Elle geri dönüş: Admin Console → Clients →
`frontend-main` → Service account roles → `cms:access`.

### Üretim sırası

1. Operatör sihirbazı sunucuda koşar
   (kopyalama komutları başında): konteyneri bulur; imajdaki betik wizard'ın bildiği
   sürümse onu, değilse yanındaki kopyayı sha256'sını denetleyip konteynerin
   `/tmp`'sine koyar; master yöneticisiyle kcadm girişi; `--check`; plan; onay;
   `--apply`; yeniden `--check` ve rapor; `frontend-arge-core-audience`'ı (§0.1)
   uzlaştırıcının biçimiyle kurar; admin panelinde yapılacak eşlemelerin listesi
   (realm'deki lider ve koordinatör gruplarıyla, raporda olanlar ✓); Evaluate ile
   örnek token'lar ve istenirse `frontend-main` service account'uyla gerçek bir
   `client_credentials` token'ı (secret belleğe okunur, basılmaz).
2. Elle koşmak gerekirse:

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab "$kc" \
     /opt/keycloak/config/inscribed-cms-roles.sh --admin-user <yönetici>            # --check
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab "$kc" \
     /opt/keycloak/config/inscribed-cms-roles.sh --admin-user <yönetici> --apply
   ```

   Hiç kurulmamış, 2026-09-28 öncesi olgularla (`frontend-main`'de yalnız `cms:access`,
   onu yalnız service account'u taşır; `frontend-arge` ve `admin`'de rol yok) beklenen:
   `check: 24 change(s) pending`. 2026-09-27'deki uygulamadan sonraki production'da
   beklenen: `frontend-main`'e `client:admin`; `frontend-arge`'a `cms:access`, iki
   `would make …/cms:access include …` ve `client:admin`; yani `check: 5 change(s)
   pending`. Uygulamadan sonra `check: 0 change(s) pending`; uyarı yalnız bir kişiye
   doğrudan verilmiş CMS rolü varsa çıkar.
3. Admin panelinde yukarıdaki tablo uygulanır; `--check`'in raporu grupları listeler.
4. inscribed'ın ortamı: `Auth__Mode=External`,
   `Auth__Authority=https://e.yildizskylab.com/realms/e-skylab`,
   `Auth__Audience=skycms`, `Auth__TenantClaim=azp`, `Auth__RolesClaim=roles`.
5. Geçiş gecesi, inscribed `/api/cms`'i devraldıktan sonra: `--post-cutover`.

Harness: `tests/inscribed-cms-roles.sh` (tek başına; Dockerfile'daki Keycloak imajını
`docker run --rm` ile dev modunda açar, sonda `docker rm -fv`) `--check`'in yazmadığını,
planı, `--apply`'ın gruplara ve kişilere hiçbir rol vermediğini (admin olayları:
yalnız iki service account), yazmayan ikinci koşuyu, admin panelinin yaptığı gibi
gruplara verilen rollerle raporu ve gerçek access token'ları doğrular: `/UYELER/YK`
alt grubundaki bir YK üyesi `frontend-main` ve `frontend-arge`'da `roles` =
{`client:admin`, `cms:access`, `content:read`, `content:write`}, `admin`'de
{`content:read`, `content:write`}; bir lider iki sitede {`cms:access`, `content:read`,
`content:write`}, `client:admin` yok; sıradan üye hiçbirini almaz; editör kapısı
(`resource_access`'te `cms:access`) liderde ve YK'da açık, üyede kapalı; ID token ve
userinfo'da `roles` yok. Ayrıca doğrudan kişi atamasında `WARNING`'i, varsayılan rol ve
varsayılan grupta `PROBLEM`'i, `--post-cutover`'dan sonra `frontend-main` service
account token'ında tam olarak `content:read` + `schema:sync`'i, kayma onarımını,
yabancı bir `roles` ya da düz `groups` mapper'ında `PROBLEM`'i,
`frontend-arge-core-audience` ile arge token'ının `aud`'unda `core` ve `skycms`'i ve
`e-skylab-sandbox`'ta `superadmin`'in yalnız yetenek rollerini aldığını, eksik site
istemcilerinin `NOTE` ile atlandığını doğrular.

## 13. Sandbox realm'inde site istemcisi: `frontend-arge`

`e-skylab-sandbox`'ta site istemcisi yoktu. `https://sandbox-arge.yildizskylab.com`
girişsiz çalışıyor, arge'nin editörü sandbox'ta denenemiyordu. Production'daki
`frontend-arge` elle kurulmuştu ve uzlaştırıcı onu yönetmez (§0.1 yalnız audience
kapsamını yönetir). Sandbox'takini `config/sandbox-site-clients.sh` kurar. Betik §12'deki
betiklerin düzenindedir: varsayılanı `--check`'tir, `--apply` yazar, ikinci koşu hiçbir
şey yazmaz. Yönetici parolası kcadm'ın kendi prompt'una yazılır ya da `--kcadm-config`
kullanılır.

**Yalnız `e-skylab-sandbox`.** `KEYCLOAK_REALM` başka bir şeyse (`e-skylab` dahil) betik
girişten önce `refusing realm …` yazar ve 2 ile çıkar. Realm ya da `skycms` istemcisi
yoksa 1 ile çıkar ve hiçbir şey yazmaz.

Kurduğu istemci `frontend-arge`, production'dakinin biçimindedir:

- gizli (`client-secret`; secret'ı Keycloak üretir, hiçbir betik basmaz);
- standard flow açık: NextAuth'un Keycloak sağlayıcısı, dönüş adresi
  `/api/auth/callback/keycloak`;
- implicit ve direct grant kapalı;
- service account açık: site içeriği sunucu tarafında okur ve `cms-sync` ile koleksiyon
  şemalarını gönderir;
- `fullScopeAllowed=false` (uzlaştırıcı production'dakini de daraltır, §21; sitenin CMS rolleri
  kendi istemci rolleridir ve token'a her zaman girer);
- redirect `https://sandbox-arge.yildizskylab.com/*`, web origin
  `https://sandbox-arge.yildizskylab.com`, post-logout `https://sandbox-arge.yildizskylab.com/*`.
  İstemcide başka adres varsa korunur ve `NOTE` ile listelenir (örneğin bir geliştiricinin
  `localhost`'u).

Access token'a şunlar girer:

1. `aud` içinde `skycms` (inscribed denetler). İstemcide ya da varsayılan kapsamlarından
   birinde bunu yapan bir audience mapper'ı varsa yeterlidir. Yoksa istemci mapper'ı
   `skycms-audience` eklenir: access token ve introspection'a yazar, ID token'a yazmaz.
2. Realm'de `core` istemcisi varsa `aud` içinde `core`. arge'nin CMS yüklemeleri editörün
   token'ıyla core `POST /v1/media`'ya gider. Kapsam `frontend-arge-core-audience`,
   uzlaştırıcının production'da kurduğu biçimin aynısıdır
   (`config/frontend-arge-core-audience-mappers.json`, §0.1; harness karşılaştırır). İstemcinin
   varsayılan kapsamı yapılır. `core` yoksa `NOTE` yazılır ve bu kalem atlanır.
3. Tam yollu `groups`: inscribed'ın koleksiyonları okur. İstemcide ya da varsayılan
   kapsamlarında tam yollu bir Group Membership mapper'ı varsa yeterlidir. Yoksa realm'in
   `groups` kapsamı varsayılan kapsam yapılır; bu, production'daki biçimdir ve yalnız kapsam
   sadece tam yollu Group Membership mapper'ları taşıyorsa yapılır. O da yoksa istemci mapper'ı
   `groups` eklenir. `groups`'u başka biçimde (düz adlarla) yazan bir mapper `PROBLEM`'dir;
   dokunulmaz.

`frontend-main` kurulmaz: bugün sandbox'ta ana site uygulaması yok. Olunca aynı betiğe eklenir.

CMS rolleri, düz `roles` claim'i ve service account'un `content:read` + `schema:sync`'i bu
betiğin işi değil. Ardından §12'deki betik koşar:
`KEYCLOAK_REALM=e-skylab-sandbox inscribed-cms-roles.sh --client frontend-arge`. O betik bu
betiğin kurduğu tam yollu `groups`'u bulur, ikinci bir groups mapper'ı eklemez. Hiçbir betik
bir gruba ya da kişiye rol vermez. Sandbox'ta editör yetkisi (`frontend-arge` · `cms:access`)
sandbox admin panelinden bir gruba verilir; wizard isterse tek bir gruba kendisi verir.

`fullScopeAllowed` notu: production olguları 2026-09-28'de `true` olarak iletildi. #47'nin
açıklaması ve §12'nin harness'i ise production `frontend-arge`'ı `false` diye anlatıyor. Site
iki durumda da çalışır: CMS rolleri istemcinin kendi rolleridir ve token her zaman
istemcinin kendi rollerini taşır. Production'daki değer
`kcadm get clients -r e-skylab -q clientId=frontend-arge --fields fullScopeAllowed` ile
görülür. Farklıysa betikteki `FLAG_*` satırları değiştirilir.

### Sandbox sırası

1. Operatör sihirbazı sunucuda koşar
   (kopyalama komutları başında):
   - Keycloak konteynerini bulur. Bu betiğin ve `inscribed-cms-roles.sh`'ın sha256'larını
     denetleyip onları konteynerin `/tmp`'sine koyar.
   - kcadm girişi yapar.
   - Bu betiği sırayla koşar: `--check`, plan, onay, `--apply`, yeniden `--check`.
   - Rol betiğini `frontend-arge` için aynı sırayla koşar.
   - İsteğe bağlı olarak tek bir gruba `cms:access` verir.
   - Evaluate ile örnek token'lara bakar ve giriş sayfasını dener.
   - İstenirse service account'la gerçek bir `client_credentials` token'ı alır. Secret
     belleğe okunur, basılmaz.
2. Elle koşmak gerekirse:

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox "$kc" \
     /opt/keycloak/config/sandbox-site-clients.sh --admin-user <yönetici>            # --check
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox "$kc" \
     /opt/keycloak/config/sandbox-site-clients.sh --admin-user <yönetici> --apply
   ```

   Hiç kurulmamış bir sandbox'ta, realm'de `core` varken beklenen: `check: 6 change(s)
   pending`. Bunlar istemci, `skycms-audience`, kapsam, mapper'ı, kapsam bağlantısı ve
   `groups`'tur. `core` yoksa `check: 3 change(s) pending` ve bir `NOTE` beklenir.
   Uygulamadan sonra beklenen: `check: 0 change(s) pending`.
3. Mac'te arge dağıtım sihirbazı koşar:
   - secret'ı sunucuda kcadm'le okur, doğrudan
     OpenBao'ya yazar;
   - sandbox arge'nin Dokploy ortamına `KEYCLOAK_CLIENT_SECRET` referansını ekler;
   - deploy eder ve girişi dener.

Geri dönüş: Admin Console → `e-skylab-sandbox` → Clients → `frontend-arge` silinir. Client
scopes → `frontend-arge-core-audience` da silinir; başka istemci onu kullanmaz. Sandbox arge
yeniden girişsiz çalışır. Dokploy ortamındaki `KEYCLOAK_CLIENT_SECRET` satırı ve OpenBao'daki
yol kaldırılır. Production'a hiçbir adımda dokunulmaz.

Harness: `tests/sandbox-site-clients.sh` tek başına çalışır. Dockerfile'daki Keycloak imajını
`docker run --rm` ile dev modunda açar; sonda `docker rm -fv`. Şunları doğrular:

- `e-skylab`, `master` ve başka bir realm girişten önce reddedilir.
- `skycms` yokken hiçbir şey yazılmaz.
- `--check` yazmaz (admin olayları).
- `--apply` yalnız planı yazar ve kimseye rol vermez. İstemcinin bayrakları ve adresleri
  beklenen biçimdedir; `core-audience` mapper'ı uzlaştırıcının JSON'uyla aynıdır.
- İkinci koşu yazmaz.
- Rol betiği sonradan ikinci bir groups mapper'ı eklemez.
- Gerçek authorization code akışı çalışır: giriş sayfası, dönüş adresine `code`, secret ile
  takas. Bir `/UYELER/ADMIN` editörünün access token'ında `aud` ⊇ {`skycms`, `core`},
  `groups` = [`/UYELER/ADMIN`], `roles` ⊇ {`cms:access`, `content:read`, `content:write`}
  bulunur; ID token'da rol, grup ve API audience'ı yoktur.
- Sıradan üye CMS rolü almaz.
- Production'ın dönüş adresi reddedilir (400).
- Service account token'ında `content:read` + `schema:sync` bulunur.
- Kaymalar onarılır; geliştiricinin ek adresi korunur.
- Düz `groups` bir `PROBLEM`'dir.
- Realm'in `groups` kapsamı varken o kapsam bağlanır.
- `core` yokken `NOTE` yazılır.
- Hiçbir çıktıda secret görünmez.

## 14. Place: `place` istemcisi, roller ve `school_email` claim'i ([ADR 0060](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0060-place-login-mode-is-configurable-and-roles-come-from-keycloak.md))

Place'in backend'i (`place-api.yildizskylab.com`) e-skylab girişini kendisi yürütür: realm
`e-skylab`'ın gizli istemcisi `place`'tir (BFF; Authorization Code + PKCE). Keycloak token'ları
tarayıcıya gitmez, Place kendi oturum cookie'sini verir ([ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md)'in yönü). İstemciyi
`config/create-place-client.sh` kurar. Betik §13'teki betiğin düzenindedir: varsayılanı
`--check`'tir, `--apply` yazar, ikinci koşu hiçbir şey yazmaz. Yönetici parolası kcadm'ın
kendi prompt'una yazılır ya da `--kcadm-config` kullanılır. Uzlaştırıcı bu istemciyi
yönetmez ve doğrulamaz; imaj yayını gerekmez, betik çalışan konteynerde koşar.

**Yalnız `e-skylab`.** Place'in sandbox'ı yok. `KEYCLOAK_REALM` başka bir şeyse betik girişten
önce `refusing realm …` yazar ve 2 ile çıkar. Realm yoksa 1 ile çıkar ve hiçbir şey yazmaz.

Kurduğu istemci `place`:

- gizli (`client-secret`; secret'ı Keycloak üretir, betik basmaz);
- yalnız standard flow: implicit, direct grant, service account, device grant, CIBA ve
  standard token exchange kapalı; PKCE `S256` zorunlu;
- `fullScopeAllowed=false`: token yalnız Place'in kendi rollerini taşır, `realm_access` ve başka
  istemcilerin rolleri gelmez (tam kapsam açık olsaydı `realm-management` rolü olan bir
  yetkilinin token'ı Admin REST'te de geçerli olurdu, §0'daki `account-center` notu);
- consent ve front-channel logout kapalı (Place'ten çıkış e-skylab oturumunu kapatmaz);
- dönüş adresi tam olarak `https://place-api.yildizskylab.com/api/auth/eskylab/callback`; web
  origin yok (tarayıcı Keycloak'ın uçlarını çağırmaz). İstemcide başka adres varsa silinir ve
  satırda listelenir.

Roller: `place:admin` ve `place:moderator` ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md): uygulama geneli izin client rolüdür).
Betik hiçbir kişiye ya da gruba rol vermez; roller SKY LAB admin panelinin "Rol ekle"sinden
verilir (core'un rol kataloğu bütün istemcilerin rollerini listeler). Betik rolleri kimin
taşıdığını raporlar: doğrudan taşıyan kişi sayısı ve grup yolları.

Token'a girenler (ID token, access token, userinfo ve introspection):

1. `school_email`: istemci mapper'ı `school-email`, `schoolEmail` özniteliğinden (User Profile'da
   §0'daki biçimde). Place hesabı bununla eşler; kişinin birincil adresi (`email`, kişisel
   olabilir, [ADR 0044](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0044-two-e-mails-per-person-either-signs-in-primary-is-chosen.md)) eşlemede kullanılmaz. Öznitelik yoksa claim de yoktur ve Place girişi
   reddeder. User Profile `schoolEmail`'i tanımlamıyorsa `WARNING` yazılır.
2. `resource_access.place.roles`: istemci mapper'ı `place-roles`. Realm'in `roles` kapsamı bu
   claim'i yalnız access token'a yazar; Place ID token'ı doğruladığı için ID token'a ve userinfo'ya
   da bu mapper yazar.

Grup yok ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md): Place grup okumaz). Keycloak yeni istemciye realm'in varsayılan ve isteğe
bağlı kapsamlarını bağlar. Bunlardan grup verisi yazan (Group Membership mapper'ı ya da claim'i
`groups` olan herhangi bir mapper; Keycloak'ın `microprofile-jwt`'si realm rollerini `groups`
adıyla yazar) `place`'ten ayrılır. Ayrılan kapsam istenirse Keycloak isteği `invalid_scope` ile
reddeder.

`school_email`'in tek kaynağı `school-email` mapper'ıdır. Bu claim'i yazan varsayılan ya da
isteğe bağlı kapsam da (claim adına bakılır) `place`'ten ayrılır. Production'da realm'in
varsayılan `profile` kapsamında elle eklenmiş bir `school_email` mapper'ı var ve core claim'i
oradan okur; bu yüzden `profile` `place`'ten ayrılır. Yalnız istemcinin kapsam bağı silinir:
realm kapsamı, mapper'ları, realm'in varsayılan kapsamları ve öteki istemciler değişmez. Place
`profile`'dan bir şey okumaz (yalnız `school_email`, `resource_access.place.roles`, `sub` ve ID
token'ın standart alanları; yalnız `openid` kapsamını ister). Ayrılmış kapsam ikinci koşuda
değişiklik üretmez.

İstemcinin kendi üzerinde grup yazan bir mapper, `school_email` yazan ikinci bir mapper ya da
`school-email`/`place-roles` adında başka türde bir mapper `PROBLEM`'dir; dokunulmaz.

### Üretim sırası

1. e-skylab-keycloak PR'ı `main`'e birleşir. İmaj yayını gerekmez.
2. Operatör sihirbazı sunucuda koşar
   (kopyalama komutları başında):
   - Keycloak konteynerini bulur, realm'i ve istemcinin durumunu okur. Betiğin sha256'sını
     wizard'daki sabitle karşılaştırır, betiği konteynerin `/tmp`'sine koyar.
   - kcadm girişi yapar. Betiği sırayla koşar: `--check`, plan, onay, `--apply`, yeniden `--check`.
   - Secret'ı konteynerde kcadm ile okur ve borudan doğrudan OpenBao'ya yazar:
     Place'in `KEYCLOAK_CLIENT_SECRET` kaydına (`cas=0`). Değer ekrana, dosyaya ya da bir
     komut satırına girmez. OpenBao'daki değerin sha256'sını Keycloak'takiyle karşılaştırır.
   - Place backend'inin ortamına girecek sır olmayan değerleri basar: issuer, client id, dönüş
     adresi ve secret'ın OpenBao referansı. Ortama yazmak Place'in yayın biletinin işidir.
3. Elle koşmak gerekirse:

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -i "$kc" sh -c 'cat > /tmp/create-place-client.sh' < create-place-client.sh
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 "$kc" \
     bash /tmp/create-place-client.sh --admin-user <yönetici>            # --check
   docker exec -it -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 "$kc" \
     bash /tmp/create-place-client.sh --admin-user <yönetici> --apply
   ```

   İlk koşuda beklenen en az `check: 5 change(s) pending` (istemci, iki rol, iki mapper) ve realm'in
   grup ya da `school_email` yazan her varsayılan ya da isteğe bağlı kapsamı için bir `detach`
   (Keycloak'ın varsayılanlarında `microprofile-jwt`; production'da `profile` de). Uygulamadan
   sonra: `check: 0 change(s) pending`.

Geri dönüş: Admin Console → `e-skylab` → Clients → `place` silinir (rolleri ve mapper'ları
birlikte gider; realm kapsamlarına dokunulmamıştır). OpenBao'daki yol kaldırılır. Place
backend'i `mail` modunda e-skylab'ı kullanmaz.

Harness: `tests/place-client.sh` tek başına çalışır. Dockerfile'daki Keycloak imajını
`docker run --rm` ile dev modunda açar; sonda `docker rm -fv`. Fixture realm'inde `groups`
kapsamı realm'in varsayılan kapsamıdır (en kötü durum); realm'in varsayılan `profile` kapsamında,
production'daki gibi, `schoolEmail`'den `school_email` yazan bir mapper vardır. Şunları doğrular:

- `e-skylab` dışındaki realm'ler girişten önce reddedilir; realm yokken hiçbir şey yazılmaz.
- `--check` yazmaz (admin olayları); `--apply` yalnız planı yazar ve kimseye rol vermez. İstemcinin
  bayrakları, PKCE'si, adresleri, rolleri, mapper'ları ve kapsamları beklenen biçimdedir.
- `profile` yalnız `place`'ten ayrılır: koşunun her admin olayı `place` üzerindedir; realm
  kapsamının mapper'ları, realm'in varsayılan kapsamları ve `core`'un `profile`'ı yerindedir.
- İkinci koşu yazmaz.
- Admin panelinin yaptığı gibi bir kişiye `place:moderator`, bir gruba `place:admin` verilince
  gerçek authorization code akışı (PKCE S256, state, nonce, giriş sayfası, dönüş adresine
  `code`, secret ve verifier ile takas) çalışır. ID token'da (aud `place`, nonce), access token'da
  ve userinfo'da `school_email` (okul adresi; `email` kişisel adres olarak kalır) ve
  `resource_access.place.roles` bulunur; `groups`, `realm_access` ve başka istemcinin rolü
  (kişinin `core` rolü) bulunmaz. Grupla verilen rol gelir; okul adresi olmayan kişide
  `school_email` ve rol yoktur. Place token'larında `profile`'ın claim'leri (`preferred_username`,
  `given_name` …) yoktur, yani `school_email` istemcinin kendi mapper'ından gelir; `core`'un
  token'ında (Evaluate) `profile`'ın claim'leri ve `school_email` durur.
- `groups`, `microprofile-jwt` ve `profile` kapsamları `invalid_scope` ile, PKCE'siz ve `plain` istek,
  `response_type=token`, yabancı dönüş adresi (400), password ve client_credentials grant'leri
  reddedilir.
- Kaymalar onarılır (bayraklar, PKCE, adresler, web origin, iki mapper, grup yazan iki kapsam,
  isteğe bağlı kapsam olarak geri bağlanan `profile`).
- Grup yazan bir istemci mapper'ı ve ikinci bir `school_email` mapper'ı `PROBLEM`'dir; dokunulmaz.
- User Profile `schoolEmail`'i tanımlamıyorsa `WARNING` yazılır.
- Hiçbir çıktıda secret görünmez.

## 15. Okul ya da kişisel e-postayla parolalı giriş

Parolalı girişte kullanıcı adı alanı artık dört şeyden birini alır: kullanıcı adı, birincil
e-posta (Keycloak `email`), YTÜ bağlantılı hesabın okul e-postası ya da kanıtlanmış kişisel
e-posta (CONTEXT.md, Primary e-mail: "Either address signs in"). Bunu SPI 1.14.0'daki
`sky-username-password-form` (`com.skylab.authenticator.SkyUsernamePasswordFormFactory`) yapar.
Uzlaştırıcı onu realm tarayıcı akışına koyar.

### Hangi adres giriş tanımlayıcısıdır

- `schoolEmail`: yalnız hesabın YTÜ Microsoft bağlantısı (`OBS`) varken. Değeri OBS'nin
  `school-email-importer` mapper'ı (Keycloak'ın `microsoft-user-attribute-mapper`'ı, FORCE)
  her YTÜ girişinde Microsoft'un verdiği gibi yazar: kırpılır, küçük harfe çevrilmez,
  benzersizlik denetlenmez. Bağlantısız bir hesapta içe aktarılmış ya da yönetici yazmış bir
  değer kanıt sayılmaz (Verified YTÜ account).
- `personalEmail`: yalnız `personalEmailVerifiedAt` damgası okunabilir bir ISO-8601 anken
  (`IdentityResource.isPersonalEmailVerified`, SPI'ın birincil seçiminde kullandığı kural).
  Değeri yalnız `email/confirm` (kod doğru girildikten sonra) ve A1c devralması yazar, ikisi de
  `PersonalEmailProof` ile: kırpılmış, `Locale.ROOT` ile küçük harf. Bekleyen değişiklik
  özniteliğe hiç girmez; tek kullanımlık depoda kodunu bekler. Benzersizlik yazılırken
  denetlenir: `change-request` ve `confirm` adresi başka birinin `email`, `schoolEmail` ya da
  `personalEmail`'inde bulursa `email_taken` döner.
- `email` ve kullanıcı adı: Keycloak'ın kendi araması (`KeycloakModelUtils.findUserByNameOrEmail`),
  büyük/küçük harf duyarsız. Realm `duplicateEmailsAllowed=false`, `loginWithEmailAllowed=true`
  (uzlaştırıcı bunu doğrular), `registrationEmailAsUsername=false` (üretim olgusu, 2026-09-21;
  uzlaştırıcı yönetmez).

İki öznitelik de büyük/küçük harf duyarsız karşılaştırılır (Keycloak'ın tam öznitelik araması
iki yanı da küçültür, sonra değer SPI'da bir kez daha denetlenir). `loginWithEmailAllowed`
kapalıysa ya da girdide `@` yoksa yalnız kullanıcı adı aranır.

### Belirsizlik ve hata cevabı

Her yol her girişte sorulur. Girdi iki farklı kişiyi gösteriyorsa (örneğin birinin `email`'i,
ötekinin okul e-postası) kimse seçilmez ve cevap, bilinmeyen bir kullanıcı adınınkiyle aynıdır:
Keycloak'ın `testInvalidUser`'ı, yani sabit süreli sahte parola özeti, `user_not_found` olayı
ve yanlış parolayla aynı "Geçersiz kullanıcı adı veya şifre" mesajı. Kanıtlanmamış bir adres de
hiç kimseyi göstermez; cevabı yazım hatasınınkidir. Kullanıcı adı `@` içeren eski bir hesap o
adresi taşıyan başka birine çözülüyorsa kişi aynı cevabı alır.

Tek istisna: girdi bir kişinin YTÜ bağlantılı okul adresiyse ve başka birinin yalnız
**doğrulanmamış** `email`'iyse YTÜ bağlantılı kişi seçilir. Adresi kanıtlayan odur; doğrulanmamış
hesap adresi yalnız yazmıştır ve o adresle giremez (kullanıcı adıyla girer). İki hesapta da kanıtlı
bir adres eskisi gibi kimseyi seçmez ve sunucu günlüğüne sayı düşer:
`sky_login_identifier_ambiguous realm=… accounts=2` (adres ve kişi yazılmaz). Bir `accounts` satırı,
o adresin sahiplerinden biri giremiyor demektir; Hesap Merkezi'nden bağlama artık yeni çift üretmez
([YTÜ hesabını bağlarken](login-flows.md#ytü-hesabını-bağlarken-okul-adresi-başka-hesaptaysa)).

### Keycloak'ın davranışı nasıl korunuyor

`SkyUsernamePasswordForm`, Keycloak'ın `UsernamePasswordForm`'unu genişletir ve yalnız
`validateForm`'u değiştirir. Keycloak'ın kendi aramasının bulduğu girdi, hiç kimseyi göstermeyen
girdi ve formdan önce kişisi belli olan akış Keycloak'ın koduna hiç değiştirilmeden gider. Yalnız
okul ya da kişisel e-postayla bulunan kişi için Keycloak'ın formu o kişinin kullanıcı adıyla
çalışır. Parola denetimi, brute force, devre dışı hesap, zorunlu eylemler, hata mesajları ve
passkey (conditional UI) yolu Keycloak'ındır. İki ayrıntı:

- Keycloak brute force için kişiyi `ATTEMPTED_USERNAME` notundan bulur; giriş ve parola
  sıfırlama sayfaları da bu notu geri gösterir. Not, form çalıştıktan sonra yazılan adrese
  geri çevrilir; bir adres kimsenin kullanıcı adını açığa vurmaz. Not artık kişiye çözülmediği
  için yanlış parola burada Keycloak'ın akışının yaptığı çağrıyla (`BruteForceProtector
  .failedLogin`, bu yürütmenin `password` kategorisiyle) bir kez sayılır.
- Hata olayı (`LOGIN_ERROR`, `invalid_user_credentials`) adresle girişte `username` ayrıntısı
  olarak kullanıcı adını taşır; başarılı giriş olayı ve oturum yazılan adresi taşır.

Belirsiz bir girdi, Keycloak'ın her girdide yaptığı gibi, kendi aramasının bulduğu kişiye
(varsa, `email`'in ya da kullanıcı adının sahibi) brute-force hatası yazar; okul ya da kişisel
e-posta sahibine yazmaz. Okul adresi başkasının doğrulanmamış `email`'ine yeğlendiğinde yanlış
parola ikisine de yazılır: Keycloak kendi bulduğuna, form gerçekten denediği kişiye.

### Uzlaştırıcı

`reconcile_password_form 'browser plus passkey'`, `account-center-browser` emekliye ayrılıp
silindikten hemen sonra koşar (o akış artık yoktur, değiştirilecek formu da yoktur). Admin REST
bir yürütmenin sağlayıcısını değiştiremediği için yeni form aynı alt akışa aynı öncelikle
eklenir (Keycloak yürütmeleri yalnız önceliğe göre sıralar), sonra eskisi silinir. O kısa anda
akış parolayı iki kez sorar; parolasız bir an hiç olmaz. `ReconcileJson password-form` şu
durumlarda hiçbir şey yazmadan durdurur: iki formdan tam olarak biri yok, form `REQUIRED`
değil, bir authenticator config'i var ya da yanındaki bir yürütme aynı önceliği paylaşıyor.
İki yazma arasında kesilmiş bir koşu iki formu yan yana, aynı öncelikte bırakır; sonraki koşu
eskisini silip tamamlar. Satırlar:

- `[reconcile] password form of flow 'browser plus passkey': updated (auth-username-password-form -> sky-username-password-form in subflow 'password flow', priority 0, REQUIRED)`
- `[reconcile] password form of flow 'browser plus passkey': unchanged (sky-username-password-form)`

Geri dönüş bayrağı `KEYCLOAK_PASSWORD_FORM` (varsayılan `sky-username-password-form`;
`auth-username-password-form` Keycloak'ın formunu aynı yere geri koyar; başka değer koşuyu
durdurur). Geri dönülen akışta adreslerle giriş durur, kullanıcı adı ve birincil e-posta çalışır.
Bayraksız sonraki koşu SKY LAB formunu yeniden koyar.

### Üretim sırası

1. SPI 1.14.0'ı taşıyan Keycloak sürümü yayımlanır (`main` → `production` tek squash,
   `keycloak-production` Touch ID onayı o commit'e bağlanır, `/health/ready` yeşil).
2. Uzlaştırıcı §9'daki `docker exec` komutuyla bir kez koşar. Beklenen tek yeni değişiklik
   satırı yukarıdaki `updated (auth-username-password-form -> sky-username-password-form in
   subflow 'password flow', priority 0, REQUIRED)` satırıdır (üretim olguları: forms →
   passwordless WebAuthn ALT / `password flow` alt akışı, formun önceliği 0, yanında
   `conditional 2fa` 1 ve `Passkey Offer` 2).
3. Aynı komut ikinci kez koşar; hiçbir satır `updated` dememelidir.
4. Admin Console → Authentication → `browser plus passkey`: `password flow` alt akışının ilk
   satırı "SKY LAB Username Password Form" (REQUIRED) olmalıdır.
5. Deneme: okul e-postası birincil olmayan bir hesapla kişisel e-posta, YTÜ bağlantılı bir
   hesapla okul e-postası girişi; bir yazım hatası "Geçersiz kullanıcı adı veya şifre" almalı.

Geri dönüş: aynı `docker exec` komutuna `export KEYCLOAK_PASSWORD_FORM=auth-username-password-form`
eklenip bir kez koşulur (beklenen satır `updated (sky-username-password-form ->
auth-username-password-form ...)`), sonra gerekirse eski imaja dönülür. Sıra önemlidir: eski
imajda `sky-username-password-form` bulunmadığından o akışla parolalı giriş de, Admin Console'da
akışın yürütme listesi de hata verir. Eski imaj zaten çalışıyorsa önce 1.14.0 imajı yeniden
dağıtılır, bayraklı koşu yapılır, sonra geri dönülür.

### Kapsam dışı: parola sıfırlama ve direct grant

Parola sıfırlama da aynı aramaya geçti (§17). `direct grant` akışı
(`direct-grant-validate-username`; üretimde `admin-cli` ve `skycloud`) değişmedi.

Harness: `tests/login-by-either-email.sh` (`run-integration.sh` içinden). İlk uzlaştırmadan
sonra akışın yalnız formu değişmiş olmalı. Kullanıcı adı, birincil, okul (karışık harfli
kayıt, boşluklu ve büyük harfli girdi) ve kişisel e-postayla giriş doğru `sub`'ı verir. Yazım
hatası, iki kişide olan adres (ikisinin doğru parolasıyla bile), kanıtsız kişisel e-posta ve
bağlantısız okul e-postası yanlış parolayla aynı cevabı alır ve kullanıcı adını hiçbir sayfada
göstermez; parola sıfırlama sayfası yazılan adresi taşır, kullanıcı adını değil. Adresle her
yanlış parola bir kez sayılır, 10. yanlış parola hesabı kilitler, kilit adreslerle de geçerlidir;
devre dışı hesap adresle de kullanıcı adıyla aldığı cevabı alır. Uzlaştırıcı tarafında: geçersiz
bayrak, ikinci form (durur, yazmaz), yarıda kalmış değişim (tamamlar), geri dönüş ve yeniden
ileri, her biri ikinci koşuda sessiz.

## 16. Admin panelinin istemcisi: dar token ve token exchange ([ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md))

Admin paneli (`admin.yildizskylab.com`, core-frontend) production'da `admin`, sandbox'ta
`superadmin` istemcisiyle girer. İkisi de elle kurulmuş ve gizlidir (production olguları
2026-09-21: `publicClient=false`, `fullScopeAllowed=true`; sandbox `superadmin`'in secret'ı
2026-09-25'te döndürüldü ve introspection'da 200 aldı, yani gizli). Tam kapsam yüzünden panelin
token'ı kişinin bütün audience ve rollerini taşıyordu: 11 audience, 12 realm rolü, ~3,3 KB.
Uzlaştırıcı (`reconcile_admin_panel_client`) istemciyi adıyla bulur ve yerinde daraltır:

| Ne | Durum |
| --- | --- |
| `admin-panel-api-audience` kapsamı | `config/admin-panel-api-audience-mappers.json`: `core-audience`, `forms-audience`, `skycms-audience` (`oidc-audience-mapper`, access token ve introspection açık, ID token kapalı); başka mapper silinir; istemcinin varsayılan kapsamı, isteğe bağlı listede olmaz (§0.1 düzeni) |
| `admin-panel-skynotify-audience`, `admin-panel-skynotify-roles` kapsamları | Yalnız SkyNotify'a token exchange için; istemcinin **isteğe bağlı** kapsamları, varsayılan listede olmaz. Production'da başka istemciye bağlı değildir; sandbox'ta panelin kopyası `admin-local` da taşır (aşağıda "SkyNotify için token"). Realm'de `skynotify` istemcisi yoksa uyarıyla atlanır |
| Rol kapsamı (scope mapping) | `core` ve `forms` istemcilerinin **her** rolü; başka istemcinin rolü ve realm rolü kaldırılır. İstemcinin kendi rolleri (`content:*`, inscribed) Keycloak'ta her zaman geçer. Realm'de `forms` yoksa uyarı yazılır, rolleri istemci oluşunca eklenir |
| İstemci | `fullScopeAllowed=false`, öznitelikler `standard.token.exchange.enabled=true` ve `client.session.max.lifespan=43200` (panelin refresh token'ı, beni-hatırla oturumunda bile, panelin istemci oturumu başladıktan en geç 12 saat sonra ölür; SSO yaşıyorsa sessiz bir panel girişi kimlik bilgisi istemeden yeni bir 12 saatlik istemci oturumu açar, yeniden kimlik doğrulamayı panelin `max_age`'i (43200) ister. 43200, realm'in SSO max'ını aşamaz: Keycloak istemci max'ının realm SSO max'ını, beni-hatırla açıksa beni-hatırla max'ını aşmasını reddeder). Yalnız bu iki öznitelik yazılır, istemcinin diğer öznitelikleri kalır. Başka alana (secret, adresler, bayraklar, istemci mapper'ları) dokunulmaz |

Sonuç: access token'da `aud` tam olarak `core`, `forms`, `skycms`; `realm_access` yok;
`resource_access` yalnız `core`, `forms` ve istemcinin kendisi; `groups`, düz `roles`, `azp`,
`sid` ve profil claim'leri olduğu gibi. Bugünkü panel (token tarayıcıda, üç API'ye aynı token)
çalışmaya devam eder. Keycloak'ın Standard Token Exchange'i (26.2'den beri varsayılan açık özellik)
istemcide açılır: gizli bir istemci kendine kesilmiş token'ı `audience=core` (ya da `forms`,
`skycms`) ile tek audience'lı bir token'a çevirebilir; token'da olmayan bir audience `400
invalid_request` alır. BFF bunu kullanacak; bugünkü panel kullanmaz.

Adımın sırası canlı paneli bozmaz: önce audience kapsamı ve API rolleri (tam kapsam açıkken
etkisizdir), en son tam kapsamın kapanması. `core` ya da `forms`'ta uzlaştırıcı dışında (Admin
Console, operatör betiği) oluşturulan yeni bir rol panelin token'ına **bir sonraki uzlaştırıcı
koşusunda** girer; o zamana kadar panelde o rolün gerektirdiği iş 403 alır.

Adım uzlaştırıcının en son adımıdır. İstemci realm'de yoksa `WARNING: client <istemci> does not
exist in realm <realm>; skipped the admin panel token contract` yazılır. İstemci **public** ise koşu
ona hiçbir şey yazmadan hata verir (diğer adımlar tamamlanmıştır) (`Client <istemci> is public: …`): token exchange gizli istemci ister ve
istemciyi gizliye çevirmek panelin secret'la girmesini gerektirir. Önce
panel secret'ını alır, sonra istemci gizliye çevrilir, sonra uzlaştırıcı yeniden koşar.

İstemci adı realm'den gelir (`e-skylab-sandbox` → `superadmin`, diğerleri → `admin`;
`inscribed-cms-roles.sh` ile aynı); `KEYCLOAK_ADMIN_PANEL_CLIENT_ID` başka bir ad verir.

### Token exchange'ten sonra API'lerin okuduğu claim'ler

Panelin sunucusu (BFF) her API'ye exchange'li bir token gönderir: `audience` tek API, `scope`
yok. Keycloak 26.7 bu token'ı panelin kendi token'ıyla aynı oturumda (`sid` aynı), aynı istemciyle
(`azp`) ve aynı varsayılan kapsamlarla üretir. Sonra `aud`'u istenen API'ye, `resource_access`'i o
API'nin anahtarına indirir (`TokenManager.restrictRequestedAudience`). İstemcinin kendi
mapper'ları (`inscribed-roles`, `groups`) ve profil kapsamları yeniden çalışır. Yani düz `roles` ve
`groups` kalır, `resource_access.admin` düşer. Yanıtta refresh token ve ID token yoktur.
`requested_token_type=…:refresh_token` istenirse `400 invalid_request` döner.

Sözleşme `tests/admin-panel-exchanged-token.jq`'dadır. İki harness de onu çalıştırır:

- `aud` tam olarak istenen API'dir.
- `resource_access`, panel token'ının yalnız o API'ye ait kısmıdır. skycms için boştur.
- `realm_access` ve `client_id` yoktur. core, `client_id`'yi servis hesabı işareti sayar.
- Panel token'ındaki her claim aynı değerle kalır. Bunun dışında kalanlar yalnız `aud`,
  `resource_access`, `exp`, `iat` ve `jti`'dir.
- Yeni claim eklenmez.
- Token, panelin token'ından uzun yaşamaz.

| API | Token'dan okuduğu claim'ler (kaynak) | Exchange'ten sonra |
| --- | --- | --- |
| core (`aud` ∋ `core`) | `iss`, `sub` (UUID), `azp`, `email`, `given_name`, `family_name`, `preferred_username`, (varsa) `school_email`, `sky_number`, `university`, `department`, `groups` (tam yol; ya da Group overage işareti `_claim_names.groups`), `resource_access.core.roles`; `client_id` = `azp` servis hesabı demektir (core-backend `internal/authn/jwt.go`) | hepsi aynen; `resource_access` yalnız `core` |
| forms-backend (`aud` ∋ `forms`) | `iss`, `sub` (GUID; erişim kapısı), `resource_access.forms.roles` (`skyforms:*`) (`FormsJwtAuthenticationExtensions.cs`, `JwtCurrentUserService.cs`) | hepsi aynen; `resource_access` yalnız `forms` |
| inscribed (`aud` ∋ `skycms`) | `azp` (tenant), `sub` (`updatedBy`), düz `roles` (`content:*`), `groups` (tam yol; koleksiyon kuralları, takım slug'ı), `email` (yalnız `/admin/*` yolları) (inscribed-dotnet 2.0.1: `ConfigureJwtBearerOptions.cs`, `ClaimPrincipalTenant.cs`, `AccessRuleEvaluator.cs`) | hepsi aynen; `resource_access` boş |

Harness'ler:

- **Production biçimi:** `tests/admin-panel-client.sh`, aşama
  `stage_admin_panel_exchange_claims`. Roller production'daki gibi gruplardan gelir. Üç kişi
  panelden gerçekten giriş yapar:
  - Privileged kişi `/UYELER/YK`'dadır. Operatörün tohumladığı core rolleri, `content:read`,
    `content:write` ve forms'un `skyforms:*` rolü bu gruptan gelir.
  - Lider `/UYELER/ARGE/WEBLAB` ve `…/LIDERLER`'dedir. `content:*` rolleri `LIDERLER`'den
    gelir.
  - Sıradan üyenin rolü yoktur.

  Panel token'ı kişinin Admin API'deki etkin rollerini ve grup yollarını birebir taşır. Üç API'ye
  yapılan exchange sözleşmeyi korur.
- **Evaluate:** Keycloak'ın Evaluate'i (`evaluate-scopes/generate-example-access-token`,
  `userId`, `audience`, `scope=openid`) exchange'le aynı token'ı verir; yalnız `sid`, `iss` ve
  zamanlar farklıdır. Bu yüzden canlı bir realm, kimsenin parolası olmadan Evaluate'le
  denetlenebilir.
- **Sandbox biçimi:** `tests/sandbox-admin-local-client.sh`. Burada `groups` bir realm
  kapsamından gelir ve istemcide elle konmuş bir claim vardır. `superadmin`'in exchange'i aynı
  sözleşmeyi korur. `admin-local` public'tir ve exchange kapalıdır, bu yüzden `400
  invalid_request` alır. Exchange açılsa bile Keycloak public istemciye `invalid_client`
  döndürür. BFF yerelde çalışmadan önce `admin-local` gizli istemciye dönmelidir.

Kalan risk elle kurulmuş canlı istemcilerdedir. `profile`, `email` ve `basic` `admin`'in
varsayılan kapsamı değil de isteğe bağlı kapsamıysa durum değişir: panelin girişi bunları
`scope` ile ister, exchange istemez. O durumda `email`, profil ve `sub` exchange'li token'da
olmaz. Bu, canlıda bir kişi ve `audience` ile Evaluate'le görülür.

### SkyNotify için token

Panel SkyNotify'ın yönetim ekranlarını gösterirken sunucusu SkyNotify'ı kişinin adına çağırır.
SkyNotify token'ı yerelde doğrular (imza, `iss`, `exp`, `typ`), yetkiyi `resource_access.skynotify.roles`'tan
okur; SkyNotify rolü olmayan bir Leader'ın ekip postası uçlarında `aud`'da `skynotify` arar. Kişinin
çağırdığı uçlar `azp`'ye göre karar vermez.

Exchange bir audience'ı ancak yeni token'da varsa verir: `aud` ve `resource_access`'i süzer, kendisi
eklemez. Yeni token ise istemcinin varsayılan kapsamlarından ve isteğin `scope` ile adlandırdığı isteğe
bağlı kapsamlardan üretilir. SkyNotify bu yüzden iki isteğe bağlı kapsamla gelir:

| Kapsam | İçinde ne var |
| --- | --- |
| `admin-panel-skynotify-audience` | Tek Audience mapper: `aud` += `skynotify` (`config/skynotify-api-audience-mappers.json`). Rol eşlemesi bilerek yoktur: Keycloak, rol eşlemesi olan bir kapsamı o rollerden hiçbirini taşımayan kişide atlar; o zaman rolsüz Leader audience'ı alamazdı |
| `admin-panel-skynotify-roles` | Mapper yok; rol eşlemesinde `skynotify`'ın her rolü. Token'a yalnız kişinin zaten taşıdığı roller girer. SkyNotify rolü olmayan kişide Keycloak kapsamı kendiliğinden atlar |

Panelin sunucusunun isteği (istemci kimliğiyle, `subject_token` panelin access token'ı):

```text
grant_type=urn:ietf:params:oauth:grant-type:token-exchange
subject_token_type=urn:ietf:params:oauth:token-type:access_token
audience=skynotify
scope=openid profile email admin-panel-skynotify-audience admin-panel-skynotify-roles
```

- Sonuç: `aud` tam olarak `skynotify`, `resource_access` yalnız `skynotify` (rolü olmayan kişide yok).
  `sub`, `azp`, `sid`, profil, `groups` ve düz `roles` öteki exchange'lerdeki gibi panelin token'ındakiyle
  aynıdır; SkyNotify son ikisini okumaz. Token panelin token'ından uzun yaşamaz, refresh token gelmez.
  `openid` yüzünden yanıtta bir ID token da olur; sunucu onu atar.
- Kapsamlar istenmezse exchange eskisi gibi `400 invalid_request` alır.
- Panelin girişi bu kapsamları istemez. Panelin kendi token'ı, `core`, `forms` ve `skycms` token'ları ve
  öteki istemcilerin token'ları değişmez. SkyNotify rollerini `admin`'in rol kapsamına koymak da çalışırdı,
  ama onları her panel token'ına yazar ve başlığı büyütürdü. Giriş isteğine bu kapsamları kendisi ekleyen
  bir tarayıcı panelin token'ını `skynotify` audience'ı ve kişinin kendi SkyNotify rolleri kadar büyütür;
  yeni yetki almaz.
- Kimse yeni yetki almaz: roller Keycloak'ta kişinin kendi rolleriyle kesişir.
- Uzlaştırıcı dışında oluşturulan yeni bir SkyNotify rolü bu token'a bir sonraki koşuda girer.

Yayında beklenen satırlar (ilk koşu; adım tek başına ya da tam uzlaştırma içinde):

```text
[reconcile] client scope admin-panel-skynotify-audience: created
[reconcile] protocol mappers of scope <id>: updated (+skynotify-audience)
[reconcile] role scope mappings of admin-panel-skynotify-audience (none): unchanged
[reconcile] client admin: attached optional scope admin-panel-skynotify-audience
[reconcile] client scope admin-panel-skynotify-roles: created
[reconcile] role scope mappings of admin-panel-skynotify-roles (every role of skynotify): updated (+skynotify/…)
[reconcile] client admin: attached optional scope admin-panel-skynotify-roles
```

`created` satırının ardından aynı kapsam için bir de `client scope <ad>: unchanged` yazılır. Sandbox'ta
istemci `superadmin`'dir. İkinci koşuda kapsam satırları `unchanged` olur, `created` ve
`attached` satırları çıkmaz. Canlıda denetim: Evaluate, bir kişi, `audience=skynotify` ve yukarıdaki `scope`.

Geri dönüş: Admin Console → Clients → `admin` → Client scopes'tan iki kapsam ayrılır; panelin SkyNotify
isteği o an `400` alır, başka hiçbir şey değişmez. Sonraki uzlaştırma onları yeniden bağlar.

### Operatör oturumuyla tek adım (sandbox)

Sandbox realm'inde uzlaştırıcı kimliği (`account-center-config`) yoktur ve tam uzlaştırma sandbox'a
uygulanmaz. Operatör aynı adımı kendi kcadm oturumuyla tek başına koşar:

```bash
# Keycloak konteynerinde; kullanıcı adını read sorar, parola kcadm'ın kendi prompt'una girilir
read -r -p 'master realm geçici yönetici: ' OPERATOR_USER
/opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
  --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
KEYCLOAK_REALM=e-skylab-sandbox \
KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/kcadm-operator.config \
KEYCLOAK_RECONCILE_ONLY=admin-panel-client \
  /opt/keycloak/config/reconcile-account-center.sh
rm -f /tmp/kcadm-operator.config
```

`KEYCLOAK_RECONCILE_KCADM_CONFIG` verilince uzlaştırıcı giriş yapmaz, config-client secret'ı
istemez ve o dosyayı silmez; `KEYCLOAK_RECONCILE_ONLY` olmadan reddeder (2), çünkü tam uzlaştırma
yalnız dar yetkili uzlaştırıcı kimliğiyle koşar. Çıktının son satırı `Admin panel client
configuration is reconciled.` olur.

### Sandbox sırası

1. Operatör sihirbazı sunucuda koşar
   (kopyalama komutları başında). Sürüm production'a çıkmadan da çalışır: gereken config
   dosyalarını sha256'larıyla denetleyip Keycloak konteynerinin `/tmp`'sine koyar.
   - kcadm girişi (şifre kcadm'ın kendi isteminde);
   - önce: `superadmin`'in bayrakları ve bir kişi için Evaluate ile örnek access token'ın boyutu,
     `aud`'u, `resource_access` anahtarları, `realm_access`'i (token ya da kişisel alan basılmaz);
   - onayla adım, ardından ikinci koşu (her satır `unchanged` olmalı);
   - sonra: aynı ölçüm;
   - `sandbox-admin.yildizskylab.com`'da yeniden giriş ve kontrol listesi: dashboard, form kapısı,
     News, SkyApp handoff hedefleri. Bir kontrol bozuksa wizard tam kapsamı geri açmayı önerir.
2. Wizard'ın sonundaki önce/sonra satırı spec'e (admin-token-authz) yazılır.

### Production sırası

1. Bu değişikliği içeren sürüm production'a çıkar (yayın kapısı ve WebAuthn onayı).
2. Uzlaştırıcı iki kez koşar (önceki yayın wizard'larındaki `reconcile` düzeni, config-client
   secret'ı stdin'den). İlk koşuda beklenen: `client scope admin-panel-api-audience: created`,
   `protocol mappers of scope <id>: updated (+core-audience +forms-audience +skycms-audience)`,
   `default client scope admin-panel-api-audience attached to client <id>`, `role scope mappings
   of admin (every role of core, forms): updated (+core/… +forms/…)` (elle konmuş başka eşleme
   varsa `-<istemci>/<rol>` ya da `-realm/<rol>`), `client admin (no full scope, standard token
   exchange): updated (fullScopeAllowed attributes)`. İkinci koşuda hepsi `unchanged`.
3. Evaluate ile önce/sonra boyut (Clients → `admin` → Client scopes → Evaluate, bir Privileged
   kişi, `openid profile email`) spec'e yazılır.
4. `admin.yildizskylab.com`'da çıkış + giriş, sonra sandbox'taki kontrol listesi.

Geri dönüş: Admin Console → Clients → `admin` (sandbox'ta `superadmin`) → Client scopes →
`admin-dedicated` → Scope → "Full scope allowed" açılır; token bir sonraki girişte eski haline
döner. Audience kapsamı kalabilir (zararsız). Uzlaştırıcı bir sonraki koşuda yeniden daraltır;
geri dönüş kalıcı olacaksa bu adımı içermeyen sürüme dönülür.

Harness (`tests/admin-panel-client.sh`, `run-integration.sh` çağırır): fixture'daki `admin`
production'ın biçimindedir (gizli, tam kapsam, `inscribed-roles` ve tam yollu `groups`
mapper'ları). Tam kapsamlı kontrol token'ı kişinin yabancı rollerini taşır; ilk koşu istemciyi
yerinde (aynı id, aynı secret) daraltır ve `forms` yokluğunu bildirir; kaymalar (tam kapsam,
exchange kapalı, eksik `core` rolü, realm ve `skynotify` rolü, isteğe bağlı kapsam, bozuk ve yabancı
mapper) ikinci koşuda onarılır. `forms` oluştuktan sonra adım operatör oturumuyla tek başına koşar:
eksik istemci uyarıyla atlanır, public istemci reddedilir ve değişmez, adımsız operatör oturumu
reddedilir, yeni `forms` rolü kapsama girer. Gerçek authorization code girişinde `aud` tam
`core`, `forms`, `skycms`, `realm_access` yok, `resource_access` tam kişinin `admin`, `core`,
`forms` rolleri, `roles` ve `groups` duruyor, `azp` ve `sid` var; hiç API rolü olmayan bir
kişinin token'ı da üç audience'ı taşır; token exchange `core`, `forms`
ve `skycms` için tek audience verir. `skynotify` için kapsamsız istek `400 invalid_request` alır; iki
kapsamla `aud` yalnız `skynotify`, `resource_access` tam kişinin SkyNotify rolleridir (Privileged kişi,
rolsüz Leader ve sıradan üye), ardından yenilenen panel token'ı öncekiyle aynıdır. Harness iki kapsamın
yalnız `admin`'e bağlı olduğunu da denetler. Değişiklik üretmeyen
koşu bu istemcinin durumunu da karşılaştırır; ardından web handoff sözleşmesi daraltılmış
istemcinin token'ıyla admin uçlarını dener.

## 17. Parola sıfırlamada okul ya da kişisel e-posta

(§16 admin panelinin istemcisine ayrıldı, skylab-kulubu/e-skylab-keycloak#52.)

Bu değişiklikten önce "Şifremi unuttum" sayfası kişiyi yalnız kullanıcı adı ve birincil e-postayla
buluyordu: okul ya da kişisel e-postasını yazan kişi "e-posta gönderildi" cevabını alıyor ama
posta gitmiyordu. SPI 1.15.0'daki `sky-reset-credentials-choose-user`
(`com.skylab.authenticator.SkyResetCredentialChooseUser`), Keycloak'ın
`reset-credentials-choose-user`'ını genişletir ve yalnız aramasını değiştirir: alan, parolalı
girişin aldığı dört şeyi alır (§15, aynı `LoginIdentifiers` kodu ve kuralları). Uzlaştırıcı onu
realm'in parola sıfırlama akışına koyar.

### Cevap ve olaylar

Sayfa her girdide aynı "e-posta gönderildi" cevabını verir; bir adresin kimseye ait olup
olmadığı sayfadan anlaşılmaz. Kullanıcı adı ve birincil e-posta Keycloak'ın adımına
değiştirilmeden gider. Yalnız okul ya da kişisel e-postayla bulunan kişi Keycloak'ın bulduğu kişi
gibi seçilir; devre dışıysa Keycloak'ın devre dışı kullanıcı adındaki gibi seçilmez
(`RESET_PASSWORD_ERROR`, `user_disabled`) ve posta gitmez. İki kişiyi gösteren girdi (Keycloak'ın
kendi araması birini bulsa bile), kanıtlanmamış adres ve bilinmeyen adres bulunamayan kullanıcı
adı gibi işlenir: kimse seçilmez, `RESET_PASSWORD_ERROR` `user_not_found`, posta gitmez.
`ATTEMPTED_USERNAME` yazılan girdidir; hiçbir sayfa kişinin başka bir tanımlayıcısını
göstermez. Keycloak'ın bu adımında brute force denetimi yoktur, eklenmedi.

### Posta nereye gider

Bağlantı her zaman kişinin birincil e-postasına (Keycloak `email`) gider, yazılan adrese
değil. Bunu Keycloak'ın sonraki adımı `reset-credential-email` yapar; bu değişiklik ona dokunmaz.

- Birincil e-posta, kişinin okul ve kişisel e-postasından posta almak için seçtiği adrestir
  (CONTEXT.md, Primary e-mail); token'lar, core, SkyNotify ve bildirimler de onu görür.
- Keycloak bağlantının action token'ını bu adrese bağlar (`eml`): birincil adres değişirse
  bağlantı geçersizleşir. Bağlantı izlenince `emailVerified=true` yazar; bu, bağlantının gittiği
  adres için doğrudur. Yazılan adrese göndermek iki güvenceyi de bozardı ve bu adımın da
  değiştirilmesini gerektirirdi.
- Kıyas: Microsoft hesabı kodu kayıtlı güvenlik bilgisine (yedek e-posta ya da telefon), Google
  kurtarma adresine yollar; ikisi de yazılan takma ada değil, hesabın kayıtlı adresine yollar
  (aynı). GitHub sıfırlamayı yalnız birincil ya da yedek adresle (varsayılan olarak her
  doğrulanmış adres) istetir ve bağlantıyı istenen adrese yollar (fark: burada yalnız birincil).
- Bilinen sınır: birincil adresi okul e-postası olan ve okul posta kutusunu kaybeden kişi (mezun)
  bağlantıyı alamaz; kişisel e-postasını yazsa da posta okul adresine gider. Microsoft ile hâlâ
  girebiliyorsa Hesap Merkezi'nden birincil adresi kişisel e-postaya çevirir; giremiyorsa
  destek gerekir. Bu durum için ürün kararı bekleniyor.

### Uzlaştırıcı

`reconcile_reset_choose_user`, `reconcile_password_form`'dan hemen sonra koşar. Realm'in
`resetCredentialsFlow` bağlantısını okur. Keycloak yerleşik (`builtIn`) akışlara yürütme
eklemeyi ve silmeyi reddeder; realm yerleşik bir akışa bağlıysa (fixture'da ve büyük olasılıkla
üretimde `reset credentials`) akış bir kez `sky reset credentials` adıyla kopyalanır. Adım,
parola formunun değişimindeki yolla (`swap_flow_execution`, `ReconcileJson password-form`
planlayıcısı, aynı durdurma kuralları) kopyada değiştirilir. Realm kopyaya ancak bundan sonra
bağlanır; hiçbir istek yarım akışa denk gelmez. Bağlama, yalnız bu alanı taşıyan bir realm
PUT'udur (realm adımlarının yazımı gibi; §0'daki CIBA/PAR notu geçerli). Kopyadan sonra kesilmiş
bir koşu kopyayı bırakır; sonraki koşu yenisini yapmaz, onu kullanır. Realm zaten yerleşik
olmayan bir akışa bağlıysa kopya yapılmaz, değişim o akışta olur. Yerleşik akıştaki üretim
olgusu bilinmiyor: wizard ilk koşunun satırlarını gösterir.

Realm yerleşik `reset credentials`'a bağlıyken ilk koşunun satırları:

- `[reconcile] authentication flow 'sky reset credentials': created (an editable copy of the built-in 'reset credentials')`
- `[reconcile] choose-user step of flow 'sky reset credentials': updated (reset-credentials-choose-user -> sky-reset-credentials-choose-user in subflow 'sky reset credentials', priority 10, REQUIRED)`
- `[reconcile] realm reset credentials flow binding: updated (reset credentials -> sky reset credentials)`

İkinci koşu:

- `[reconcile] choose-user step of flow 'sky reset credentials': unchanged (sky-reset-credentials-choose-user)`
- `[reconcile] realm reset credentials flow binding: unchanged (sky reset credentials)`

Öncelik Keycloak 26'nın yerleşik akışında 10'dur; eski bir sürümde kurulmuş realm'de farklı
olabilir, değişim neyse onu korur.

Geri dönüş bayrağı `KEYCLOAK_RESET_CHOOSE_USER` (varsayılan `sky-reset-credentials-choose-user`;
`reset-credentials-choose-user` Keycloak'ın adımını bağlı akışta aynı yere geri koyar; başka
değer koşuyu hiçbir şey okumadan durdurur). Geri dönüş bağlantıyı değiştirmez: realm
`sky reset credentials`'a bağlı kalır, kopya artık yalnız Keycloak'ın adımlarını taşır.
Yerleşik akışa bağlı bir realm'de geri dönüşün yapacağı bir şey yoktur. Bayraksız sonraki koşu
SKY LAB adımını yeniden koyar.

### Üretim sırası

1. SPI 1.15.0'ı taşıyan Keycloak sürümü yayımlanır (`main` → `production` tek squash,
   `keycloak-production` Touch ID onayı o commit'e bağlanır, `/health/ready` yeşil). İmaj tek
   başına davranışı değiştirmez; akış uzlaştırıcıyla değişir.
2. Uzlaştırıcı bir kez koşar: bu değişikliğin yayın sihirbazı
   (sunucuda) ya da §9'daki `docker exec` komutu. Beklenen yeni değişiklik satırları
   yukarıdaki üç satırdır (realm yerleşik olmayan bir akışa bağlıysa yalnız `choose-user step`
   satırı). Geri kalan her satır `unchanged` olmalıdır.
3. Aynı komut ikinci kez koşar; hiçbir satır `updated` dememelidir.
4. Admin Console → Authentication: `sky reset credentials` "Used by: Reset credentials flow"
   göstermeli, ilk satırı "SKY LAB Choose User" (REQUIRED) olmalıdır.
5. Deneme (gizli pencere, `https://my.yildizskylab.com` → "Şifremi unuttum"): birincil adresi
   kişisel e-posta olan YTÜ bağlantılı bir hesabın okul e-postası ve birincil adresi okul
   e-postası olan bir hesabın kişisel e-postası; ikisinde de posta birincil adrese gelir.
   Var olmayan bir adres aynı cevabı alır, posta gitmez.

Geri dönüş: aynı komuta `export KEYCLOAK_RESET_CHOOSE_USER=reset-credentials-choose-user`
eklenip bir kez koşulur (beklenen satır `choose-user step of flow 'sky reset credentials':
updated (sky-reset-credentials-choose-user -> reset-credentials-choose-user …)`), sonra gerekirse
eski imaja dönülür. Sıra önemlidir: 1.15.0'dan eski imajda `sky-reset-credentials-choose-user`
bulunmadığından o akışla her parola sıfırlama isteği ve Admin Console'da akışın yürütme listesi
hata verir. Eski imaj zaten çalışıyorsa önce 1.15.0 imajı yeniden dağıtılır, bayraklı koşu
yapılır, sonra geri dönülür. 1.14.0'dan da eskiye dönülecekse aynı koşuya
`KEYCLOAK_PASSWORD_FORM=auth-username-password-form` da eklenir (§15). Realm'i yerleşik
`reset credentials`'a geri bağlamak gerekmez; yayın sihirbazının `--rollback`'i bunu da
yapar.

**Acil yol (her imajda çalışır, uzlaştırıcı gerekmez):** Admin Console → `e-skylab` realm'i →
Authentication → listede `reset credentials` (yerleşik akış) satırının ⋮ menüsü (ya da akışı açıp sağ
üstteki Action menüsü) → **Bind flow** → **Reset credentials flow** → Save. Realm o anda Keycloak'ın kendi akışına döner ve bu değişiklikten önceki
duruma gelir; `sky reset credentials` kopyası bağlantısız kalır, silinmesi gerekmez. 1.15.0'dan eski
bir imaj zaten çalışıyorsa ve parola sıfırlama hata veriyorsa önce bu yapılır. Bundan sonra
bayraksız bir uzlaştırıcı koşusu realm'i yeniden kopyaya bağlar; geri dönüşte kalınacaksa
uzlaştırıcı `KEYCLOAK_RESET_CHOOSE_USER=reset-credentials-choose-user` ile koşulur (yerleşik akışa
bağlı realm'de hiçbir şey yazmaz).

Harness: `tests/reset-by-either-email.sh` (`run-integration.sh` içinden). İlk uzlaştırmada
yerleşik akış değişmez; kopya, yerleşik akıştan yalnız adımıyla (ve §17.1'in OTP adımıyla) ayrılır
ve realm ona bağlanır.
Yarıda kalmış bir koşu (realm yerleşik akışa geri bağlı, kopyada Keycloak'ın adımı) ikinci
uzlaştırmada aynı kopyayla tamamlanır; no-op koşu sessizdir. Geri dönüş ve yeniden ileri, §15'teki parola formunun
koşularıyla birlikte (`tests/login-by-either-email.sh`): geri dönüşte kişisel e-posta kimseyi
bulmaz, kullanıcı adı bulur; ileride kişisel e-posta birincil adrese posta başlatır; geçersiz
bayrak durdurulur. Postalar SkyNotify'dan çıktıktan sonra (§6): okul e-postası (karışık harfli
kayıt, boşluklu ve büyük harfli girdi) ve kişisel e-posta sıfırlama postasını birincil adrese
yollatır; kullanıcı adı Keycloak'ın yoluyla çalışır; bilinmeyen, iki kişide olan, kanıtsız
kişisel, bağlantısız okul e-postası ve devre dışı hesap aynı sayfayı alır, posta gitmez ve olayları
Keycloak'ınki gibidir; SkyNotify tam olarak üç posta alır. Postadaki bağlantı, isteyen tarayıcıda
yeni parolayı kurar ve kişi okul e-postası ile yeni parolasıyla girer; adresleri değişmez.

### 17.1 Sıfırlamada kayıtlı OTP ile doğrulama

Keycloak'ın yerleşik `reset credentials` akışı (ve kişi seçme adımı için yapılan kopyası `sky reset credentials`) son
adımda "Reset - Conditional OTP" alt akışını taşır: `Condition - user configured` +
`Reset OTP` (`reset-otp`). OTP'si olan herkeste koşul tutar ve `reset-otp` çalışır: config yoksa
(yerleşik akışta ve kopyada yok) mevcut OTP silinmez ama oturuma `CONFIGURE_TOTP` eklenir; kişi
e-postadaki bağlantıdan sonra kayıtlı kodunu girmek yerine "Mobil kimlik doğrulayıcıyı kur" (QR)
sayfasını görür, tamamlarsa iki OTP kaydı olur. Kayıtlı faktörle doğrulama hiç yapılmaz.

Karar (Microsoft Entra SSPR ve Google hesap kurtarma modeli): sıfırlamada kişi önceden **kayıtlı**
yöntemiyle doğrulanır; sıfırlama MFA yöntemini silmez, yenisini kurdurmaz. Uzlaştırıcının
`reconcile_reset_otp_step`'i, `reconcile_reset_choose_user`'dan hemen sonra, realm'in bağlı
sıfırlama akışında `reset-otp`'nin yerine aynı alt akışta, aynı öncelik ve `REQUIRED` ile
`auth-otp-form`'u (Keycloak'ın "OTP Form"u) koyar (`swap_flow_execution`, aynı durdurma kuralları).
Koşul aynen kalır:

- OTP'si olan kişi: e-postadaki bağlantı → kayıtlı doğrulayıcının kodu → yeni parola. OTP kaydı
  aynı kalır, kurulum istenmez. Yanlış kod brute force sayacına girer (giriş formundaki gibi);
  `failureFactor`'a (10) ulaşınca kişi kilitlenir ve doğru kod da reddedilir. Sıfırlama bitince
  kişi oturum açmış olur (Keycloak; Microsoft Entra'da kişi yeni parolayla ayrıca girer).
- OTP'si olmayan kişi (yalnız parola ya da passkey): koşul tutmaz, kod sorulmaz; bağlantıdan
  doğrudan yeni parola.
- `reset-password` parolayı akışta değil `UPDATE_PASSWORD` required action'ında değiştirir; OTP
  doğrulanmadan parola değişmez.

Admin REST, birden fazla gereklilik seçeneği sunan adımları (`auth-otp-form`, `reset-otp`)
`DISABLED` ekler; değişim yeni adımı ekledikten sonra `REQUIRED` yapar, ardından eskisini siler.
Bu iki yazım arasında kesilmiş bir koşuyu (aynı yerde REQUIRED `reset-otp` + DISABLED
`auth-otp-form`) sonraki koşu tamamlar (`reset-otp`'de config varsa değişim gibi reddeder). Acil yolun bıraktığı hâli (DISABLED `reset-otp` yanında
REQUIRED `auth-otp-form`, öncelik farklı olabilir) uzlaştırıcı devralır: yalnız DISABLED
`reset-otp`'yi siler; geri alınmış acil yolun DISABLED `auth-otp-form`'unu silip değişimi yapar.
Keycloak'ın yerleşik akışı değiştirilemez; realm yerleşik akışa bağlıysa
(yalnız kişi seçme adımının geri dönüşü kopyası olmayan bir realm'de) koşu uyarı yazar ve geçer.

`verify`'de değişimden sonra `ReconcileJson otp-guard` adımın gerçekten çalıştığını denetler:
tek REQUIRED `auth-otp-form`, CONDITIONAL bir alt akışta, alt akışın tek etkin koşulu REQUIRED
`conditional-user-configured`, alt akışta başka REQUIRED ya da CONDITIONAL adım yok, üstteki hiçbir alt
akış DISABLED değil. Değilse (Admin Console'da alt akış DISABLED yapılmış, koşul silinmiş, adım alt
akış dışına taşınmış ya da yanına REQUIRED bir adım, ör. WebAuthn, eklenmişse OTP'li kişi yalnız
e-postayla sıfırlar; `user configured` yanındaki her REQUIRED adımın kişide kurulu olmasını ister) `unchanged` satırı yazılmaz, yerine uyarı gelir; diğer adımlar koşar, koşu
başarı satırı yerine şu satırla **3** çıkış koduyla biter:

- `[reconcile] WARNING: OTP step of flow 'sky reset credentials': subflow 'sky reset credentials Reset - Conditional OTP' is DISABLED; OTP is not verified on reset as intended`
- `Account Center Keycloak configuration is reconciled except the reset OTP step (OTP step of flow 'sky reset credentials': subflow 'sky reset credentials Reset - Conditional OTP' is DISABLED); fix the subflow in the Admin Console and run again`

(Nedenin metni duruma göre değişir: `subflow '…' is REQUIRED, not CONDITIONAL`, `subflow '…' has the
enabled conditions […], not exactly one REQUIRED conditional-user-configured`, `subflow '…' also
requires [webauthn-authenticator REQUIRED] besides auth-otp-form, so a person with OTP alone skips it`,
`auth-otp-form is at the top level, outside a conditional subflow`.) Admin Console'da alt akış CONDITIONAL'a, koşul
yerine konup koşu yinelenir. Yayın wizard'ı `WARNING: OTP step of flow` satırında ve 3 çıkışında
durmalıdır. Realm yerleşik akışa bağlıysa `verify`'nin uyarısı:
`[reconcile] WARNING: OTP step of flow 'reset credentials' was not changed: Keycloak's built-in flow cannot be edited and runs reset-otp; a run with the default KEYCLOAK_RESET_CHOOSE_USER binds the realm to 'sky reset credentials' first`
(çıkış 0; wizard bunu da durdurucu saymalıdır, çünkü `reset-otp` e-postayla yeni OTP kurdurur).

Satırlar (realm `sky reset credentials`'a bağlı, ilk koşu):

- `[reconcile] OTP step of flow 'sky reset credentials': updated (reset-otp -> auth-otp-form in subflow 'sky reset credentials Reset - Conditional OTP', priority 20, REQUIRED)`

İkinci koşu:

- `[reconcile] OTP step of flow 'sky reset credentials': unchanged (auth-otp-form)`

Acil yol sonrası ilk koşu:
`[reconcile] OTP step of flow 'sky reset credentials': updated (removed the DISABLED reset-otp next to the REQUIRED auth-otp-form)`.

Öncelik Keycloak 26'nın yerleşik akışında 20'dir; değişim neyse onu korur. `reset-otp`'de
authenticator config varsa (Admin Console'dan "Remove one/all" seçilmişse) koşu hiçbir şey
yazmadan durur; o zaman önce config kaldırılır ya da koşu `KEYCLOAK_RESET_OTP_STEP=reset` ile
yapılır (o yönde `reset-otp` zaten yerindeyse `unchanged` der). Üretimdeki hâli salt okur
bir operatör betiği gösterir.

Geri dönüş bayrağı `KEYCLOAK_RESET_OTP_STEP` (varsayılan `verify`; `reset` Keycloak'ın
`reset-otp`'sini aynı yere geri koyar, beklenen satır `OTP step of flow 'sky reset credentials':
updated (auth-otp-form -> reset-otp …)`; başka değer koşuyu hiçbir şey okumadan durdurur). İkisi
de Keycloak'ın adımıdır; geri dönüş imaj sırası gerektirmez (§7). Dikkat: kişi seçme adımının yayın
sihirbazının `--rollback`'i realm'i yerleşik `reset credentials`'a bağlarsa yerleşik akıştaki
`reset-otp` (değiştirilemez) geri gelir.

**Acil yol (Admin Console, uzlaştırıcı gerekmez; yayın gelene kadar elle yapılmış fark olarak
not edilir):**

1. Admin Console → `e-skylab` realm'i → Authentication → `sky reset credentials`
   ("Used by: Reset credentials flow" yazmalı).
2. `… Reset - Conditional OTP` alt akışının satırındaki **+** → **Add step** → **OTP Form** → Add.
3. Yeni **OTP Form** satırının Requirement'ı → **Required**.
4. **Reset OTP** satırının Requirement'ı → **Disabled** (silmek yerine; geri dönüş tek tık).
   `Condition - user configured` DISABLED adımları saymaz, yalnız OTP Form'a bakar.
5. Dene: OTP'li bir test hesabıyla "Şifremi unuttum" → postadaki bağlantı → **kod sorulmalı**, QR
   gelmemeli → yeni parola. OTP'siz hesapla kod sorulmadan yeni parola.
6. Geri: Reset OTP → Required, OTP Form → Disabled (ya da sil).

Bu düzeltmeyi taşıyan uzlaştırıcı sonraki yayında acil yolun hâlini bozmaz, devralır (yukarıdaki
satır). Acil yol geri alınmışsa (Reset OTP Required, OTP Form Disabled) koşu önce DISABLED OTP
Form'u siler (`updated (removed the DISABLED auth-otp-form next to the REQUIRED reset-otp)`),
sonra değişimi yapar.

Bilinen sapmalar (ayrı karar): (a) OTP'si olmayan ama passkey'i olan yöneticiler sıfırlamada
ikinci doğrulama vermez (Microsoft yönetici rollerinden iki yöntem ister); istenirse passkey
doğrulaması sonraki iş. (b) Hem parolasını hem OTP cihazını kaybeden kişi kendi başına
sıfırlayamaz: yönetici Admin Console → Users → kişi → Credentials'tan OTP kaydını siler
(Microsoft'ta da yardım masası yolu).

Harness (`tests/reset-by-either-email.sh`): ilk uzlaştırma `reset-otp`'yi `auth-otp-form` ile
değiştirir, kopya yerleşik akıştan yalnız iki adımla ayrılır; DISABLED eklenmiş `auth-otp-form`'da
kesilmiş değişimi ikinci uzlaştırma tamamlar; no-op koşu `unchanged` der. §15'teki parola formunun geri dönüş
koşularında `KEYCLOAK_RESET_OTP_STEP=reset` kopyayı yerleşik akışın tam eşi yapar (ikinci koşu
sessiz); ileri koşu acil yolun hâlini devralır; geçersiz bayrak durdurulur. Postalar SkyNotify'dan çıktıktan sonra gerçek
sıfırlama: OTP'li kişide postadaki bağlantı kod sayfasını (`login-otp.ftl`) açar, QR kurulum
sayfası gelmez; yanlış kod sayfada tutar, doğru kod yeni parola sayfasına götürür; sonunda OTP
kaydı aynı (aynı kimlik), required action yok, parola yeni. OTP'siz kişide bağlantı doğrudan yeni
parola sayfasını açar. Yanlış kod brute force sayacını 1 yapar; ikinci sıfırlamada `failureFactor`
yanlış koddan (aralarında quick login denetiminden uzun bekleme) sonra kişi kilitlidir, doğru kod
reddedilir, parola değişmez. Alt akış DISABLED yapılınca gerçek koşu uyarı satırını yazar, `unchanged`
demez, diğer adımları koşar ve 3 ile biter. Planlayıcı vakaları: `otp-guard` (koşulsuz, REQUIRED alt
akış, üst düzey adım, yanında REQUIRED WebAuthn; DISABLED ya da ALTERNATIVE WebAuthn geçer) ve config'li `reset-otp`'de `resume` reddi.

## 18. Etkinlik sitelerinin site istemcileri ve editör grupları ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md) eki)

ARTLAB, YıldızJam ve SkyDays canlıdaki inscribed'ın kendi tenant'larıdır; tenant sitenin Site
client'ıdır. Üç betik sırayla koşar, hepsi §12'deki düzendedir (varsayılan `--check`, `--apply`
yazar, ikinci koşu hiçbir şey yazmaz; kcadm prompt'u ya da `--kcadm-config`):

1. `config/site-clients.sh [--site artlab|yildizjam|skydays]...` (varsayılan: üçü). `KEYCLOAK_REALM`
   zorunludur ve yalnız `e-skylab` ya da `e-skylab-sandbox` olabilir; başka değer ya da boş değer
   girişten önce `refusing realm …` ile 2 döner. Realm ya da `skycms` istemcisi yoksa 1 döner, hiçbir
   şey yazmaz. Her istemci:
   - gizli; standard flow açık ve PKCE `S256` zorunlu (NextAuth'un Keycloak sağlayıcısı PKCE gönderir);
     implicit ve direct grant kapalı; servis hesabı açık; `fullScopeAllowed=false`; consent kapalı;
   - redirect tam olarak `https://<site>.yildizskylab.com/api/auth/callback/keycloak` (sandbox'ta
     `https://sandbox-<site>.yildizskylab.com/…`), web origin site kökeni, post-logout `<köken>/*`.
     İstemcideki başka adresler (localhost dahil) silinir ve listelenir;
   - `aud` içinde `skycms`: ortak realm kapsamı `skycms-audience` (tek Audience mapper'ı, access token
     ve introspection), varsayılan kapsam; yoksa kurulur;
   - `aud` içinde `core`: `frontend-<site>-core-audience`, uzlaştırıcının `frontend-arge` için kurduğu
     biçimde; realm'de `core` yoksa `NOTE` ile atlanır;
   - tam yollu `groups`; `groups`'u başka biçimde yazan varsayılan ya da isteğe bağlı kapsam (Keycloak'ın
     `microprofile-jwt`'si realm rollerini `groups`'a yazar) yalnız bu istemciden ayrılır. İstemcinin
     kendi üzerindeki böyle bir mapper `PROBLEM`'dir.
   `frontend-main` ve `frontend-arge` elle yapılmıştır; betik onları yalnız raporlar (Full scope,
   redirect adresleri, `skycms`'in nereden geldiği).
2. `config/inscribed-cms-roles.sh --client frontend-<site>`: §12. Etkinlik siteleri de editör sitesidir
   (`cms:access`, `client:admin`); servis hesabı yalnız `content:read` + `schema:sync` alır. `cms-sync`
   (`POST /cms/sync`) yalnız `schema:sync` ister; yazma yetkisi gerekmez.
3. `config/site-editor-grants.sh [--site …]... [--team SITE=/YOL]...`: `cms:access` Privileged gruplardan
   `ADMIN` ve `YK`'ya (`/<AD>` ve `/UYELER/<AD>` hangisi varsa) ve sitenin iki takımının doğrudan
   `LIDERLER`/`KOORDINATORLER` alt gruplarına: sahip lab takımı ve etkinliğin organizasyon takımı
   (karar 2026-10-03, CONTEXT.md "Site editor"); `client:admin` `ADMIN` ve `YK` gruplarına;
   `content:read` `DK` gruplarına (DK okur, yazmaz: [ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md), §28). `DK`'da `cms:access` ya da
   `client:admin` varsa `WARNING` (alınmaz; `config/dk-read-only.sh` bir kez kaldırır). Takımlar:
   ARTLAB → `/UYELER/ARGE/AIRLAB` + `/UYELER/ORGANIZASYON/ARTLAB`, YıldızJam → `/UYELER/ARGE/GAMELAB`
   + `/UYELER/ORGANIZASYON/YILDIZJAM`, SkyDays → `/UYELER/ARGE/SKYSEC` + `/UYELER/ORGANIZASYON/SKYDAYS`.
   Realm'de olmayan bir takım ya da `LIDERLER`/`KOORDINATORLER`'i olmayan bir takım `WARNING`'dir; öbür
   yetkiler yine verilir. `--team` bir siteye bir en üst takım (`/UYELER/<alan>/<ekip>`) daha ekler;
   daha derin (alt ekip) ya da daha sığ bir yol girişten önce `refusing --team …` ile 2 döner
   ([ADR 0065](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0065-team-leaders-manage-their-subtree-through-core.md)'in 2026-10-12 eki). Kişiye, `/UYELER`'e ya da bir
   varsayılan grubu kapsayan gruba rol verilmez (`PROBLEM`). Hiçbir şey geri alınmaz: beklenmeyen bir
   sahip `WARNING`'dir. İstemci ya da rolleri (`cms:access`, `client:admin`, `content:read`) yoksa site
   `MISSING` ile atlanır, çıkış 1.

Harness `tests/site-clients.sh` (Dockerfile'daki stok Keycloak, dev modu, `docker run --rm`): realm
reddi, `--check`'in yazmadığı, planın tam boyu, istemci bayrakları ve adresleri, `microprofile-jwt`'nin
yalnız istemciden ayrıldığı, `frontend-main`'e yazılmadığı, ikinci koşunun yazmadığı; grupların tam
listesi; PKCE'li gerçek yetkilendirme kodu akışıyla AIRLAB liderinin token'ında `aud` ⊇ {skycms, core},
tam yollu `groups`, `roles` ⊇ {cms:access, content:read, content:write}; ARTLAB organizasyon
takımı liderinin de editör olduğu; organizasyon takımı yoksa `WARNING`; YıldızJam editörünün ARTLAB
token'ında CMS rolü olmadığı (Full scope kapalı); PKCE'siz akışın, localhost'un ve başka adreslerin
reddi; servis hesabının yalnız `content:read` + `schema:sync` taşıdığı; kaymanın onarımı; sandbox
realm'inde köken, `core` yokluğu ve `/UYELER/ADMIN`; secret'ın hiç basılmadığı.

Operatör: site CMS kurulum sihirbazı (`--site <site> --sandbox|--production`)
üç betiği Keycloak konteynerinde koşar (git'ten okur, SHA-256 ile denetler), secret'ı sunucuda
OpenBao'ya taşır, inscribed tenant'ını, Dokploy ortamını ve deploy hook'unu kurar. İmaj yayını
gerekmez: betikler imaja girmeden kullanılır.

**Ana sitenin sandbox'ı (`--site main`, 2026-10-04).** Production'daki `frontend-main` elle yapılmıştır
ve yalnız raporlanır; sandbox realm'inde ise yoktu. `site-clients.sh --site main` ve
`site-editor-grants.sh --site main` yalnız `KEYCLOAK_REALM=e-skylab-sandbox` ile çalışır; `e-skylab`'da
girişten önce `refusing --site main …` ile 2 döner. `--site main` varsayılana girmez, açıkça verilir.
İstemci etkinlik sitelerininkiyle aynı biçimdedir (PKCE `S256`, `fullScopeAllowed=false`, ortak
`skycms-audience`, `frontend-main-core-audience` (uzlaştırıcının adı ve biçimi), tam yollu `groups`);
köken `https://sandbox.yildizskylab.com` (sitenin kodu `sandbox.` ve `sandbox-` ile başlayan
`NEXTAUTH_URL`'yi sandbox sayar ve arama motorlarına kapatır), redirect birebir
`https://sandbox.yildizskylab.com/api/auth/callback/keycloak`. Rolleri `inscribed-cms-roles.sh --client
frontend-main` kurar (servis hesabı yalnız `content:read` + `schema:sync`); editörleri yalnız
Privileged gruplardır (takım yok; `--team main=/YOL` eklenebilir), `client:admin` `ADMIN` ve `YK`'ya.
Harness bunu da dener: production reddi, istemcinin biçimi, ADMIN üyesinin token'ında `cms:access` +
`client:admin`, düz üyede CMS rolü olmadığı, servis hesabının salt okuma kaldığı, ikinci koşunun
yazmadığı. Operatör: aynı sihirbaz, `--site main --sandbox`.

**Yalnız ortak kapsam (`--shared-scope`, 2026-10-05).** `site-clients.sh --shared-scope [--apply]`
yalnız ortak `skycms-audience` kapsamını kurar ya da onarır ve elle yapılmış istemcileri raporlar;
hiçbir site istemcisini okumaz, yazmaz (`--site` ile birlikte kullanım hatasıdır, çıkış 2). Kapsam
bugün etkinlik sitelerinden önce gerekiyor: production'da `frontend-main` ve `frontend-arge`'ın
varsayılan kapsamıdır, `config/skyapp-cms-editor.sh` de `skyapp`'e bağlar ve kapsamda `skycms`'i
access token'a yazan bir Audience mapper'ı yoksa `MISSING` ile durur. Production'daki kapsam elle
yapılmıştı; 2026-09-21 realm dökümünde tek mapper'ı `audience-mapper`'dır ve ne
`included.client.audience` ne `included.custom.audience` taşır, yani Keycloak onun için hiçbir şey
eklemez. `skycms` o güne kadar `frontend-main` token'ına yalnız audience-resolve ile, kişi bir
`skycms` rolü taşıyorsa giriyordu. Betik kapsamın kendi `skycms-audience` mapper'ını ekler
(access token ve introspection, ID token değil), öznitelikleri `include.in.token.scope=false`,
`display.on.consent.screen=false` yapar ve yalnız `skycms`'i adlandıran (ya da hiçbir audience
adlandırmayan) başka bir Audience mapper'ını kendi mapper'ı yerindeyken siler: o mapper'ın
ekleyebileceği her şeyi kendi mapper'ı da ekler. Başka bir audience adlandıran mapper `PROBLEM`'dir
ve kalır. Harness: `tests/site-clients.sh` (production'ın biçimi, plan, yazılanlar, `skycms`'siz
kişinin `frontend-main` token'ında önce yok sonra var olan `skycms`, ikinci koşu, özel audience,
başka audience) ve `tests/skyapp-cms-editor.sh` (production'ın 2026-10-05'te bastığı `MISSING`
satırı, `--shared-scope --apply`'dan sonra koşunun sürmesi). Operatör
sihirbazı bunu `skyapp-cms-editor.sh`'tan önce koşar.

## 19. core'un kaynak rolleri ve Privileged gruplara bir kez verilmesi ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md))

core bugün etkinlik, bilet, sertifika, kullanıcı, grup gibi işlerde "kişi `ADMIN`, `YK` ya da `DK`
grubunda mı" diye bakar (Privileged). [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md) bunu Microsoft'un uygulama rolleri modeline taşır:
her kaynak için `core` istemcisinde bir rol, rollerin gruplara eşlemesi SKY LAB admin panelinden.
Rol listesi ve her rolün core'da hangi denetimin yerini aldığı core'la paylaşılan
"Sözleşme: core'un kaynak rolleri" tablosundadır (core
04/05 aynı adları okur; adı değiştiren önce o tabloyu değiştirir):

`event:manage`, `season:manage`, `ticket:manage`, `ticket:validate`, `competitor:manage`,
`media:manage`, `media:private:read`, `certificate:manage`, `users:manage`, `groups:manage`,
`github:activity:read` (yeni) ve `url:moderator`, `url:access` (var olan; kısa link ve form
bağlantısında Privileged'ın yetkisini bugün de bu ikisi veriyor).

**Haber rolleri ([ADR 0099](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md)).** `news:approve` (YK'nın haber
sürümü kararı: onayla, geri gönder, reddet, yüzeyi daralt, öne çıkar) ve `news:manage` (her ekibin ve
kulübün haberini yaz, arşivle, arşivden geri getir) listeye eklendi. Yazma rolleridir: yalnız `ADMIN` ve
`YK`'ya bir kez tohumlanır (`/ADMIN`, `/YK`, `/UYELER/ADMIN`, `/UYELER/YK`'dan hangisi varsa);
DK'ya verilmez ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md); `config/dk-read-only.sh` onları yazma rolü sayar, DK'da görünürlerse
`app-assignments` S2-fazla der). Leader gruplarına da verilmez: liderin haber hakkı core'un liderlik
cevabından gelir (Team mail kalıbı). Yayında beklenen satırlar: tam uzlaştırma `client roles of core
(18 resource roles): created (news:approve, news:manage)` ve `WARNING: core roles not yet granted to
the Privileged groups: news:approve news:manage (…)`; operatörün `core-roles` kuru koşusu iki rol için
`/ADMIN` ve `/UYELER/YK` eşlemeleri (production'da 2 rol × 2 grup = 4 eşleme) ve iki işaret yazımı;
uygulayan koşu `core role news:approve: seeded once to /ADMIN,/UYELER/YK (granted to: /ADMIN,
/UYELER/YK)` (aynısı `news:manage`); ikinci koşu `group mappings of the core resource roles:
unchanged`. Panelin token'ı `core`'un her rolünü kapsamında taşıdığı için yeni adım gerekmez.

**Çalışma alanı rolü ([ADR 0096](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0096-team-workspace-runs-team-meetings-tasks-and-reports-in-core-apart-from-events.md)).** `workspace:manage`
(her ekibin çalışma alanını yönet: toplantı, yoklama, görev, değerlendirme) listeye eklendi. Yazma
rolüdür, core onu yönetici rolü sayar: yalnız `ADMIN` ve `YK`'ya bir kez tohumlanır. DK'ya verilmez
([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md); okuması `global:read`'den gelir, `config/dk-read-only.sh` rolü yazma rolü sayar), Leader
gruplarına da verilmez (lider kendi ekibini core'un liderlik cevabıyla yönetir). core yetkiyi gruplardan
okurken (`AUTHZ_ROLE_MODE=groups`) rol hiçbir kararı değiştirmez; `both` ve `roles` kiplerinde ADMIN ve
YK'nın zaten yapabildiğini verir.

**Başvuru rolü.** `subject-request:manage` (kişisel veri başvurularının kaydını görür ve yönetir) listeye
eklendi. Aynı kalıptır: yazma rolü, core onu yönetici rolü sayar, yalnız `ADMIN` ve `YK`'ya bir kez
tohumlanır, DK'ya ve Leader gruplarına verilmez. Farkı okumadadır: core bu kaydın okunmasını da yazma
sayar, DK onu `global:read` ile de okumaz ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md), karar 4). `AUTHZ_ROLE_MODE=groups`'ta
rol hiçbir kararı değiştirmez; `both` ve `roles` kiplerinde ADMIN ve YK'nın bugün yapabildiğini verir.

**Yayında beklenen satırlar (`subject-request:manage` ve `workspace:manage` aynı yayında; production).**
`<n>` listedeki rol sayısıdır.

- Tam uzlaştırmanın kuru koşusu iki yazma tutar, rol başına bir `would kcadm create clients/<core>/roles
  (-s name=<rol> …)`; `client roles of core (<n> resource roles): created (subject-request:manage,
  workspace:manage)` ve `WARNING: core roles not yet granted to the Privileged groups:
  subject-request:manage workspace:manage (…)`. Kapsam satırları `unchanged` der (`role scope mappings of
  admin (every role of core, forms): unchanged`, `role scope mappings of api-docs (every role of core,
  skynotify): unchanged`): roller henüz olmadığı için kuru koşu eklenecekleri göremez. Son satır
  `Account Center Keycloak configuration is checked; nothing was written (2 write(s) withheld).`
- Uygulayan koşu rolleri oluşturur ve `core`'un her rolünü taşıyan iki istemcinin rol kapsamına ekler:
  aynı iki satır `updated (+core/subject-request:manage +core/workspace:manage)` olur. Kapsam kimseye rol
  vermez.
- Operatörün `core-roles` kuru koşusu `client roles of core (<n> resource roles): unchanged` ile başlar ve
  dört yazma tutar: `/ADMIN` ve `/UYELER/YK`'ya birer eşleme (iki rol tek yazmada) ve iki işaret. Her rol
  için `core role <rol>: seeded once to /ADMIN,/UYELER/YK (granted to: /ADMIN, /UYELER/YK)`; son satır
  `Core resource roles are checked; nothing was written (4 write(s) withheld).` Sayı şöyle kurulur:
  oluşturulan rol + var olan `ADMIN` ve `YK` kökü başına bir eşleme (rol sayısından bağımsız) + rol başına
  bir işaret; production'da 0 + 2 + 2.
- Sandbox'ta tam uzlaştırma koşmaz, `core-roles` rolleri de oluşturur; orada `/UYELER/ADMIN` de var:
  2 rol + 3 eşleme + 2 işaret = yedi yazma. Satırlar `client roles of core (<n> resource roles): created
  (subject-request:manage, workspace:manage)` ve rol başına `core role <rol>: seeded once to
  /ADMIN,/UYELER/ADMIN,/UYELER/YK (granted to: /ADMIN, /UYELER/ADMIN, /UYELER/YK)`. Gruplar değişmişse
  sayı aynı kuralla yeniden hesaplanır.
- İkinci koşu `group mappings of the core resource roles: unchanged (each seeded once; the SKY LAB admin
  panel owns them)` der ve 0 yazar.

**Üyelik rolleri.** Yıllık üyelik için listeye iki yazma rolü eklendi; core ikisini de yönetici rolü sayar,
DK'ya, Leader gruplarına ve servis hesaplarına verilmez (DK kayıtları `global:read` ile okur).

- `membership:manage` (kaydet, iptal et, yıl ayarını yap) `ADMIN` ve `YK`'ya bir kez tohumlanır.
- `membership:record` (kaydet, kayıtları oku; iptal yok) **hiçbir gruba tohumlanmaz**
  (`CORE_ROLE_SEED_GROUPS`'ta boş liste): uyarıda "bekliyor" diye görünmez, işaret almaz. Tek yeri yetki
  paketi `/ROLLER/CORE-UYELIK-KAYIT`'tır (§26). Bir Privileged kökte görünürse `app-assignments` S2-fazla der.

**Yayında beklenen satırlar (üyelik rolleri; aynı yayının öbür satırlarına eklenir).** Sıra: tam
uzlaştırma, `core-roles`, `role-groups`. Rol yokken koşan `role-groups` paketi `WARNING` ile atlar.

- Tam uzlaştırmanın kuru koşusu bu iş için iki yazma tutar (iki rol) ve `client roles of core (<n> resource
  roles): created (membership:record, membership:manage)` ile `WARNING: core roles not yet granted to the
  Privileged groups: membership:manage (…)` basar. Uygulayan koşu iki rolü `core`'un her rolünü taşıyan
  istemcilerin rol kapsamına da ekler: `updated (+core/membership:manage +core/membership:record)`.
- Operatörün `core-roles` koşusu: production'da üç yazma (`/ADMIN` ve `/UYELER/YK`'ya birer eşleme, bir
  işaret); `core role membership:manage: seeded once to /ADMIN,/UYELER/YK (granted to: /ADMIN, /UYELER/YK)`.
  Rolleri de kendisi oluşturduğu sandbox'ta, `/UYELER/ADMIN` ile, altı yazma: 2 rol + 3 eşleme + 1 işaret.
- Operatörün `role-groups` koşusu: iki değişiklik (`/ROLLER/CORE-UYELIK-KAYIT` açılır, `core/membership:record`
  eşlenir). Paket üyesiz gelir.
- Üç adımın da ikinci koşusu bu iş için 0 yazar.

Davranış değişmesin diye her rol o günkü Privileged gruplara verildi: `ADMIN`, `YK`, `DK`; her biri
`/<AD>` ve `/UYELER/<AD>` yollarından hangisi varsa (`site-editor-grants.sh` ile aynı kural).
Keycloak'ta bir grubun rolleri alt gruplarının üyelerine de geçer; bu altı yoldan birinin alt
grubundaki (ör. `/UYELER/YK/…`) kişi rolleri miras alır.

**DK salt okur (2026-10-14).** Yazma rolleri artık yalnız `ADMIN` ve `YK`'ya
tohumlanır (`CORE_PRIVILEGED_NAMES=(ADMIN YK)`). Listeye iki okuma rolü eklendi, kendi grup kümeleriyle
(`CORE_ROLE_SEED_GROUPS`): `global:read` yalnız `DK`'ya (Entra Global Reader), `audit:read` `ADMIN`,
`YK` ve `DK`'ya (ekip denetim kaydı). `url:access` (kişinin kendi kısa linkleri,
uygulama rolü) da üçüne tohumlanır: DK onu tutar; production'da zaten işaretli, yalnız yeni
bir realm'i etkiler. Operatör koşusu her küme için ayrı tohumlar,
önce yazma rollerinin kümesini. DK'nın daha önce aldığı yazma rolleri işaretli olduğu için bu adım onları
kaldırmaz; bir kez kaldırma `config/dk-read-only.sh`'tır (§28).

**Birebir karşılık değildir.** core'un `isPrivileged`'ı adı `ADMIN`, `YK` ya da `DK` olan bir grubu
ağacın **herhangi bir yerinde** Privileged sayar; tohumlama yalnız altı yolu kapsar: `/ADMIN`,
`/YK`, `/DK`, `/UYELER/ADMIN`, `/UYELER/YK`, `/UYELER/DK`. Bu yolların dışında aynı adı taşıyan bir
grubun (ör. `/TAKIMLAR/<takım>/YK`) üyeleri bugün core'da Privileged'dır ama bu rolleri almaz. Bu
yüzden core `AUTHZ_ROLE_MODE`'u `roles`'a çevirmeden önce production'da bu altı yolun dışında
`ADMIN`, `YK` ya da `DK` adlı gruplar listelenir (Admin Console → Groups arama kutusu, üç ad için);
her biri ya SKY LAB admin panelinden rolleri alır ya da bilerek dışarıda bırakılır.

**Bir kez.** Rol verildikten sonra rolün `skylab.seeded-group-mappings` özniteliğine zaman ve grup
yolları yazılır (ör. `2026-10-04T09:00:00Z /ADMIN,/UYELER/YK,/UYELER/DK`). İşaretli bir role
uzlaştırıcı bir daha eşleme eklemez; admin panelinden kaldırılan eşleme geri gelmez, eklenen
eşleme silinmez. Hiçbir koşu eşleme ya da rol silmez. Listeye sonradan eklenen bir rol kendi ilk
koşusunda (işaretsiz olduğu için) aynı gruplara verilir. Rolün kendisi silinirse bir sonraki koşu
(uzlaştırıcı kimliğininki de) onu yeniden oluşturur; işaret rolle birlikte gittiği için rol
işaretsizdir. Uzlaştırıcı kimliği onu gruplara **vermez**, yalnız uyarır; rolü yeniden veren
yalnız operatörün `core-roles` koşusudur. Eşlemeler önce yazılır, işaret en son; yarıda kalan
koşu sonraki koşuda tamamlanır (var olan eşleme yeniden yazılmaz).

**Kim yazar.** Rolleri oluşturmak `manage-clients` ister, uzlaştırıcı kimliğinde var. Gruba rol
vermek kullanıcı yetkisi (`manage-users`) ister; uzlaştırıcı kimliğinde yoktur ve ona verilmez
(`keycloak-mailer` ve `core-erasure` ile aynı gerekçe). Bu yüzden:

- Tam uzlaştırma (uzlaştırıcı kimliği) eksik rolleri oluşturur ve işaretsiz roller için
  `WARNING: core roles not yet granted to the Privileged groups: … run this step alone with an
  operator session: KEYCLOAK_RECONCILE_ONLY=core-roles` yazar. Hepsi işaretliyse iki satır da
  `unchanged`'dir (`client roles of core (<n> resource roles): unchanged`, `group mappings of the
  core resource roles: unchanged (…)`).
- Operatör aynı adımı kendi kcadm oturumuyla tek başına koşar ve tohumlar (Keycloak konteynerinde;
  kullanıcı adını `read` sorar, parola kcadm'ın kendi prompt'una girilir, config dosyası sonda
  silinir):

```bash
read -r -p 'master realm geçici yönetici: ' OPERATOR_USER
/opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
  --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
KEYCLOAK_REALM=e-skylab \
KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/kcadm-operator.config \
KEYCLOAK_RECONCILE_ONLY=core-roles \
  /opt/keycloak/config/reconcile-account-center.sh
rm -f /tmp/kcadm-operator.config
```

  Her işaretsiz rol için `core role <rol>: seeded once to <yollar> (granted to: <yeni eşlenenler>)`
  satırı, sonunda `Core resource roles are reconciled.` basılır. Eksik bir Privileged grup (ör. `DK`
  yoksa) uyarıdır, ona rol verilmez. Hiç Privileged grup yoksa hiçbir şey yazılmaz ve roller
  işaretsiz kalır. Bir varsayılan grup (`default-groups`) bir Privileged grubun kendisi ya da altıysa
  koşu hiçbir şey yazmadan hata verir: her yeni kişi bu rolleri alırdı. Denetimler kapalı tarafta
  başarısız olur: varsayılan grupların okunması başarısız olursa (`The default groups of realm …
  could not be read`) ya da bir Privileged grubun araması Keycloak'ın "yok" cevabı dışında bir
  nedenle başarısız olursa (`The Privileged group … could not be looked up`) koşu hiçbir eşleme ve
  işaret yazmadan hata verir; yalnız gerçek "yok" cevabı grubu eksik sayar.

`core` istemcisinin adı `KEYCLOAK_CORE_CLIENT_ID` ile değişir (varsayılan `core`); istemci yoksa
uyarıyla atlanır.

**Sıra.** Adım admin panelinin adımından (§16) önce koşar; tam uzlaştırmada yeni roller aynı koşuda
`admin` istemcisinin rol kapsamına girer. Operatör yolunda `core-roles`'tan sonra
`admin-panel-client` adımı da koşulur. Yeni rol getiren yayında tam uzlaştırma ile `core-roles` aynı
oturumda, ara vermeden koşulur: ikisinin arasına düşen gece sapma alarmı (§33.1) henüz tohumlanmamış
rolün her eksik eşlemesini `S2-eksik` sayar (rol başına iki: `/ADMIN` ve `/UYELER/YK`). core'un rol denetimine geçen sürümü
production'a ancak bu adım production'da tohumlandıktan sonra çıkar.

**Token boyutu.** Bir Privileged kişinin `core` rolleri olan her token'ı (bugün `admin`, ve tam
kapsamlı giriş istemcileri) taşıdığı `core` rollerinin adı kadar büyür (rol başına yaklaşık 20 bayt; ADMIN ve YK'da yazma rolleri ve
`audit:read`, DK'da yalnız `global:read` ve `audit:read`). `admin` §16'da daraldığı için bu
pay oradan geliyor; tam kapsamlı diğer istemciler sonraki adımlarda daralır (§21).

Geri dönüş: roller zararsızdır (core 04'e kadar okumaz). Eşlemeler Admin Console'dan ya da SKY LAB
admin panelinden kaldırılabilir; işaret kaldığı için uzlaştırıcı onları geri koymaz. Yeniden
tohumlamak için rolün özniteliği silinir ve operatör adımı koşulur.

Harness (`tests/core-roles.sh`, `run-integration.sh` çağırır): ilk tam koşu listedeki rolleri açıklamalarıyla
oluşturur, hiçbirini gruba vermez, işaretlemez ve operatör adımını söyleyen uyarıyı basar; admin
panelinin kapsamı yeni rolleri içerir. Operatör adımı: Privileged bir varsayılan grup varken
reddeder ve yazmaz; varsayılan grupların ya da `/UYELER/YK`'nın okunması (enjekte edilmiş bir
kcadm hatasıyla, `tests/kcadm-core-roles-failure.sh`) başarısız olunca da reddeder ve yazmaz; sonra
yazma rollerini yalnız `/ADMIN` ve `/UYELER/YK`'ya, `audit:read`'i ve `url:access`'i bu ikisine ve
aşama için açılan `/UYELER/DK`'ya, `global:read`'i yalnız `/UYELER/DK`'ya verir, eksik Privileged grup
bildirmez, her rolü işaretler (listede olmayan `url:create`'e dokunmaz); DK üyesinin `admin`
token'ında core rolü olarak yalnız `audit:read`, `global:read` ve `url:access` vardır.
`/UYELER/DK` aşamanın sonunda silinir. Gerçek authorization code girişinde YK üyesinin `admin`
token'ında roller var; grupsuz kişide yok; YK'nın bir alt grubuna eklenen kişide miras yoluyla var.
Panelden kaldırılmış bir eşleme ikinci koşuda geri gelmez, panelden eklenmiş bir eşleme silinmez; işareti kaldırılan rol (listeye yeni eklenmiş gibi) üçüncü koşuda yalnız eksik
gruba verilir. Değişiklik üretmeyen tam koşu rolleri, işaretleri ve grupların eşlemelerini de
karşılaştırır.

### 19.1 `competition:manage`: `competitor:manage`'ın yeni adı (yarışma modülü, [ADR 0068](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0068-competitions-belong-to-an-event-and-score-through-strategies.md))

core'un yarışma modülü (core-backend `feat/competitions-core`, `docs/authz-roles.md`) eski
yarışmacı yetkisini `competition:manage` adıyla okur. Geçişte core iki adı eşdeğer sayar
(`renamedRoles`): birini taşıyan ikisinin verdiğini alır. Sıra: core yayınlanır; Keycloak yeni rolü
oluşturur ve eskinin bulunduğu her yere verir (bu adım); eski `competitor:manage` daha sonraki bir
değişiklikte kalkar, bu adım onu silmez.

Uzlaştırıcı rolü diğerleri gibi her koşuda oluşturur (açıklamasıyla) ve işaretsizse ayrı bir uyarıyla
bildirir (`WARNING: core roles not yet carried over from their old names: competition:manage (from
competitor:manage) …`; Privileged grupların uyarısında geçmez). Operatörün
`core-roles` koşusu onu Privileged gruplara **değil**, o anda `competitor:manage`'ın bulunduğu her yere
**bir kez** verir; böylece ad değişikliği kimseye yetki kazandırmaz, kimseden almaz (admin panelinden
bir gruptan kaldırılmış ya da bir gruba eklenmiş eski rol aynen izlenir):

- doğrudan eşlendiği gruplar ve kullanıcılar (servis hesapları dahil);
- onu içeren kompozit roller (realm rolleri ve her istemcinin rolleri);
- `fullScopeAllowed`'ı kapalı istemcilerin rol kapsamı ve istemci kapsamları (client scope) — rol
  token'a ancak kapsamdaysa girer.

Önce her şey okunur; bir okuma başarısız olursa (`… could not be read in realm …; nothing was
granted`) hiçbir şey yazılmadan koşu durur; bir yazma başarısız olursa işaret yazılmadan durur (yeniden
koşmak eksikleri tamamlar). Sonra eksik yerlere yeni rol eklenir, en son işaret yazılır. İşaret yalnız
sayı taşır, çünkü Keycloak'ta bir rol özniteliğinin değeri en çok 255 karakterdir ve çok sayıda grup
yolu sığmaz: `skylab.seeded-group-mappings` = `<zaman> where competitor:manage is held: groups <sayı>;
users <sayı>; composite roles <sayı>; role scopes <sayı>; client scopes <sayı>`. Adlar log satırındadır:
`core role competition:manage: seeded once where competitor:manage is held: groups <yollar>; users
<sayı>; composite roles <adlar>; role scopes <istemciler>; client scopes <adlar> (granted to N of them;
the rest already held it)`. Kullanıcı adları ne log'a ne işarete yazılır, yalnız sayıları. Eski rol
henüz işaretsizse (ör. Privileged grubu olmayan yeni bir realm) yeni rol işaretlenmez, uyarılır
(`not carried over: its old name competitor:manage is not seeded yet`); eski rol tohumlandığı koşuda
ya da sonrakinde yeni rol onu izler. Yeni bir
realm'de iki rol aynı koşuda işaretsizse önce Privileged roller tohumlanır, sonra yeni ad eskinin
gruplarını izler. İşaretli rol için sonraki koşular bir şey yapmaz; işaret silinirse sonraki
operatör koşusu yalnız eksik yerlere yeniden verir.

Production sırası: Keycloak yayını (§19'daki gibi uzlaştırma) → operatörün `core-roles` koşusu
(`seeded once where competitor:manage is held` satırı; `granted to` sayısı eski rolün bulunduğu yer
sayısına yakın olmalı) → `admin-panel-client` adımı. Rol Keycloak'ta oluşana kadar core'un açılış
denetimi onu eksik listeler; bu arada kimse bir şey kaybetmez (core iki adı eşdeğer okur).

**Geri alma ve 02b.** Tohumlamadan sonra core iki adı eşdeğer okur: bir yerden yetkiyi geri almak
için **iki rol de** kaldırılır (yalnız `competitor:manage`'ı kaldırmak yetmez). Tohumlama tek seferliktir:
sonradan admin panelinden yalnız eski rolün verildiği yerlere yeni rol kendiliğinden gitmez (geçişte
kayıp yok, core eşdeğer okur). Eski rolü silen değişiklikten (yarışma 02b) önce: yeni rolün işareti
silinir, operatör `core-roles`'u yeniden koşar (eksikleri tamamlar), eski rolün sahipleri ⊆ yeni rolün
sahipleri denetlenir; rol adıyla atıf yapan ama eşleme olmayan yerler (kimlik sağlayıcı, federasyon ve
protokol mapper'ları, yetkilendirme politikaları, `conditional-user-role` akış koşulları) ve eski rolün
kompozit olup olmadığı ayrıca denetlenir.

Harness (`tests/core-roles.sh`): ilk koşu listedeki rolleri oluşturur, `competition:manage` açıklamasında
`competitor:manage` ve [ADR 0068](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0068-competitions-belong-to-an-event-and-score-through-strategies.md) geçer. Operatör koşusundan önce eski rol Privileged olmayan bir gruba,
uzun adlı 8 takım grubuna (yolları toplamı 255'i aşar), bir kullanıcıya, bir realm kompozit rolüne ve
bir istemci kapsamına eşlenir; koşudan sonra yeni rolün
grupları eskininkilerle birebir aynı, doğrudan kullanıcısı aynı, kompozit rol ve istemci kapsamı iki adı
da içerir, admin panelinin rol kapsamı ikisini de taşır, log bütün yolları adlandırır, işaret 255
karakteri aşmaz ve sayıları doğrudur, işaret ve log'da kullanıcı adı yok. İlk koşunun uyarısı rolü
Privileged gruplara değil eski adına bağlar. Sonra
işareti silinip `/ADMIN`'den kaldırılan rol için `client-scopes` okuması enjekte edilerek bozulur:
koşu yazmadan ve işaretlemeden reddeder; gerçek koşu yalnız `/ADMIN`'e verir (`granted to 1 of them`).

## 20. core'un servis rolleri: `media:attach`, `ticket:forms`, `url:forms`, `users:read`, `consent:record` (Forms servis hesabı)

Bir ürünün servis hesabının (client credentials) taşıdığı ve core'un `resource_access.core.roles`'tan
okuduğu `core` istemci rolleri. Hepsinde core `aud` içinde `core` ister.

| Rol | core'da ne açar | Sahibi |
| --- | --- | --- |
| `media:attach` | `POST /v1/media/{id}/attachments`, `DELETE …/attachments/{attachmentId}`, anonim form yüklemesinin kuralı ([ADR 0052](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0052-media-declares-a-purpose-and-the-owner-decides-reads.md)); `azp`/`client_id` core'un `MEDIA_SERVICE_CLIENTS` listesinde olmalı (ayarsızken `forms:forms`) | yalnız servis hesapları |
| `ticket:forms` | Forms cevaplarını bildirir, `POST /v1/forms/{formId}/responses` (core `docs/form-response-tickets.md`); core, bir Etkinlik formuna kabul edilen cevabın kazandırdığı Ticket'ları yazar. core yalnız `forms` ürününün servis hesabından kabul eder | yalnız servis hesapları |
| `url:forms` | forma bağlı kısa linkler (`/v1/urls/forms/{formId}`, `GET /v1/urls/availability`) | yalnız servis hesapları |
| `users:read` | `GET /v1/users/{id}` | kişiler de taşıyabilir (Java döneminden) |
| `consent:record` | Davet onayı / tanıtım izni kaydı: `POST /v1/consents`, `POST /v1/consents/withdrawals`, `POST /v1/consents/lookup` (core `docs/contact-consents.md`, [ADR 0062](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0062-retention-periods-and-periodic-destruction.md)); `azp` core'un `CONTACT_CONSENT_SERVICE_CLIENTS` listesinde olmalı (ayarsızken `forms:forms,place:place,guessr:guessr`). Ayrıntı §20.2 | yalnız servis hesapları |

`ticket:forms` adını core verir (`internal/authz/authorizer.go`, core-backend#201): admin-token-authz
sözleşmesindeki `ticket:manage` ve `ticket:validate` ile aynı biçim, o tablodaki bir rolle çakışmaz;
Privileged rol değildir, hiçbir gruba verilmez. Forms Guest apply'ı artık çağırmaz; Guest apply için
servis rolü yoktur. `url:forms` ve `users:read` production'da daha önce elle verilmişti (forms-url-role wizard'ı,
Java dönemi); şimdi öbür ikisiyle aynı adımda kodlu. Kişinin token'ında `client_id` yoktur; core
servis rollerini kişiden kabul etmez. Uzlaştırıcının listesi (`CORE_SERVICE_ROLE_DEFINITIONS`; rol,
istemciler, sahiplik, açıklama) `media:attach` için core'un `MEDIA_SERVICE_CLIENTS`'ıyla aynı
tutulur; CMS'in servis istemcisi ikisine birlikte eklenir. `ticket:forms` ve `url:forms` yalnız
`forms` içindir. core ürünü `client_id == azp`'den okur: `forms` yalnız servis hesabıdır (standart
akış, implicit akış ve direct access grants kapalı), yani `forms` token'ı her zaman servis
hesabınındır. Forms kişileri `skyforms` istemcisiyle giriş yaptırır; forms-frontend `forms`'u yalnız
core sorgusunda parametre olarak, forms-backend yalnız client-credentials kimliği olarak kullanır
(forms-frontend `f94a441`, forms-backend `b7baa07`, `origin/production`, 2026-10-07). Production ve
sandbox'ta `standardFlowEnabled=true` ölçüldü (2026-10-07, Evaluate); operatör adımı kapatır.

**Ne yapılır** (`reconcile_core_service_roles`, core rollerinin adımından sonra, admin panelinin
adımından önce):

| Ne | Kim | Davranış |
| --- | --- | --- |
| `core` istemcisinde Forms'un beş rolü | her koşu | yoksa açıklamasıyla oluşturulur (`manage-clients`; varsa açıklamaya dokunulmaz); yeni rol aynı koşuda admin panelinin rol kapsamına girer (§16), kişi taşımadığı için panel token'ına girmez |
| `forms`'un varsayılan kapsamı `roles` | her koşu | yalnız doğrulanır: `resource_access`'i ve audience resolve mapper'ı ile `aud: core`'u o verir. Yoksa uyarı; istemciye dokunulmaz. İkinci bir audience mapper **eklenmez** |
| `forms`'un rol kapsamı | her koşu | `fullScopeAllowed=false` ise eksik `core/<rol>` kapsam eşlemesine eklenir (yoksa rol token'a girmez); tam kapsamda bir şey yapılmaz |
| `forms` yalnız servis hesabı (`CORE_SERVICE_ONLY_CLIENTS`) | uzlaştırıcı doğrular, operatör yazar | `standardFlowEnabled`, `implicitFlowEnabled`, `directAccessGrantsEnabled` `false` ise `client forms: service account only, verified`; değilse uzlaştırıcı kimliği uyarır ve dokunmaz, operatör adımı `false` olmayanları `false` yapar (`would set standardFlowEnabled=false on client forms …`, `client forms: updated (…)`). Başka istemciye dokunulmaz |
| `service-account-forms`'a roller | yalnız operatör | eksik olan verilir; rolün `skylab.granted-service-accounts` özniteliğine zaman ve servis hesapları yazılır (ör. `2026-10-06T20:00:00Z service-account-forms`); elle verilmiş rol `unchanged (held)` olur ve yalnız kaydı yazılır |
| Başka sahipler | yalnız operatör | yalnız servis hesaplarının rolünü taşıyan kullanıcı, grup, varsayılan rol ya da onu içeren bileşik rol (composite; realm'in ve her istemcinin rolleri bir kez taranır) uyarıyla bildirilir (`users:read` için değil); servis hesabının listede olmayan core rolleri `NOTE` ile bildirilir; **hiçbir şey silinmez** |

`forms` istemcisi yoksa ya da servis hesabı kapalıysa uyarı yazılır ve atlanır; istemcinin
ayarları değiştirilmez. `core` yoksa adım atlanır.

**Kim yazar.** Servis hesabına rol vermek ve onun rollerini okumak kullanıcı yetkisi ister;
uzlaştırıcı kimliğinde yoktur (§19 ile aynı gerekçe). Uzlaştırıcı kimliği rolleri ve kapsam
eşlemelerini kurar, servis hesabını okuyamaz: öznitelikte servis hesabı yazılıysa `service account
service-account-forms: <rol> unchanged (granted by the operator step at …)`, yazılı değilse
`WARNING: <rol> is not yet granted to service account service-account-forms by the operator step …
KEYCLOAK_RECONCILE_ONLY=service-roles (runbook §20)` basar. Operatör adımı her koşuda servis
hesabının rollerini yeniden okur. Adımın eski adı `KEYCLOAK_RECONCILE_ONLY=media-attach` aynı adımı
koşar.

**Kuru koşu.** `KEYCLOAK_RECONCILE_CHECK=true` (yalnız operatör oturumu ve `service-roles` ile, ya da
§26/§27'nin `role-groups`/`leader-app-roles` adımlarıyla; başka türlüsü 2 ile reddedilir) her şeyi okur, her değişikliği `would create …`, `would set … on client
forms …`, `would map …`, `would grant
<rol> to service account …`, `would record the grant of …` diye yazar ve hiçbir şey yazmaz. Son
satırlar `check: N change(s) pending; nothing was written` ve `Core service roles are checked;
nothing was written.` Uygulayan koşu `applied N change(s)` ve `Core service roles are reconciled.`
ile biter; ikinci koşu `applied 0 change(s)`.

**Kapalı tarafta başarısızlık.** Operatör adımı önce her şeyi okur (istemci, bayraklar, varsayılan
kapsamlar, rol kapsamı, servis hesabı ve rolleri, varsayılan rol, rollerin kullanıcıları ve
grupları), sonra yazar. Bir okuma Keycloak'ın "yok" cevabı dışında başarısız olursa (`… could not be
read in realm …; nothing was granted`) koşu hiçbir şey vermeden ve işaretlemeden hata verir; boş
cevap "yok" sayılmaz. Eksik rolün oluşturulması (zararsız, hiçbir şey vermez) okumalardan önce gelir.
İstisna: eksik varsayılan `roles` kapsamı okuma sırasında eklenir (§20.1); sonraki bir okuma düşerse
kapsam eklenmiş kalır (zararsız, idempotent).

Operatör adımı (Keycloak konteynerinde; kullanıcı adını `read` sorar, parola kcadm'ın kendi
prompt'una girilir, config dosyası sonda silinir). Önce sandbox, sonra production; önce kuru koşu:

```bash
read -r -p 'master realm geçici yönetici: ' OPERATOR_USER
/opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
  --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
KEYCLOAK_REALM=e-skylab-sandbox \
KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/kcadm-operator.config \
KEYCLOAK_RECONCILE_ONLY=service-roles KEYCLOAK_RECONCILE_CHECK=true \
  /opt/keycloak/config/reconcile-account-center.sh
KEYCLOAK_REALM=e-skylab-sandbox \
KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/kcadm-operator.config \
KEYCLOAK_RECONCILE_ONLY=service-roles \
  /opt/keycloak/config/reconcile-account-center.sh
rm -f /tmp/kcadm-operator.config
```

Production için aynı komutlar `KEYCLOAK_REALM=e-skylab` ile koşar. Operatör
sihirbazı bunu iki realm için yapar (kuru koşu, onay,
uygulama, yeniden kuru koşu 0, Evaluate ve `forms`'un giriş bayrakları: standart akış ve direct
access grants kapalı beklenir). Rolleri verilmiş bir realm'de (2026-10-07 sonrası) beklenen tek
değişiklik `would set standardFlowEnabled=false on client forms (…)`'tur. Beklenen ilk koşu
(production, `users:read`, `url:forms`, `media:attach` elle ya da önceki adımla verilmişken): `client
role ticket:forms of core: created`, `service account service-account-forms: ticket:forms granted`, öbür üçü için
`unchanged (held)`, yazılmamış kayıtlar için `grant recorded (…)`. İkinci koşu: dördü `unchanged
(held)`, `applied 0 change(s)`.

**Doğrulama.** Admin Console → Clients → `forms` → Client scopes → Evaluate → kullanıcı
`service-account-forms`: üretilen access token'da `aud` `core`'u, `resource_access.core.roles`
beş rolü içerir (`client_id` yalnız gerçek client-credentials token'ında görünür). Uçtan uca
(`media:attach`): sandbox core'a Forms konteynerinin kendi kimliğiyle `POST
/v1/media/00000000-0000-4000-8000-000000000000/attachments`: `422 media_not_linkable` her kimlik
denetiminin geçtiğini, `403 media_attach_forbidden` geçmediğini gösterir.

Geri dönüş: Admin Console → Users → `service-account-forms` → Role mapping → `core` rolü
kaldırılır ve rolün `skylab.granted-service-accounts` özniteliği silinir (yoksa uzlaştırıcı
"granted" der); operatör adımı bir sonraki koşusunda rolü yeniden verir, yani kalıcı geri dönüş
rolü ya da istemciyi listeden çıkaran sürümdür. Rollerin kendisi zararsızdır. `forms`'un bayrakları
için geri dönüş yoktur: bir kişinin `forms`'la girmesi core'un ürün varsayımını bozar; gerekirse
Admin Console → Clients → `forms` → Capability config'den açılır, operatör adımı yeniden kapatır.

Bileşik roller (skynotify-backend #75 incelemesinin koşulu): operatör adımı
okumaların sonunda realm'in ve her istemcinin bileşik rollerini bir kez okur (`roles-by-id/<id>/composites`;
iki kaynak, core ve SkyNotify, aynı taramayı paylaşır). Yalnız servis hesaplarının bir rolü bir bileşik
rolün içindeyse `WARNING: <rol> is in the composite roles <kap>/<ad> (nothing was removed; every
holder of them holds it, remove it in the Admin Console)` yazılır (`kap` `realm` ya da istemci adı;
varsayılan rol kendi satırıyla bildirildiği için burada sayılmaz). Tarama okuması düşerse koşu
hiçbir şey yazmadan durur (`The composites of <kap>/<ad> could not be read …`). Production'da
istemci başına bir okuma ve bileşik rol başına bir okuma ekler.

Harness (`tests/core-service-roles.sh`, `run-integration.sh` çağırır): ilk tam koşu dört rolü
açıklamasıyla oluşturur, `forms` yokluğunu bildirir, kimse rolleri taşımaz. `forms` oluştuktan
(core-erasure) sonra: kontrol token'ında rol yok; uzlaştırıcı kimliğiyle adım (eski adıyla
`media-attach`) vermez, işaretlemez ve operatör adımını söyler; uzlaştırıcı kimliğinin kuru koşusu
reddedilir; dört okumadan (varsayılan kapsamlar, servis hesabının rolleri, rolün kullanıcıları,
varsayılan rol) biri enjekte edilmiş kcadm hatasıyla başarısız olunca operatör adımı hiçbir şey
yazmadan durur. `forms` fikstürü production gibi `standardFlowEnabled=true` ile başlar; uzlaştırıcı kimliği bunu
uyarır ve dokunmaz. `users:read` servis hesabına elle verilmiş, `ticket:forms` bir kişiye ve
`/ADMIN`'e, `users:read` bir kişiye, `url:create` servis hesabına elle verilmişken: kuru koşu yalnız
`standardFlowEnabled=false`'u, eksik üç rolü ve dört kaydı planlar (8), `users:read`'i vermeye
kalkmaz, kişinin `users:read`'ini bildirmez, admin olayı üretmez; uygulayan koşu aynı 8 değişikliği
yapar (sonra `forms`'un üç bayrağı `false`, `skyforms` değişmez), öbür sahipleri uyarıyla ve
`url:create`'i `NOTE` ile bildirir, hiçbirini silmez. Gerçek client-credentials token'ında `azp` ve
`client_id` `forms`, `aud` içinde `core`, `resource_access.core.roles` içinde dört rol;
`ticket:forms`'u servis hesabından başka kullanıcı (`core-erasure`'ınki dahil) ve grup taşımaz,
`core-erasure`'ın token'ında servis rolü yok; bayraklar kapandıktan sonra `forms`'un client-credentials
token'ı aynı dört rolle çalışır. İkinci operatör koşusu `applied 0 change(s)`, admin olayı yok; ardından
kuru koşu `0 change(s) pending`. `fullScopeAllowed=false` yapılınca roller token'dan düşer
(kontrol), uzlaştırıcı kimliği dört kapsam eşlemesini ekler ve roller `aud: core` ile geri gelir.
Değişiklik üretmeyen tam koşu `forms`'un bayraklarını, rol kapsamını, servis hesabının `core`
rollerini ve kayıtları da karşılaştırır.

## 21. Giriş istemcilerinin dar token'ı: `frontend-main`, `frontend-arge`, `skynotify` ([ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md), [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md))

Üç giriş istemcisi production'da elle ve "Full scope allowed" açık kuruldu. Token kişinin bütün
audience'larını, realm rollerini ve başka istemcilerin rollerini taşıyordu; çoğunu hiçbir servis
okumuyordu. Uzlaştırıcı (`reconcile_login_clients`) her istemciyi uygulamanın çağırdığı API'lere
daraltır (admin paneli için §16'nın deseni).

**Ölçüm** (uygulamaların ve API'lerin `origin/main`'i, 2026-10-05: skylab-site `cbf670c`, arge
`74e3969`, `@skylab-kulubu/inscribed-auth` 0.3.1 (npm, `6994873`), skynotify-frontend `f394739`,
skynotify-backend `d9d6874`, core-backend `a6cec45` (production `3cbb235` bu dosyalarda aynı),
inscribed-dotnet `2ecc548`):

| İstemci | Token'ın gittiği API | Okunan | Daraltılmış token |
| --- | --- | --- | --- |
| `frontend-main` (ana site ve CMS editörü) | inscribed `/api/cms/cms/*` (tarayıcıdan, editörün ve oturum açmış her kişinin token'ı); core `POST /v1/media` (`/api/cms-media` köprüsü, amaç gönderilmez → `legacy`, kural `authenticated`) | inscribed: `aud ∋ skycms`, tenant `azp`, düz `roles` (`content:*`, `client:admin` + `email`), koleksiyon kuralları tam yollu `groups` (`teams`: `…/<TAKIM>/(LIDERLER\|KOORDINATORLER)`; `news`: Privileged yolları); core: imza, `iss`, `aud ∋ core`, UUID `sub` (rol ve grup gerekmez); site: herhangi bir istemcinin `resource_access` rollerinde `cms:access` (editör kapısı), ID token'dan ad ve e-posta | `aud` tam `core`, `skycms`; `realm_access` yok; `resource_access` yalnız `frontend-main`; `roles`, `groups`, `sub`, `azp`, ad ve e-posta aynı |
| `frontend-arge` (arge) | aynı iki API (köprü önce `cms:access`'e bakar) | aynı; arge'nin takımlar bölümü `teams` koleksiyonunu kullanır | `aud` tam `core`, `skycms`; `resource_access` yalnız `frontend-arge`; gerisi aynı |
| `skynotify` (SkyNotify arayüzü) | yalnız SkyNotify `/api/skynotify/v1` | SkyNotify her `/v1` isteğinde token'la Keycloak userinfo'yu çağırır (`openid`, `sub`, `name`, `email`, `email_verified`); roller `resource_access.skynotify.roles`; `aud`, `azp`, `realm_access`, `groups` okunmaz; posta listelerinin grupları SkyNotify'ın kendi servis hesabıyla okunur | `aud` tam `skynotify` ve `core` (`skynotify-core-audience`, 2026-12-06: `GET /v1/users/me/shell`); `resource_access` yalnız `skynotify`; `realm_access` ve `groups` yok |

Sitelerin servis hesabı token'ı (arge her sunucu çizimde, ana site `cms-sync`'te) da aynı istemciden
çıkar: `aud ∋ skycms`, `roles` = `content:read`, `schema:sync`; daraltmadan sonra da öyledir.

**Adım** (her istemci için, sırayla; istemci realm'de yoksa `WARNING: client <istemci> does not exist
in realm <realm>; skipped client scope <kapsamlar> and its token narrowing` ve sonraki istemci):

| Ne | Durum |
| --- | --- |
| Audience kapsamları | `frontend-main`: `frontend-main-core-audience` (`core`) ve `skycms-audience` (`skycms`); `frontend-arge`: `frontend-arge-core-audience` ve `skycms-audience`; `skynotify`: `skynotify-api-audience` (`skynotify`, `config/skynotify-api-audience-mappers.json`) ve `skynotify-core-audience` (`core`, `config/skynotify-core-audience-mappers.json`). §0.1 düzeni: kapsam adla devralınır, `include.in.token.scope=false`, tek `oidc-audience-mapper` (access token ve introspection, ID token değil), başka mapper silinir, varsayılan kapsamdır (isteğe bağlı listeden alınır) |
| Ortak `skycms-audience` | Etkinlik sitelerinin (`site-clients.sh`) ve SkyApp'in (`skyapp-cms-editor.sh`) de kullandığı realm kapsamı; uzlaştırıcı onu `site-clients.sh`'in biçimine getirir (`config/skycms-audience-mappers.json`, mapper adı `skycms-audience`). Production'daki tek mapper (`audience-mapper`) hiçbir audience adlandırmıyordu: sitelerin `skycms`'i yalnız audience-resolve'dan, yani tam kapsamdan ve kişinin bir `skycms` rolünden geliyordu. O mapper silinir, `skycms-audience` eklenir; etkisi `skycms-audience`'ı taşıyan her istemcide herkese `aud skycms` (e-skylab-keycloak#71 aynı onarımı `site-clients.sh --shared-scope` ile yapar; ikisi aynı sonuca varır) |
| Rol kapsamı | Boş: realm rolü ve başka istemcinin rolü yok, elle konmuş eşlemeler kaldırılır. İstemcinin kendi rolleri (`cms:access`, `content:*`, `schema:sync`, `client:admin`, `skynotify:*`) Keycloak'ta her zaman geçer; core rolü gerekmez (core `/v1/media` yüklemesi rol istemez) |
| `groups` | Sitelerde dokunulmaz (inscribed okur). `skynotify`'da `groups` yazan (Group Membership, `sky-group-overage-mapper` ya da claim'i `groups` olan; `microprofile-jwt` realm rollerini oraya yazar) her varsayılan ve isteğe bağlı kapsam yalnız `skynotify`'dan ayrılır, realm'de ve diğer istemcilerde kalır; `skynotify`'ın kendi böyle bir mapper'ı silinir ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md): grup okumayan uygulama grup almaz) |
| İstemci | `fullScopeAllowed=false`; başka alana (secret, sitelerin adresleri, bayraklar, istemcinin diğer mapper'ları) dokunulmaz |
| `skynotify`'ın adresleri | Aşağıdaki "SkyNotify arayüzünün adresi" bölümü ([ADR 0090](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0090-product-hostnames-are-english-proper-names-stay-old-names-are-deleted.md)) |

Sıra uygulamaları bozmaz: önce audience'lar (tam kapsam açıkken zararsız), en son tam kapsamın
kapanması. Tam uzlaştırmada adım `skyapp` audience adımından sonra, `skyforms`'unkinden önce koşar.

Bilinçli davranış değişiklikleri:

- Sitelerin editör kapısı (`inscribed-auth` 0.3.1) `cms:access`'i token'daki **herhangi bir**
  istemcinin rollerinde arar. Tam kapsamda başka bir sitenin `cms:access`'i bu sitenin editörünü
  açıyordu; inscribed yazmayı yine reddediyordu (düz `roles` yalnız bu istemcinin rolleri). Daraltmadan
  sonra her site yalnız kendi `cms:access`'ine bakar. §12'deki atama tablosuna göre bundan yalnız
  `/UYELER/DK` etkilenir: arge'de editörü artık görmez (arge'de `cms:access` DK'ya verilmedi), ana
  sitede görmeye devam eder.
- Rolü olmayan bir kişinin site token'ında `skycms` de bulunur (önceden yoktu: oturum açmış
  editör olmayan kişinin koleksiyon okumaları inscribed'dan 401 alabiliyordu).
- SkyApp'in CMS rolleri (`skyapp-cms-editor.sh`, #62) `frontend-main`'in kendi `cms:access` ve
  `client:admin` rollerinin bileşenidir. Keycloak kapsamdaki rollerin bileşenlerini de açar ve
  istemcinin kendi rolleri her zaman kapsamdadır: #62 uygulandıktan sonra bir editörün ana site
  token'ı tam kapsam kapalıyken de `resource_access.skyapp` (`cms:access`, `content:*`, ADMIN/YK'da
  `client:admin`) ve `aud skyapp` taşır. Hiçbir servis bunları site token'ından okumaz (inscribed düz
  `roles`'a, yani `frontend-main`'in kendi rollerine bakar; editör kapısı aynı kişilerde açıktır);
  editör olmayanın token'ında yoktur. Harness bunu `skyapp-cms-editor.sh --apply`'dan sonra sınar.
- SkyNotify token'ı `aud skynotify` taşır (önceden SkyNotify kendi adını `aud`'da görmüyordu; okumuyor da,
  RFC 9068 §2.2 ve [ADR 0019](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0019-one-resource-server-per-api.md)'un "token API'yi `aud`'da adlandırır" kuralına uyum için).

### SkyNotify arayüzünün adresi ([ADR 0090](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0090-product-hostnames-are-english-proper-names-stay-old-names-are-deleted.md))

SkyNotify arayüzünün adresi `https://notify.yildizskylab.com`, sandbox realm'inde
`https://sandbox-notify.yildizskylab.com` ve yerel geliştirme için `http://localhost:3000`
(production'da localhost yok). Bu tarihe kadar `skynotify` istemcisinin adresleri elle
tutuluyordu: production'da `iletisim.` ve `mail.`, sandbox'ta `sandbox-iletisim.` ve `sandbox-mail.`.
Uzlaştırıcı (`reconcile_skynotify_client_addresses`, aynı adımın sonunda) artık yalnız şunları bırakır:

| Alan | Değer (her köken için) |
| --- | --- |
| `redirectUris` | `<köken>/api/auth/callback/keycloak` (Auth.js geri dönüşü) |
| `webOrigins` | `<köken>` |
| `post.logout.redirect.uris` | `<köken>` (skynotify-frontend çıkışta kendi kökenine döner) |
| `rootUrl` / `baseUrl` | ilk köken / ilk köken + `/` |
| `backchannel.logout.url` | ilk köken + `/api/auth/backchannel-logout` (OIDC Back-Channel Logout 1.0) |
| `backchannel.logout.session.required` | `true` (çıkış token'ı `sid` taşır) |
| `frontchannelLogout` | `false` (Keycloak tarayıcı çıkışında arka kanalı yalnız ön kanalı kapalı istemcilere çağırır) |

Kişinin Keycloak oturumu herhangi bir yerde bitince (başka sitede çıkış, yönetici, devre dışı ya da
silinen hesap) Keycloak çıkış token'ını bu adrese gönderir; arayüz Auth.js oturum çerezini hemen
düşürür (skymail-frontend ve skynotify-frontend `src/lib/auth/backchannel-logout.ts`), erişim
token'ının bitmesini beklemez. Kendi satırı vardır: `client skynotify back-channel logout
(https://notify.yildizskylab.com/api/auth/backchannel-logout): updated (…)`, sonraki koşularda
`unchanged`. Aynı üç alan `skymail` istemcisine de aynı yoldan (`reconcile_ui_client_addresses`) gelir.

Eski adlar yönlendirme olarak da tutulmaz: ilk koşudan sonra eski adla başlayan giriş ve eski ada
çıkış dönüşü 400 alır. Satır öncesini ve sonrasını basar: `client skynotify addresses
(https://notify.yildizskylab.com): updated (…; before: …; after: …)`; sonraki koşularda `unchanged`.
Kuru koşu aynı satırı ve `would kcadm update clients/<id>` satırını basar, hiçbir şey yazmaz.
`adminUrl` ve ön kanal çıkış adresi yönetilmez; başka bir ada işaret eden mutlak bir değer
`WARNING` basar (`/` ile başlayan göreli değer basmaz).

**Yayın sırası:** bu adımı içeren sürüm `notify.` geçiş penceresinde canlıya çıkar. DNS, Dokploy alan
adı, sertifika ve skynotify-frontend'in `AUTH_URL`'i `notify.`'da hazır olur; aynı pencerede
uzlaştırıcı eski adları kaldırır. Uzlaştırıcı daha önce koşarsa `iletisim.`'ten giriş kesilir ve
`notify.` henüz açılmamıştır.

**Geri dönüş:** `KEYCLOAK_SKYNOTIFY_UI_ORIGINS` kökenleri ezer (boşlukla ayrılmış, ilki arayüzün kendi
adresi). Eski ada dönmek için uzlaştırma bu değerle koşar:
`KEYCLOAK_SKYNOTIFY_UI_ORIGINS="https://iletisim.yildizskylab.com"`
(sandbox'ta `"https://sandbox-iletisim.yildizskylab.com http://localhost:3000"`). `mail.`
(`sandbox-mail.`) bu listeye girmez: o ad artık SkyMail'in (§37); iki istemci aynı kökeni almaz. Değer ayarlı kaldıkça sonraki koşular da onu uygular; değişken kaldırılınca
`notify.`'a döner. `http://localhost` yalnız `e-skylab-sandbox`'ta kabul edilir; başka realm'de koşu
hiçbir şey okumadan durur.

### Operatör oturumuyla tek adım (sandbox)

Sandbox realm'inde uzlaştırıcı kimliği yoktur (§16). Operatör adımı kendi kcadm oturumuyla tek başına
koşar; sandbox `frontend-main`'i (`site-clients.sh --site main`, #65) zaten bu biçimdedir ve
değişmez, `frontend-arge`'a (`sandbox-site-clients.sh`) `skycms-audience` eklenir ve eski kurulumda
tam kapsam kapanır, sandbox'ta `skynotify` varsa daralır:

```bash
read -r -p 'master realm geçici yönetici: ' OPERATOR_USER
/opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
  --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
KEYCLOAK_REALM=e-skylab-sandbox \
KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/kcadm-operator.config \
KEYCLOAK_RECONCILE_ONLY=login-clients \
  /opt/keycloak/config/reconcile-account-center.sh
rm -f /tmp/kcadm-operator.config
```

Kuru koşu için aynı komuta `KEYCLOAK_RECONCILE_CHECK=true` eklenir: her yazma `would kcadm …`
satırıdır, son satır `Login client configuration is checked; nothing was written (N write(s)
withheld).`

Son satır `Login client configuration is reconciled.` İkinci koşu hiçbir şey yazmaz. Ardından
`site-clients.sh --site main --check`, `sandbox-site-clients.sh --check` ve `inscribed-cms-roles.sh
--check --client frontend-main --client frontend-arge` sıfır değişiklik planlar (harness'te kanıtlı).

### Production sırası

1. Bu değişikliği içeren sürüm production'a çıkar (yayın kapısı ve WebAuthn onayı).
2. **Önce** (sürümden önce ya da uzlaştırıcıdan önce): Evaluate ile üç istemcide örnek access token
   (Clients → istemci → Client scopes → Evaluate, `openid email profile`; bir Privileged kişi, bir
   takım lideri, bir üye): payload baytı, `aud`, `resource_access` anahtarları, `realm_access` rol
   sayısı, `groups` yol sayısı (§16'daki wizard'ın `measure` düzeni; token ve kişisel alan
   basılmaz). Ayrıca `frontend-main` ve `frontend-arge`'ın `fullScopeAllowed`'ı, `skynotify`'ın
   varsayılan ve isteğe bağlı kapsamları ve kendi mapper'ları not edilir (geri dönüş için).
3. Uzlaştırıcı iki kez koşar. İlk koşuda beklenen satırlar (production'ın bilinen hâline göre):
   `client scope frontend-main-core-audience: unchanged` (ya da `updated (attributes)`),
   `client scope skycms-audience: updated (attributes)`, `pruned protocol mappers from scope <id>:
   audience-mapper`, `protocol mappers of scope <id>: updated (+skycms-audience)`, `default client
   scope skycms-audience attached to client <frontend-arge id>` (ana sitede zaten bağlıysa yalnız
   arge), `role scope mappings of <istemci> (none: only its own roles): unchanged` (elle eşleme varsa
   `updated (-…)`), `client frontend-main (no full scope): updated (fullScopeAllowed)` (arge tam
   kapsamı zaten kapalıysa onunki `unchanged`), `client scope skynotify-api-audience: created`,
   `protocol mappers of scope <id>: updated (+skynotify-audience)`, `default client scope
   skynotify-api-audience attached to client <skynotify id>`, `groups claim of skynotify (none): updated
   (-default scope groups …)` (kapsamın ya da mapper'ın adı canlıdakine göre), `client skynotify (no
   full scope): updated (fullScopeAllowed)`. İkinci koşuda hepsi `unchanged`. `#71` daha önce
   uygulandıysa `skycms-audience` satırları `unchanged` olur.
4. **Sonra:** 2. adımdaki ölçüm aynı kişilerle; önce/sonra satırı spec'e (admin-token-authz) yazılır.
5. Uygulama kontrolleri (her birinde çıkış + giriş, yeni token için):
   - ana site: ADMIN/YK üyesi editörü görür, bir sayfa bloğunu ve bir haberi düzenleyip kaydeder,
     görsel yükler (`/api/cms-media` → core 201); bir takım lideri kendi takım sayfasını düzenler;
     DK üyesi editörü görür; oturum açmış editör olmayan biri sayfaları görür;
   - arge: lider editörü görür, bir takım kaydını düzenler, görsel yükler; sayfalar açılır
     (servis hesabıyla sunucu çizimi); DK üyesi editörü görmez (beklenen);
   - SkyNotify: giriş, şablon listesi, posta görevleri özeti, onaylar ekranı (approver); sandbox'ta bir
     deneme gönderimi;
   - SkyApp'ten haber/takım düzenleme kurulduysa (`skyapp-cms-editor.sh`, #62) bir düzenleme.

Geri dönüş (istemci başına, Admin Console): Clients → istemci → Client scopes →
`<istemci>-dedicated` → Scope → "Full scope allowed" açılır; `skynotify`'ın grupları için not edilen
`groups` kapsamı yeniden varsayılan kapsam yapılır. Token bir sonraki girişte (ya da yenilemede) eski
hâline döner; audience kapsamları kalabilir (zararsız). Uzlaştırıcı bir sonraki koşuda yeniden
daraltır; geri dönüş kalıcı olacaksa bu adımı içermeyen sürüme dönülür.

Harness (`tests/login-clients.sh`, CI'da `login-clients` işi; tek başına stok Keycloak imajında, adımı
operatör yoluyla koşar): fixture production'ın biçimindedir (üç istemci elle, tam kapsamla;
`frontend-main`'de realm `groups` kapsamı, elle kurulmuş `frontend-main-core-audience` ve
production'daki boş `skycms-audience`; CMS rolleri `inscribed-cms-roles.sh` ile; Privileged kişide
sekiz başka istemcinin rolü ve 12 realm rolü). Önce kontrol token'ları yabancı audience'ları, realm
rollerini ve grupları taşır; rolsüz üyenin ana site token'ında `skycms` yoktur; DK üyesi arge
editörünü ana sitenin `cms:access`'iyle açar. Adımdan sonra gerçek girişlerde (PKCE, `openid email
profile`) siteler `aud` tam `core`, `skycms`, `realm_access` yok, `resource_access` yalnız sitenin
kendisi; sitenin, core'un ve inscribed'ın okuduğu claim'ler (Privileged kişi, lider, DK üyesi, üye)
öncekiyle aynı; servis hesabı token'ları `aud skycms` ve `content:read` + `schema:sync`; SkyNotify `aud`
tam `skynotify` ve `core`, aynı roller, grup ve realm rolü yok, userinfo `sub`, ad ve e-postayı verir; her token
küçülür. `skynotify`'ın elle kurulmuş `iletisim.`/`mail.` adresleri `notify.`'a iner, eski geri dönüşle
giriş 400 alır; sandbox'ta kuru koşu değişikliği gösterip hiçbir şey yazmaz, gerçek koşu
`sandbox-notify.`'ı bırakır ve o adla giriş çalışır. İkinci koşu admin olayı üretmez; `inscribed-cms-roles.sh --check` değişiklik planlamaz;
`skyapp-cms-editor.sh --apply` artık geçer, SkyApp `cms:access`'i `frontend-main` üzerinden alır;
editörün site token'ı yalnız kendi bileşenlerinden gelen SkyApp rollerini ekler, üyeninki eklemez.
Adımdan önce açılmış oturumlar (ana site, arge, SkyNotify) bir sonraki yenilemede dar token alır,
yeniden giriş gerekmez. Kaymalar onarılır. Sandbox realm'inde `site-clients.sh` ve
`sandbox-site-clients.sh`'in kurduğu istemcilerde adım yalnız `skycms-audience`'ı arge'ye ekler ve
üç betiğin `--check`'i sonra sıfır değişiklik planlar. Tam uzlaştırma yolu `run-integration.sh`'te
(`tests/login-client-audiences.sh`): `skynotify` ilk koşuda, siteler ikinci koşuda daralır, değişiklik
üretmeyen koşu bu istemcilerin durumunu da karşılaştırır.

## 22. İlk YTÜ girişinde okul adresi birincil ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md))

`MicrosoftMapper` her YTÜ girişinde aracı e-postasını boşaltır (bağlı hesabın birincil adresi
hiçbir girişte değişmesin diye). Bu yüzden ilk YTÜ girişiyle açılan hesap birincil e-postasız
kalıyordu; Forms kopyaları, takım ve SkyNotify postaları bu kişilere 400 ile düşüyordu (`config/fill-missing-primary-from-school.sh`
eldekileri bir kez düzeltti). SPI 1.17.0'daki `sky-ytu-first-login`
(`com.skylab.authenticator.SkyYtuFirstLogin`) first broker login akışının ilk adımıdır ve yeni
hesabın birincil adresini okul adresi yapar. `MicrosoftMapper` değişmedi.

### Adımın kararı

Aracı kimliğin `schoolEmail` özniteliği (OBS'nin öznitelik eşleyicisi onu akıştan önce Graph
`userPrincipalName`'den yazar) kırpılır, küçük harfe çevrilir. Geçerli bir adres değilse ya da
YTÜ alan adlarından birinde (`std.yildiz.edu.tr`, `yildiz.edu.tr`; [ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md)) değilse hiçbir şey
yapılmaz: doğrulanmış birincil adres olacak değer kiracı kilidine ve eşleyicinin alanına güvenmez.

- Adres kimsede yok: aracı e-postası olur. `trustEmail=true` ile hesap onu doğrulanmış birincil
  olarak alır; doğrulama postası gitmez, profil sayfası çıkmaz.
- Adres bir hesabın doğrulanmış `email`'i ya da (e-postayla giriş açıkken) kullanıcı adı: yine yazılır.
  Keycloak'ın "Create User If Unique" adımı o hesabı bulur ve hazır "Handle Existing Account"
  yoluna geçer: "Confirm Link Existing Account", sonra yeniden kimlik doğrulama (parola, OTP ya da
  passkey). Bağlantıyla doğrulama kapalı (aşağıda). İkinci hesap açılmaz.
- Adres yalnız başka bir hesabın `schoolEmail` ya da `personalEmail`'i, ya da başka bir hesabın
  **doğrulanmamış** `email`'i: yazılmaz, profil sayfası zorla gösterilir (`ENFORCE_UPDATE_PROFILE`);
  bugünkü yol budur (kişi gerekirse sayfada kullanıcı adını değiştirip kendi hesabını açar;
  doğrulanmamış bir adres gerçek sahibini kilitleyemez). Bilet 12 buraya "Zaten bir SKY LAB hesabın
  var mı?" sayfasını koyacak.
- IdP `syncMode=FORCE` iken Keycloak'ın bildiği bir adres de, Keycloak'ın bir hesabı bulacağı aracı
  kullanıcı adı da yazılmaz: FORCE'ta Keycloak aracı e-postasını bağlanan hesaba kopyalar, YTÜ
  girişi ise var olan hesabın birincilini değiştiremez. Profil sayfasında elle yazılan bir kullanıcı
  adı bu korumanın dışındadır: **OBS FORCE'a alınmadan önce adım kapatılır** (`KEYCLOAK_YTU_FIRST_LOGIN=off`).
  Üretim `LEGACY`; operatör koşusu FORCE görürse uyarı basar.
- Akışta zaten bir kişi var (bağlama ya da yeniden doğrulama), aracı kimlik bir e-posta taşıyor
  ya da "existing account" yolu başlamış: hiçbir şey yapılmaz. A6'nın `kc_action=idp_link`'i first
  broker login'e hiç girmez.

Adım hiçbir sayfa göstermez, adresin kime ait olduğunu söylemez, her durumda akışa devam eder.

### Uzlaştırıcı

`reconcile_first_broker_login`, `reconcile_reset_choose_user`'dan hemen sonra koşar
(`KEYCLOAK_RECONCILE_ONLY=first-broker-login` ile tek başına da). Bayrak `KEYCLOAK_YTU_FIRST_LOGIN`:
`keep` (varsayılan) bağlamayı olduğu gibi bırakır, realm kopyaya bağlıysa kopyanın üç düzenlemesini
denetler ve onarır; böylece hiçbir tam uzlaştırma (wizard'lar dahil) özelliği kendiliğinden açıp
kapatmaz. `on` açar, `off` geri alır; başka değer koşuyu durdurur. `on` ile realm'in `firstBrokerLoginFlow`
bağlaması Keycloak'ın yerleşik `first broker login`'iyse akış bir kez `sky first broker login`
adıyla kopyalanır (§17'deki `sky reset credentials` gibi; kesilmiş bir koşunun bıraktığı kopya yeniden kullanılır).
Kopyada:

1. `sky-ytu-first-login` en üst düzeyde, "review profile"ın hemen önünde (onun önceliği eksi 1),
   REQUIRED (biri DISABLED yaptıysa sonraki koşu `updated (sky-ytu-first-login DISABLED -> REQUIRED)`
   ile geri koyar; okuma denetimi REQUIRED ister);
2. "review profile"ın kendi config'inde `update.profile.on.first.login=missing` (yerleşik akışın
   config'ine dokunulmaz);
3. her `idp-email-verification` ("Verify Existing Account By Email") DISABLED ([ADR 0044](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0044-two-e-mails-per-person-either-signs-in-primary-is-chosen.md)).

Realm ancak bundan sonra kopyaya bağlanır. Realm başka bir akışa bağlıysa (yerleşik değil, kopya
değil) koşu hiçbir şey yazmadan durur: geri dönüş tam olarak yerleşik akışı geri verebilmeli.
`ReconcileJson first-broker-login` planlayıcısı "review profile" bir tane ve en üst düzeyde
değilse, adım iki kez ya da yanlış yerdeyse durdurur.

İlk koşunun satırları (yerleşik akıştan):

- `[reconcile] authentication flow 'sky first broker login': created (an editable copy of the built-in 'first broker login')`
- `[reconcile] first login step of flow 'sky first broker login': updated (added sky-ytu-first-login before the review profile step, priority 9, REQUIRED)`
- `[reconcile] link verification of flow 'sky first broker login': updated (idp-email-verification ALTERNATIVE -> DISABLED)`
- `[reconcile] review profile of flow 'sky first broker login': updated (update.profile.on.first.login=missing)`
- `[reconcile] realm first broker login flow binding: updated (first broker login -> sky first broker login)`
- `[reconcile] identity provider OBS first login flow: ...` (aşağıda)

Her koşuda kopyanın kendisi de denetlenir (#96 incelemesinin bulgusu). Adım ve DISABLED bağlantıyla
doğrulama dışında kopya yerleşik akışla aynı biçimde olmalı (`ReconcileJson same-shape … sky-ytu-first-login`):
`[reconcile] shape of flow 'sky first broker login': unchanged (the built-in 'first broker login' plus the SKY LAB edits)`.
Elle eklenmiş bir adım (ör. `idp-auto-link`, `idp-detect-existing-broker-user`) ya da değişmiş bir
gereklilik şu uyarıyla bildirilir:
`[reconcile] WARNING: flow 'sky first broker login' is not shaped like the built-in 'first broker login' apart from the SKY LAB edits: …; nothing was changed`.
Uzlaştırıcı kopyayı değiştirmez, wizard ✗ sayar. Bir Keycloak yükseltmesi yerleşik akışı
değiştirirse aynı uyarı çıkar.

İkinci koşuda hepsi `unchanged`; bayraksız (`keep`) koşuda bağlama satırı
`unchanged (sky first broker login; KEYCLOAK_YTU_FIRST_LOGIN=on or off changes it)`. Öncelik
Keycloak 26'nın yerleşik akışında 10'dur (adım 9). Kopya yerleşik akışı dondurur: Keycloak
yükseltmesinde yerleşik `first broker login` değişirse kopyaya geçmez (§17'deki `sky reset
credentials` gibi yükseltme listesine).

**OBS'nin kendi ilk giriş akışı.** Bir IdP'de "First login flow override" seçiliyse realm
bağlaması o IdP için geçmez (Keycloak 26.7.4 `LoginActionsService`: IdP'nin akışı varsa o, yoksa
realm'inki). Üretimde OBS'nin geçersiz kılması **`first broker login for obs`** (2026-09-21
olguları; 2026-10-13 salt okur dökümü): yerleşik `first broker login`'in Admin Console'da
"Duplicate" ile alınmış, önce `first broker login kopyasi` adıyla yapılıp sonra yeniden adlandırılmış
elle bir kopyası. Biçimi (adım, düzey, sıra, gereklilik) yerleşik akışla aynı; tek farkı review
profile config'inde `update.profile.on.first.login=on` (yerleşikte ve `sky first broker login`'de
`missing`). Bu yüzden 2026-10-13'teki `on` koşusundan sonra realm kopyaya bağlandı ama adım hiçbir
YTÜ girişinde çalışmadı.

Uzlaştırıcı kimliği IdP okuyamaz (tasarım gereği), satır şöyle olur:
`identity provider OBS first login flow: unchanged (not readable with this identity; an operator checks it with KEYCLOAK_RECONCILE_ONLY=first-broker-login)`.
Bir yönetici oturumuyla koşulan adım OBS'yi okur (`keep` OBS'ye hiç bakmaz):

- `on`, geçersiz kılma yok: `identity provider OBS first login flow: unchanged (follows the realm binding)`.
- `on`, geçersiz kılma `first broker login` ya da `sky first broker login`: kaldırılır,
  `identity provider OBS first login flow: updated (its override is removed; it follows the realm binding)`.
- `on`, geçersiz kılma bilinen eski adlardan biri (`first broker login for obs`, `first broker login
  kopyasi`; `YTU_IDP_LEGACY_FIRST_BROKER_FLOWS`): önce o akışın biçimi yerleşik akışla
  karşılaştırılır (`ReconcileJson same-shape`: aynı adımlar aynı sırada, aynı düzey, sıra, gereklilik
  ve sağlayıcı; ad, açıklama, öncelik ve config değerleri karşılaştırılmaz). Aynıysa geçersiz
  kılma kaldırılır ve kaldırılan ad OBS'nin kendi config'ine not edilir
  (`skyFirstLoginFlowBeforeYtuStep`, tek güncellemede):
  `identity provider OBS: first login flow binding removed (follows realm binding 'sky first broker login'; previous 'first broker login for obs' kept, unused)`.
  Akış silinmez (geri dönüş için kalır, kullanılmaz). Biçim farklıysa OBS'de hiçbir şey değişmez,
  çıkış 0 ama uyarı basılır:
  `[reconcile] WARNING: identity provider OBS: first login flow binding refused (its override 'first broker login for obs' is not shaped like the built-in 'first broker login': execution N is …, not …; …)`.
  Bu satır görülürse fark Admin Console'da okunur (ör. eklenmiş bir `idp-auto-link`), karar
  verilmeden yeniden koşulmaz.
- `off`, OBS'de not varsa (geçersiz kılma boş ya da kopyayı gösteriyorsa): geçersiz kılma nottaki
  akışa geri yazılır, not boşaltılır:
  `identity provider OBS: first login flow binding restored ('first broker login for obs', as before KEYCLOAK_YTU_FIRST_LOGIN=on)`.
  Yalnız şu üç koşul birlikte tutarsa yazılır (#96 incelemesinin bulgusu; not ve kullanılmayan akış `on`'dan
  sonra değiştirilebilir):
  - nottaki ad bilinen eski adlardan biri;
  - akış hâlâ var;
  - akış hâlâ yerleşikle aynı biçimde.

  Değilse hiçbir şey geri yazılmaz. Kopyayı gösteren geçersiz kılma boşaltılır, OBS realm bağlamasını
  (yerleşik akış) izler, not okunmak için kalır:
  `WARNING: identity provider OBS: first login flow binding not restored (<neden>; OBS follows the realm binding 'first broker login'; inspect it in the Admin Console)`.
  Nedenler:
  - `its note names '…', not one of the known earlier flows`
  - `the flow '…' it had before KEYCLOAK_YTU_FIRST_LOGIN=on is absent`
  - `the flow '…' is not shaped like the built-in 'first broker login' any more: …`

  Wizard bunu ✗ sayar; durum zararsızdır (10-13 öncesinden tek fark review profile `missing`).
  İkinci `off`: `identity provider OBS first login flow: unchanged (keeps its own first login flow 'first broker login for obs', as before KEYCLOAK_YTU_FIRST_LOGIN=on)`.
- `off`, not yoksa: kopyayı gösteren geçersiz kılma kaldırılır (önceki satır), yoksa dokunulmaz.
- Başka bir akışı gösteren geçersiz kılmaya hiç dokunulmaz:
  `WARNING: identity provider OBS keeps its own first login flow '…' and ignores the realm binding`.

**Neden not, sabit ad değil:** `off` yalnız `on`'un kaldırdığını geri yazar; birinin elle
kaldırdığı (ya da hiç olmamış) bir geçersiz kılmayı tahminle geri koymaz. Not IdP'nin üzerinde
durur, IdP silinirse onunla gider. Not kaybolursa (ör. Admin Console bilinmeyen config anahtarını
düşürürse) `off` OBS'yi realm bağlamasında (yerleşik akış) bırakır; tek fark review profile
`missing` olur, zararsız. Acil yol aşağıda.

**Bilerek bırakılan fark (karar, 2026-10-13):** `first broker login for obs`'teki
`update.profile.on.first.login=on` kopyaya taşınmaz. Kopyada `missing`: profil sayfası yalnız
zorunlu bir alan eksikse çıkar; ilk YTÜ girişinde adım okul adresini birincil yazar ve profil
zaten dolu gelir. Microsoft ve Google'ın federasyonlu ilk girişte yaptığı gibi yalnız eksik olan
sorulur. `off` `on`'u geri getirir.

OBS'yi elle kopyaya bağlamayın; realm bağlaması yeter. OBS'nin geri kalanı (secret, `syncMode`,
`trustEmail`, post broker login akışı) aynı kalır.

**Elle yapılmış broker akışları (bu adım dokunmaz; ikisi de 2026-11-22'den beri koddadır: aşağıda
"broker-flows adımı"):**

- `post-broker-passkey-offer`: OBS'nin post broker login akışı ("sso sonrası passkey teklif et").
  `passkey-offer-authenticator` REQUIRED ve CONDITIONAL "cond 2fa" alt akışı (`conditional-user-role`
  DISABLED, config "admin mi2" `condUserRole=ADMIN`; `auth-otp-form` REQUIRED).
  - Passkey teklifi her YTÜ girişinde çalışır: passkey'i olmayan ve son 30 günde "hayır" dememiş
    kişiye sorulur; `account-center` istemcisinde ve `kc_action`'lı isteklerde atlanır.
  - "cond 2fa" **hiç çalışmaz, yöneticiler dahil kimseye OTP sorulmaz.** Keycloak 26.7.4
    `DefaultAuthenticationFlow.isConditionalSubflowDisabled`: CONDITIONAL alt akışın koşulları
    yalnız **etkin** koşul adımlarıdır (`isConditionalAuthenticator` `model.isEnabled()` ister);
    etkin koşul yoksa liste boştur ve alt akış devre dışı sayılır (`conditionalAuthenticatorList.isEmpty()
    || …`). Tek koşul DISABLED olduğu için `auth-otp-form`'a hiç gelinmez. Koşul ENABLED yapılsaydı
    sonuç realm'e bağlı olurdu: `ADMIN` adlı bir realm rolü yoksa (üretimde `ADMIN` bir grup, rol
    değil) koşul hiç eşleşmez, yine kimseye OTP sorulmaz ve her YTÜ girişinde Keycloak günlüğüne
    `Invalid role name submitted: ADMIN` hatası düşer (`ConditionalRoleAuthenticator.matchCondition`);
    böyle bir rol varsa onu taşıyanlar her YTÜ girişinde OTP'ye (OTP'si yoksa kuruluma) zorlanır.
- `first broker login + http ` (sonunda boşlukla): hiçbir IdP'ye bağlı değil (2026-10-13 dökümünde
  tek IdP OBS, onun geçersiz kılması `first broker login for obs`) ve hiçbir realm bağı değil
  (2026-09-21 dökümü). Üst düzeyi yerleşik akışla aynı (review profile, User creation or linking,
  Conditional Organization). Bağlı olmadığı için çalışmaz.

**broker-flows adımı.** Operatör adımı
`KEYCLOAK_RECONCILE_ONLY=broker-flows` (IdP'leri yalnız yönetici oturumu okur; uzlaştırıcı kimliğiyle
`Identity provider OBS is not readable with this session; …` ile exit 1). Kuru koşusu var
(`KEYCLOAK_RECONCILE_CHECK=true`: yazmalar `would kcadm …` satırı olur, hiçbir şey yazılmaz).

- `post-broker-passkey-offer`: yalnız `passkey-offer-authenticator` REQUIRED kalır. "cond 2fa" alt
  akışı, içindeki her koşul DISABLED ve alt akış CONDITIONAL ya da DISABLED iken kaldırılır (bugün hiç
  çalışmadığı için davranış değişmez; harness bunu YTÜ girişiyle önce ve sonra gösterir: ADMIN rolünde
  bir hesap teklifi görür, OTP görmez). Koşullardan biri etkinse ya da alt akış REQUIRED ise, ya da
  akışta başka bir adım varsa adım hiçbir şey değiştirmeden durur (exit 1, `… can run (…): removing it
  would change who is asked for an OTP; nothing was changed` ya da `… holds steps this step does not
  know (…)`). Akış yoksa kurulur, OBS'nin post broker login akışı boşsa ona bağlanır; OBS başka bir
  akışa bağlıysa `WARNING: identity provider OBS keeps its own post broker login flow '…'` ve dokunulmaz.
  OBS yoksa (sandbox) `identity provider OBS post broker login flow: unchanged (absent)`.
- `first broker login + http `: realm'in yedi akış bağından hiçbiri, hiçbir IdP'nin first/post broker
  login akışı (IdP'lerin hepsi, 100'lük sayfalarla okunur), hiçbir istemcinin akış geçersiz kılması onu
  göstermiyorsa ve başka bir akışta alt akış olarak kullanılmıyorsa silinir. Boşluksuz adlı bir kardeş
  akış (`first broker login + http`) varsa ona dokunulmaz. Biri gösteriyorsa
  `Authentication flow 'first broker login + http ' is bound (…); nothing was deleted` ve exit 1.
  Silme geri alınmaz (akış hiçbir yerde kullanılmıyordu); geri dönüş gerekmez.

Beklenen satırlar, kuru koşu (yayından sonra ilk kez):

```text
[reconcile] post broker login flow 'post-broker-passkey-offer': would remove subflow 'cond 2fa' (CONDITIONAL; no enabled condition: it never runs)
[reconcile] identity provider OBS post broker login flow: unchanged ('post-broker-passkey-offer')
[reconcile] authentication flow 'first broker login + http ': would be deleted (bound nowhere: no realm binding, identity provider, client override or parent flow)
Broker flows are checked; nothing was written (2 write(s) withheld).
```

Gerçek koşuda `would remove …` yerine `updated (removed subflow 'cond 2fa', CONDITIONAL; no enabled
condition: it never ran)`, `would be deleted` yerine `deleted (…)` ve son satır `Broker flows are
reconciled.` İkinci koşu yalnız `unchanged` satırları basar. Komut, yukarıdaki first-broker-login
komutunun aynısıdır; yalnız `KEYCLOAK_RECONCILE_ONLY=broker-flows` (önce `-e KEYCLOAK_RECONCILE_CHECK=true`
ile). Adım bu kodu taşıyan imaj yayımlandıktan sonra bir kez koşulur.

### Üretim sırası

1. SPI 1.17.0'ı taşıyan imaj yayımlanır (`main` → `production`, Touch ID kapısı). Tema
   değişmedi (kişisel e-posta teklifi metinleri §23'e taşındı).
2. Sandbox önce (`e-skylab-sandbox`'ta uzlaştırıcı kimliği yok; operatör oturumu). Sandbox'ta OBS
   yoksa adım akışı kurar ve bağlar, satır `identity provider OBS first login flow: unchanged
   (absent)` olur; yürüyüş için önce sandbox'a OBS eklenir.

   ```bash
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   docker exec -it "$kc" /opt/keycloak/bin/kcadm.sh config credentials --config /tmp/fbl-kcadm.config \
     --server http://127.0.0.1:8080 --realm master --user <geçici-yönetici>
   docker exec -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox \
     -e KEYCLOAK_RECONCILE_ONLY=first-broker-login -e KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/fbl-kcadm.config \
     -e KEYCLOAK_YTU_FIRST_LOGIN=on "$kc" /opt/keycloak/config/reconcile-account-center.sh
   ```
3. Sandbox yürüyüşü: yeni bir YTÜ kimliğiyle Microsoft'tan sonra sayfa
   çıkmamalı; Admin Console'da `email` = okul adresi, Email verified açık, Required user actions boş.
4. Canlı: aynı komut `KEYCLOAK_REALM=e-skylab` ile (`KEYCLOAK_YTU_FIRST_LOGIN=on` açıkça), **yönetici
   oturumuyla** (OBS'yi yalnız o okur). Satırlar yukarıdaki gibi; OBS satırı
   `identity provider OBS: first login flow binding removed (follows realm binding 'sky first broker login'; previous 'first broker login for obs' kept, unused)`
   (ilk koşu), `updated (its override is removed ...)` ya da `unchanged (follows the realm binding)`
   olmalı. `WARNING: identity provider OBS: first login flow binding refused …` ya da `keeps its own
   first login flow` görülürse adım OBS'de çalışmıyor: durulur, fark okunur.
   Sonra oturum dosyası silinir: `docker exec "$kc" rm -f /tmp/fbl-kcadm.config`.
5. Sonraki tam uzlaştırmalar (wizard'lar, uzlaştırıcı kimliği, bayraksız) bağlamayı korur
   (`unchanged`); 2-4'ten önce koşan bir tam uzlaştırma özelliği açmaz.
6. 7 gün sonra sayım: `email_bos` 0 kalmalı, ilk YTÜ girişini tamamlama oranı.

### Geri dönüş

`KEYCLOAK_YTU_FIRST_LOGIN=off` realm'i yerleşik `first broker login`'e geri bağlar:
`realm first broker login flow binding: updated (sky first broker login -> first broker login)`.
Yerleşik akış hiç değişmediği için bugünkü davranış (profil sayfası, boş birincil) aynen döner.
Kopya kalır; bayraksız (`keep`) sonraki koşular geri dönüşü korur, yalnız `on` yeniden bağlar.
1.17.0'dan eski bir
imaja dönülecekse ÖNCE geri dönüş koşulur; yoksa realm'in her ilk YTÜ girişi bilinmeyen adım
yüzünden düşer. Geri dönüş uzlaştırıcı kimliğiyle de (wizard) operatör oturumuyla da koşar, ama
OBS'yi yalnız operatör oturumu okur (uzlaştırıcı kimliği IdP okuyamaz). Operatör oturumundaki `off`
OBS'nin geçersiz kılmasını `on`'un not ettiği akışa (üretimde `first broker login for obs`) geri
yazar: `identity provider OBS: first login flow binding restored ('first broker login for obs', as
before KEYCLOAK_YTU_FIRST_LOGIN=on)`. Böylece geri dönüş 2026-10-13 öncesini tam verir (review
profile `on`, bağlantıyla doğrulama yolu açık). Kopyayı gösteren bir geçersiz kılma (not yoksa)
kaldırılır; OBS'nin `first broker login` geçersiz kılması geri konmaz (realm bağlamasını izlemesi
zararsızdır). Acil yol (her imajda): Admin Console → Authentication → yerleşik `first broker login`
→ Bind flow → First broker login flow; sonra Identity providers → OBS → Advanced → "First login
flow override" = `first broker login for obs` → Save (geçersiz kılma `sky first broker login` ya da
boşsa).

### Harness

`tests/ytu-first-login.sh` (CI'da `ytu-first-login` işi): stok Keycloak imajı dev kipinde, SPI
jar'ı `/opt/keycloak/providers`'ta, `config/` salt okunur. YTÜ kiracısını ikinci bir realm
(`ytu-mock`) OIDC IdP `OBS` arkasında oynar: Keycloak'ın Microsoft sağlayıcısı gibi kullanıcı adı
olarak adresi verir, e-posta vermez (MicrosoftMapper'ın bıraktığı durum), `upn` → `schoolEmail`,
`department` FORCE, `university` sabit; her aşama taze kcadm oturumuyla başlar; OBS'nin geçersiz kılması
`first broker login`. `e-skylab` üretim ayarlarında (`verifyEmail=true`, üretim User Profile'ı,
yerleşik "review profile" `on`). Önce bugünkü hata görülür (profil sayfası, birincilsiz hesap),
sonra bayraksız (`keep`) koşunun hiçbir şey açmadığı, `on` ile uzlaştırıcının realm-management
rolleriyle (OBS okunamaz) ve yönetici oturumuyla (geçersiz kılma kalkar) kurulduğu, ikinci
koşuların (`on`, `keep`) bir şey değiştirmediği ve DISABLED yapılan adımın REQUIRED'a döndüğü
görülür; yeni kimlik, bağlı hesap, başka hesabın `personalEmail`'i, doğrulanmış `email`'i (onay,
parolayla yeniden doğrulama, posta yok) ve doğrulanmamış `email`'i (sahip kilitlenmez), OBS FORCE
(uyarı, bağlanan hesabın birincili değişmez), A6, kopyayı gösteren OBS geçersiz kılmasıyla geri
dönüş, `keep`'in kapalı bırakması, yeniden açma ve başka akışa bağlı realm'in reddi gerçek
girişlerle (curl, Keycloak'ın kendi sayfaları) denenir. Sonra üretimdeki OBS kurulur: yerleşik
akışın `first broker login for obs` adlı kopyası (review profile `on`) OBS'ye bağlanır. Realm
kopyaya bağlıyken adımın OBS'de çalışmadığı (2026-10-13 hatası), `keep`'in OBS'ye dokunmadığı,
fazladan `idp-auto-link` eklenmiş ya da bir gerekliliği değişmiş kopyanın uyarıyla reddedildiği
(OBS değişmez), kopyaya eklenen adımın `keep`'te uyarıyla bildirildiği (dokunulmaz), `off`'un
sonradan değiştirilmiş eski akışı ya da kopyayı gösteren notu geri yazmadığı, biçimi aynı
kopyada `on`'un geçersiz kılmayı kaldırıp not ettiği (adım çalışır, kopya ve config'i değişmez),
`off`'un geri yazıp notu boşalttığı (profil sayfası yine çıkar) ve ikinci koşuların bir şey
değiştirmediği görülür. Birim testi: `SkyYtuFirstLoginTest`
(kırpma, büyük/küçük harf, alan adı ve tırnaklı yerel kısım, sahip türleri, FORCE yolları).

## 23. İlk YTÜ girişinin sonunda kişisel e-posta önerisi

Karar (Microsoft "security info" ve Google kurtarma e-postası deseni):
§22'nin açtığı yeni hesabın birincil adresi okul adresidir; mezun olunca okul posta kutusu
kapanabilir, "Şifremi unuttum" ve kulüp postası yalnız birincil adrese gider. İlk YTÜ girişinin
sonunda bir kez, atlanabilir bir sayfa çıkar: "Mezun olunca okul adresin kapanabilir. Kişisel
e-postanı ekle." Adres kutusu, [Kod gönder], [Şimdilik geç]. Kod aynı sayfada yazılır; doğruysa
`personalEmail` doğrulanmış olarak yazılır, birincil okul adresi kalır (Hesap Merkezi'nden
değişir), giriş uygulamaya döner. my.'ya yönlendirme yoktur. Hatırlatma hoş geldin postasındadır
(skynotify-frontend) ve Hesap Merkezi'nin uyarısındadır; sayfa yeniden sorulmaz.

### Ne zaman çıkar

SPI 1.18.0'daki `sky-personal-email-offer` gerekli eylemi (`com.skylab.account.PersonalEmailOffer`).
Onu yalnız `sky-ytu-first-login` ekler, kullanıcıya değil giriş oturumuna
(`authSession.addRequiredAction`), ve yalnız okul adresini yeni hesabın birincili olarak yazdığında
(adres kimsede yokken; §22'nin ilk maddesi) ve realm'de eylem kayıtlı ve açıkken. Sayfa gelmeden
önce eylem yeniden bakar:

- hesabı bu giriş oturumu açtı (Keycloak'ın `BROKER_REGISTERED_NEW_USER` notu; bağlanan hesapta yok),
- `email` hâlâ o okul adresi ve doğrulanmış,
- `personalEmail` yok, `personalEmailOfferSkippedAt` yok.

Biri tutmazsa giriş sayfasız sürer. Bu yüzden sayfa bağlanan hesapta, adresi başka hesapta olan
(profil sayfası yolu) ya da Keycloak'ın "existing account" yoluna giden ilk girişte, A6'da
(`kc_action=idp_link` first broker login'e girmez), YTÜ'süz girişte ve ikinci girişte çıkmaz.
`kc_action` ile istenemez.

### Kod ve sınırlar

Hesap Merkezi'nin `email/change-request` / `email/confirm`'üyle aynı ortak parça
(`PersonalEmailVerification`, `PendingEmailChanges`): 6 hane, 10 dakika, 5 yanlışta ölür, tek
kullanım, depoda yalnız tuzlu SHA-256 özeti, aynı `sky-personal-email-confirm` postası (SkyNotify'da
`keycloak.personal-email-confirm`, SkyNotify yoksa Keycloak SMTP). Depodaki kayıt kullanıcıya değil,
bu giriş oturumunun notundaki rastgele bir tutamağa bağlıdır: kod başka bir oturumda ya da Hesap
Merkezi'nde çalışmaz, oturum bitince ölür. Başka hesabın `email`, `schoolEmail` ya da
`personalEmail`'i ya da kullanıcı adı (büyük/küçük harf gözetmeden) `email_taken`; kişinin kendi
okul adresi `own_address`; üniversite alan adı ve her alt alan adı (`yildiz.edu.tr`,
`std.yildiz.edu.tr`, bölüm alan adları) `email_school_domain` (okul adresi mezun
olunca kapanabilir). Alan adı ASCII biçiminde (IDNA `toASCII`) karşılaştırılır: Keycloak'ın
doğrulayıcısının kabul ettiği tam genişlikli harf, ideografik nokta, sıfır genişlikli boşluk ya da
yumuşak tire içeren benzerleri de (SMTP göndericisi onları yine `yildiz.edu.tr`'ye çevirir)
reddedilir; ASCII biçimi olmayan alan adı ve geçersiz adres `invalid_address`. Aynı alan adı kuralı Hesap Merkezi'nin
`email/change-request` ve `email/confirm`'ünde de geçerlidir (`400 email_school_domain`,
`field: "address"`): elde YTÜ alan adlı `personalEmail`'ler kalır (göç yok), A1c yolunda YTÜ alan
adlı eski bir birincil artık kişisel e-posta olarak kanıtlanamaz. Adresin başkasında olduğunu Hesap
Merkezi kadar söyler, daha fazla değil: bütçeler bu denemeden önce düşülür (alan adı, geçersiz ve
kendi adres yanıtları bütçe harcamaz, başka hesap hakkında bir şey söylemez). Gönderim bütçeleri
(`RateLimiter`, single-use deposu): giriş oturumu başına 3, adres başına saatte 3, IP sınıfı başına
(IPv4 /24, IPv6 /64) saatte 100, realm genelinde saatte 200. Pencereler saat dilimleridir (saat
başını aşan bir oturum 3 kod daha alabilir). IP sınıfı, adres ve oturum anahtarları realm'e özeldir
(sandbox aynı sunucudadır) ve HMAC-SHA256'dır; HMAC anahtarı realm'in etkin HS512 anahtarından
türetilir (`HMAC(anahtar, "sky-personal-email-limits")`; imzalama anahtarı doğrudan kullanılmaz).
HS512 anahtarı olmayan realm'e Keycloak kendisi bir `fallback-HS512` anahtarı yaratır; SHA-256 yalnız
anahtar yöneticisi olmayan birim testlerinde kullanılır. IP'nin kendisi hiçbir yere yazılmaz; /24 ya
da /64 sınıfı yalnız bu HMAC olarak, saat dilimi bitene dek bellekte durur. Anahtarın dönmesi
bütçeleri yalnız bir kez sıfırlar (realm geneli sınırı realm kimliğine bağlıdır, sıfırlanmaz). Günlükte yalnız kullanıcı kimliği geçer. IP
sınıfı bütçesi bir kampüs ağında aynı saatte çok sayıda ilk girişe (kulüp tanıtım günü) yer
bırakır; sayfaya ulaşmak zaten hiç girmemiş bir YTÜ Microsoft kimliği ister.

**Büyük/küçük harf ve veritabanı.** `schoolEmail`/`personalEmail` karşılaştırması Keycloak'ın
JPA aramasında `lower(value)` ile yapılır; Postgres'te `lower()` veritabanının `LC_CTYPE`'ına
uyar. Türkçe bir ctype'ta `lower('I')` `ı` verir ve Graph'ın büyük `I`'lı yazdığı adresler eşleşmez
(§22'nin `holder()`'ı ve parolalı giriş de aynı aramayı kullanır). PostgreSQL 15+ ICU yerel ayar
sağlayıcısıyla kurulduysa `lower()` ICU yerel ayarına uyar ve `SHOW lc_ctype` bunu göstermez; bu
yüzden veritabanı satırına da bakılır. Bir kez denetlenir (production sunucusu, Keycloak
veritabanı; beklenen: `datlocprovider` = `c` ve `datctype` `en_US.utf8` ya da `C`; ICU (`i`) ise
`datlocale` (PostgreSQL 17+) ya da `daticulocale` (15-16) `tr` olmamalı):

```bash
docker exec -it "$(docker ps -q -f name=keycloak-db | head -n 1)" psql -U postgres -d keycloak -c 'SHOW lc_ctype'
```

```bash
docker exec -it "$(docker ps -q -f name=keycloak-db | head -n 1)" psql -U postgres -d keycloak -x -c 'SELECT * FROM pg_database WHERE datname = current_database()'
```

(konteyner adı ortama göre değişir, Dokploy'daki adı `docker ps` ile bulunur; production'da süper
kullanıcı dışındaki roller NOLOGIN olduğu için `-U postgres`; sonuç değişiklik kaydına yazılır).

"Şimdilik geç" kişiye `personalEmailOfferSkippedAt` (ISO-8601 UTC; User Profile'da, yalnız yönetici
düzenler) yazar. Ölçüm (spec §11) olaylardan: `CUSTOM_REQUIRED_ACTION`, ayrıntı
`sky_personal_email_offer` = `shown` (oturum başına bir), `code_sent`, `added`, `skip`;
`wrong_code`, `address_taken`, `send_failed` hata olarak. 30 gün içinde ekleyenler
`personalEmailVerifiedAt`'ten sayılır. **Sorgular olay türünü süzmeli** (`type=CUSTOM_REQUIRED_ACTION`
ve `details.custom_required_action=sky-personal-email-offer`): `skip` ve `added` girişin ortak olay
kaydına yazıldığı için ardından gelen `LOGIN` olayında da görünür; sayfa gerekmediğinde (koşul
tutmadı) Keycloak ayrıntısız bir `CUSTOM_REQUIRED_ACTION` başarısı da yazar. Örnek (Admin REST):

```bash
kcadm.sh get events -r e-skylab -q type=CUSTOM_REQUIRED_ACTION -q max=10000 \
  | jq '[.[] | select(.details.custom_required_action == "sky-personal-email-offer") | .details.sky_personal_email_offer // "none"] | group_by(.) | map({(.[0]): length}) | add'
```

### Uzlaştırıcı

`reconcile_personal_email_offer`, `reconcile_first_broker_login`'den hemen sonra koşar
(`KEYCLOAK_RECONCILE_ONLY=first-broker-login` ile de). Bayrak `KEYCLOAK_PERSONAL_EMAIL_OFFER`:
`keep` (varsayılan) dokunmaz ve yalnız bildirir; `on` eylemi kaydeder (imaj sunmuyorsa koşu hiçbir
şey yazmadan durur) ve açar, `defaultAction` hep `false` (yoksa her yeni hesaba eklenirdi); `off`
kapatır. Eylem `account-center-required-actions.tsv`'de değildir: o dosya eylemlerin açık/kapalı
hâlini her koşuda dayatır, bu eylem ise yalnız bayrakla değişir. Her yazmadan sonra okunur. Satırlar:

- `[reconcile] personal e-mail offer required action: unchanged (not registered; KEYCLOAK_PERSONAL_EMAIL_OFFER=on registers and enables it)`
- `[reconcile] personal e-mail offer required action: updated (registered and enabled)` (ilk `on`)
- `[reconcile] personal e-mail offer required action: unchanged (enabled)` (ikinci `on`)
- `[reconcile] personal e-mail offer required action: updated (enabled=true -> disabled)` (`off`)
- `[reconcile] personal e-mail offer required action: unchanged (enabled=true|false; KEYCLOAK_PERSONAL_EMAIL_OFFER=on or off changes it)` (`keep`)

Uzlaştırıcı kimliğinin `manage-realm` rolü yeter.

### Üretim sırası

1. SPI 1.18.0'ı ve yeni tema sayfasını taşıyan imaj yayımlanır (`main` → `production`). **Tema
   değişti: Touch ID kapısı yeni bir fiziksel testle** (`keycloak-production` ortamındaki
   değişkenler tam birleştirme SHA'sı ve issue #1 kanıtı). §22'nin adımı (`KEYCLOAK_YTU_FIRST_LOGIN=on`)
   açık değilse öneri hiç çıkmaz; önce o. Adımın açık olması yetmez, OBS realm bağlamasını izlemeli
   (§22 "OBS'nin kendi ilk giriş akışı": yönetici oturumundaki `on` koşusunda OBS satırı `binding
   removed …` ya da `unchanged (follows the realm binding)`); OBS kendi akışındaysa öneriyi koyan
   adım hiç çalışmaz. Bu imajla Hesap Merkezi YTÜ alan adlı kişisel adresi
   `400 email_school_domain` ile reddeder; account-center'ın bu kodu tanıyan sürümü (account-center
   #79) aynı sırada yayımlanmalı.
1a. **`on`'dan önce IP denetimi:** IP sınıfı bütçesi Keycloak'ın gördüğü istemci IP'si kadar
   doğrudur. Keycloak Traefik'in adresini görüyorsa herkes tek bir /24 kovasını paylaşır (öneri realm
   genelinde saatte 100 gönderimle sınırlanır); güvenilen vekil listesi yoksa ve `X-Forwarded-For`
   istemciden geçiyorsa bütçe atlatılabilir (oturum ve genel sınır yine bağlar). Tanılama
   sihirbazı sunucuya kopyalanır (nasıl kopyalanacağı kendi
   başlığında yazar) ve **production sunucusunda root olarak** koşulur. Sunucuda:

   ```bash
   sudo bash ~/real-client-ip-diagnostics-v2.sh
   ```

   Keycloak satırı `KC_PROXY_HEADERS=xforwarded` ve `KC_PROXY_TRUSTED_ADDRESSES` göstermeli ve
   Keycloak gerçek istemci IP sınıfını görmeli. Değilse önce Dokploy'daki Keycloak ortamı düzeltilir.
2. Sandbox önce, §22'deki operatör oturumuyla:

   ```bash
   docker exec -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox \
     -e KEYCLOAK_RECONCILE_ONLY=first-broker-login -e KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/fbl-kcadm.config \
     -e KEYCLOAK_PERSONAL_EMAIL_OFFER=on "$kc" /opt/keycloak/config/reconcile-account-center.sh
   ```

   (`KEYCLOAK_YTU_FIRST_LOGIN` verilmezse `keep`: §22'nin bağlaması olduğu gibi kalır.)
3. Sandbox yürüyüşü: yeni bir YTÜ kimliği Microsoft'tan sonra öneriyi görür; kişisel bir adrese kod
   gider (SkyNotify gönderim kaydı), kod yazılınca uygulamaya dönülür; Admin Console'da
   `personalEmail` ve `personalEmailVerifiedAt` dolu, `email` okul adresi. İkinci bir kimlikle
   "Şimdilik geç": uygulamaya dönülür, ikinci girişte sayfa yok. SkyNotify'ın
   `keycloak.personal-email-confirm` metni "Hesap Merkezi'nde açık olan sayfaya" der; giriş
   sayfası için de doğru olsun diye skynotify-frontend'de metin genelleştirilmeli (açık iş).
4. Canlı: aynı komut `KEYCLOAK_REALM=e-skylab` ile; sonra `docker exec "$kc" rm -f /tmp/fbl-kcadm.config`.
5. Sonraki tam uzlaştırmalar (`keep`) eylemi olduğu gibi bırakır.

### Geri dönüş

`KEYCLOAK_PERSONAL_EMAIL_OFFER=off` eylemi kapatır; Keycloak kapalı eylemi giriş oturumundaki
listeden de atlar, ilk YTÜ girişi sayfasız biter (§22 değişmez). 1.18.0'dan eski bir imaja
dönülecekse ÖNCE `off` koşulur. Acil yol (her imajda): Admin Console → Authentication → Required
actions → "SKY LAB personal e-mail offer (first YTÜ login)" → Enabled kapalı. Yazılmış
`personalEmail`'ler kalır (Hesap Merkezi'ndekiyle aynı kayıt); `personalEmailOfferSkippedAt`
zararsızdır.

### Harness

`tests/ytu-first-login.sh` (CI'da `ytu-first-login` işi) §22'nin aşamalarından sonra önerinin
aşamalarını koşar. Tema burada yok, sayfa SPI'nın yedek şablonudur (aynı alanlar, düğmeler ve
`data-sky-offer-error` kodları). Keycloak'ın SMTP'si Mailpit'e (entegrasyon harness'ının sabitli
imajı) teslim eder; kod oradan okunur, postada bağlantı olmadığı denetlenir. Sınananlar: `keep`
kaydetmez, `on` uzlaştırıcı kimliğiyle kaydeder ve açar, ikinci koşular değiştirmez; yeni kimlik
sayfayı bir kez görür, "Şimdilik geç" uygulamaya döner, işaret yazılır, ikinci girişte sayfa yok;
kodla `personalEmail` eklenir, birincil okul adresi kalır; başka hesabın kullanıcı adı alınmış
sayılır; beş yanlış kod kodu öldürür; başka hesabın `email`'i ve büyük harfle saklanmış
`personalEmail`'i (gerçek JPA aramasında büyük/küçük harf), kendi okul adresi ve üniversite alt
alan adı (`email_school_domain`) reddedilir, postalanmaz; oturumun dördüncü
gönderimi sınıra takılır; bağlı hesap, A6, başkasında olan okul adresi ve parolalı giriş sayfa
görmez; `off` kapatır, yeni kimlik doğrudan uygulamaya gider. Süresi dolan kod, IP sınıfı ve adres
bütçeleri, realm'e özel HMAC'li anahtarlar, başka oturumdan kod ve gönderim hatası birim
testindedir (`PersonalEmailOfferTest`; alan adı kuralı ve kullanıcı adı `PersonalEmailVerificationTest`).
Hesap Merkezi tarafı `tests/sky-account-contract.sh`'ta: YTÜ alt alan adı `400 email_school_domain`
(`field: "address"`), büyük harfle saklanmış başka `personalEmail` `409 email_taken`.
Tema sayfası: `PersonalEmailOffer.test.tsx`, `Template.test.tsx` ve görsel temeller
(`sky-personal-email-offer-{desktop,mobile}`, kod aşaması `sky-personal-email-offer-code-*`).

## 24. YTÜ girişinden sonra "Bu cihazda oturumum açık kalsın mı?"

Karar (Microsoft'un federasyonlu girişten sonraki "Stay signed in?" sorusu):
kullanıcıların çoğu yalnız YTÜ (OBS) ile girer ve parola formundaki "Beni hatırla" kutusu YTÜ
düğmesine taşınmaz, bu yüzden bugün bütün YTÜ oturumları olağan oturumdur. Her YTÜ girişinin
sonunda bir soru çıkar: "Bu cihazda oturumum açık kalsın mı?" [Evet, açık kalsın] / [Hayır]. Evet
oturumu beni-hatırla oturumu yapar (realm'in beni-hatırla süreleri: 7 gün hareketsizlik, en çok 30
gün; kalıcı çerez), Hayır olağan oturum bırakır (30 dk hareketsizlik, en çok 12 saat; tarayıcı
kapanınca biten çerez). Sayfa ortak ya da başkasının bilgisayarında Hayır'ı seçmeyi ve iş bitince
çıkış yapmayı söyler (tarayıcılar oturum çerezini geri yükleyebilir, sunucu oturumu da boşta süre
dolana kadar yaşar).
Microsoft paylaşılan cihazı sezip soruyu gizliyor; biz sezemiyoruz, yalnız metinle uyarıyoruz.

SPI 1.22.0'dan sonra soru e-postaya gelen kodla
girişin sonunda da çıkar: kod sayfalarında "Beni hatırla" kutusu yok, Microsoft da e-posta kodundan
sonra "Stay signed in?" sorar. `evaluateTriggers` girişin `sky-email-code` adımıyla bittiğini o adımın
kimlik doğrulama notundan anlar. Soru son sayfa olduğu için `LOGIN` olayı onun isteğinde yazılır; eylem
`sky_method=email_code` ayrıntısını o olaya yeniden koyar (§29 ölçümü bozulmasın). Parola ve passkey
girişi yine sorulmaz.

### Nasıl çalışır

SPI 1.19.0'daki `sky-stay-signed-in` gerekli eylemi (`com.skylab.authenticator.SkyStaySignedIn`).
Bir authenticator değil, çünkü bağlı bir hesabın YTÜ girişinde Keycloak IdP'den doğrudan girişin
sonuna gider; realm'e bağlı hiçbir akış çalışmaz (yalnız IdP'ye özel post broker login akışı
çalışırdı, onu da uzlaştırıcı kimliği okuyamaz). Üretimde OBS'nin post broker login akışı
`post-broker-passkey-offer` §22'deki broker-flows adımıyla koddadır (yalnız passkey teklifi); gerekli eylemler ondan
sonra çalışır, bu eylem ona dokunmaz. Her girişte çalışan şey realm'in gerekli
eylemlerinin `evaluateTriggers`'ıdır. Eylem kendini kullanıcıya değil **giriş oturumuna** ekler
(`authSession.addRequiredAction`), yalnız şunlar birlikte tutunca:

- giriş OBS üzerinden geldi (Keycloak'ın `identity_provider` kullanıcı oturumu notu `OBS`);
- realm'de beni-hatırla açık (`rememberMe=true`; kapalıyken Keycloak beni-hatırla oturumunu geçersiz sayar);
- istemci SkyApp (`skyapp`) değil: uygulamanın giriş tarayıcısı yalnız uygulamaya kendi token'larını
  verir, Microsoft da native uygulama girişinde "Stay signed in?" göstermez;
- pasif giriş değil (IdP'ye iletilen `prompt=none`: Keycloak gerekli eylemle karşılaşan pasif girişi
  `interaction_required` ile bitirir);
- uygulamanın başlattığı bir eylem değil (`kc_action`);
- giriş yeni bir kullanıcı oturumu açacak: aynı kimlikte canlı bir oturum varsa (`prompt=login`,
  `max_age` ile yeniden kimlik doğrulama) Keycloak onu olduğu gibi tutar, cevap bir şey değiştirmezdi;
- bu girişte daha önce cevaplanmadı.

Cevap Keycloak'ın kendi `REMEMBER_ME` kimlik doğrulama notudur (Evet yazar, Hayır siler). Keycloak
kullanıcı oturumunu gerekli eylemlerden sonra bu notla açar (`AuthenticationProcessor.attachSession`);
parola formundaki kutu da aynı notu yazar (`AuthenticatorUtils.processRememberMe`). Kalıcı çerez,
`KEYCLOAK_REMEMBER_ME` (giriş sayfasında kullanıcı adı ipucu) ve süreler Keycloak'ın beni-hatırla
oturumundaki davranışıdır, SPI ayrıca bir şey yazmaz. Olay `CUSTOM_REQUIRED_ACTION`, ayrıntı
`sky_stay_signed_in` = `yes` ya da `no`; `LOGIN` olayı Evet'te `remember_me=true` taşır.
`kc_action` ile istenemez. Eylem elle bir kullanıcıya konursa sayfa çıkmaz, giriş sürer.

Sayfa realm'in beni-hatırla hareketsizlik süresini ve en uzun ömrünü tam gün olarak alır
(`skyStaySignedInIdleDays`, `skyStaySignedInMaxDays`; Keycloak'ın hesabıyla, olağan değerden kısa
olamaz). Tema sayfası `sky-stay-signed-in.ftl` (`theme/src/login/StaySignedIn.tsx`), temasız realm
için SPI'nın yedek şablonu (`theme-resources/templates/sky-stay-signed-in.ftl`).

### Bayrak ve sıra

`KEYCLOAK_STAY_SIGNED_IN` (§23'ün `KEYCLOAK_PERSONAL_EMAIL_OFFER`'ı gibi; ikisi aynı ortak işlevden
geçer): `keep` (varsayılan) dokunmaz ve yalnız bildirir, hiçbir tam uzlaştırma soruyu açıp kapatmaz;
`on` eylemi kaydeder (imaj sunmuyorsa hiçbir şey yazmadan durur), açar, `defaultAction=false` tutar
ve realm'in bütün gerekli eylemlerinden sonraya koyar (girişin son sayfası; ilk YTÜ girişinde §23'ün
önerisinden sonra); `off` kapatır. Eylem tam uzlaştırmada ve `KEYCLOAK_RECONCILE_ONLY=first-broker-login`
operatör adımında çalışır. Satırlar:

- `[reconcile] stay signed in required action: unchanged (not registered; KEYCLOAK_STAY_SIGNED_IN=on registers and enables it)`
- `[reconcile] stay signed in required action: updated (registered and enabled)` (ilk `on`)
- `[reconcile] stay signed in required action order: unchanged (priority N, after every other required action)`
- `[reconcile] stay signed in required action order: updated (priority -> N, after every other required action)` (`on`, sıra bozulmuşsa)
- `[reconcile] WARNING: the stay signed in question runs before another required action (…); KEYCLOAK_STAY_SIGNED_IN=on puts it last` (`keep`, sıra bozulmuşsa)
- `[reconcile] WARNING: the realm has remember-me off: …` (eylem açık, realm'de beni-hatırla kapalı)
- `[reconcile] stay signed in required action: updated (enabled=true -> disabled)` (`off`)

Uzlaştırıcı kimliğinin `manage-realm` rolü yeter. Realm oturum ayarları (beni-hatırla açık, 7 g / 30 g)
`config/account-center-realm.json`'dadır.

### Üretim sırası

1. SPI 1.19.0'ı ve yeni tema sayfasını taşıyan imaj yayımlanır (`main` → `production`). **Tema
   değişti: Touch ID kapısı yeni bir fiziksel testle** (`keycloak-production` ortamındaki
   değişkenler tam birleştirme SHA'sı ve issue #1 kanıtı). İmaj ve bayraksız tam uzlaştırmalar
   soruyu açmaz.
2. Sandbox önce, §22'deki operatör oturumuyla (`/tmp/fbl-kcadm.config`):

   ```bash
   docker exec -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox \
     -e KEYCLOAK_RECONCILE_ONLY=first-broker-login -e KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/fbl-kcadm.config \
     -e KEYCLOAK_STAY_SIGNED_IN=on "$kc" /opt/keycloak/config/reconcile-account-center.sh
   ```

   Beklenen satırlar: `stay signed in required action: updated (registered and enabled)` ve
   `stay signed in required action order: … after every other required action`. Remember-me uyarısı
   çıkarsa önce realm ayarları (`config/account-center-realm.json`, tam uzlaştırma).
3. Sandbox yürüyüşü: YTÜ ile giriş, Microsoft'tan sonra soru gelir. Evet: uygulamaya dönülür;
   tarayıcının geliştirici araçlarında `KEYCLOAK_IDENTITY` çerezinin bitişi yaklaşık 30 gün sonra;
   tarayıcı kapatılıp açılınca giriş sayfasız. Başka bir tarayıcıda Hayır: çerez oturum çerezidir.
   Parolalı giriş soruyu görmez, "Beni hatırla" kutusu eskisi gibi.
4. Canlı: aynı komut `KEYCLOAK_REALM=e-skylab` ile; sonra `docker exec "$kc" rm -f /tmp/fbl-kcadm.config`.
5. Sonraki tam uzlaştırmalar (`keep`) eylemi olduğu gibi bırakır.

### Geri dönüş

`KEYCLOAK_STAY_SIGNED_IN=off` eylemi kapatır; Keycloak kapalı eylemi giriş oturumundaki listeden
de atlar, YTÜ girişi sorusuz biter ve olağan oturum açar. 1.19.0'dan eski bir imaja dönülecekse ÖNCE
`off` koşulur. Acil yol (her imajda): Admin Console → Authentication → Required actions → "SKY LAB
stay signed in (after a YTÜ login)" → Enabled kapalı. Evet denmiş açık oturumlar süreleri dolana dek
beni-hatırla oturumu kalır; hemen bitirmek gerekirse Admin Console → Sessions ya da realm'de
`rememberMe=false` (Keycloak beni-hatırla oturumlarını bir sonraki kullanımda geçersiz sayar; parola
formundaki kutuyu da kapatır).

### Gizlilik metni

Gizlilik politikası taslağının çerez tablosu (`KEYCLOAK_IDENTITY`, `KEYCLOAK_SESSION`: en çok 12 saat,
beni hatırla seçilirse en çok 30 gün) sürelerle tutarlı kalır. "Beni hatırla" satırına "YTÜ ile
girişte giriş sonrasında sorulur" cümlesi eklenmeli. `KEYCLOAK_REMEMBER_ME` Keycloak 26.7.4'te
kullanıcı adını (YTÜ girişinde okul adresini) giriş ipucu olarak bir yıla kadar tutar; tablo "seçimi
saklar, en çok 30 gün" diyor.

### Harness

`tests/ytu-first-login.sh` (CI'da `ytu-first-login` işi) §23'ün aşamalarından sonra sorunun
aşamalarını koşar; sayfa SPI'nın yedek şablonudur. Realm üretimin oturum ayarlarını alır. Sınananlar:
`keep` kaydetmez; `on` uzlaştırıcı kimliğiyle kaydeder, açar ve öneriden sonraya koyar; öne alınmış
eylemi `keep` yalnız uyarır, `on` yeniden sona koyar; ikinci koşular değiştirmez; geçersiz bayrak
durur. Yeni YTÜ kimliği önce öneriyi, sonra soruyu görür (gün sayıları ve ortak bilgisayar uyarısı);
Evet beni-hatırla kullanıcı oturumu, ~30 gün süreli `KEYCLOAK_IDENTITY` çerezi, `yes` olayı ve
`remember_me=true` `LOGIN` olayı bırakır, aynı tarayıcı sonra sayfasız girer. Bağlı hesap yeniden
sorulur; Hayır olağan oturum ve oturum çerezi bırakır. Parolalı giriş "Beni hatırla" ile sorulmaz ve
yine beni-hatırla oturumu alır; canlı oturum içinde `prompt=login` ile YTÜ ve kiracıya iletilen
`prompt=none` pasif girişi sorulmaz (pasif giriş uygulamaya kodla döner). `off` kapatır, YTÜ girişi
doğrudan uygulamaya gider, `keep` kapalı bırakır. Kalan durumlar (`kc_action`, süresi dolmuş ya da
kullanıcısız eski oturum, realm'de beni-hatırla kapalı, elle konmuş eylem, geçersiz cevap) birim
testindedir (`SkyStaySignedInTest`). Tema sayfası: `StaySignedIn.test.tsx`, `Template.test.tsx` ve
görsel temeller (`sky-stay-signed-in-{desktop,mobile}`).

### 20.1 SkyNotify'ın servis hesabı ve core'un SkyNotify rolleri

Aynı adım iki servis hesabını daha yönetir:

| Rol | Hangi istemcide | Sahibi | Ne için |
| --- | --- | --- | --- |
| `audience:read` | `core` (adım oluşturur) | yalnız `skynotify-backend`'in servis hesabı | `POST /v1/audiences/resolve`: bir haber ya da duyuru gönderiminin kime gideceği (core #242, core `docs/news-audience.md`); ayrıca `POST /v1/audiences/recipients/resolve` (gönderenin seçtiği alıcılar) ve `GET /v1/users/{sub}/teams` (kişinin ekipleri; [ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)). core rolü yalnız servis hesabı token'ından okur; `skynotify-backend` SkyNotify'ın `KEYCLOAK_SERVICE_CLIENT_ID`'sidir |
| `skynotify:access`, `skynotify:mails:send` | `skynotify` (oluşturulmaz) | `core`'un ve Place'in servis hesapları (`service-account-core`, `service-account-place-service`, §20.2; kişiler de taşır); `skynotify:access` SkyMail'in servis hesabında da (`service-account-skymail-service`; §37) | core'un tekil postaları (core `internal/mail/mail.go`) ve Place'in giriş postası (yildizplace-backend, `PLACE_MAIL_SENDER=skynotify`), `POST /v1/mail_tasks/single`. `skynotify:access` SkyNotify'ın `protectedAPI` altındaki `/v1` uçlarının kapısıdır (skynotify-backend `main.go`): SkyMail'in `POST /v1/notifications` bildirimi onsuz uca varmadan 403 alır |
| `skynotify:lists:read`, `skynotify:lists:write` | `skynotify` (oluşturulmaz) | `core`'un servis hesabı (kişiler de taşır) | core'un etkinlik posta listeleri: `GET /v1/mailing_lists/…` okuma, `POST`/`DELETE` yazma (core `internal/mail/lists.go`, SkyNotify `main.go` rota tablosu) |
| `consent:audience:read` | `core` (adım oluşturur) | yalnız `skynotify-backend`'in servis hesabı | `GET /v1/consents/audience` ve `POST /v1/consents/renewal-requests`: rıza kaydının davet ve tanıtım kitlesi (core `docs/contact-consents.md`). Ayrıntı ve yayın sırası §20.2 |
| `members:read` | `core` (adım oluşturur) | yalnız `skymail-service`'in ve `skynotify-backend`'in servis hesapları (`service-account-skymail-service`, §37; `service-account-skynotify-backend`) | `POST /v1/members/resolve`, `GET /v1/members/yk` ve `GET /v1/members?q=`: kim Member, kim YK'da, hesabı açık mı, YK listesi ve ada göre Member araması (core `docs/club-members.md`; arama aynı izinle, ayrı rol yok). SkyNotify yalnız `POST /v1/members/resolve`'u çağırır: silme komutu (`PUT /v1/account-erasures/{id}`) kendi kaydında silme satırı yoksa kişinin core'da silinip silinmediğini sorar (skynotify-backend #180); rol yoksa uç 503 döner. Kayıt (`skylab.granted-service-accounts`) iki hesabı adlandırır. core rolü yalnız servis hesabı token'ından okur, kişi token'ını rol taşısa da reddeder (`403 members_service_only`), rolsüz servis hesabına `403 members_role_missing` döner. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |
| `club-email:write` | `skymail-service` (**adım oluşturur**; istemcinin kendi rolü, `SKYMAIL_SERVICE_ROLE_DEFINITIONS`) | yalnız `skymail-service`'in kendi servis hesabı (`service-account-skymail-service`; §37) | Bu imajdaki `sky-club-email` uzantısı (`docs/sky-club-email-api.md`): SkyMail Kulüp e-postasını yazar (`PUT /realms/{realm}/sky-club-email/v1/users/{sub}`), koşullu siler (`DELETE …?address=`) ve listeler (`GET …/v1/users`). Uygulama izni ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)): uzantı yalnız `skymail-service`'in client credentials token'ını (`client_id` = `azp`, kendi servis hesabı) `resource_access.skymail-service`'te bu rolle kabul eder ve servis hesabının rolü hâlâ tuttuğunu denetler; kişinin token'ı rolü taşısa da `403`. Ucu sunan Keycloak'ın API için ayrı istemcisi olmadığından rol çağıranın kendi rolüdür (News publisher'ınki gibi): rol kapsamı eşlemesi yok, rol her zaman token'a girer. `realm-management` rolü verilmez. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |
| `skymail:exchange` | `skymail` (**adım oluşturur**; SkyMail'in API rolü, `SKYMAIL_API_SERVICE_ROLE_DEFINITIONS`) | yalnız `skymail-exchange-worker`'ın servis hesabı (`service-account-skymail-exchange-worker`; §37) | SkyMail'in Exchange işçisi canlı bir Exchange komutunun kaydını okur: `GET /v1/exchange-commands/{id}` ([ADR 0104](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md); RabbitMQ komutu adres taşımaz, kayıt taşır). Uygulama izni ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md), `core-erasure` kalıbı): skymail-backend token'da `azp` = `client_id` = `skymail-exchange-worker`, `aud` ∋ `skymail`, `resource_access.skymail.roles` ∋ `skymail:exchange` ve kullanıcının istemcinin kendi servis hesabı olmasını ister. Rol API'nin (`skymail`) istemcisindedir: işçinin rol kapsamına eşlenir (`fullScopeAllowed=false`), `aud skymail` varsayılan `roles` kapsamının audience resolve'undan gelir (ikinci audience mapper yok). Privileged rol değildir: tohum, panel ataması, `realm-management` rolü yok. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |
| `communication-preferences:read` | `core` (adım oluşturur) | yalnız `skynotify-backend`'in servis hesabı | `POST /v1/communication-preferences/tracking/resolve`: SkyNotify takipli bir gönderimi kuyruğa koymadan önce kimi takip edebileceğini sorar (core #256, core `docs/communication-preferences.md`). core kişi token'ını rol taşısa da 403 ile reddeder |
| `view-users`, `view-clients` | `realm-management` (Keycloak'ın; oluşturulmaz) | `skynotify-backend`'in servis hesabı (kişiler ve gruplar da taşır) | SkyNotify kişileri Admin REST'ten okur: grup üyeleri, onay rollerinin sahipleri ve tekil postada takip için adresin tek Keycloak hesabı (`GET /users?email=…&exact=true`, skynotify-backend #85). `view-users` gerekir (yalnız `query-users` kullanıcıları döndürmez), `view-clients` istemciyi ve rollerini okur. Production'da 2026-09-23'te elle verildi; burada kodlandı |
| `view-events` | `realm-management` (Keycloak'ın; oluşturulmaz) | `core`'un servis hesabı (`service-account-core`) | Yönetim panelinin kişi kartı kişinin son girişlerini gösterir: `GET /events?user=…&type=LOGIN…&max=10` (core `docs/user-accounts.md`; [ADR 0079](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0079-the-keycloak-console-is-for-settings-and-emergencies-and-its-changes-reach-cores-audit.md) karar 6'nın olay okuma rolü). Yalnız okur. Rol yokken core "okunamıyor" der, hiçbir şey bozulmaz. Kayıt `core` istemcisinin `skylab.granted-realm-management-roles` özniteliğidir |
| `skynotify:tracking:withdraw` | `skynotify` (**adım oluşturur**; açıklamalı SkyNotify satırı) | yalnız `core`'un servis hesabı (`service-account-core`) | `PUT /v1/tracking-withdrawals/{sub}`: kişi takibi kapatınca core SkyNotify'daki olaylarını sildirir (skynotify-backend #75, core #256). SkyNotify `azp=core`, `aud ∋ skynotify` ve bu rolü ister; `/v1` yolunda token'ın servis hesabınınki olduğunu da (`client_id` = `azp`) denetler. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |
| `skynotify:news:send` | `skynotify` (**adım oluşturur**; açıklamalı SkyNotify satırı) | yalnız `core`'un servis hesabı (`service-account-core`) | `POST /v1/news_sends/approved`: panelde onaylanan haberin e-postasını core gönderir; `GET /v1/news_sends/{id}`: core yalnız kendi gönderiminin sonucunu okur (skynotify-backend `docs/gonderim-kaynaklari.md`). SkyNotify `client_id = azp = core` ve bu rolü ister. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |
| `skynotify:notifications:send` | `skynotify` (**adım oluşturur**; açıklamalı SkyNotify satırı) | yalnız `core`'un ve SkyMail'in servis hesapları (`service-account-core`, `service-account-skymail-service`; §37) | `POST /v1/notifications`: core ne olduğunu ve kime olduğunu söyler, SkyNotify kanalı ve metni seçer ([ADR 0070](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0070-communication-is-one-service-core-says-what-and-to-whom-the-service-picks-the-channel.md); skynotify-backend #79, `docs/notifications.md`; core'un yeni bilet bildirimi). SkyNotify bu ucu yalnız servis hesabı token'ından (`client_id` = `azp`) kabul eder; Forms ve `keycloak-mailer` almaz, `/v1/mail_tasks/single` ile devam eder. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |
| `skyforms:responses:read-service` | `forms` (**adım oluşturur**; açıklamalı Forms satırı, `FORMS_SERVICE_ROLE_DEFINITIONS`) | yalnız `core`'un servis hesabı (`service-account-core`) | Forms'un iç okuma uçları ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)'deki dar rol, [ADR 0075](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0075-domain-services-do-not-know-each-other-core-decides-notifications-and-forms-mail-moves-to-core.md)): form, yanıtlar, tek yanıt, gecikmiş değerlendirmeler ve gönderenin rolüyle yanıtlayanlar. Forms bu uçları yalnız iç ağdan sunar. `aud ∋ forms` varsayılan `roles` kapsamının audience resolve'undan gelir, yeni eşleyici yok. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez. core bir kişinin `forms` etkin rollerini (`skyforms:*`, [ADR 0075](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0075-domain-services-do-not-know-each-other-core-decides-notifications-and-forms-mail-moves-to-core.md) karar 6) zaten taşıdığı `realm-management` rolleriyle okur (site istemcilerindeki gibi, core `docs/keycloak-admin-permissions.md`); burada ek yetki verilmez |
| `skynotify:templates:system` | `skynotify` (**adım oluşturur**; açıklamalı SkyNotify satırı) | yalnız `skynotify-seed`'in servis hesabı (`service-account-skynotify-seed`) | `PUT /v1/templates/by-key/{key}`: bir şablonu sistem şablonu yapmak ya da işareti kaldırmak (skynotify-backend README "Keycloak"). `account.*`/`keycloak.*` sistem şablonu bastırma listesini atladığı için `skynotify:templates:write` artık işareti değiştirmez. `skynotify-seed` istemcisini ve öbür üç SkyNotify rolünü operatör sihirbazı kurar; adım o istemci yoksa uyarır. Rol hiçbir kişiye, gruba, bileşik role ya da varsayılan role girmez |

Liste `CORE_SERVICE_ROLE_DEFINITIONS` (core), `SKYNOTIFY_SERVICE_ROLE_DEFINITIONS` (SkyNotify),
`FORMS_SERVICE_ROLE_DEFINITIONS` (Forms) ve `REALM_MANAGEMENT_SERVICE_ROLE_DEFINITIONS`
(realm-management) dizilerindedir (News publisher'ın ve `skymail-service`'in kendi rolleri
`NEWS_PUBLISHER_SERVICE_ROLE_DEFINITIONS` ve `SKYMAIL_SERVICE_ROLE_DEFINITIONS`'ta, SkyMail'in işçiye verdiği `skymail:exchange` `SKYMAIL_API_SERVICE_ROLE_DEFINITIONS`'ta, adımın sonunda); hepsi aynı gövdeyle (`reconcile_service_roles`) yürür ve operatör adımının sonunda tek
toplam yazılır (`check: N change(s) pending…` / `applied N change(s)`). SkyNotify'ın rolleri SkyNotify'ın
kataloğudur: yoksa `WARNING: client role <rol> of skynotify does not exist in realm …; it is not granted
to core` yazılır ve o rol atlanır. Bunlar bugüne kadar elle verilmişti; kuru koşu production'daki
farkı gösterir. `core`'un servis hesabı `skynotify:mails:write` da taşıyorsa `NOTE: service account
service-account-core also holds the skynotify roles skynotify:mails:write …` yazılır, rol alınmaz (tekil
gönderim için `skynotify:mails:send` yeter; geniş rolü kaldırmak ayrı bir karardır).

**`roles` varsayılan kapsamı.** core `aud ∋ core` ister (`internal/authn/jwt.go`); bunu ve
`resource_access`'i servis token'ına varsayılan `roles` kapsamı koyar. Listelenen bir istemcide
(`forms`, `skynotify-backend`, `core`) bu kapsam yoksa adım onu ekler (istemci ayarı, `manage-clients`:
uzlaştırıcı kimliği de yapar): `default client scope roles of <istemci>: added …`, kuru koşuda `would
add the default client scope roles to client …`. Realm'de `roles` kapsamı hiç yoksa yalnız uyarır.
Ekleme okuma döngüsünün içinde yapılır ve tam uzlaştırmada da kuru koşusuz çalışır. Yayından sonraki otomatik tam uzlaştırma operatör kuru koşusundan önce koştuğu için,
eksik kapsamı o ekler. Bu yüzden önizleme, o tam uzlaştırmanın çıktısıdır: `default client scope
roles of <istemci>: verified` ya da `added …` satırlarına (`forms`, `skynotify-backend`, `core`) bakılır.
Sonraki `service-roles` kuru koşusu yalnız `verified` gösterir. Ekleme idempotenttir ve yalnız bu üç
servis istemcisine dokunur. Bu kontrol, SkyNotify'ın kitle çağrısını açan yayından önce yapılır.

**Sıra.** `audience:read` core #242'nin ucunu açar; uç rol yokken 403 `audience_role_missing` döner
(zararsız). Rolün Keycloak'ta oluşması ve `skynotify-backend`'e verilmesi SkyNotify'ın kitle çağrısını
açan yayından önce yapılır.

**Template seed'in rolü (`skynotify:templates:system`).** skynotify-backend'in sistem işaretini
`skynotify:templates:write`'tan ayıran sürümü bu rol olmadan da güvenle açılır: var olan şablonları
aynı işaretle yeniden yazan seed çalışır, yalnız işareti değiştiren (yeni bir sistem şablonu ekleyen
ya da işaret kaldıran) seed `403 server.forbidden` (`params.missing_roles`) alır. Seed'in yeni sistem
şablonu ekleyebilmesi için sıra: bu Keycloak yayını → tam uzlaştırma (rol oluşur, `WARNING:
skynotify:templates:system is not yet granted to service account service-account-skynotify-seed by the
operator step`) → operatörün `service-roles` kuru koşusu (`would grant skynotify:templates:system to
service account service-account-skynotify-seed` ve `would record the grant of …`) ve gerçek koşusu
(önce sandbox, sonra production) → SkyNotify yayını. `skynotify-seed`'in servis hesabı öbür üç SkyNotify
rolünü de taşıdığı için operatör adımı `NOTE: service account service-account-skynotify-seed also
holds the skynotify roles skynotify:access, skynotify:templates:read, skynotify:templates:write …` yazar;
bir şey alınmaz.

**Açılma ve tıklama takibinin iki rolü.** `aud` için ayrı eşleyici eklenmez:
`skynotify-backend` zaten core rolü (`audience:read`) taşıdığı için token'ında `aud ∋ core`, `core`
SkyNotify rolleri taşıdığı için token'ında `aud ∋ skynotify` vardır (varsayılan `roles` kapsamının
audience resolve'u; adım kapsamı doğrular). `SKYNOTIFY_SERVICE_ROLE_DEFINITIONS`'ta açıklaması olan
satırın rolü yoksa oluşturulur (`client role skynotify:tracking:withdraw of skynotify: created`); öbür
SkyNotify satırları eskisi gibi yalnız bildirilir. Yayından sonraki tam uzlaştırma iki rolü oluşturur
ve `WARNING: communication-preferences:read is not yet granted to service account
service-account-skynotify-backend by the operator step`, `WARNING: skynotify:tracking:withdraw is not
yet granted to service account service-account-core by the operator step` yazar. Operatör
`service-roles` kuru koşusunda (önce sandbox, sonra production) bu iki rol için beklenen satırlar
şunlardır: `would grant communication-preferences:read to service account
service-account-skynotify-backend`, `would grant skynotify:tracking:withdraw to service account
service-account-core` ve ikisinin `would record the grant of …`'u. Şu durumlarda başka satırlar da
gelebilir:
- Realm'de roller henüz yoksa (o realm'de tam uzlaştırma koşmadıysa) kuru koşu iki `would create
  client role …` satırı daha gösterir; rolleri uygulayan koşu oluşturur.
- `skynotify-backend` ya da `core`'da `fullScopeAllowed=false` ise `would map … in the role scope of …`
  satırları gelir.
- Bileşik tarama bu yayınla geldiği için, mevcut başka bir servis rolünü (ör. `media:attach`,
  `audience:read`) içeren bir bileşik rol varsa onun için de ilk kez `WARNING: … is in the composite
  roles …` görünebilir.
Bileşik rol, grup ya da kişi uyarısı çıkarsa uygulamadan önce Admin Console'dan kaldırılır.

Sıra: roller zararsızdır (SkyNotify'ın bayrağı kapalıyken kimse takip edilmez; core'un geri alma işi
rol yokken 403'te 15 dakikada bir yeniden dener, SkyNotify'ın `tracking/resolve` çağrısı 403'te o
gönderimde kimseyi takip etmez). Keycloak yayını ve operatör adımı production'da core #256'dan ve
SkyNotify'ın `SKYNOTIFY_TRACKING=on`'undan önce yapılır. Geri dönüş: Admin Console'dan rol servis
hesabından kaldırılır ve `skylab.granted-service-accounts` özniteliği silinir; kalıcı geri dönüş
satırı listeden çıkaran sürümdür.

**Haber gönderme rolü (`skynotify:news:send`).** Yayından sonraki tam uzlaştırma rolü `skynotify`
istemcisinde açıklamasıyla oluşturur (`client role skynotify:news:send of skynotify: created`) ve
`WARNING: skynotify:news:send is not yet granted to service account service-account-core by the
operator step` ile uyarır. Operatör `service-roles` kuru koşusunda (önce sandbox, sonra production) bu
rol için beklenen satırlar: `would grant skynotify:news:send to service account service-account-core` ve
`would record the grant of skynotify:news:send (skylab.granted-service-accounts=<now>
service-account-core)`. `core`'da `fullScopeAllowed=false` ise `would map skynotify/skynotify:news:send in
the role scope of core …` da gelir. Realm'de rol henüz yoksa (tam uzlaştırma koşmadıysa) `would create
client role skynotify:news:send of skynotify` görünür. Kişi, grup ya da bileşik rol uyarısı çıkarsa
uygulamadan önce Admin Console'dan kaldırılır.

**Forms'un iç okuma rolü (`skyforms:responses:read-service`).** Yayından
sonraki tam uzlaştırma rolü `forms` istemcisinde açıklamasıyla oluşturur (`client role
skyforms:responses:read-service of forms: created`), `default client scope roles of core: verified
(… aud forms in the token)` yazar ve `WARNING: skyforms:responses:read-service is not yet granted to
service account service-account-core by the operator step` ile uyarır. `forms` istemcisi olmayan
realm'de `WARNING: client forms does not exist in realm …; skipped its service roles` yazılır. Operatör
`service-roles` kuru koşusunda (önce sandbox, sonra production) bu rol için beklenen satırlar:
`would grant skyforms:responses:read-service to service account service-account-core` ve `would record
the grant of skyforms:responses:read-service (skylab.granted-service-accounts=<now>
service-account-core)`. `core`'da `fullScopeAllowed=false` ise `would map
forms/skyforms:responses:read-service in the role scope of core …` da gelir. Realm'de rol henüz yoksa
(tam uzlaştırma koşmadıysa) `would create client role skyforms:responses:read-service of forms` görünür.
Kişi, grup ya da bileşik rol uyarısı çıkarsa uygulamadan önce Admin Console'dan kaldırılır. Admin
panelinin rol kapsamı `forms`'un her rolünü aldığı için (§16) sonraki tam uzlaştırma rolü panelin
kapsamına da ekler; rolü kimse taşımadığı için panel token'ına girmez. Sıra: rol zararsızdır (Forms'un
iç uçları ve core'un okuyucusu açılmadan kimse kullanmaz); Keycloak yayını ve operatör adımı, core'un
Forms'tan okuyan sürümü açılmadan önce yapılır. Geri dönüş: Admin
Console'dan rol `service-account-core`'dan kaldırılır ve rolün `skylab.granted-service-accounts`
özniteliği silinir; kalıcı geri dönüş satırı listeden çıkaran sürümdür.

**`realm-management` rolleri.** Production'da `service-account-skynotify-backend` iki rolü 2026-09-23'ten
beri taşıdığı için operatör kuru koşusu bunlar için yalnız `service account
service-account-skynotify-backend: view-users unchanged (held)` (ve `view-clients`) ile ilk kez bir
`would record the grant of realm-management roles view-clients,view-users on client skynotify-backend
(skylab.granted-realm-management-roles=<now> view-clients,view-users)` satırı gösterir. Keycloak
realm-management rollerinin güncellenmesini reddettiği (403) için kayıt, öbür rollerdeki gibi rolün
değil `skynotify-backend` istemcisinin özniteliğidir; izin değiştirmez. `skynotify-backend`'de
`fullScopeAllowed=false` ise ve rol kapsamında eşli değilse `would map realm-management/view-users in
the role scope of skynotify-backend …` da gelir (Admin REST rolü token'ın kapsamından da ister). `would
grant view-users …` görünürse production'da rol yok demektir: uygulamadan önce durulur. Bu iki rol
için `NOTE: … also holds …` yazılmaz (etkin rollerde `query-users`, `query-groups`, `query-clients`
bileşen olarak gelir). Uzlaştırıcı kimliği servis hesabının rollerini okuyamadığı için kayıt
yazılana kadar `WARNING: view-users is not yet granted …` uyarır.

`service-account-core`'un `view-events`'i production'da yoktur: ilk operatör kuru koşusu `would grant
view-events to service account service-account-core` ve `would record the grant of realm-management
roles view-events on client core (…)` gösterir; uygulayan koşu ikisini yazar. Geri dönüş: Admin
Console'dan rol `service-account-core`'dan kaldırılır ve `core` istemcisinin
`skylab.granted-realm-management-roles` özniteliği silinir; core kartta girişleri "okunamıyor" diye
gösterir.

Harness (`tests/core-service-roles.sh`): ilk tam koşu iki rolü açıklamasıyla oluşturur, kimseye
vermez ve uyarır; `skynotify:tracking:withdraw` bir realm rolünün bileşeniyken operatörün kuru ve
uygulayan koşusu bunu uyarır ve silmez (bileşik okuması düşerse koşu yazmadan durur). Sonra
`skynotify-backend`'in gerçek client-credentials token'ında `aud ∋ core` ve
`communication-preferences:read`, `core`'unkinde `azp=core`, `aud ∋ skynotify` ve
`skynotify:tracking:withdraw` var, `core-erasure`'ınkinde ikisi de yok; her rolü yalnız kendi servis
hesabı taşır: başka kullanıcı, grup, bileşik rol (realm'in ve her istemcinin rolleri taranır) ve
varsayılan rol yok. `skyforms:responses:read-service`'i `forms`'u ilk gören tam uzlaştırma
oluşturur (ilk koşu `forms` yokken adımı atladığını yazar); operatör adımından sonra `core`'un gerçek
token'ında `azp=core`, `aud ∋ forms` ve `forms` rolü olarak yalnız o vardır, `core-erasure`'ın ve
`forms`'un kendi token'ında yoktur; rolü yalnız `service-account-core` taşır.

**SkyNotify'ın `members:read`'i (skynotify-backend #180).** Rol production'da vardır (§37); açıklaması
yalnız rol oluşturulurken yazıldığı için değişmez. Yayından sonraki tam uzlaştırma `WARNING: members:read
is not yet granted to service account service-account-skynotify-backend by the operator step` yazar.
Operatörün `service-roles` kuru koşusunda bu iş için yeni satırlar yalnız `would grant members:read to
service account service-account-skynotify-backend` ve `would record the grant of members:read (…
service-account-skymail-service,service-account-skynotify-backend)`'dır; `skynotify-backend`'de
`fullScopeAllowed=false` ise `would map core/members:read in the role scope of skynotify-backend …` de
gelir (rol kapsamını uzlaştırıcı kimliği de eşler). `aud ∋ core` zaten vardır (`audience:read`). Başka
`would grant` çıkarsa uygulamadan önce durulur. Geri dönüş: Admin Console'dan rol
`service-account-skynotify-backend`'den kaldırılır; SkyNotify'ın silme ucu kayıtsız kişide yine 503 döner.
Harness: `skynotify-backend`'in gerçek token'ında `aud ∋ core` ve `members:read` var, `forms`'unkinde ve
`core-erasure`'ınkinde yok; rolü yalnız iki servis hesabı taşır.

### 20.2 Rıza kaydının rolleri (`consent:record`, `consent:audience:read`) ve Place'in servis hesabı

core'un rıza kaydı (Davet onayı ve tanıtım izni; [ADR 0062](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0062-retention-periods-and-periodic-destruction.md), core `docs/contact-consents.md`) iki
`core` istemci rolü ister. İkisini de aynı adım oluşturur ve yalnız servis hesaplarına verir;
kişilere ve gruplara **verilmez**. core bu uçlarda kişi token'ını rol taşısa da reddeder
(`403 consent_role_missing`).

| Rol | Sahibi | core'da ne açar |
| --- | --- | --- |
| `consent:record` | yalnız `service-account-forms` ve `service-account-place-service` | `POST /v1/consents` (kaydet), `POST /v1/consents/withdrawals` (kutuyu kaldırdı), `POST /v1/consents/lookup` (durum). core ayrıca `azp`'nin `CONTACT_CONSENT_SERVICE_CLIENTS`'te bir kaynağa eşli olmasını ister (`forms:forms`; yoksa `403 consent_source_unknown`) |
| `consent:audience:read` | yalnız `service-account-skynotify-backend` | `GET /v1/consents/audience` (davet ve tanıtım kitlesi) ve `POST /v1/consents/renewal-requests` (yenileme sorusu gönderildi); SkyNotify'ın rıza davetleri |

**Place'in servis istemcisi `place-service`**. `place` Place'in BFF giriş
istemcisidir ve servis hesabı kapalı kalır (`config/create-place-client.sh` kapalı tutar); Place'in
rıza kaydı ve giriş postası ayrı bir istemciyle yapılır. Uzlaştırıcı kimliğinin tam uzlaştırması
(`reconcile_place_service_client`, servis rolleri adımından hemen önce) istemciyi yoksa oluşturur ve
her koşuda alanlarını geri koyar. Tam uzlaştırma yalnız production'da (`e-skylab`) koşar: sandbox
realm'inde uzlaştırıcı kimliği yoktur, operatörün `service-roles` adımı da istemciyi oluşturmaz.
Sandbox'ta `place-service` yoktur (Place'in sandbox'ı da yok); gerekirse elle kurulur:

| Alan | Değer |
| --- | --- |
| tür | gizli (`publicClient=false`, `clientAuthenticatorType=client-secret`) |
| akışlar | yalnız client credentials (`serviceAccountsEnabled=true`); `standardFlowEnabled`, `implicitFlowEnabled`, `directAccessGrantsEnabled` `false`; device grant, CIBA ve token exchange kapalı |
| adresler | redirect URI yok, web origin yok |
| kapsam | `fullScopeAllowed=false`: token yalnız rol kapsamına eşlenmiş rolü taşır; servis rolleri adımı `core/consent:record`, `skynotify/skynotify:access` ve `skynotify/skynotify:mails:send`'i eşler (uzlaştırıcı kimliği de yapar). `aud ∋ core` ve `aud ∋ skynotify` varsayılan `roles` kapsamından gelir |
| rol | `service-account-place-service`'e yalnız `core` `consent:record` ile `skynotify` `skynotify:access` ve `skynotify:mails:send` (operatörün `service-roles` adımı); başka istemci rolü yok |

İstemci `CORE_SERVICE_ONLY_CLIENTS`'tedir: servis rolleri adımı giriş bayraklarını da doğrular
(`client place-service: service account only, verified (…)`). Kişi `place-service` ile giriş yapamaz.

**Place'in giriş postası (`skynotify:access`, `skynotify:mails:send`).** Place giriş bağlantısını SkyNotify'dan
gönderebilsin diye (`POST /v1/mail_tasks/single`; yildizplace-backend `PLACE_MAIL_SENDER=skynotify`)
`place-service` SkyNotify'ın iki rolünü taşır: `/v1`'in kapısı ve tekil gönderim. `skynotify:mails:write`
verilmez: toplu gönderimi, zamanlamayı ve iptali de açar. Roller SkyNotify'ındır ve kişilerde de bulunur;
adım onları oluşturmaz, yalnız verir. Yeni audience mapper yoktur.
Rollerin verilmesi hiçbir postayı değiştirmez; Place'in ayarı değişince kullanılırlar.
Yayının tam uzlaştırması `client place-service: updated (description)`, `role scope of place-service: updated
(+skynotify/skynotify:access; fullScopeAllowed is false)`, aynısı `skynotify:mails:send` için, ve iki rol için
`WARNING: … is not yet granted to service account service-account-place-service by the operator step` yazar.
`consent:record`'u verilmiş bir realm'de operatörün `service-roles` kuru koşusunun bu iş için yeni satırları
yalnız şunlardır (`check: 4 change(s) pending`): `would grant skynotify:access to service account
service-account-place-service`, `would record the grant of skynotify:access (…
service-account-core,service-account-place-service,service-account-skymail-service)`, `would grant
skynotify:mails:send to service account service-account-place-service`, `would record the grant of
skynotify:mails:send (… service-account-core,service-account-place-service)`. Sandbox realm'inde istemci yoktur:
`WARNING: client place-service does not exist in realm e-skylab-sandbox; its skynotify service roles are not
granted to its service account` beklenir.
Geri dönüş: önce Place SMTP'ye döner (`PLACE_MAIL_SENDER` satırı silinir, yeniden yayınlanır), sonra iki rol Admin
Console'dan `service-account-place-service`'ten kaldırılır ve iki rolün `skylab.granted-service-accounts`
özniteliğinden yalnız `service-account-place-service` çıkarılır. Ad orada kalırsa uzlaştırma rolü verilmiş sayar;
öznitelik bütün silinirse kayıttaki öteki hesaplar için de "not yet granted" uyarısı çıkar. Kalıcısı
`place-service`'i iki satırdan çıkaran sürümdür.

**Sır.** İstemci sırrını Keycloak istemciyi oluştururken üretir; uzlaştırıcı onu okumaz, yazdırmaz,
repoya ya da log'a girmez (harness bunu sınar). Place'e taşımak ayrı bir operatör adımıdır, bu
sürüm yapmaz. Kalıp, `place` istemcisinin sırrını taşıyan
operatör sihirbazıdır; yalnız **production** (`e-skylab`;
Place'in sandbox'ı yok, sandbox realm'de `place-service` de yok):

1. Production sunucusunda Keycloak konteynerinde operatörün kcadm oturumu; sır
   `kcadm.sh get clients/<place-service uuid>/client-secret -r e-skylab` ile okunur ve **yalnız
   borudan** (`jq -j .value`) OpenBao'ya yazılır
   (`cas=0`: varsa üstüne yazılmaz). Değer ekrana, dosyaya ya da bir komut satırına (argv) girmez.
2. Doğrulama: OpenBao'daki değerin sha256'sı Keycloak'takiyle aynı; isteğe bağlı olarak sırrı
   borudan alan bir client-credentials isteği (`azp=place-service`, `resource_access.core.roles`
   = `["consent:record"]`, `resource_access.skynotify.roles` = `["skynotify:access","skynotify:mails:send"]`),
   token ekrana basılmadan.
3. Place'in Dokploy ortamına referans (değer değil), Place'in yayın bileti ekler:
   `KEYCLOAK_SERVICE_CLIENT_ID=place-service` ve
   `KEYCLOAK_SERVICE_CLIENT_SECRET` (OpenBao referansı)
   (adları Place'in bileti belirler).

Sır yenilemesi (Admin Console → Clients → `place-service` → Credentials → Regenerate) aynı yoldan
OpenBao'ya yeniden yazılır (`cas` ile), sonra Place yeniden başlatılır.

**core'da `place:place-service` yok.** Place'in rıza kutusu henüz yok; core'un
`CONTACT_CONSENT_SERVICE_CLIENTS`'ine `place:place-service` **eklenmez**: istemcinin rolü olsa da
core onun isteğini `403 consent_source_unknown` ile reddeder. Kutu yazıldığında core'da
`place:place-service` (varsayılan `place:place` değil) eklenir. Guessr'ın istemcisi yoktur; kutusu
yazıldığında aynı biçimde kurulur.

**Audience.** Yeni audience mapper yok: `forms`, `skynotify-backend` ve `place-service` core rolü
taşıdığı için token'larında `aud ∋ core` vardır (varsayılan `roles` kapsamının audience resolve'u; adım
kapsamı doğrular, yoksa ekler). İstemci `fullScopeAllowed=false` ise adım rolü rol kapsamına ekler.

**Sıra.** Roller zararsızdır: `CONTACT_CONSENT_KEY` ayarlı değilken uçlar 503 döner, rol yokken 403.
Keycloak yayını → yayının tam uzlaştırması (yalnız production) iki rolü ve `place-service`
istemcisini oluşturur (`client place-service: created`, `client place-service: updated (…)`, `role scope of place-service:
updated (+core/consent:record; fullScopeAllowed is false)`) ve `WARNING: consent:record is not yet
granted to service account service-account-forms by the operator step`, aynısı
`service-account-place-service` için, `WARNING: consent:audience:read is not yet granted to service
account service-account-skynotify-backend by the operator step` yazar → operatörün `service-roles`
kuru koşusu (önce sandbox, sonra production): beklenen satırlar `would grant consent:record to
service account service-account-forms`, `would grant consent:record to service account
service-account-place-service`, `would grant consent:audience:read to service account
service-account-skynotify-backend`, `would record the grant of consent:record
(skylab.granted-service-accounts=<now> service-account-forms,service-account-place-service)` ve
`would record the grant of consent:audience:read (…)`; production'da tam uzlaştırma koştuysa toplam
`check: 5 change(s) pending`. Sandbox'ta tam uzlaştırma ve `place-service` olmadığı için beklenen
satırlar farklıdır ve DUR sayılmaz: `WARNING: client place-service does not exist in realm
e-skylab-sandbox; its core service roles are not granted to its service account`, `forms`'a ve
`skynotify-backend`'e iki `would grant`, `consent:record` kaydı yalnız `service-account-forms`'u
adlandırır (`would record the grant of consent:record (skylab.granted-service-accounts=<now>
service-account-forms)`), roller henüz yoksa iki `would create client role … of core`, tam kapsam
kapalıysa `would map …`; rolleri sandbox'ta uygulayan operatör koşusu oluşturur. `forms` ya da
`skynotify-backend`'de `fullScopeAllowed=false` ise rol kapsamı eşlemesini uzlaştırıcı kimliği de
yazar: yayının tam uzlaştırması koştuysa eşleme orada `role scope of <istemci>: updated
(+core/<rol>; fullScopeAllowed is false)` olarak çıkar ve operatör kuru koşusunda görünmez. Production'da
tam uzlaştırma koşmadıysa `place-service` yoktur: kuru koşu iki `would create client role …`
satırı, `WARNING: client place-service does not exist in realm …` ve (tam kapsam kapalıysa) `would
map core/<rol> in the role scope of … (fullScopeAllowed is false)` gösterir; önce tam uzlaştırma
koşulur (production'da bu uyarı DUR'dur, sandbox'ta beklenen).
Başka bir `would grant` ya da bir kişi, grup, bileşik rol uyarısı çıkarsa uygulamadan önce durulur.
Uygulayan koşu, ardından kuru koşu `check: 0 change(s) pending`. Bütün bunlar rıza anahtarından
(`CONTACT_CONSENT_KEY` sihirbazı) önce yapılır.
Uyarı: Forms servis rolleri için yazılmış eski operatör sihirbazı dört rollük sabit
listeyle çalışır, `consent:record`'u tanımaz; yeniden kullanılmaz. Sandbox'ta elle koşulan
`config/sandbox-admin-local-client.sh`'nin bir sonraki koşusu `add the core roles
consent:audience:read, consent:record to the role scope of admin-local` der: beklenen, zararsız.

**Doğrulama.** Admin Console → Clients → `forms` (ve `skynotify-backend`, `place-service`) → Client
scopes → Evaluate → kullanıcı `service-account-forms` (`service-account-skynotify-backend`,
`service-account-place-service`): access token'da `aud` `core`'u, `resource_access.core.roles`
`consent:record`'u (`consent:audience:read`'i) içerir; `forms`'unki `consent:audience:read`'i,
`skynotify-backend`'inki `consent:record`'u içermez; `place-service`'inki yalnız `core`
`consent:record`'u ve `skynotify` `skynotify:access` ile `skynotify:mails:send`'i taşır, `aud`'unda `skynotify`
da vardır (başka `resource_access` ve realm rolü yok).

Geri dönüş: §20 ile aynı (rol servis hesabından kaldırılır, `skylab.granted-service-accounts`
özniteliği silinir; kalıcı geri dönüş satırı listeden çıkaran sürüm).

`place-service` için hemen geri dönüş iki adımdır (Place'in giriş postası SkyNotify'dan gidiyorsa önce Place
SMTP'ye döndürülür, yoksa posta ile giriş durur):
1. Admin Console → Clients → `place-service` → Enabled kapalı (`enabled=false`): istemci token alamaz.
   İstemci silinmez: uzlaştırıcı istemci silmez ve `reconcile_place_service_client` kodda kaldıkça
   sonraki tam uzlaştırma silinen istemciyi yeniden oluşturur.
2. Admin Console → Users → `service-account-place-service` → Role mapping → `core` `consent:record`
   kaldırılır. `consent:record`'un `skylab.granted-service-accounts` özniteliği `forms` ile ortaktır
   (`<zaman> service-account-forms,service-account-place-service`): tamamen silinmez, yalnız
   `,service-account-place-service` girdisi çıkarılır (silinirse tam uzlaştırma `forms` için de "not
   yet granted" uyarır).

Bu geri dönüş yalnız bir sonraki Keycloak yayınına kadar sürer. Her yayın wizard'ı iki adımı da
koşar: tam uzlaştırmanın istenen alanları `enabled=true` içerdiği için istemci yeniden açılır
(`client place-service: updated (enabled)`), operatörün `service-roles` adımı da `consent:record`'u
`service-account-place-service`'e yeniden verir (tanım satırı `consent:record|forms place-service|…`
kodda kaldıkça). Kalıcı geri dönüş `place-service`'i `consent:record` satırından (ve gerekirse
`reconcile_place_service_client`'i) koddan çıkaran sürümdür; istemci ondan sonra elle silinebilir.
Pratik risk düşüktür: core'un `CONTACT_CONSENT_SERVICE_CLIENTS`'inde `place:place-service` yoktur,
core bu istemcinin isteğini rol taşısa da `403 consent_source_unknown` ile reddeder.

Harness (`tests/core-service-roles.sh`): ilk tam koşu iki rolü açıklamasıyla ve `place-service`'i
(bayraklar, servis hesabı, rol kapsamında core'dan tam olarak `consent:record`, SkyNotify'dan o an var olan
`skynotify:access`, realm rolü yok; sırrı çıktıda yok) oluşturur, kimseye vermez ve uyarır; operatörün kuru koşusu verilecekleri yazar ve hiçbir şey yazmaz, uygulayan koşu
verir ve kaydeder, ikinci koşu 0 değişiklik. `forms`'un gerçek client-credentials token'ında
`consent:record` var, `consent:audience:read` yok; `skynotify-backend`'inkinde tersi, `aud ∋ core`;
`core-erasure`'ınkinde ikisi de yok; `place-service`'inkinde `azp` = `client_id` = `place-service`,
`aud ∋ core` ve `aud ∋ skynotify`, rol olarak yalnız `consent:record`, `skynotify:access` ve
`skynotify:mails:send`, servis hesabında başka istemci rolü yok. Her rolü yalnız
kendi servis hesapları taşır (`consent:record`: `forms` ve `place-service`): başka kullanıcı, grup,
bileşik rol ve varsayılan rol yok.

### 20.3 core'un haber yayıncısı: `core-news-publisher` ([ADR 0099](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md))

core haberin iş akışını tutar (taslak, onay, sürüm, denetim); onaylanan sürümü inscribed'ın `news`
koleksiyonuna **ayrı bir yayıncı istemcisinin** client-credentials token'ıyla yazar. inscribed'ın
`news` yazma kuralı (`access.create` ve `access.write`) `azp = core-news-publisher` ve `roles ∋
content:write` ister. İstemci core'un genel servis
hesabından (`core`) ayrıdır: sırrı sızarsa yalnız haber yazılır; core'un Keycloak ve SkyNotify
yetkileri ondan ayrı kalır.

inscribed 2.1.0'ın okuduğu (kaynak `v2.1.0` = `680f271`): `Auth:Audience` = `skycms` (production ve
sandbox kurulum sihirbazları), `Auth:RolesClaim` = `roles` (`CapabilityCatalog.RolesClaim`),
`ContentWrite` = `roles ∋ content:write`, `Auth:TenantClaim` = `azp`. `UpdatedBy` token'ın `sub`'ıdır
(servis hesabının kimliği; kişisel veri değil).

| Alan | Değer |
| --- | --- |
| tür | gizli (`publicClient=false`, `clientAuthenticatorType=client-secret`) |
| akışlar | yalnız client credentials (`serviceAccountsEnabled=true`); `standardFlowEnabled`, `implicitFlowEnabled`, `directAccessGrantsEnabled` `false`; device grant, CIBA ve token exchange kapalı; redirect URI ve web origin yok |
| kapsam | `fullScopeAllowed=false`: token yalnız istemcinin kendi rollerini taşır (kendi rolleri Keycloak'ın kapsam süzgecinden her zaman geçer; rol kapsamı eşlemesi gerekmez) |
| roller | istemcinin kendi rolleri `content:read`, `content:write` (`services` sınıfı: yalnız `service-account-core-news-publisher`; kişi, grup, bileşik rol ya da varsayılan rol taşırsa uyarı) |
| mapper | tek mapper `inscribed-roles` (`oidc-usermodel-client-role-mapper`, kendi rolleri, `claim.name=roles`, çok değerli, yalnız access token ve introspection; `config/news-publisher-roles-mappers.json`). Başka mapper silinir |
| varsayılan kapsamlar | tam olarak `basic` (`sub`) ve `skycms-audience` (`aud skycms`); Keycloak'ın her servis hesaplı istemciye eklediği `service_account` tolere edilir (`core-erasure`'da ise zorunludur). `roles` kapsamı yok: `resource_access` ve `realm_access` yok. İsteğe bağlı kapsam yok |

Beklenen token: `azp` = `client_id` = `core-news-publisher`, `aud` = `skycms` (yalnız), `roles` =
`["content:read","content:write"]`, `sub` dolu, `resource_access` ve `realm_access` yok.

**Kim yazar.** İstemciyi, rollerini, mapper'ını ve kapsamlarını uzlaştırıcı kimliği
(`manage-clients`) tam uzlaştırmada kurar (`reconcile_news_publisher_client`, `place-service`'ten sonra,
servis rolleri adımından önce) ve her koşuda geri koyar. `skycms-audience`'ı burada oluşturmaz (sahibi
site istemcilerinin adımıdır); yoksa `WARNING: client scope skycms-audience does not exist …` der.
İki rolü servis hesabına operatörün `service-roles` adımı verir (kullanıcı yetkisi gerekir) ve
`skylab.granted-service-accounts` ile kaydeder. Sandbox realm'inde uzlaştırıcı kimliği yoktur: orada
operatör ikisini birden `KEYCLOAK_RECONCILE_ONLY=news-publisher` adımıyla yapar (önce
`KEYCLOAK_RECONCILE_CHECK=true`).

**Beklenen yazımlar (yeni realm).**

- Tam uzlaştırmanın kuru koşusu (`KEYCLOAK_RECONCILE_CHECK=true`), yayıncı için 7 yazım:
  `would kcadm create clients (-s clientId=core-news-publisher …)`, istemci alanlarının `update`'i,
  iki rol (`client roles of core-news-publisher (2): created (content:read, content:write)`), mapper
  (`protocol mappers of client core-news-publisher: updated (+inscribed-roles)`), iki varsayılan
  kapsam (`client scopes of core-news-publisher: updated (+basic +skycms-audience)`); ardından
  `WARNING: client core-news-publisher does not exist in realm …; skipped its service roles`
  (istemci kuru koşuda yok). Haber rolleri için ayrıca 2 yazım (§19). Kuru koşu Keycloak'ın yeni
  istemciye kendiliğinden eklediği realm varsayılan kapsamlarını göremez: uygulayan koşu onları ayrıca
  söker (`client scopes of core-news-publisher: updated (-acr -email -profile -roles -web-origins …
  +skycms-audience -optional:address …)`); bu satır beklenendir, DUR değildir.
- Uygulayan tam uzlaştırma: `client core-news-publisher: created`, `client core-news-publisher:
  updated (…)`, yukarıdaki rol, mapper ve kapsam satırları; iki rol için `WARNING: content:read is
  not yet granted to service account service-account-core-news-publisher by the operator step`.
- Operatörün `service-roles` kuru koşusu: `would grant content:read to service account
  service-account-core-news-publisher`, `would record the grant of content:read
  (skylab.granted-service-accounts=<now> service-account-core-news-publisher)`, aynısı
  `content:write` için (4 değişiklik); uygulayan koşu bunları yazar, ikinci kuru koşu 0.
- `news-publisher` adımı (sandbox): kuru koşu `News publisher client is checked; nothing was written
  (7 write(s) withheld).`; uygulayan koşu istemciyi kurar ve `applied 4 grant change(s)`; ikinci koşu
  her satırı `unchanged`, `applied 0 grant change(s)`, admin olayı yok.
- İkinci tam uzlaştırma: yayıncı satırlarının hepsi `unchanged` (servis hesabı satırı `unchanged
  (granted by the operator step at …)`).

**Sır ([ADR 0049](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0049-secrets-live-in-openbao-and-services-hold-references.md)) ve rotasyon.** Sırrı Keycloak istemciyi oluştururken üretir; uzlaştırıcı onu okumaz,
yazdırmaz (harness sınar). core'a taşıma operatör adımıdır, `place-service` ve `core-erasure`
kalıbıyla: sır Keycloak'tan admin API ile
okunur ve **yalnız borudan** OpenBao'ya yazılır
(`cas=0`); core'un Dokploy ortamına değer değil referans girer:
`NEWS_PUBLISHER_CLIENT_ID=core-news-publisher` ve
`NEWS_PUBLISHER_CLIENT_SECRET` (OpenBao referansı)
(adları core'un haber yayıncısı değişikliği kesinleştirir). Gece rotasyonu ([ADR 0050](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0050-secrets-rotate-nightly-and-database-logins-alternate.md)) `keycloak` sınıfını ad
listesiyle tanır: `NEWS_PUBLISHER_CLIENT_SECRET` (eşi `NEWS_PUBLISHER_CLIENT_ID`) o listeye eklenmeden
otomatik dönmez; liste rotasyon betiğindedir (`ACCOUNT_ERASURE_CLIENT_SECRET`
satırı). Eklenince core'da üçüncü kalem olur, `core` ve `core-erasure` ile aynı birimde döner, core bir
kez deploy edilir.

**Doğrulama.** Admin Console → Clients → `core-news-publisher` → Client scopes → Evaluate → kullanıcı
`service-account-core-news-publisher`: access token yukarıdaki biçimdedir. Laboratuvarda atılabilir
inscribed 2.1.0'a bu token'la `PUT /cms/collections/news/{slug}` 201, aynı kurala karşı bir kişinin
token'ıyla 403.

**Geri dönüş.** Admin Console → Clients → `core-news-publisher` → Enabled kapalı: istemci token alamaz,
core inscribed'a yazamaz (giden kutusu bekler, yeniden dener). İstemci silinmez (`place-service` ile
aynı: kodda kaldıkça tam uzlaştırma yeniden kurar ve bir sonraki yayın `enabled=true`'yu geri koyar).
Kalıcı geri dönüş istemciyi ve satırlarını koddan çıkaran sürümdür.

Harness (`tests/core-service-roles.sh`): ilk tam koşu istemciyi (bayraklar, servis hesabı, iki rol
açıklamasıyla, tek `inscribed-roles` mapper'ı, `skycms-audience` henüz yokken yalnız `basic`, isteğe
bağlı kapsam yok, sır çıktıda yok) kurar ve uyarır; operatörün `service-roles` kuru koşusu verilecekleri
yazar, uygulayan koşu verir ve kaydeder, ikinci koşu 0. Gerçek client-credentials token'ı yukarıdaki
sözleşmededir; `core`'un ve `core-erasure`'ın token'ı `roles ∋ content:write` taşımaz. İstemci
silinip `news-publisher` adımı koşulunca kuru koşu 7 yazımı tutar ve hiçbir şey yazmaz, uygulayan
koşu kurar ve verir, ikinci koşu 0 değişiklik ve 0 admin olayı.

## 25. SkyNotify'ın Privileged rolü: `skynotify:system-mails:read` (skynotify-backend #61)

skynotify-backend #61 tekil sistem postalarının (doğrulama, bildirim gibi tek alıcılı postalar)
içeriğini ayrı bir role bağlar: `skynotify:system-mails:read`. Karar: rol YK, DK ve ADMIN'de
olsun. Bu yüzden rol §19'daki core kaynak rolleriyle aynı biçimde yönetilir:

- Her koşu `skynotify` istemcisinde rolü var eder (yoksa açıklamasıyla oluşturur; varsa dokunmaz).
  `skynotify` istemcisi yoksa uyarıyla atlanır.
- Rol Privileged gruplara (`/ADMIN`, `/YK`, `/DK`, `/UYELER/ADMIN`, `/UYELER/YK`, `/UYELER/DK`;
  hangileri varsa) **bir kez** verilir; rolün `skylab.seeded-group-mappings` özniteliği zamanı ve
  yolları kaydeder. İşaretli role eşleme eklenmez, sonradan SKY LAB admin panelinde ya da Keycloak Admin
  Console'da değişen eşlemeye dokunulmaz,
  hiçbir koşu eşleme ya da rol silmez. Privileged bir varsayılan grup varsa, varsayılan grupların ya
  da bir Privileged grubun okunması "yok" dışında bir nedenle başarısız olursa hiçbir şey yazılmaz
  (§19'un denetimleri; iki adım aynı `seed_privileged_client_roles` gövdesini kullanır, eksik
  Privileged grup ad başına uyarılır).
- Uzlaştırıcı kimliği yalnız rolü oluşturur ve `WARNING: skynotify roles not yet granted to the
  Privileged groups: skynotify:system-mails:read …` yazar. Tohumlamayı operatörün §19'daki
  `KEYCLOAK_RECONCILE_ONLY=core-roles` koşusu yapar (aynı komut; core rollerinden sonra SkyNotify
  rolünü de tohumlar): `skynotify role skynotify:system-mails:read: seeded once to <yollar> (granted to:
  …)`. Sonraki koşularda iki satır da `unchanged`'dir (`Privileged roles of skynotify (1): unchanged`,
  `group mappings of the skynotify Privileged roles: unchanged (…)`).
- `skynotify` SkyNotify'ın giriş istemcisidir; istemcinin kendi rolleri dar rol kapsamından (§21) her
  zaman geçer, yani Privileged bir kişinin SkyNotify token'ındaki `resource_access.skynotify.roles` rolü
  taşır. Ek kapsam eşlemesi gerekmez.

**SkyNotify'ın kod alanı rolleri (2026-10-23).** Aynı listede
(`SKYNOTIFY_PRIVILEGED_ROLE_DEFINITIONS`, `rol|Privileged adlar|açıklama`) SkyNotify'ın kendi rolleri de
var: `skynotify:templates:read`, `skynotify:lists:read`, `skynotify:mails:send` ve `skynotify:mails:write`
`ADMIN` ve `YK`'ya ([ADR 0067](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0067-news-and-announcements-are-mailed-through-skymail-and-core-picks-the-audience.md): YK doğrudan gönderir), `skynotify:access` ve `skynotify:mails:read`
`ADMIN`, `YK` ve `DK`'ya (DK 2026-11-22'den beri, aşağıda),
`skynotify:mails:approve` yalnız `YK`'ya (S2: Mail onayının onaycısı YK kökü; dönem devrinde
kendiliğinden değişir). Açıklama sütunu `-` olan rol SkyNotify'ındır: uzlaştırıcı onu **oluşturmaz**,
realm'de varsa bir kez tohumlar, yoksa `Privileged roles of skynotify (9): unchanged; not in the
realm, the application makes them, seeded once they exist: …` satırında adını yazar. DK yazma
rollerinin hiçbirini almaz ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md)). `skynotify:access` ve `skynotify:templates:read` uygulama rolüdür: köklerin
dışındaki atamaları panelindir (§33), uzlaştırıcı onlara dokunmaz.

**`skynotify:announcements:send` listeden çıktı.** Okuyan servis yok;
YK'nın doğrudan gönderimi `mails:write`/`mails:send` ile. Listeden çıkınca yeni bir realm onu almaz;
var olan rol ve ADMIN/YK eşlemeleri yerinde kalır (uzlaştırıcı bir şey silmez), §33'ün denetimi
onları "kodda yok" diye bildirir, sıfırlama penceresi (bir kerelik yetki sıfırlaması) kaldırır.

**`skynotify:mails:tracking:read` kaldırıldı.** skynotify-backend
#157 rolü kaldırdı; rol listeden çıktı, yeni realm'de oluşturulmaz ve tohumlanmaz. Reconciler hiçbir
rolü ve eşlemeyi silmez: rolün ve eşlemelerinin bulunduğu realm'de ikisi de elle ya da sıfırlama
penceresiyle kaldırılana kadar kalır. Aşağıdaki paragraf tarihçedir. Rol eskiden aynı listede üçüncü rol:
gönderimlerin kişi bazındaki açılma ve tıklama raporunu okur (skynotify-backend
`internal/handlers/tracking_read.go`, `TrackingReadRole`). Aydınlatma metni kişi bazındaki bilgiyi
YK'nın, DK'nın, sistem yöneticilerinin ve postayı gönderen yetkilinin göreceğini söylüyor; anahtar
kapalıyken (varsayılan) gönderen bunu görmediği için metin gerçekte olandan fazlasını söyler. Bu
yüzden rol `ADMIN`, `YK` ve `DK`'ya (`/ADMIN`, `/YK`, `/DK`, `/UYELER/ADMIN`, `/UYELER/YK`,
`/UYELER/DK`; hangileri varsa) bir kez verilir. Okuma rolüdür, DK salt okur kuralıyla uyumludur
(`config/dk-read-only.sh` onu okuma rolü sayar ve DK'da bırakır). Gönderen kendi gönderiminde yalnız
toplamları görür; SkyNotify'da `SKYNOTIFY_SENDER_SEES_RECIPIENTS=on` ona kendi gönderiminin kişilerini
geri açar (skynotify-backend #129; [ADR 0074](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0074-skymail-records-opens-and-clicks-per-person-and-members-object-in-account-center.md) 2026-11-08 eki). Kişi bazında açma-tıklama yalnız
bu rolle görülür; `skynotify:mails:read` (`/ROLLER/SKYNOTIFY-MAILS-READ`) gönderimleri ve kuyrukta
alıcıların adını, adresini ve teslim durumunu görür, açma-tıklama görmez. Rol kişiye doğrudan
verilmez, yalnız bu gruplara verilir. Bu yayında `core-roles` öncesindeki uyarı satırında beklenen
rol budur: `WARNING: skynotify roles not yet granted to the Privileged groups:
skynotify:mails:tracking:read`. Operatör çıktısı `skynotify role skynotify:mails:tracking:read: seeded
once to <yollar> (granted to: …)`. Rol yokken SkyNotify'ın kişi bazındaki rapor ucu kimseye açık
değildir; anahtar `on` ise yalnız gönderene açıktır (zararsız).

**`skynotify:audit:read`.** Aynı listede bir
okuma rolü: maskeli (hassas) bir postanın içeriğini kimin, ne zaman, hangi alıcının satırında açtığını
okur. SkyNotify her açılışı `sent_content_views`'a yazar; rol yalnız bu kaydı okuyan uca açar
(skynotify-backend `GET /v1/mail_tasks/{id}/content-views`, `AuditReadRole`). İçeriği açan roller
(`skynotify:system-mails:read`, toplu gönderimde `skynotify:mails:write`, gönderimin sahibi) bu rolü
kendiliğinden **almaz**: kaydın konusu onlardır. Rol yalnız `DK`'ya (`/DK`, `/UYELER/DK`; hangisi
varsa) bir kez verilir; ADMIN ve YK'ya verilmez. Sektör karşılığı: Microsoft Purview'da denetim kaydını
okumak içerik yetkisinden ayrı bir roldür (Audit Reader / View-Only Audit Logs), Google Workspace'te
denetim raporları ayrı bir yönetici yetkisidir (Reports), NIST SP 800-53 AU-9(4) denetim kaydına
erişimi ayrıcalıklı kullanıcıların küçük bir alt kümesine bırakır (görevler ayrılığı). Okuma rolüdür,
DK salt okur kuralıyla uyumludur (`config/dk-read-only.sh` onu okuma rolü sayar). Açıklaması var:
SkyNotify onu yalnız denetler, her koşu yoksa açıklamasıyla oluşturur. Uzlaştırıcı kimliğinin uyarı
satırı onu da sayar (`WARNING: skynotify roles not yet granted to the Privileged groups: …
skynotify:audit:read …`); operatör çıktısı `skynotify role skynotify:audit:read: seeded once to /UYELER/DK
(granted to: /UYELER/DK)`. Realm'de DK grubu yoksa rol tohumlanmaz ve uyarılır (`no Privileged group
(DK, at /<NAME> or under /UYELER) exists in realm …; nothing was granted, the skynotify Privileged roles
stay unseeded`). Tohumdan sonra eşleme paneldir: DK'nın
alt grubundaki eşleme `BILGI|S2-tohum`, ADMIN ya da YK'daki eşleme `SAPMA|S2-fazla` (§33). Rol yokken
ya da tohumlanmadan SkyNotify'ın ucu kimseye açık değildir (zararsız; kayıt yazılmaya devam eder).
DK'nın SkyNotify'a girmesi için `skynotify:access`, gönderim sayfasını açması için `skynotify:mails:read`
gerekir; ikisi de aşağıdaki tohum ekiyle DK'ya verilir.

**Bilinçli sapma: DK hem içeriği açar hem açılış kaydını okur.** DK
`skynotify:system-mails:read`'i (ADMIN, YK, DK) korur: "DK her şeyin sahibi, her şeyi görebilmeli"; DK
kulübün denetim organıdır, tam görünürlük ister. Bu rol maskeli içeriği açar, yani DK kendi açışlarının
kaydını da okur. NIST SP 800-53 AU-9(4)'ün görevler ayrılığından (denetlenen kendi kaydını okumaz) ve
Purview'daki ayrımdan bilinçli sapmadır; gerekçe kulüp yönetiminin kararıdır. Telafi: DK'nın açışları da
`sent_content_views`'a yazılır ve "Kim açtı"da görünür kalır; kayıt yalnız eklenir, hiçbir rol onu
gizlemez ya da silemez (yalnız `SENT_CONTENT_VIEWS_RETENTION_DAYS` sonunda süpürülür). ADMIN ve YK
içeriği açar, kaydı okumaz. DK'nın `system-mails:read`'i bugüne kadar `skynotify:access` ve
`skynotify:mails:read` olmadığı için fiilen çalışmıyordu; bu yayınla DK maskeli içerik dahil bütün
gönderimleri açabilir hale gelir.

**DK'nın SkyNotify okuması: `skynotify:access` ve `skynotify:mails:read`.** DK her şeyi
okur, hiçbir şeyi değiştirmez (Entra Global Reader; denetim kaydı için Audit Reader karşılığı
`skynotify:audit:read`). Bu yüzden iki rolün kümesi `ADMIN YK DK` oldu. İkisi de içerik açmaz:
skynotify-backend bir gönderimin içeriğini yalnız göndereninine, `skynotify:system-mails:read` sahibine ve
toplu gönderimde `skynotify:mails:write` sahibine açar (`mayRead`); `mails:read` gönderimleri, alıcıları
ve teslim durumunu gösterir. Onaya gönderme `skynotify:templates:read` ister; DK almaz. İki rol de yazma
rolü değildir (`config/dk-read-only.sh` okuma rolü sayar).

İki rol production'da ADMIN ve YK'ya çoktan tohumlandı (işaretli); tohum bir kez çalıştığı için yeni
küme kendiliğinden DK'ya gitmez. **Tohum eki** (`SKYNOTIFY_PRIVILEGED_SEED_ADDITIONS`, `rol|ad`) bunu bir
kez yapar: işaretli bir rolün işareti eklenen adın hiçbir yolunu (`/DK`, `/UYELER/DK`) anmıyorsa,
operatörün `core-roles` adımı rolü o adın gruplarına verir ve işareti eski değeri önde kalarak
`<eski işaret>; <zaman> /UYELER/DK` yapar. Çıktı: `skynotify role skynotify:access: seed addition, once to
/UYELER/DK (granted to: /UYELER/DK)`, aynısı `skynotify:mails:read` için. İşaret yolu andığında (ek
yapılmış ya da realm küme DK'yı içerirken tohumlanmış) bir şey yapılmaz; ekten sonra panelden kaldırılan
eşleme kaldırılmış kalır. İşaretsiz rol eskisi gibi bütün kümesiyle tohumlanır. Operatör oturumu yokken
uyarı satırı eki de sayar: `WARNING: skynotify roles not yet granted to the Privileged groups: …
skynotify:access(DK) skynotify:mails:read(DK) …`. Sapma bekçisi (§33) DK'daki iki eşlemeyi beklenen sayar;
eksiği tohumdan sonra `BILGI|S2-tohum`.

**`skynotify:suppressions:manage` ve `skynotify:unsubscribes:reactivate` ([ADR 0073](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0073-skymail-reads-bounces-from-its-own-sender-mailboxes-and-one-permanent-failure-suppresses.md), [ADR 0072](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0072-every-bulk-mail-honours-the-central-preference-and-skymail-keeps-a-per-stream-block-list.md) karar 7).**
Aynı listede iki yazma rolü. `suppressions:manage` SkyNotify'ın bastırma listesini (adresler) okur,
kalıcı ret (bounce) kaydını listeden kaldırır ve bounce oranını okur (skynotify-backend
`internal/handlers/suppressions.go`, `SuppressionsManageRole`).
`unsubscribes:reactivate` kimliği olmayan bir adresin kendi çıkışını yalnız kişi isteyince ya da bir
hata olunca, gerekçeyle geri alır ve geri almaları okur (`UnsubscribesReactivateRole`). İkisinin de açıklaması var: SkyNotify onları yalnız denetler, başka bir şey
oluşturmaz, bu yüzden her koşu yoksa açıklamasıyla oluşturur. `ADMIN` ve `YK`'ya (`/ADMIN`, `/YK`,
`/UYELER/ADMIN`, `/UYELER/YK`; hangileri varsa) bir kez verilir, DK'ya verilmez (yazma rolleri;
`config/dk-read-only.sh` onları yazma rolü sayar). Uzlaştırıcı kimliğinin uyarı satırı onları da
sayar: `WARNING: skynotify roles not yet granted to the Privileged groups: … skynotify:suppressions:manage
skynotify:unsubscribes:reactivate …`; operatör çıktısı `skynotify role skynotify:suppressions:manage: seeded
once to <yollar> (granted to: …)`. Rol yokken SkyNotify'ın bastırma listesi uçları kimseye açık
değildir (zararsız: liste uygulanmaya devam eder, yalnız görülemez ve kaldırılamaz). Grup seçimi
öneridir (Yönetim Kurulu ve ADMIN); başka bir küme istenirse eşlemeler tohumdan sonra SKY
LAB admin panelinden değişir.

**Kuru koşu.** `KEYCLOAK_RECONCILE_CHECK=true` ile `core-roles` adımı hiçbir şey
yazmaz: her yazma `[reconcile] would kcadm VERB YOL …` satırıdır, adımın kendi satırları gerçek
koşunun yazacağını söyler (`skynotify role …: seeded once to … (granted to: …)`), son satır `Core
resource roles are checked; nothing was written (N write(s) withheld).` Wizard kuru koşuyu planla
karşılaştırır, eşleşirse gerçek koşuyu yapar, sonra kuru koşu 0 olmalıdır (§33.4).

**Sıra.** Rol SkyNotify'da yalnız bir yetkiyi açar; rol yokken #61'in kapısı kapalı kalır (içerik
gizli). Bu yüzden Keycloak yayını ve operatör tohumlaması skynotify-backend #61'in yayınından önce
yapılırsa YK/DK/ADMIN #61 yayınlandığı an içeriği görür; sonra yapılırsa arada içerik kimseye
görünmez (zararsız, yalnız gecikme).

Geri dönüş: eşlemeler SKY LAB admin panelinin grup sayfasından (core'un `/v1/client-roles`'u
her istemcinin rollerini, `skynotify`'ınkileri de listeler) ya da Keycloak Admin Console'dan kaldırılır;
işaret kaldığı
için uzlaştırıcı onları geri koymaz.

Harness (`tests/skynotify-roles.sh`, `run-integration.sh` çağırır, `roles` grubu): ilk tam koşu iki okuma
rolünü açıklamasıyla oluşturur, SkyNotify'ın kendi rollerini oluşturmaz, kimseye vermez, işaretlemez ve
uyarır; operatörün `core-roles` koşusu rolleri `/ADMIN` ve `/UYELER/YK`'ya verir ve işaretler (fixture'da
olan `skynotify:access`, `skynotify:lists:read`, `skynotify:mails:send` da); YK üyesinin etkin `skynotify`
rolleri tam bunlar, gruba üye olmayan kişide rol yok. Sonradan oluşan `skynotify:mails:approve` yalnız
`/UYELER/YK`'ya gider, `/ADMIN` ve `/DK` almaz. Gruptan kaldırılan eşleme sonraki koşuda geri gelmez;
işareti silinen rol yalnız eksik gruba yeniden verilir. Değişiklik üretmeyen tam koşu rolleri,
işaretleri ve grupların `skynotify` eşlemelerini de karşılaştırır.

## 26. Rol grupları: `/ROLLER/<UYGULAMA>-<ROL>`

Microsoft Entra bir uygulama rolünü kişiye değil güvenlik grubuna verir. Karşılığı: kişi bir client
rolünü `/ROLLER` altındaki bir yaprağa üye olarak alır; yaprak tek bir istemcinin rollerini taşır. Yapraklar
`config/role-groups.json`'dadır (ad, istemci, roller, `display_name_tr`, `description_tr`):

| Yaprak | İstemci / rol |
| --- | --- |
| `FORMS-ACCESS`, `FORMS-ALL` | `forms` `skyforms:access`, `skyforms:*` |
| `PLACE-ADMIN`, `PLACE-MODERATOR` | `place` `place:admin`, `place:moderator` |
| `SKYNOTIFY-ACCESS`, `SKYNOTIFY-TEMPLATES-READ`, `SKYNOTIFY-TEMPLATE-WRITE`, `SKYNOTIFY-LISTS-READ`, `SKYNOTIFY-LISTS-WRITE`, `SKYNOTIFY-MAILS-READ`, `SKYNOTIFY-MAILS-WRITE`, `SKYNOTIFY-MAILS-APPROVE` | `skynotify` `skynotify:<rol>` (her rol için bir yaprak) |
| `CF-ZERO-TRUST-ACCESS` | `cloudflare-zero-trust` `cloudflare:zero-trust:access` |
| `CORE-UYELIK-KAYIT` | `core` `membership:record` (yetki paketi "Üyelik kaydı": üyelik ücretini alır ve panelde işler, iptal edemez; rol başka hiçbir gruba verilmez, §19) |
| `SKYCLOUD-ACCESS`, `SKYCLOUD-ADMIN` | `skycloud` `skycloud:access`, `admin` (SkyCloud/Nextcloud yöneticisi) |

SkyCloud kullanılıyor ve kalıyor (S8'in SkyCloud kısmını değiştirir): erişim ve
yönetici rolü yaprak olur, liderler `skycloud:access`'i Leader grubundan alır (§27). `SKYCLOUD-ADMIN`'in
rol adı (`admin`) F0 ölçümündeki `f3|kayip|skycloud|admin` satırından alındı; production kuru
koşusunda `the role skycloud/admin does not exist` uyarısı çıkarsa ad `role-groups.json`'da
düzeltilir. core #240 SkyCloud rollerini sınıflandırmaz: korunan (yönetici) sayılır, yaprağın
üyeliğini yalnız Privileged değiştirir. SkyAutomate ve SkyLapp için yaprak yoktur (kullanılmıyor).

**Ne yapılır** (`config/role-groups.sh`; operatör betiği, kuru koşu varsayılan, `--apply` yazar):

- `/ROLLER` (rolsüz) ve eksik yapraklar öznitelikleriyle açılır; öznitelik farklıysa yeniden yazılır.
- Her yaprağa yalnız kendi rolleri eşlenir. Yaprakta listede olmayan bir rol (başka istemcinin rolü,
  realm rolü), `/ROLLER`'in kendisinde rol, yaprağın altında alt grup ve dosyada olmayan bir `/ROLLER`
  grubu `WARNING`'dir; **hiçbir şey alınmaz ya da silinmez**.
- **Üye hiç eklenmez ve çıkarılmaz.** Üyelik yalnız SKY LAB yönetim panelinden yapılır (denetim kaydı
  ve posta panelden); kişiye doğrudan verilmiş rollerin yapraklara göçü rol-temizligi F2 wizard'ının
  işidir. Bu PR'dan sonra `/ROLLER` yapraklarının üyelikleri boştur.
- İstemcisi ya da rollerinden biri realm'de olmayan yaprak `WARNING` ile atlanır (açılmaz): aynı dosya
  sandbox'ta da koşar (sandbox'ta `place` ya da `cloudflare-zero-trust` yoksa o yapraklar atlanır).
- `/ROLLER` ya da altı varsayılan grupsa `PROBLEM`: hiçbir şey yazılmaz (her yeni kişi rolleri alırdı).

**Ad kuralı** (spec §7.3): yaprak adı ekip kodu kuralına uyar (`^[A-Z][A-Z0-9-]{1,23}$`), dosyada bir
kez geçer, tek istemci taşır (`ReconcileJson role-groups` dosyayı okurken reddeder, betik 2 ile
çıkar) ve realm'deki hiçbir en üst ekibin (`/UYELER/<alan>/<ekip>`) ya da onun hemen altındaki alt
ekibin (Leader grupları hariç) kodunu alt dize olarak içermez (içerirse o yaprak `PROBLEM` ile
atlanır). Yeni rol grubu: `role-groups.json`'a bir nesne eklenir, PR
açılır, yayından sonra betik önce kuru, sonra `--apply` koşulur. Kuru koşuda `PROBLEM … team code`
görülürse (ör. `AI` gibi kısa bir alt ekip kodu `SKYNOTIFY-*` yapraklarının adında geçer) `--apply`
koşulmadan önce ekip ya da yaprak adı ad kuralına göre değiştirilir; değiştirilmezse o yaprak atlanır,
öbürleri uygulanır ve betik 1 ile çıkar.

**Denetim (`--audit`, salt okur).** Her client ve realm rolünün doğrudan sahiplerini okur (rol başına
iki okuma; production'da dakikalar sürer) ve yalnız sayı ile grup yolu basar, **kişi adı basmaz**:
rol başına `audit: <istemci>/<rol>: N person(s) directly; groups: …`; `audit K1:` doğrudan client
rolü ve realm rolü taşıyan kişi sayısı (servis hesapları ve `default-roles-<realm>` hariç; hedef 0);
`audit K3:` `realm-management` rolü taşıyan kişi ve grup; `audit K4:` izinli yerler dışında rol
taşıyan gruplar ve rolleri. İzinli yerler core'un kuralıyla birebir aynıdır (core
`internal/authz/role_placement.go` `RolePlacement`, varsayılan kökler `DefaultPrivilegedRoots`): bir
Privileged kökün kendisi (`/ADMIN`, `/YK`, `/DK`, `/UYELER/ADMIN`, `/UYELER/YK`, `/UYELER/DK`; altındaki
görev grupları değil), en üst ekiplerin `LIDERLER`/`KOORDINATORLER` grupları ve altında grup olmayan
`/ROLLER/<AD>` yaprakları. En üst ekibin Leader grubunda yönetici rolü yalnız adı geçen istisnalarla
durur: `leader-app-roles.sh --print-expected`'in her en üst ekibe verdiği rol (`skycloud:access`), bir
sitenin `cms:access`'i yalnız o sitenin kendi ekiplerinde (`site-editor-grants.sh --print-expected`:
etkinlik sitelerinin lab ve organizasyon ekibi, ana sitenin Ek-2 listesi) ve kararı bekleyen
`frontend-arge`; başka bir sitenin `cms:access`'i K4'e yazılır. core'un varsayılanı altı köktür, production'da üçü vardır; core
`AUTHZ_PRIVILEGED_ROOTS` ile daraltılırsa bu liste de daraltılır. Kim hangi SkyNotify rolünü
elle taşıyor sorusunun sayı cevabı da buradadır; adları rol-temizligi F0
wizard'ı yalnız operatörün terminalinde gösterir.

Operatör adımı (Keycloak konteynerinde; önce sandbox, sonra production; önce kuru koşu). Uzlaştırıcı
adı da aynı betiği koşar: `KEYCLOAK_RECONCILE_ONLY=role-groups` (+ `KEYCLOAK_RECONCILE_KCADM_CONFIG`;
`KEYCLOAK_RECONCILE_CHECK=true` kuru koşu, yoksa `--apply`; operatör oturumu olmadan 2 ile reddedilir):

```bash
read -r -p 'master realm geçici yönetici: ' OPERATOR_USER
/opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
  --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/role-groups.sh --kcadm-config /tmp/kcadm-operator.config --audit
KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/role-groups.sh --kcadm-config /tmp/kcadm-operator.config --apply
KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/role-groups.sh --kcadm-config /tmp/kcadm-operator.config
rm -f /tmp/kcadm-operator.config
```

Son satır `check: 0 change(s) pending, …` olmalıdır. Geri dönüş: yapraklar boşken Admin Console'dan
silinebilir; üyesi olan yaprak silinmeden önce üyeler F2'nin durum dosyasındaki doğrudan rollere
döndürülür.

**Okuma hatası.** Bir grubun okunması Keycloak'ın "yok" cevabı dışında başarısız olursa (ağ, yetki,
sunucu hatası) betik `the group … could not be read in realm …; stopped` yazar ve 1 ile çıkar; hata
"grup yok" sayılmaz.

Harness `tests/role-groups.sh` (CI işi `role-groups`) tek başına çalışır: kuru koşu 34 değişiklik
planlar (kök + 16 yaprak + 16 eşleme + OpenBao yaprağı) ve yazmaz (admin olayı yok); `--apply` `/ROLLER`'i ve 17 yaprağı
kurar (öznitelikler, roller, üye yok); ikinci `--apply` hiçbir şey yazmaz; kayma onarılır, fazlası
raporlanır ve kalır; yaprağa eklenen kişinin token'ında rol vardır; varsayılan grup, en üst ekip ve
alt ekip adlı yaprak `PROBLEM`'dir; `/ROLLER` okuması düşerse 1 ile durur, yazmaz; sandbox'ta eksik
istemcinin yaprakları atlanır (9 rol yaprağı açılır, 7 atlanır); `--audit` kişi adı basmaz ve K4'te YK görev
grubunu ve alt gruplu yaprağı listeler; uzlaştırıcı adımı betiği koşar.

## 27. Leader gruplarının uygulama rolleri: Forms koltuğu ve SkyCloud

Java dönemindeki `<EKİP>_LEADER` realm rolünün canlı işi composite'iydi: Forms koltuğu ve SkyCloud.
Rol F3'te kalkmadan önce bunlar client rolü olarak doğrudan Leader gruplarına verilir:

| İstemci / rol | Neden |
| --- | --- |
| ~~`forms` `skyforms:access`~~ | **Bilet 03'ten (2026-10-23) beri yazılmaz**: Forms koltuğu uygulama rolüdür, köklerin ve `/ROLLER`'in dışındaki ataması panelindir (§33). Betiğin önceden yaptığı eşlemeler yerinde kalır; bütün en üst ekiplere tek seferlik başlangıç ataması (§33.3) verir |
| `skycloud` `skycloud:access` (isteğe bağlı) | SkyCloud kullanılıyor ve kalıyor; bugün `_LEADER` composite'iyle geliyor, liderler F3'te kaybetmesin diye. `skycloud` yoksa (sandbox) `WARNING` ile atlanır |

Composite'in öbür üç Forms rolü (`skyforms:form:manage`, `skyforms:response:manage`,
`skyforms:feedback:manage`) **verilmez**: Forms depolarında okuyan yok, F3 kilidi onları ölü sayar;
Forms tarafı okuduğunu teyit edene kadar yayılmazlar; teyit gelince `APP_ROLES`'a
eklenir.

**Yeni koltuk.** Bugün `<EKİP>_LEADER` realm rolünü taşımayan bir Leader grubunun üyeleri rolleri
**yeni** alır (ör. SKYDEVOPS, F5'te açılanlar). Kuru ve uygulayan koşu bunları ayrı satırda yazar:
`NEW SEAT: <yol> holds no <TEAM>_LEADER realm role: its N member(s) get the roles newly` ve sonda
`new seats: G Leader group(s) without a <TEAM>_LEADER realm role, M member(s) in all` (yalnız sayı,
kişi adı yok). Bu liste operatöre gösterilir.

`config/leader-app-roles.sh` (kuru koşu varsayılan, `--apply` yazar; `KEYCLOAK_RECONCILE_ONLY=leader-app-roles`
aynı betiği koşar):

- Ekipler canlı ağaçtan okunur, liste tutulmaz: `/UYELER/<alan>/<ekip>` (alan `ADMIN`, `YK`, `DK`
  değil) ve doğrudan alt grupları `LIDERLER`, `KOORDINATORLER`. Alt ekiplerin Leader grupları ([ADR 0065](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0065-team-leaders-manage-their-subtree-through-core.md)
  eki) ve YK görev grupları almaz. Leader grubu olmayan ekip `NOTE` ile yazılır (F5 açar, sonra adım
  yeniden koşulur).
- Yalnız eksik eşleme eklenir; ikinci koşu `applied 0 change(s)`.
- Beklenen yerler (en üst ekiplerin Leader grupları, `/ROLLER/<AD>`, Privileged kökler) dışında bu
  rolleri taşıyan grup `WARNING`; rolü doğrudan taşıyan kişiler yalnız sayıyla `WARNING` (rol uygulama
  rolü değil; F2 taşır); hiçbir şey alınmaz. Varsayılan grup bir Leader grubunun altındaysa o gruba
  verilmez (`PROBLEM`).
- `skycloud` yoksa ya da bir rol yoksa `WARNING` ile atlanır.
- `--print-expected` kod alanının beklediğini yazar (`top-team-leaders<TAB>skycloud<TAB>skycloud:access`;
  §33.1 okur), oturum açmaz.
- Bir grubun okunması "yok" dışında bir nedenle düşerse (ör. `/UYELER`) betik 1 ile durur ve yazmaz;
  hata "ekip yok" sayılmaz.

**Ne zaman koşulur.** Her yeni en üst ekip ya da Leader grubu açıldığında (site editörlüğüyle aynı yer,
§18), F5'ten sonra ve F3'ten (realm rollerinin kaldırılması) önce. Yeni ekibin uygulama atamalarını
(Forms, SkyNotify) YK panelden yapar (§33). En üst ekip Leader grubunu yalnız
Privileged değiştirir; devir kuralı değişmez.

```bash
KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/leader-app-roles.sh --kcadm-config /tmp/kcadm-operator.config
KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/leader-app-roles.sh --kcadm-config /tmp/kcadm-operator.config --apply
```

Harness: `tests/role-groups.sh` (aynı CI işi): yalnız en üst ekibin `LIDERLER` ve `KOORDINATORLER`'i
`skycloud:access`'i alır (2 değişiklik), Forms koltuğu planlanmaz; `_LEADER` taşımayan `LIDERLER`
`NEW SEAT` satırında 1 üyeyle görünür, `AIRLAB_LEADER` taşıyan `KOORDINATORLER` görünmez; Leader'ın
token'ında SkyCloud vardır, Forms rolü yoktur; alt ekip grubundaki rol `WARNING`'dir; `/UYELER`
okuması düşerse 1 ile durur, yazmaz; sandbox'ta `skycloud` atlanır (0 değişiklik, 1 uyarı).

## 28. DK salt okur: okuma rolleri ve yazma rollerinin bir kez kaldırılması

Karar ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md)): DK panelde her şeyi ve denetim kaydını **okur**, hiçbir şeyi
**değiştirmez**. Microsoft Entra karşılığı Global Reader ("Global Administrator'ın okuyabildiği her
şeyi okur, hiçbir şeyi değiştirmez") ile Reports Reader'ın (denetim ve giriş raporları) toplamıdır;
core'da `global:read` + `audit:read`. core bunu production'da uygular (core-backend #244, #245, #247):
okuyucu kökün (`AUTHZ_PRIVILEGED_READER_ROOTS`, varsayılan `/DK`, `/UYELER/DK`) üyesi token'ı ne
taşırsa taşısın hiçbir kipte yazamaz. Keycloak tarafı düzen içindir ve core'un `roles` kipine geçişinin
önkoşuludur: o kipte DK'nın okuması yalnız `global:read`'den gelir.

**Yerleşim: DK kökü, `/ROLLER` yaprağı değil.** `global:read`, `audit:read` ve `skyforms:read-all`
yönetici rolleridir (kulüp geneli kişisel veri okur, devredilmez). Rol
temizliğinin K4 kuralında yönetici rolleri Privileged köklerde, uygulama rolleri `/ROLLER`
yapraklarında durur (spec §4.1, §4.2). DK'nın okuyucu oluşu da kökten gelir: core `groups` kipinde
okuyucuyu yoldan tanır, `global:read` o kipte tek başına hiçbir şey açmaz. Rol bir yaprağa konsaydı
`roles` kipinde DK dışından birini okuyucu yapardı, `groups` kipinde yapmazdı: iki kip ayrışırdı.
Entra'dan sapma: Global Reader herkese ayrı ayrı atanabilir, bizde yalnız DK kökünün üyeliğiyle gelir
(core `docs/authz-roles.md` "Privileged readers", sapma 3).

**Okuma rolleri (her yayında uzlaştırıcı; gruplara bir kez operatör):**

| İstemci / rol | Kime | Nereden |
| --- | --- | --- |
| `core` `global:read` | DK | `core-roles` adımı, bir kez (§19; `CORE_ROLE_SEED_GROUPS`) |
| `core` `audit:read` | ADMIN, YK, DK | `core-roles` adımı, bir kez (önceki "DK görmez" kuralı, DK'nın her şeyi okuduğu kararla düştü) |
| `forms` `skyforms:read-all` | DK | `core-roles` adımı, bir kez (`FORMS_PRIVILEGED_ROLE_DEFINITIONS`); forms-backend henüz okumuyor, zararsız (şimdiden eşlenir) |
| `core` `url:access` (uygulama rolü: kendi kısa linkleri) | ADMIN, YK, DK | production'da zaten eşli ve işaretli; yeni realm'de `core-roles` adımı (DK'da kalır) |
| `skynotify` `skynotify:system-mails:read` | ADMIN, YK, DK | §25 (değişmedi) |
| etkinlik sitelerinin `content:read` | DK | `site-editor-grants.sh` (§18), `cms:access` yerine |

Yazma rolleri artık yalnız ADMIN ve YK'ya tohumlanır (`CORE_PRIVILEGED_NAMES=(ADMIN YK)`): bu yalnız
işaretsiz (yeni ya da yeni realm'deki) rolleri etkiler. `skynotify:announcements:send` (§25) ve
`client:admin` (§18) zaten DK'ya verilmiyordu; `site-editor-grants.sh` artık `cms:access`'i de DK'ya
vermez, DK'da bulursa `WARNING` yazar ve bu bölümün betiğini adlandırır.

`skyforms:read-all` sözleşmesi (Forms ekibiyle
anlaşma): rolü taşıyan her formu,
cevaplarını ve iş akışlarını görür, hiçbir yazma ucu bu rolle açılmaz. Admin panelinin rol kapsamı
`forms`'un her rolünü taşıdığı için (§16) rol panelin token'ına da girer. core #240'ın sınıf listesinde
yoktur, yani core onu yönetici rolü sayar (sınıflandırılmamış = korunan).

### Bir kez kaldırma: `config/dk-read-only.sh`

Uzlaştırıcı bir Privileged rolü **bir kez** tohumlar ve hiçbir eşlemeyi geri almaz (§19). DK, core
rollerinin ADMIN, YK ve DK'ya tohumlandığı günden kalan yazma rollerini bu yüzden taşımaya devam
eder; normal uzlaştırma onları kaldırmaz. Ayrı betik (kuru koşu varsayılan, `--apply` yazar) her DK
kökünün (`/DK`, `/UYELER/DK`; hangisi varsa) doğrudan eşlemelerini okur ve sınıflar:

- **Yazma (kalkar):** core'un sözleşme tablosundaki rolleri: `event:manage`, `season:manage`,
  `ticket:manage`, `ticket:validate`, `competitor:manage`, `competition:manage`, `media:manage`,
  `media:private:read`, `certificate:manage`, `users:manage`, `groups:manage`, `github:activity:read`,
  `news:approve`, `news:manage`, `subject-request:manage`, `workspace:manage`, `membership:record`, `membership:manage`, `url:moderator` (core
  `docs/authz-roles.md`; `global:read` ve `url:access` hariç). `media:private:read`
  ve `github:activity:read` yalnız okur, ama DK bu okumaları `groups` kipinde kökünden, `both`/`roles`
  kipinde `global:read`'den alır; ayrı rol gerekmez, okuma kaybı yoktur. Ayrıca her istemcide
  `cms:access`, `content:write`, `client:admin` (istemcide `content:read` varsa ve kök taşımıyorsa
  onların yerine `content:read` verilir; `frontend-main`/`frontend-arge`'da elle verilmiş olanlar da
  böylece okumaya döner), SkyNotify'ın gönderme/yazma rolleri ve Place'in rolleri.
- **Uygulama rolü (kalır):** kişinin kendisine bağlı core uygulama rolleri (core `role_classes.go`
  `AppRoles`): `url:access` (ve `url:create`/`get`/`update`/`delete`): DK üyesi kendi kısa linklerini
  oluşturur ve yönetir; bu yönetim değildir (Entra'da Global Reader kişinin kendi uygulama
  erişimini almaz). Forms'un koltuğu ve ekranları `skyforms:access`, `skyforms:form:manage`,
  `skyforms:response:manage`, `skyforms:feedback:manage` da kalır: formlara yalnız iş birlikçiler
  üzerinden erişilir, Forms ileride DK'nın `/admin` girişi için `skyforms:access`'i kullanabilir.
- **Forms yöneticisi (şimdilik kalır):** `skyforms:*` ve `skyforms:feedback:*` (core `AdminRoles` ile
  aynı). forms-backend `skyforms:read-all`'u okumadan kaldırılırsa DK Forms'u okuyamaz; Forms tarafının
  teyidi bekleniyor. `--forms` yalnız bu ikisini yazma sayar; kökte `forms/skyforms:read-all` yoksa `PROBLEM`.
- **Okuma (kalır):** `global:read`, `audit:read`, `users:read`, SkyNotify'ın okuma rolleri
  (`system-mails:read` dahil), her istemcinin `content:read`'i, `skyforms:read-all`.
- **Diğer:** başka her client rolü ve her realm rolü (ör. Java döneminin `DK`'sı, gruba eşliyse;
  rol-temizligi F3 kaldırır) `WARNING` olur ve kalır.

Bir yazma rolü köke bir kompozit rolden ya da üst gruptan (ör. `/UYELER`) hâlâ geliyorsa, ya da DK
kökünün bir alt grubu (her derinlikte) bir yazma rolünü doğrudan taşıyorsa `WARNING` yazılır: betik
yalnız köklerin doğrudan eşlemesini kaldırır. Alt gruptaki eşlemeyi SKY LAB yönetim paneli zaten
koymaz (core `PlacementPrivilegedSubgroup`); Admin Console'dan kaldırılır. Her kök için `…: write
roles held: none` ya da kalan yazma rollerinin listesi basılır; kabul ölçütündeki "`--check` çıktısı
DK'da yazma rolü kalmadığını gösterir" bu satırdır.

Kilitler (hiçbir şey yazılmaz, çıkış 1): core rolü kaybedecek kök `core/global:read` ve
`core/audit:read` taşımıyorsa (önce `core-roles` koşulur), `--forms`'ta `forms/skyforms:read-all`
taşımıyorsa, bir varsayılan grup bir DK kökünün kendisi ya da altıysa, bir okuma "grup yok" dışında
bir nedenle düşerse.

**Yedek ve geri alma.** `--apply` yedeğin yolunu ilk satırında yazar (`backup=…`; `--backup-file`,
verilmezse konteynerde `/tmp/dk-read-only-<realm>-<UTC zaman>.tsv`), hiçbir şeyi değiştirmeden önce
yedeği yazar (izin 0600; var olan dosyanın üstüne yazmaz) ve hemen `backup: … (N mapping(s) to take
away; …)` der: kaldırılacak her eşleme için `yol<TAB>istemci<TAB>rol` satırı; yerine verilen
`content:read` yorum satırıdır. Sonra `content:read`'i verir, sonra yazma rollerini kaldırır. Bir
yazma yarıda düşerse betik 1 ile durur ve yedeği adlandırır; `--restore` alınmış olanı geri verir
(olanı atlar), betik yeniden koşulunca işi bitirir. İkinci koşu hiçbir şey değiştirmez ve yedek
yazmaz. `--restore <yedek>` (kuru koşu varsayılan, `--apply` yazar) yedekteki eşlemeleri geri verir;
`content:read` kalır. Yedekte bir DK kökü dışında yol, `realm-management` ya da bu betiğin
kaldırmadığı bir rol varsa dosya geçersizdir (çıkış 2, giriş yapılmadan). Yedek kişisel veri
taşımaz (grup yolu ve rol adı). Keycloak tarafını geri almak core'da DK'ya yazma açmaz: core'da geri
dönüş `AUTHZ_PRIVILEGED_READER_ROOTS=none`'dır (core `docs/authz-roles.md`); ikisi birlikte yapılır.
Kaldırma Keycloak'a doğrudan yapılır: core'un denetim kaydına ve yetki postasına girmez, yalnız
Keycloak admin olaylarında (30 gün) görünür; kalıcı iz yedek dosyası ve operatör notudur.

### Operatör sırası (önce sandbox, sonra production)

Komutlar production sunucusunda koşar; sandbox realm'i
aynı Keycloak konteynerindedir.

1. Bu değişikliği taşıyan Keycloak sürümü yayımlanır (Touch ID kapısı). Tam uzlaştırma
   `global:read`, `audit:read` ve `skyforms:read-all`'u oluşturur, admin panelinin kapsamına koyar ve
   `WARNING: core roles not yet granted …: global:read audit:read` ile `WARNING: forms roles not yet
   granted …: skyforms:read-all` yazar; ayrıca `client roles of core (<n> resource roles)` ve
   `Privileged roles of forms (1): created (skyforms:read-all)`. Yayın wizard'ı bunları beklemelidir.
2. Operatör `core-roles` adımını koşar (§19'daki komut, önce `KEYCLOAK_REALM=e-skylab-sandbox`, sonra
   `e-skylab`); ardından `admin-panel-client` adımı. Beklenen: `core role global:read: seeded once to
   /UYELER/DK`, `core role audit:read: seeded once to /ADMIN,/UYELER/YK,/UYELER/DK`, `forms role
   skyforms:read-all: seeded once to /UYELER/DK`. Yazma rolleri işaretli olduğu için yeniden
   tohumlanmaz.
3. Site CMS kurulum sihirbazının `SHA_SITE_GRANTS`'ı bu değişikliğin
   `site-editor-grants.sh`'ına **birleştirmeyle aynı anda** güncellenir: wizard betiği `origin/main`'den
   okur ve özetini denetler. Etkinlik siteleri için betik yeniden koşulduğunda DK `content:read` alır
   (yalnız ekler; DK'nın `cms:access`'ini 4. adım kaldırır).
4. `dk-read-only.sh` kuru koşu → çıktı operatöre → **operatör onayı** → `--apply` → yedek konteynerden
   sunucuya alınır → kuru koşu `check: 0 change(s) pending` ve `write roles held: none` der. Konteynerde
   (`docker exec -it "$(docker ps -q -f name=<keycloak servisi> | head -n 1)" bash`):

   ```bash
   read -r -p 'master realm geçici yönetici: ' OPERATOR_USER
   /opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
     --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
   KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/dk-read-only.sh --kcadm-config /tmp/kcadm-operator.config
   KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/dk-read-only.sh --kcadm-config /tmp/kcadm-operator.config \
     --apply --backup-file /tmp/dk-read-only-e-skylab-sandbox.tsv
   KEYCLOAK_REALM=e-skylab-sandbox /opt/keycloak/config/dk-read-only.sh --kcadm-config /tmp/kcadm-operator.config
   rm -f /tmp/kcadm-operator.config
   ```

   Production'da aynı üç komut `KEYCLOAK_REALM=e-skylab` ve `--backup-file
   /tmp/dk-read-only-e-skylab.tsv` ile. Her `--apply`'dan sonra (sandbox, production, sonra `--forms`)
   yedek konteynerden çıkınca sunucuya **yeni, zaman damgalı bir ada** alınır; var olan dosyanın üstüne
   yazılmaz (konteyner yeniden başlarsa `/tmp` gider, ikinci bir kopyalama eski yedeği boşaltmasın).
   Sunucuda, `YEDEK` konteynerdeki dosyanın adı:

   ```bash
   YEDEK=dk-read-only-e-skylab.tsv
   kc=$(docker ps -q -f name=<keycloak servisi> | head -n 1)
   dest="$HOME/${YEDEK%.tsv}-$(date -u +%Y%m%dT%H%M%SZ).tsv"
   test ! -e "$dest" && docker cp "$kc:/tmp/$YEDEK" "$dest" && test -s "$dest" && ls -l "$dest"
   ```

   Sandbox için `YEDEK=dk-read-only-e-skylab-sandbox.tsv`, `--forms` için
   `YEDEK=dk-read-only-forms-e-skylab.tsv`. Son satır dosyayı göstermezse (kopyalanmadı ya da boş)
   konteynerdeki yedek silinmeden önce sebep bulunur.

   Production kuru koşusunda beklenen: `/UYELER/DK` için 13 core rolünün `would take … away` satırı,
   DK'nın elinde ne varsa site istemcilerinin `cms:access`'i ve yerine `content:read`, `read roles
   kept: core/audit:read, core/global:read, forms/skyforms:read-all, skynotify/skynotify:system-mails:read`,
   `app roles kept (…): core/url:access` (DK'da varsa Forms koltuğu da), `NOTE: … Forms roles kept …
   forms/skyforms:*` (DK'da varsa); realm rolü `DK` gruba eşliyse onun için `WARNING`. Başka bir
   `WARNING` (beklenmeyen rol, alt grup ya da üst gruptan gelen yazma) operatöre ayrıca gösterilir.
5. DK üyelerine bilgilendirme mesajı **gönderilmez** (karar: "mesajsız çıkar"). core
   tarafı zaten yayında olduğu için Keycloak adımı onlar için görünür bir değişiklik getirmez; token'ları
   yalnız küçülür, kendi kısa linkleri (`url:access`) kalır.
6. **Forms (sonra):** `skyforms:read-all`'u okuyan forms-backend yayınlanınca aynı sıra
   `--forms` ile: kuru koşu → onay → `--forms --apply --backup-file /tmp/dk-read-only-forms-e-skylab.tsv`
   → yedek dışarı → kuru koşu. Yalnız `skyforms:*` ve `skyforms:feedback:*` kalkar; koltuk ve ekran
   rolleri kalır. O zamana kadar DK `skyforms:*`'ı taşır (Forms'ta okur ve yazar; Forms core'un okuyucu
   kuralını bilmez).

Geri alma. Yedek gerekirse sunucudan konteynere geri konur (sunucuda; konteynerdeki dosya konteynerin
kullanıcısına ait olur, var olanın üstüne yazılmaz). `GERI` sunucudaki zaman damgalı dosyanın adı:

```bash
GERI=dk-read-only-e-skylab-20261015T090000Z.tsv
docker exec -i "$(docker ps -q -f name=<keycloak servisi> | head -n 1)" sh -c 'set -C; cat > /tmp/dk-read-only-restore.tsv' < "$HOME/$GERI"
```

Sonra konteynerde, kcadm girişinden sonra (önce kuru):

```bash
KEYCLOAK_REALM=e-skylab /opt/keycloak/config/dk-read-only.sh --kcadm-config /tmp/kcadm-operator.config --restore /tmp/dk-read-only-restore.tsv
KEYCLOAK_REALM=e-skylab /opt/keycloak/config/dk-read-only.sh --kcadm-config /tmp/kcadm-operator.config --restore /tmp/dk-read-only-restore.tsv --apply
```

Okuma rollerinin eşlemeleri admin panelinden ya da Admin Console'dan kaldırılabilir; işaretli
oldukları için uzlaştırıcı geri koymaz.

**Harness.** `tests/dk-read-only.sh` (CI işi `dk-read-only`, stok Keycloak, dev modu): production'ın
bu değişiklikten önceki biçimini kurar (core'un 14 rolü (13 yazma rolü ve `url:access`) ADMIN, YK ve DK'da işaretli, SkyNotify'ın iki
rolü ve DK'da elle `skynotify:mails:approve`, etkinlik sitesinde `cms:access`, DK'da `skyforms:*`, Forms
koltuğu ve realm rolü `DK`, DK'nın alt grubu); `core-roles`'dan önce betik `PROBLEM` verir ve yazmaz;
`core-roles` okuma rollerini bir kez doğru köklere tohumlar, yazma rollerine dokunmaz; kuru koşu 15
kaldırma (13 core rolü, `cms:access`, `skynotify:mails:approve`) + 1 `content:read` planlar, `url:access`
ve koltuğu planlamaz, yazmaz (admin olayı yok); `--apply` yedeği ilk satırda adlandırır ve 0600 yazar,
yalnız onları kaldırır, ADMIN ve YK değişmez; DK üyesinin token'ında core `[audit:read, global:read,
url:access]`, site `[content:read]`, SkyNotify `[system-mails:read]`, Forms `[skyforms:*, skyforms:access,
skyforms:read-all]`; DK'nın alt grubundaki kişi aynısını miras alır; YK üyesininki yalnız `audit:read`
kazanır; hem DK hem YK üyesi YK'nın yazma rollerini korur; sonraki kuru koşu `write roles held: none`
ve 0 değişiklik, ikinci `--apply` yazmaz; `--restore` kuru koşar, `--apply` ile 15 eşlemeyi geri verir,
ikinci kez yazmaz; `--forms` `skyforms:read-all` yokken `PROBLEM`, varken yalnız `skyforms:*`'ı kaldırır,
koltuk kalır; kompozit yazma rolü, `/UYELER`'den gelen yazma rolü, alt gruptaki yazma rolü ve realm rolü
`WARNING`; `/DK` kökü `/UYELER/DK`'nın yanında işlenir; DK altında varsayılan grup ve düşen okumalar
(enjekte) 1 ile durur, yazmaz; düşen yazma (enjekte) 1 ile durur ve yedeği adlandırır, `--restore`
alınmışı geri verir, sonraki koşu (varsayılan yedek adıyla) işi bitirir; sandbox'ta DK yoksa iş yok;
yabancı yedek satırları (`url:access`, `skyforms:access` dahil) ve seçenek çakışmaları girişten önce 2
ile reddedilir. Entegrasyon harness'ında (`tests/core-roles.sh`) `core-roles` adımı yazma rollerini
yalnız `/ADMIN` ve `/UYELER/YK`'ya, `audit:read`'i üçüne, `global:read`'i ve `skyforms:read-all`'u
yalnız aşama için açılan `/UYELER/DK`'ya verir; DK üyesinin panel token'ında core rolü olarak yalnız
ikisi vardır. `tests/site-clients.sh`: DK `content:read` alır, `cms:access` almaz; DK üyesinin site
token'ında yalnız `content:read` vardır ve editör kapısı kapalıdır.

## 29. "E-postayla devam et": e-postaya gelen kodla giriş ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md))

[ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md) karar 2: herkes e-postasına gelen 6 haneli kodla girebilir; TOTP'si
olana koddan sonra TOTP yine sorulur. Kayıt (§30) bu adımın "hesap yok" dalıdır, realm başına
ayarla açılır ve varsayılan kapalıdır (§30): kapalıyken kod yalnız var olan hesaba gider.

### Nasıl çalışır

SPI 1.21.0'daki `sky-email-code` (`com.skylab.account.EmailCodeAuthenticator`), realm'in tarayıcı
akışında kendi ALTERNATIVE alt akışının ilk adımıdır:

```
browser plus passkey forms (ALTERNATIVE)
├─ password flow (ALTERNATIVE)            bugünkü: SKY LAB parola formu, koşullu OTP, passkey önerisi
├─ passwordless WebAuthn (ALTERNATIVE)    bugünkü
└─ sky email code (ALTERNATIVE)           yeni
   ├─ sky-email-code                      REQUIRED
   ├─ sky email code conditional otp      CONDITIONAL (conditional-user-configured + auth-otp-form)
   └─ passkey-offer-authenticator         REQUIRED
```

- Tema ilk ekrandaki "E-postayla devam et" ile Keycloak'ın yürütme seçimini kullanır
  (`authenticationExecution`, seçenek `auth.authenticationSelections`'ta `sky-email-code-display-name`);
  "Parolanla gir" aynı yolla parola formuna döner. Alt akış yoksa tema bugünkü parola görünümünü açar.
- Adres sayfası: e-posta ya da kullanıcı adı, [Kod gönder] ve Keycloak'ın passkey koşullu arayüzü
  (`WebAuthnConditionalUIAuthenticator`, parola formundakinin aynısı). Kod sayfası: kod, [Kodu yeniden
  gönder] (60 sn sonra), [Başka bir adres yaz].
- Kod nereye: kişinin birincil e-postası; birincili yoksa ve YTÜ bağlantısı varsa okul adresi;
  kapalı hesap ve servis hesabı için hiçbir yere. Kim olduğu parola formunun kuralıyla
  (`LoginIdentifiers`) bulunur: kullanıcı adı, birincil, YTÜ bağlı hesabın okul adresi, kanıtlı kişisel
  adres. Kod, yazılan adrese değil, hep o kişinin kod adresine gider.
- Ekran her girdide aynıdır (spec §7.4): hesaba çıkmayan, iki kişiye çıkan ya da kapalı hesaba çıkan
  girdi aynı kod sayfasını ve hiç postalanmayan bir kodu alır (deneme hakları da aynı işler). Posta
  istekten sonra arka planda, kendi Keycloak oturumunda gider (`BackgroundLoginCodeMail`, yürütücü
  `sky-email-code`); yanıt süresi posta yüzünden değişmez. Sayfa hiçbir zaman "hesap yok" demez
  (#103 incelemesi): kimseye postalanmamış bir kodun tutturulması (pratikte olmaz) süresi dolmuş kodun
  sayfasını alır (`code_expired`); yalnız yöneticinin okuduğu olay `no_account` der. Kayıt açıksa
  (§30) hesabı olmayan e-posta adresine kayıt kodu gider ve doğru kayıt kodu kayıt formunu açar.
- Doğru kodda: kilit (kaba kuvvet) ve kapalı hesap denetlenir, kodun gittiği adres hâlâ kişinin kod
  adresi mi bakılır (10 dakikada birincil değiştiyse kod çalışmaz), birincil doğrulanmamışsa
  doğrulanır (Keycloak'ın sıfırlama bağlantısı gibi; `VERIFY_EMAIL` eylemi kalkar), sonra koşullu OTP
  ve passkey önerisi gelir. Giriş olayının `username` ayrıntısı ve oturumun giriş adı, parola
  formundaki gibi yazılan tanımlayıcıdır.
- Çalışma anı koruması (güvenlik incelemesi, `OtpAfterCode`): kişinin OTP'si varsa kod, ancak akış
  koddan sonra OTP'yi hâlâ soruyorsa kabul edilir. Aranan biçim: kodun alt akışında, koddan sonra
  CONDITIONAL bir alt akış; tek etkin koşulu REQUIRED `conditional-user-configured`, tek REQUIRED ya da
  CONDITIONAL adımı REQUIRED `auth-otp-form` (sıfırlama akışındaki `otp-guard` kuralı). Admin
  Console'da OTP alt akışı kapatılır, koşul ya da form değiştirilir ya da yanına başka bir koşul veya
  REQUIRED adım eklenirse, bir sonraki yayını beklemeden OTP'li kişi doğru kodla da giremez: sayfa
  `unavailable` ("E-postayla giriş şu an kullanılamıyor. Parolanla ya da erişim anahtarınla gir.") der, olay
  `otp_unguarded`, sunucu günlüğünde `sky_email_code_otp_unguarded realm=…` ERROR satırı (kişi, adres,
  IP yok). OTP'si olmayan kişi etkilenmez. Düzeltme: `KEYCLOAK_EMAIL_CODE_LOGIN=on` (ya da `off`).

### Kod, sınırlar ve olaylar

- Kod: CONTEXT "Login code" (`LoginCodes`, Hesap Merkezi'nin koduyla ortak `SingleUseCodes`): 6 hane
  (önceki 8 hane kararının yerine; kutu
  `inputmode=numeric`, `autocomplete=one-time-code`, boşluklu yazım kabul, en çok 20 karakter),
  10 dakika, 5 yanlışta ölür, tek kullanım, yalnız isteyen giriş oturumunda (tarayıcı ve sekme)
  çalışır, depoda yalnız tuzlu SHA-256 özeti. Kayıt, oturumun kimlik doğrulama notundaki rastgele bir
  tutamağa bağlıdır; yeni kod eskisini geçersiz kılar.
- **SPI 1.22.1 geçişi:** yayın öncesinde gönderilmiş 8 haneli kod yeni sürümde kabul edilmez. Kişi
  "Kodu yeniden gönder" ile bir kez yeni 6 haneli kod ister (mevcut 60 saniye bekleme ve bütçeler
  korunur); eski kod bir deneme tüketmez. Kod sayfası hesaplı/hesapsız adres için aynı biçimde
  6 hane ister. Ortak imaj tek sürüme geçmelidir; eski/yeni replika karışımıyla rollout yapılmaz.
  En uzun açık kod 10 dakikada sona erer; kalıcı veri göçü veya realm bayrağı değişikliği yoktur.
- Yanlış kod Keycloak'ın kaba kuvvet sayacına kişinin hatası olarak yazılır (kategorisiz
  `failedLogin`; parola gibi sayılır). Realm ayarıyla (§ kaba kuvvet: 10 hata, 1 sn içinde iki hata
  60 sn kilit) kilitli kişi doğru kodla da giremez (`account_locked`). Kod girişi başarılı girişte
  sayacı sıfırlamaz: Keycloak sıfırlamayı yalnız parola, OTP ve kurtarma kodu için yapar; sayaç
  `maxDeltaTimeSeconds` (12 saat) sonra kendiliğinden düşer.
- Hesap başına yanlış kod tavanı (güvenlik incelemesi): bir hesap UTC gününde
  yaklaşık 10 yanlış kod alır (`SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT`, 1-1000). Tavana ulaşınca o hesaba
  gün bitene kadar kod postalanmaz; kod isteyen aynı kod sayfasını ve postalanmayan bir kodu alır
  (sahte kod yolu; olay `wrong_code_ceiling`, hata `sky_email_code_rate_limited`). O hesaba önceden
  gönderilmiş, hâlâ geçerli kodlar artık denetlenmez: deneme yazılanla karşılaştırılmadan yanlış sayılır
  (sayfa yine `wrong_code`; olay `wrong_code_ceiling`), böylece günde ancak yaklaşık 10 tahmin olur (aynı anda tahmin eden birkaç oturum, sayaç dolmadan birkaç deneme daha yapabilir). Tavana
  ulaşan her hesap `sky_email_code_wrong_ceiling accounts=N ceiling=10 realm=…` WARN satırı yazar (kişi
  yok); günün ilk hesabı alarm grubuna (`/ADMIN`) bir posta atar (SkyNotify `keycloak.login-code-alarm`,
  `subjectKey=skyLoginCodeAlarmCeilingSubject`; kişi adı, adres, IP yok). Parola, passkey ve YTÜ girişi
  etkilenmez; bedeli: saldırgan 10 yanlış kodla bir hesabın o günkü kodla girişini kapatabilir (bunun
  için kurbana en az iki kod postası gider, kod başına beş deneme; saldırı görünürdür).
  - Hesap: kod başına 5 deneme, hesap başına günde yaklaşık 10 yanlış; 6 hanede bir tahminin tutma olasılığı
    10⁻⁶. Hesap başına yılda yaklaşık 10 × 365 = 3.650 tahmin; bir yılda en az bir isabet olasılığı
    1 − (1 − 10⁻⁶)³⁶⁵⁰ ≈ **%0,364**. Kullanılabilirlik için altı hane seçildi;
    günlük tavan ve diğer korumalar korunur (önceki 8 haneli düzende yaklaşık %0,004).
  - Sayaç diğer bütçelerle aynı yerde: `RateLimiter`, Keycloak'ın single-use deposu (Infinispan). Tek
    kopyada sayaç tutarlıdır, Keycloak yeniden başlayınca (diğer bütçeler gibi) sıfırlanır; küme
    önbelleğinde deploy sırasında yeni düğüme geçer ([cluster-and-health.md](cluster-and-health.md)).
  - NIST SP 800-63B: hesapta ardışık başarısız denemeyi en çok 100 ile sınırla. Uyan: günde yaklaşık 10
    yanlış, Keycloak'ın kaba kuvvet kilidi ek olarak. Sapan: sayaç ardışık değil günlüktür ve
    başarılı girişte sıfırlanmaz; kesintisiz bir saldırı 100 ardışık başarısızlığa 10 günde ulaşır
    (yeniden başlatma da günün sayacını sıfırlar). Günlük alarm yöneticiyi ilk gün uyarır. Tam uyum için
    kullanıcı özniteliğinde ardışık sayaç (≤100, başarılı girişte sıfır) ayrı iş olarak açık.
- Gönderim sınırları (`RateLimiter`, single-use deposu; anahtarlar §23'teki gibi realm'e özel HMAC,
  IP yalnız /24 ya da /64 sınıfı olarak):

  | Sınır | Değer | Aşılınca |
  | --- | --- | --- |
  | Giriş oturumu | saatte 5 | sayfa `rate_limited` der |
  | IP sınıfı | saatte 100 | sayfa `rate_limited` der |
  | Adres | 15 dakikada 3, günde 10 | posta gitmez, ekran aynı, oturumun eski kodu yerini postalanmayan yeni koda bırakır, olay yazılır |
  | Realm geneli | günde 500 (`SKY_EMAIL_CODE_DAILY_LIMIT`, UTC günü) | giriş kodu durmaz; yarısında ve dolduğunda operatör alarmı |

  Spec §7.2'nin önerisinden bir sapma: IP sınıfı saatte 20 değil 100'dür (§23'ün öneri bütçesiyle aynı
  gerekçe: kulüp tanıtım gününde tek kampüs ağı). Adres bütçesi hesabı olmayan girdi için de yazılan
  adres üzerinden harcanır (ekran ve iş aynı kalsın diye). Bütçe dolunca gönderilmiş kodun çalışmaya
  devam etmesi kolaylığı bilerek bırakıldı (güvenlik incelemesi): eski kod kalsaydı, bir yanlış
  denemeden sonra gösterilen kalan hak (3 ya da 4), iki tanımlayıcının (ör. kullanıcı adı ve okul
  adresi) aynı hesabın kod adresine çıkıp çıkmadığını söylerdi.
- Alarm: genel bütçenin ortadaki ve son dilimini alan istek, günde birer kez,
  `sky_email_code_budget level=half|full daily_limit=… realm=…` WARN satırı yazar ve alarm grubunun
  (`SKY_EMAIL_CODE_ALARM_GROUP`, varsayılan `/ADMIN`)
  etkin ve e-posta adresi olan her üyesine, en çok 50 kişiye, birer posta atar (SkyNotify
  `keycloak.login-code-alarm`; SkyNotify yoksa realm SMTP'si düz metinle). Gönderim `keycloak-mailer`'ın
  mevcut `skynotify:mails:send` yetkisiyle kişi başına tek postadır: SkyNotify'ın kendi grup gönderimi
  (`POST /v1/mail_tasks`) `skynotify:mails:write` ister, servis hesabına bu yetki verilmedi. Grup realm'de
  yoksa ya da üyesi yoksa yalnız log (`sky_email_code_alarm_unsent reason=no_recipient`). Postada kod
  isteyen kişi, adres ya da IP yoktur.
- Olaylar: başarılı giriş Keycloak'ın `LOGIN` olayı, ayrıntısı `sky_method=email_code` (alt akışın
  bittiği istekte, `onParentFlowSuccess`; TOTP ve passkey önerisi sayfası gelse de). Girişten sonra
  sayfa gösteren bir gerekli eylem çıkarsa `LOGIN` sonraki istekte yazılır ve ayrıntıyı taşımaz (kod
  girişinde nadir: doğrulanmamış birincil zaten doğrulanır). Her ret ayrı bir `LOGIN_ERROR`:
  `sky_method=email_code`, `sky_email_code` = `wrong_code`, `code_expired`, `rate_limited`,
  `rate_limited_address`, `wrong_code_ceiling`, `no_account`, `account_disabled`, `account_locked`, `otp_unguarded`; hata
  `invalid_code`, `expired_code`, `sky_email_code_rate_limited`, `user_not_found`, `user_disabled`,
  `user_temporarily_disabled`, `invalid_config`. Bu olaylarda IP (`ipAddress`) ve yazılan tanımlayıcı (`username`) yoktur
  (spec §7.5): jboss-logging dinleyicisi olayları sunucu günlüğüne de yazar. Kodun gönderilmesi
  Keycloak olayı değildir; gönderim kaydı SkyNotify'dadır (`keycloak.login-code`). Ölçüm (spec §11):
  `LOGIN` ve `details.sky_method == "email_code"`; reddedilenler `LOGIN_ERROR` ve
  `details.sky_email_code`.

```bash
kcadm.sh get events -r e-skylab -q type=LOGIN -q max=10000 \
  | jq '[.[] | .details.sky_method // "password_or_other"] | group_by(.) | map({(.[0]): length}) | add'
```

- Ortam (Keycloak, Dokploy'da; üçü de isteğe bağlı): `SKY_EMAIL_CODE_ALARM_GROUP` (grup yolu;
  yoksa `/ADMIN`, `off` yalnız log), `SKY_EMAIL_CODE_DAILY_LIMIT` (1-100000; yoksa 500),
  `SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT` (1-1000; yoksa 10). Bozuk değer bir kez
  `sky_email_code_config reason=…` uyarısıyla varsayılana düşer, Keycloak yine açılır. Yalnız açılışta
  okunur.

### Uzlaştırıcı

`reconcile_email_code_login`, parola formu adımından hemen sonra koşar; operatör oturumuyla tek başına
`KEYCLOAK_RECONCILE_ONLY=email-code-login`. Realm'in bağlı tarayıcı akışını izler (Keycloak'ın yerleşik
akışına bağlı realm'de `on` reddedilir). Bayrak `KEYCLOAK_EMAIL_CODE_LOGIN`: `keep` (varsayılan) yalnız
bildirir; `on` eksiği ekler (önce alt akış DISABLED, sonra parçaları, sonra gereklilikleri, en son alt
akış ALTERNATIVE: alt akış adımsız hiç çalışmaz), kesilmiş bir koşuyu sonraki koşu tamamlar; `off` alt
akışı DISABLED yapar. Parola alt akışına ve WebAuthn'a dokunulmaz. `ReconcileJson email-code-flow`
planlar ve şu durumlarda hiçbir şey yazmadan durdurur: akışta tam olarak bir REQUIRED parola formu yok,
form bir alt akışta değil ya da o alt akış ALTERNATIVE değil, yanında REQUIRED ya da CONDITIONAL bir
yürütme var (ALTERNATIVE yanında hiç çalışmazdı), `sky email code` ya da bir parçası iki kez var,
`sky-email-code` alt akışın dışında, alt akışta elle eklenmiş başka bir yürütme var, parçalar sırasız.
Satırlar:

- `[reconcile] e-mail code sign-in of flow 'browser plus passkey': unchanged (no subflow; KEYCLOAK_EMAIL_CODE_LOGIN=on adds it)`
- `[reconcile] e-mail code sign-in of flow 'browser plus passkey': updated (added subflow 'sky email code' to 'browser plus passkey forms' at priority N; added sky-email-code; …; subflow 'sky email code' DISABLED -> ALTERNATIVE)` (ilk `on`)
- `[reconcile] e-mail code sign-in of flow 'browser plus passkey': unchanged (subflow 'sky email code' ALTERNATIVE)` (ikinci `on`)
- `[reconcile] e-mail code sign-in of flow 'browser plus passkey': updated (subflow 'sky email code' ALTERNATIVE -> DISABLED)` (`off`)
- `[reconcile] e-mail code sign-in of flow 'browser plus passkey': unchanged (subflow 'sky email code' ALTERNATIVE; KEYCLOAK_EMAIL_CODE_LOGIN=on or off changes it)` (`keep`)
- `[reconcile] WARNING: e-mail code sign-in of flow 'browser plus passkey' could not be planned (…); KEYCLOAK_EMAIL_CODE_LOGIN=on or off would stop here` (`keep`, planlanamayan akış: diğer adımlar koşar; `on` ve `off` aynı durumda hiçbir şey yazmadan çıkış 1 ile durur). Akışta `sky-email-code` varsa koddan sonra OTP'ye kefil olunamaz: koşu aşağıdaki gibi 3 ile biter.

OTP kayması (güvenlik incelemesi; §17.1'deki sıfırlama korumasının eşi): `keep`'te alt akış DISABLED
değilken parçaları yerinde değilse (Admin Console'da `sky email code conditional otp` kapatılmış, koşul
ya da form DISABLED yapılmış, bir parça silinmiş) ya da akış `sky-email-code`'u taşıyıp planlanamıyorsa
uyarı yazılır; diğer adımlar koşar, koşu başarı satırı yerine **3** çıkış koduyla biter:

- `[reconcile] WARNING: subflow 'sky email code' of flow 'browser plus passkey' runs without all its parts (sky-email-code REQUIRED, subflow 'sky email code conditional otp' DISABLED, conditional-user-configured REQUIRED, auth-otp-form REQUIRED, passkey-offer-authenticator REQUIRED); a person with TOTP may not be asked for it after the code; KEYCLOAK_EMAIL_CODE_LOGIN=on completes it, off turns it off`
- tam uzlaştırmada: `Account Center Keycloak configuration is reconciled except the OTP after the e-mail code (subflow 'sky email code' of flow 'browser plus passkey' runs without all its parts); run again with KEYCLOAK_EMAIL_CODE_LOGIN=on (or off), or fix the subflow in the Admin Console`
- operatör adımında (`KEYCLOAK_RECONCILE_ONLY=email-code-login`): `E-mail code sign-in is reconciled except the OTP after the code (…); run again with KEYCLOAK_EMAIL_CODE_LOGIN=on (or off), or fix the subflow in the Admin Console`

Sıfırlama koruması da tetiklenmişse iki `reconciled except` satırı birlikte yazılır, çıkış yine 3'tür.
Yayın wizard'ı `WARNING: subflow 'sky email code'`, `reconciled except the OTP after the e-mail code`
satırlarında ve 3 çıkışında durmalıdır (bugünkü wizard yalnız sıfırlama satırını tanır; sonraki yayının
wizard'ına eklenir). Bu arada SPI, OTP'li kişiyi kendiliğinden reddeder (yukarıda, çalışma anı
koruması). Onarım: `KEYCLOAK_EMAIL_CODE_LOGIN=on` eksik parçayı ekler ve gereklilikleri düzeltir
(`updated (subflow 'sky email code conditional otp' DISABLED -> CONDITIONAL)`); `off` alt akışı kapatır.

Uzlaştırıcı kimliğinin `manage-realm` rolü yeter. Üretimin akış adları (`browser plus passkey forms`
ve alt akışların öncelikleri) 2026-09-21 olgularından; ilk `on`'dan önce Admin Console'da bakılır.

### Üretim sırası

1. SPI 1.21.0'ı taşıyan imaj yayımlanır (`main` → `production`, Touch ID kapısı). Bu imajla hiçbir şey
   değişmez: adım bir akışa konmadıkça çalışmaz.
2. SkyNotify şablonları (`keycloak.login-code`, `keycloak.login-code-alarm`) skynotify-frontend'den
   tohumlanır. Önce `on` edilirse posta SkyNotify 404 ile SMTP'ye düşer (`skynotify_fallback
   reason=template_missing`), yine gider.
3. Tema PR'ı (ilk ekrandaki "E-postayla devam et" ve kod sayfaları, SPI 1.22.0 ile "Bu cihazda
   oturumum açık kalsın mı?" kod girişinde de) yayımlanır. O olmadan alt akış açılsa da SKY LAB
   temasında ona giden düğme yoktur. Tema düğmesi alt akış yokken ya da `off` iken bugünkü parola
   görünümünü açar; tema alt akıştan önce yayımlanabilir.
4. IP denetimi §23 1a'daki gibi (IP sınıfı bütçesi Keycloak'ın gördüğü IP kadar doğrudur).
5. Ortam değişikliği gerekmez: alarm varsayılan olarak `/ADMIN` üyelerine gider. Başka bir grup ya da
   yalnız log isteniyorsa Dokploy → Keycloak → Environment: `SKY_EMAIL_CODE_ALARM_GROUP` (grup yolu ya
   da `off`), gerekirse `SKY_EMAIL_CODE_DAILY_LIMIT`; Deploy.
6. Sandbox önce, §22'deki operatör oturumuyla (production sunucusunda):

   ```bash
   docker exec -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox \
     -e KEYCLOAK_RECONCILE_ONLY=email-code-login -e KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/fbl-kcadm.config \
     -e KEYCLOAK_EMAIL_CODE_LOGIN=on "$kc" /opt/keycloak/config/reconcile-account-center.sh
   ```

   Sandbox realm'i Keycloak'ın yerleşik `browser` akışına bağlıysa `on` hiçbir şey yazmadan reddedilir
   (`Realm e-skylab-sandbox is bound to Keycloak's built-in browser flow 'browser', which cannot be
   edited; nothing was changed`; `keep` yalnız `unchanged (Keycloak's built-in flow)` der). Yerleşik
   akışı kopyalayan bir uzlaştırıcı kipi yok (parola formu adımı `browser plus passkey`'i adıyla arar
   ve yalnız tam uzlaştırmada koşar; sandbox'ta uzlaştırıcı kimliği yok). Bu yüzden önce aynı operatör
   oturumuyla (production sunucusunda) bağlama bakılır:

   ```bash
   docker exec "$kc" /opt/keycloak/bin/kcadm.sh get realms/e-skylab-sandbox --config /tmp/fbl-kcadm.config --fields browserFlow
   ```

   `browser` çıkarsa yerleşik akış production'ın adıyla kopyalanır ve realm ona bağlanır:

   ```bash
   docker exec "$kc" /opt/keycloak/bin/kcadm.sh create authentication/flows/browser/copy -r e-skylab-sandbox --config /tmp/fbl-kcadm.config -s "newName=browser plus passkey"
   ```

   ```bash
   docker exec "$kc" /opt/keycloak/bin/kcadm.sh update realms/e-skylab-sandbox --config /tmp/fbl-kcadm.config -s "browserFlow=browser plus passkey"
   ```

   Sonra yukarıdaki `on` komutu alt akışı kopyanın en üst düzeyine, `forms`'un yanına koyar
   (`updated (added subflow 'sky email code' to 'browser plus passkey' at priority …)`). Kopya
   Keycloak'ın kendi parola formunu taşır: sandbox'ta parolayla girişte okul ve kişisel adres
   tanımlayıcı olmaz (§15'teki parola formu yalnız tam uzlaştırmayla gelir); kodla giriş tanımlayıcıların hepsini alır.
   Geri dönüş: `-s "browserFlow=browser"` ile realm yerleşik akışa geri bağlanır (kopya kalır).
   `tests/login-by-email-code.sh`'ın son aşaması bu sırayı (red, kopya, bağlama, `on`, giriş sayfası
   adımı sunuyor) sınar.
7. Sandbox yürüyüşü: masaüstü ve telefon, gerçek posta kutusu (Gmail, Outlook, okul): kodla
   giriş; TOTP'li hesapla giriş; yanlış kod; yeniden gönder; postanın gelen kutusuna düşmesi.
8. Üç gün sandbox, sonra canlı: aynı komut `KEYCLOAK_REALM=e-skylab` ile; sonra
   `docker exec "$kc" rm -f /tmp/fbl-kcadm.config`. 7 gün sonra spec §11'in sayıları.

### Geri dönüş

`KEYCLOAK_EMAIL_CODE_LOGIN=off` alt akışı DISABLED yapar; tema düğmesi kendiliğinden bugünkü parola
görünümüne döner, parola ve passkey yolları hiç değişmemiştir. 1.21.0'dan eski bir imaja dönülecekse
ÖNCE `off` koşulur (yoksa Admin Console akışı bilinmeyen sağlayıcı yüzünden gösteremez). Acil yol (her
imajda): Admin Console → Authentication → `browser plus passkey` → `sky email code` → Disabled.

### Harness

`tests/login-by-email-code.sh` (CI'da `login-by-email-code` işi): stok Keycloak imajı dev kipinde, SPI
jar'ı, production'ın akış biçimi, sayfalar SPI'nın yedek şablonları. Posta production'daki gibi SkyNotify'a
gider (entegrasyon harness'ının SkyNotify fixture'ı, `keycloak-mailer`'ın gerçek token'ı;
`SKYNOTIFY_TOKEN_URL` verilmez, token adresi istekten türetilir: arka plandaki gönderim isteğin adresini
taşır); fixture'ın reddettiği bir alıcı SMTP yedeğini (Mailpit) kanıtlar. Sınananlar: `keep` eklemez; `on` uzlaştırıcı kimliğiyle alt akışı kurar, parola alt akışına
dokunmaz, ikinci koşu değiştirmez; kodla giriş (kullanıcı adı), TOTP sayfası yok, token'ın `aud` ve
claim'leri parolalı girişinkiyle aynı, `LOGIN` olayında `sky_method=email_code`; okul ve kişisel adresle
istekte kod birincile, birincilsiz YTÜ hesabında okul adresine; hesapsız adreste aynı sayfa, posta yok;
başka tarayıcıda kod çalışmaz; beş yanlış kodu öldürür; olaylarda IP ve tanımlayıcı yok; kilitli kişi
doğru kodla giremez; bir adrese 15 dakikada dördüncü kod gitmez (aynı sayfa, olay); hesap yanlış kod
tavanına ulaşınca (harness'ta 6) ona kod postalanmaz, sayfa hesapsız girdininkiyle aynı, önceden
postalanmış kodun doğrusu denetlenmez (`wrong_code`), `/ADMIN` üyelerine bir tavan alarmı ve günlük
satırı; operatör alarmı
yarıda ve dolunca gider, kodlar gitmeye devam eder; SkyNotify reddedince kod SMTP'den (FreeMarker kopyası,
bağlantısız, konuda kod yok) gelir ve çalışır, `config`/`token` geri düşüşü yoktur; TOTP'li kişiye koddan sonra TOTP; "Parolanla gir"
parola formuna götürür; sunucu günlüğünde kod, adres ve istemci IP'si yok; `off` kapatır ve Keycloak
adımı artık sunmaz; `on` kesilmiş alt akışı tamamlar; yanında REQUIRED yürütme olan akış yazılmadan
reddedilir, `keep` aynı akışta uyarır ve 3 ile çıkar; OTP alt akışı Admin Console'da kapatılınca `keep`
uyarır ve 3 ile çıkar, TOTP'li kişi doğru kodla `unavailable` alır (`otp_unguarded` olayı ve günlük
satırı), TOTP'siz kişi girer, `on` onarır ve TOTP yeniden sorulur. Süre dolumu, tek kullanım, oturum ve IP sınıfı bütçeleri, hesapsız girdinin kodu ve
passkey yolu birim testindedir (`EmailCodeAuthenticatorTest`, `LoginCodesTest`, `RateLimiterTest`).

## 30. E-postayla kayıt: aynı kapıdan hesap açma ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md))

[ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md) karar 1: YTÜ hesabı olmayan kişi kişisel e-postası ve e-postasına gelen
kodla hesap açar, parola istenmez (CONTEXT "Self-registration"). Kayıt §29'daki "E-postayla devam et"
kapısının hesap yok dalıdır; Keycloak'ın hazır kayıt sayfası (`registrationAllowed`) kapalı
kalır (S2). Realm başına, varsayılan kapalı. **Canlıda Sudo e-posta kodu ve çift hesap
koruması canlıda olmadan açılmaz**.

### Nasıl çalışır

SPI 1.23.0. Ayar, realm'in `sky-email-code` yürütmesinin Keycloak yapılandırmasındadır (Admin Console →
Authentication → `browser plus passkey` → `sky-email-code` → ayar dişlisi; ad `sky email code sign-up`,
alan `sign-up`). Yürütme ve ayar realm'e özel olduğu için sandbox ve canlı ayrı açılır.

- Adres sayfası (§29) aynı. Ayar açıkken hiçbir hesaba çıkmayan (`LoginIdentifiers`: kullanıcı adı,
  birincil, YTÜ bağlı hesabın okul adresi, kanıtlı kişisel adres) ve geçerli bir e-posta adresi olan
  girdiye **kayıt kodu** gider: yazılan adrese, küçük harfle, SkyNotify `keycloak.login-code`
  (`purpose=signup`, `subjectKey=skySignUpCodeSubject`, konu "SKY LAB hesap açma kodun"). Kullanıcı adı
  biçimindeki ya da e-posta olmayan girdiye yine hiçbir şey gitmez. Kod sayfası her durumda aynıdır;
  hesabın olup olmadığı ancak doğru koddan sonra belli olur (spec §7.4).
- Kod kuralları Login code'unkidir (6 hane, 10 dakika, 5 yanlış, tek kullanım, yalnız isteyen oturumda).
  Bütçeler aynı: oturum, IP sınıfı, adres (15 dakikada 3, günde 10). Genel günlük bütçe
  (`SKY_EMAIL_CODE_DAILY_LIMIT`) dolunca **yalnız kayıt kodları durur** (spec §7.2; olay `sign_up_paused`),
  giriş kodları sürer. Yanlış kayıt kodları adres başına aynı günlük tavana sayılır
  (`SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT`; tavanda o adrese kayıt kodu gitmez, eski kod denetlenmez;
  `sky_email_code_sign_up_wrong_ceiling` WARN satırı, alarm postası yok: hesap yok). Kaba kuvvet sayacına
  yazılmaz (kişi yok).
- Doğru kayıt kodu SPI'nın ayrı sayfasını açar: `sky-email-code-sign-up.ftl` (SKY LAB teması:
  `theme/src/login/EmailCodeSignUp.tsx`). Aşamalar (`skySignUpStage`):
  - `form` "Hesabını oluşturalım": adres salt okunur, Ad ve Soyad, KVKK yalnız bilgilendirir (onay kutusu
    yok, spec §9), [Hesabı aç], [Başka bir adres yaz]. Kanıt 30 dakika geçerlidir; sayfayı yenilemek süreyi uzatmaz.
  - `ytu`: adres YTÜ alan adındaysa (`yildiz.edu.tr` ve alt alan adları) hesap açılmaz; "Okul adresinle
    YTÜ hesabınla devam et" ve OBS girişine bağlantı. Olay `REGISTER_ERROR`, `school_domain`.
  - `existing`: tema "Hesap aç"ı yürütme seçimiyle birlikte `sky-email-code-intent=sign-up` göndererek
    açtıysa ve adres bir hesaba çıkıyorsa giriş kodu birincile gider; koddan sonra "Bu adresle zaten
    hesabın vardı, giriş yaptın." ve [Devam et]; kişi denetimler (kapalı, kilit, kod adresi, OTP)
    yeniden yapılarak girer, ikinci hesap açılmaz. Ara sayfa aynı sabit 30 dakikalık kanıt süresini korur;
    formdan bu aşamaya geçmek ya da sayfayı yenilemek süreyi uzatmaz. Niyet olmadan hesabı olan kişi doğrudan girer.
  - `unavailable`: adres bir hesapta kodla girişe çıkmayan biçimde duruyor (ör. kanıtsız kişisel adres,
    bağlantısız okul adresi) ya da ayar bu arada kapandı. Olay `sign_up_taken` ya da `sign_up_off`.
- [Hesabı aç]: ad ve soyad Hesap Merkezi'nin kuralıyla (boşluklar sadeleşir, en çok 64, Keycloak'ın
  `person-name-prohibited-characters`'ı), sonra realm'in User Profile'ı (yönetici bağlamı `USER_API`:
  realm ad ve adresi kişiye salt okunur tuttuğu için Keycloak'ın kayıt bağlamı bunları reddederdi; değerleri
  kişi değil SPI yazar). Hesap:
  - `email` = adres, `emailVerified=true`; `personalEmail` = adres, `personalEmailVerifiedAt` = an
    (`PersonalEmailProof`, Hesap Merkezi'nin kanıtıyla aynı kayıt);
  - kullanıcı adı formdaki **Ad ve Soyad** alanlarından `ad.soyad` (`SignUpUsernames`):
    Türkçe ve aksanlı harfler ASCII'ye, boşluk ve ayırıcılar noktaya; Hesap Merkezi alfabesi
    `[a-z0-9._]{3,30}`. Uzun adlarda iki alandan da parça korunur. ASCII'ye dönmeyen geçerli Unicode
    adlarda kullanılabilen bölüm, hiçbiri dönmezse nötr `uye` kullanılır; e-posta hiçbir zaman girdi
    olmaz. Çakışmada `ada.lovelace2`, `ada.lovelace3`…; 100 denemeden sonra rastgele 6 rakam.
    Ayrı kullanıcı adı sorusu yok; kişi Hesap Merkezi'nden değiştirebilir. İsimleri kabul eden son
    merci realm'in User Profile doğrulamalarıdır;
  - parola, TOTP, passkey yok; grup yok; rol yalnız realm varsayılanı (`default-roles-e-skylab`);
  - `REGISTER` olayı (`register_method=email_code`, `sky_method=email_code`, kullanıcı adı ve adres:
    Keycloak'ın kendi kaydı gibi); kişi girer, `LOGIN` olayı `sky_method=email_code`. Oturum notu
    `sky-email-code.signed-up=true` kayıt sonrası soruları içindir (§32). O sorular gelene kadar
    kayıttan sonra bugünkü passkey önerisi çıkar.
  - Core, kişiyi ilk token'da açar (JIT: `sub`, `email`, `given_name`, `family_name`,
    `preferred_username`; `school_email` yok) ve hoş geldin postasını yollar.
- Yarış: adres başına bir dakikalık kilit (single-use deposu, düğümler arası) ve veritabanının tekil
  e-postası. Kod doğrulanınca ya da form gönderilince adres bir hesaba çıkıyor ve o hesabın kod adresiyse
  hesap açılmaz, o hesapla girilir (`existing` aşaması); başka bir kayıt aynı anda yazıyorsa form
  "birkaç saniye sonra yeniden dene" der. Kullanıcı adı da seçilince bir dakika tutulur.
- Kayıt, Hesap Merkezi'nin son e-posta doğrulaması/birincil değişimi ve ilk YTÜ girişindeki kişisel
  e-posta teklifinin doğrulaması ayrıca realm satırında aynı **veritabanı transaction kilidini** alır
  (`EmailAddressOwnership`, `PESSIMISTIC_WRITE`), ardından adresin kendi dar kilidini. Kilit ilk sahiplik yazımından önce alınır ve
  commit/rollback'e kadar kalır; altında posta ya da Graph çağrısı yapılmaz. Kilit sonrası scalar ID
  sorgusu birincil adresi, kullanıcı adını, kişisel ve okul adresi özniteliklerini taze veritabanından
  denetler; Keycloak'ın eski kullanıcı önbelleği olumsuz sonucu yeni sahibin üstünü örtemez. DB'nin
  tekil `email` kuralı tek başına `personalEmail` özniteliğini korumaz. Kilit hatası yazımı durdurur ve
  rollback işaretler; timeout ipucu sürücüye bağlıdır. Bu koruma ürün yolları içindir: yönetici
  Admin REST/import ve eski adres devralma gibi bakım yazıları aynı kilidi kullanmaz, adres sahipliği
  bakımında ürün mutasyonları durdurulur.
- Parola formu sayfası (`login.ftl`) kaydın açık olduğunu `skyEmailCodeSignUp=true` ile söyler; tema
  "Hesabın yok mu? E-postayla hesap aç" bağlantısını yalnız o zaman gösterir (tema işi, aşağıda).
- Olaylar: `REGISTER` (başarı) ve `REGISTER_ERROR` (`sky_email_code` = `school_domain`, `sign_up_taken`,
  `sign_up_off`, `sign_up_paused`, `wrong_code_ceiling`), IP'siz ve adressiz. Ölçüm (spec §11):

```bash
kcadm.sh get events -r e-skylab -q type=REGISTER -q max=10000 \
  | jq '[.[] | .details.register_method // "?"] | group_by(.) | map({(.[0]): length}) | add'
```

### Uzlaştırıcı

`reconcile_email_code_sign_up`, `reconcile_email_code_login`'den hemen sonra koşar; operatör adımı
aynı: `KEYCLOAK_RECONCILE_ONLY=email-code-login`. Bayrak `KEYCLOAK_EMAIL_CODE_SIGN_UP`: `keep`
(varsayılan) yalnız bildirir; `on` adımın yapılandırmasını kurar ya da `sign-up=true` yapar; `off`
`sign-up=false` yapar (geri dönüş). Her yazım geri okunur. Adım yoksa `on` hiçbir şey yazmadan reddedilir
(aynı çağrıda `KEYCLOAK_EMAIL_CODE_LOGIN=on` önce adımı kurar). Yerleşik akışa bağlı realm'de `on`
reddedilir. Uzlaştırıcı kimliğinin `manage-realm` rolü yeter; kcadm'de `-c` ile `--fields` birlikte
kullanılmaz. Satırlar:

- `[reconcile] e-mail code sign-up of flow 'browser plus passkey': unchanged (no sky-email-code step)`
- `[reconcile] e-mail code sign-up of flow 'browser plus passkey': unchanged (off; KEYCLOAK_EMAIL_CODE_SIGN_UP=on or off changes it)` (`keep`)
- `[reconcile] e-mail code sign-up of flow 'browser plus passkey': updated (off -> on)` (`on`)
- `[reconcile] e-mail code sign-up of flow 'browser plus passkey': unchanged (on)` (ikinci `on`)
- `[reconcile] e-mail code sign-up of flow 'browser plus passkey': updated (on -> off)` (`off`)
- `Flow 'browser plus passkey' has no sky-email-code step for the sign-up setting; KEYCLOAK_EMAIL_CODE_LOGIN=on adds it (it may run in the same call)` (çıkış 1)

### Üretim sırası

1. SPI 1.27.0 veya tüm açılış bağımlılıklarını içeren daha yeni **entegre** imaj yayımlanır (`main` → `production`).
   Yalnız sürüm numarası yeterli değildir: B11 Sudo e-posta (#110), B12, B24, B10 ve hoş geldin postası
   bağımlılıkları gerçekten yayımlanmış olmalıdır. Kayıt ve kayıt sonrası sorular varsayılan kapalı kalır.
   Sanal passkey otomasyonu fiziksel Touch ID davranışını kanıtlamaz; cihaz yürüyüşü ayrı kanıttır.
2. Tema: ilk ekrandaki “Hesabın yok mu? Hesap aç” ve parola görünümündeki “E-postayla hesap aç” bağlantısı, “Hesap aç” başlığı,
   kayıt ve bağlama ekranlarında ekip arka planı; B10 okul/credential sayfaları ve native link onayı
   yayımlanan tema JAR'ında doğrulanır. B24 alarm şablonu önce seed edilmeli, bütün KC örnekleri yeni
   kalıcı sayaç sürümünde olmalıdır. Sandbox'ta kayıt sonrası sorular önce hazırlanır (§32), kayıt
   bayrağı bütün önkoşullar doğrulanınca en son açılır.
3. Bilet 11 ve 12 canlıda olmalı (yukarıda). Bilet 10 (kayıt sonrası sorular), 13 (hoş geldin postası)
   ve 24 (ardışık yanlış kod sayacı) de açılış bağımlılığıdır. Kayıt bu bağımlılıklar bitmeden açılmaz.
4. Sandbox önce, §22'deki operatör oturumuyla (production sunucusunda; sandbox realm'inde e-posta kodu
   alt akışı §29'daki gibi kurulu olmalı):

   ```bash
   docker exec -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox \
     -e KEYCLOAK_RECONCILE_ONLY=email-code-login -e KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/fbl-kcadm.config \
     -e KEYCLOAK_EMAIL_CODE_SIGN_UP=on "$kc" /opt/keycloak/config/reconcile-account-center.sh
   ```

5. Sandbox yürüyüşü (operatör ve iki gönüllü, biri Gmail biri Outlook): kayıt, hemen ardından
   çıkış, kodla yeniden giriş; YTÜ adresiyle deneme (YTÜ aşaması); var olan adresle "Hesap aç".
6. Bir hafta "Hesap aç" bağlantısı yalnız sandbox'ta, sonra canlı: aynı komut `KEYCLOAK_REALM=e-skylab`
   ile; sonra `docker exec "$kc" rm -f /tmp/fbl-kcadm.config`. 7 gün sonra spec §11'in sayıları
   (`REGISTER` `email_code`, doğrulanmayan kayıt kodu oranı: SkyNotify `purpose=signup` gönderimleri ile
   `REGISTER` + `school_domain` karşılaştırması; Turnstile eşikleri spec §8).

### Geri dönüş

`KEYCLOAK_EMAIL_CODE_SIGN_UP=off` (aynı komut): hesabı olmayan adrese yeniden hiçbir şey gitmez; o anda
formda bekleyen kişi `unavailable` görür. Açılmış hesaplar kalır ve kodla girer. Acil yol: Admin Console
→ Authentication → `browser plus passkey` → `sky-email-code` ayarı → `sign-up` kapalı. 1.23.0'dan eski bir
imaja dönülecekse önce `off` (eski imaj ayarı tanımaz ama yapılandırma zararsızdır; `off` yine de temiz
bırakır). §29'un `off`'u (alt akış DISABLED) kaydı da kapatır.

### Harness

`tests/sign-up-by-email-code.sh` (CI'da `sign-up-by-email-code` işi), §29'un harness'ı gibi: stok imaj
dev kipinde, SPI jar'ı, production'ın akış biçimi ve User Profile'ı, SkyNotify fixture'ı ve Mailpit. Sınananlar:
`keep` adımsızken ve kapalıyken bildirir; adımsız `on` yazmadan reddedilir; `on` uzlaştırıcı kimliğiyle
ayarı kurar, ikinci `on` değiştirmez, `registrationAllowed` kapalı kalır; kapalıyken hesapsız adrese posta
yok; yeni adres: kayıt kodu SkyNotify'a (`purpose=signup`, bağlantısız), form, hesap (doğrulanmış birincil ve
kanıtlı kişisel adres, `ayse.yilmaz` kullanıcı adı, kimlik bilgisi, grup ve ek rol yok, `REGISTER` ve `LOGIN`
olayları, core JIT'in okuduğu claim'ler), sonra kodla yeniden giriş; dolu kullanıcı adına sayı eklenir;
yasak karakterli ad formu tutar, hesap açmaz; hesaplı ve hesapsız adreste kod sayfası aynı (süreler
yazdırılır: ilk yerel koşuda medyan 17,7 ms ve 14,2 ms); "Hesap aç" + var olan hesap: giriş kodu,
`existing`, [Devam et] ile giriş, ikinci hesap yok; YTÜ adresi: `ytu` aşaması, OBS bağlantısı, hesap yok,
`REGISTER_ERROR school_domain`; aynı adresin iki kaydı aynı anda: tek hesap, sunucu hatası yok; SkyNotify
reddedince kayıt kodu SMTP'den kayıt metniyle, sayfanın dilinde (Türkçe ya da İngilizce); sunucu
günlüğünde kod, adres ve istemci IP'si yok; `off` sonrası posta yok, açılan hesaplar girer. Tavanlar,
genel bütçe duraklaması, yarış pencereleri, kanıtın ömrü ve sayfa yenileme birim testindedir
(`EmailCodeAuthenticatorTest`, `SignUpUsernamesTest`, `EmailCodeSignUpTest`).

## 31. İlk Microsoft girişinde mevcut hesabı kanıtla bağlama

SPI 1.25.0 `sky-existing-account-prompt`, `sky-broker-review-profile` ve
`sky-existing-account-proven` adımlarını taşır. Yeni Microsoft kimliği, mevcut SKY LAB hesabına
yalnız current-primary'ye gelen altı haneli `Purpose=link` kodu veya native parola/passkey ve varsa
native TOTP kanıtıyla bağlanır. Primary ve doğrulama durumu korunur. Microsoft'un kanıtladığı okul
adresi başka hesabın kanıtlı `personalEmail`'iyse yalnız o okul adresi aday olarak önerilir; bu bir
link kanıtı değildir. Bilinmeyen hedef aynı kod ekranını görür, posta almaz. Yeni hesap açmak ayrı,
açık kullanıcı kararıdır. Normal bağlı hesap ve A6 ilk giriş sorusunu görmez.

Bayrak `KEYCLOAK_EXISTING_ACCOUNT_PROMPT=keep|on|off`, varsayılan `keep`; ilk kurulumda hiçbir adım
açılmaz. `on` yalnız §22 ile kurulmuş etkin SKY LAB first-broker-login kopyasını değiştirir. Native
duplicate/confirm/reauth/OTP yolları korunur ve e-postayla link doğrulama kapalı kalır. `off` yeni
adımları geri alır, orijinal native review config'ini korur ve pending B12 kanıtlarını iptal eder.
Browser akışının veya realm'in global bağlamasını B12 değiştirmez. PostgreSQL gerekir; üretim
hedefi PG17'dir. FeatureON ortak subject guard, normal native/A6 Microsoft callback'lerinde de
aynı external subject'in iki yerel hesaba bağlanmasını önler; kilit doluysa kısa güvenli hata ve
yeniden deneme gerekir. OFF bu ek guard'ı çalıştırmaz.

Uygulama, callback transaction sınırı, NOWAIT/try-lock sırası, kanıtın sabit süresi ve geri dönüş
ayrıntıları [broker-existing-account.md](broker-existing-account.md) içindedir. IdP alias kaynağı
`SKY_ACCOUNT_YTU_IDP_ALIAS`, varsayılan `OBS`; bu özellikte ayrı component alias yoktur.

Yayın sırası kayıt altyapısı → Sudo e-posta koruması → çift hesap korumasıdır. Bilet 10/13/24,
fiziksel Touch ID ve sandbox yürüyüşü tamamlanmadan §30'daki kayıt canlıda açılmaz. Sürüm etiketi
özelliğin canlıda açıldığı anlamına gelmez. Önce sandbox'ta kişisel hesap aç → çıkış → ilk YTÜ
girişi → Evet → primary kodu → tek hesap ve değişmeyen primary doğrulanır; normal bağlı giriş ve
A6 da denenir. Canlı değişiklik ayrı yayın/onay kapısına tabidir.

`tests/existing-account-link.sh` ve CI `existing-account-link` işi gerçek Keycloak26.7.4/PG17'de
üretim User Profile'ını kullanır. Ayrı fixture JAR'ı yalnız local Microsoft transport ve transaction
barrier sağlar; üretim SPI/JAR'ına girmez. Gerçek kod, personalEmail parola alias'ı ve native BF,
TOTP yanlış/doğru, virtual resident passkey target binding (explicit mediation), A6/defaultOFF,
primary/factor/disabled/config drift, proof replay, callback/prepare TTL, managed entity refresh,
snapshot sonrası OTP row lock ve aynı Microsoft subject yarışları sınanır. Fiziksel Touch ID ve
platformun gerçek conditional UI'si bu fixture'ın kapsamı değildir. Güvenli test özeti yalnız
sonuç/sınıf/sayı içerir; kod, adres, IP veya token yazdırılmaz.


## 32. E-posta kaydından sonra isteğe bağlı giriş yolları

SPI 1.27.0, `sky-after-login` ve session-only `sky-sign-up-credentials` action'ını taşır.
`KEYCLOAK_AFTER_SIGN_UP=keep` varsayılandır; `email-code-login` operatör adımında açık `on` yeni
soruları kurar, `off` eski email-code passkey offer'ına döner. `on` native credential action'ları
önceden enabled/non-default ister, kendi RA/provider/priority'sini ve offer leaf'ini geri okur;
realm flag en son açılır. `off` flag'i ilk kapatır. Parola branch'i ve TOTP adımları değiştirilmez.
Kesilmiş swap DISABLED child bırakır; açık `KEYCLOAK_EMAIL_CODE_LOGIN=on` ve
`KEYCLOAK_AFTER_SIGN_UP=on` birlikte yeniden çalıştırılınca tamamlanır. Aynı realm'e flow yazımları
seridir; drift duplicate/foreign leaf ile örtülmez. Ayrıntı: [Kayıt sonrası seçenekler](after-sign-up-credentials.md).

Native YTÜ rol/scope/provider yetkisi olmayan RP'ye yeni grant verilmez; okul bağlama açıklaması ve
“Devam et” normal credential sayfasına gider. Yetkili RP native idp_link success/cancel sonrası
ikinci sayfaya döner; terminal conflict/error ekranı atlanmaz. İlk kayıt ad/soyadı korunur; Graph adı
senkronizasyonu eklenmez. Parola/passkey isteğe bağlıdır, hepsini atlayınca kodla giriş sürer.
Özgün RP callback/state/nonce/PKCE korunur; genel AC redirect'i yoktur. Bu bölüm canlı açılış yetkisi
vermez; §30'daki bütün kayıt bağımlılıkları ve sandbox doğrulaması ayrıca tamamlanmalıdır.

## 33. Kod alanı ve panel alanı, başlangıç ataması, varsayılan rol

Microsoft Entra'da bir uygulamanın tanımı (roller, "Assignment required") ve yönetici rollerinin
role-assignable gruplara ataması yapılandırmadır; uygulamanın hangi gruba ya da kişiye atandığı
("Users and groups") ise yöneticinin portaldan tuttuğu veridir. Bizde:

| Alan | Ne | Kim değiştirir | Uzlaştırıcı |
| --- | --- | --- | --- |
| **Kod** | rol tanımları ve "atama gerekli" (`config/app-assignments.json`); Privileged kökler (`/ADMIN`, `/YK`, `/DK`, `/UYELER/ADMIN`, `/UYELER/YK`, `/UYELER/DK` ve altları) üzerindeki her eşleme; `/ROLLER` ve yaprakları; yönetici ya da sınıfsız rolün ve realm rolünün her eşlemesi (adlı istisnalar: en üst ekip Leader gruplarında `skycloud:access`, site editörlerinin `cms:access`'i); servis hesapları; varsayılan rol | PR + Keycloak yayını | kurar (Privileged kökler bir kez, §19/§25/§28/§33.6/§33.7), farkı raporlar, kaldırmaz |
| **Panel** | uygulama rolünün (`config/app-assignments.json`, tam olarak core'un `AppRoles`'u) bir ekip grubuna (en üst ekip, alt ekip, Leader grubu) ya da kişiye ataması | `ADMIN` ve YK, core'un Uygulamalar sayfasından | **dokunmaz**, sapma saymaz |

`/UYELER`, alan grupları ve varsayılan grubu kapsayan gruplar panel hedefi olamaz (herkese gider:
varsayılan rolün işi).

### 33.1 Denetim: `KEYCLOAK_RECONCILE_ONLY=app-assignments`

Operatör adımı, yalnız okur. `config/app-assignments.sh --check`'i uzlaştırıcının Privileged
beklentileriyle (§19, §25, §28, §33.6, §33.7 listeleri) koşar; öbür beklentiler `config/role-groups.json`,
`config/leader-app-roles.sh --print-expected`, `config/site-editor-grants.sh --print-expected` ve DK'nın
geçici Forms yönetici rolleridir. Her rolün doğrudan sahiplerini okur (rol başına iki okuma; production'da
dakikalar). Önek `[app-assignments] `'den sonra makine okur satırlar:

- `KOD|<grup yolu ya da kişi:<n>>|<istemci ya da realm>|<rol>|<beklenen>|<var|yok>`; beklenen `evet`,
  `hayır` (kodda yok), `geçici` (DK'nın `skyforms:*`'ı, `dk-read-only.sh --forms`'a kadar) ya da
  `karar-bekliyor` (`frontend-arge`: arge yeniden yapılıyor; rolünü taşıyan her grup, ADMIN ve YK
  dahil);
- `PANEL|<grup yolu ya da kişi:<n>>|<istemci>|<rol>`;
- sonda sayılar (`KOD: … as expected, … missing, … not in code, …`, uygulama başına `PANEL: …`) ve
  panel alanına düşmüş yönetici, sınıfsız ya da realm rolü, kişiye doğrudan yönetici rolü ve herkese
  giden hedefteki uygulama rolü için `PROBLEM` satırları.

Kişi adı basmaz. Sapma ve PROBLEM'le de çıkış 0'dır (rapor; gecelik alarm okur), okuma düşerse 1.
Varsayılan rol ve IdP ayarları §33.2'nin, servis hesapları §20'nin işidir.

**Sapma özeti (Entra PIM'in "rol PIM dışında atandı" uyarısı).** Sayılardan
sonra her sapma bir satır `SAPMA|<sınıf>|<hedef>|<istemci>|<rol>`, en sonda
`SAPMA: S1=… S1-realm=… (bilgi|alarm) S2-eksik=… S2-fazla=… S2b=… S3=… S5=… S2-tohum=… (bilgi), alarm=<n>`.
Panel alanı, `geçici` ve `karar-bekliyor` sapma değildir.

Yalnız kodun sahibi olduğu alan sapma sayılır (groups-only rol modeli, Microsoft Entra kalıbı: tohum bir
kez, sonra panelin). Uzlaştırıcının Privileged kökler için bir kez tohumladığı roller (§19, §25, §28,
§33.6, §33.7 listeleri; rolde `skylab.seeded-group-mappings` işareti) tohumdan sonra SKY LAB admin
panelinindir: böyle bir rolün kendi tohum kümesindeki bir kökten (listenin adladığı Privileged adlar,
`/<AD>` ve `/UYELER/<AD>`, ya da altlarındaki grup) alınması ya da oraya verilmesi sapma değil, tek bir
bilgi satırıdır, `BILGI|S2-tohum|<grup yolu>|<istemci>|<rol>|<eksik|fazla>`; alarma katılmaz.
Tohumlanmamış (işaretsiz) rolün eksik eşlemesi kodun bekleyen işidir: `S2-eksik`. Privileged kökte
hiçbir listenin tohumlamadığı rol (`--privileged-file`'da olmayan istemci, yönetici ya da realm rolü)
kodundur: `S2-fazla`. Tohumlanmış rol de kendi tohum kümesi dışındaki bir Privileged köke (ya da
altındaki gruba) verilirse `S2-fazla`dır (ör. yalnız YK'ya tohumlanan `skynotify:mails:approve` ADMIN'de);
DK'ya ya da altındaki gruba verilen her yazma rolü (`config/dk-read-only.sh` `WRITE_ROLES`,
`--print-write-roles`) de öyle: DK okur, yazmaz. DK'nın geçici Forms
yönetici rollerinin (`geçici`, `dk-read-only.sh --forms`'un alacağı) yokluğu hedef durumdur: tek bir
`BILGI|S2-geçici|<grup yolu>|<istemci>|<rol>|eksik` satırı, alarma ve özete katılmaz. Karar tablosu
Keycloak'sız `tests/check-app-assignments-drift.sh`'ta (CI static işi).

| Sınıf | Ne |
|---|---|
| S1 | kişide doğrudan yönetici ya da sınıfsız client rolü (rol başına bir satır, `kişi:<n>`) |
| S1-realm | kişide doğrudan realm rolü: Java dönemi rolleri, kaldırılacakları rol temizliği adımına kadar yalnız bilgi; `KEYCLOAK_APP_ASSIGNMENTS_REALM_ROLES=alarm` (`--realm-roles alarm`) alarma katar |
| S2-eksik | kodun beklediği, realm'de olmayan eşleme (beklenen `evet`, canlı `yok`); tohumlanmış Privileged rolün kendi tohum kümesindeki eksiği hariç (`S2-tohum`) |
| S2-fazla | kodun beklemediği kod alanı eşlemesi: Privileged kök (tohumlanmamış rol, tohum kümesi dışındaki kök, DK'da yazma rolü), `/ROLLER` ve `role-groups.json`'daki yapraklar, `/UYELER`, alan ve öbür gruplar; herkese giden hedefteki uygulama rolü |
| S2b | panel hedefinde (ekip, alt ekip, Leader grubu) yönetici, sınıfsız ya da realm rolü |
| S3 | `/ROLLER` altında `role-groups.json`'ın adlamadığı yaprakta ya da yaprağın altındaki grupta eşleme |
| S5 | Leader gruplarının (LIDERLER, KOORDINATORLER) hiçbirinde etkin üye olmayan en üst ekip |
| S2-tohum (bilgi) | tohumlanmış Privileged rolün kendi tohum kümesindeki kökte (ya da altındaki grupta) panelden alınan (`eksik`) ya da verilen (`fazla`) eşlemesi; DK'da yazma rolü hiçbir zaman; alarma katılmaz |

Varsayılan rol ve IdP ayarları (S4, S7) §33.2'nin, konsol yazımları (S6) Keycloak yönetici
olaylarının, katalog-core karşılaştırması (S8) `tests/check-app-assignments.sh`'ın; bu adım okumaz.

`KEYCLOAK_APP_ASSIGNMENTS_ALARM=true` (`--alarm`; yalnız `--check` ve `--privileged-file` ile, bu adım
geçirir): `alarm=0` ise çıkış 0, sapma varsa 1, ölçülemeyen her şey (düşen okuma dahil) 2. Gecelik
alarm (sunucu zamanlayıcısı ve ADMIN postası operatör tarafında) bu adımı
`config/app-assignments-alarm.sh` sarmalayıcısıyla koşar (ortam adımınkiyle aynı:
`KEYCLOAK_REALM`, `KEYCLOAK_RECONCILE_KCADM_CONFIG`; `KEYCLOAK_RECONCILE_ONLY` ve
`KEYCLOAK_APP_ASSIGNMENTS_ALARM`'ı kendisi koyar). Sarmalayıcı çıktıyı olduğu gibi basar; sonucu yalnız
tek bir `[app-assignments] SAPMA: …, alarm=<n>` satırı varsa ve çıkış onunla uyuşuyorsa (0 ile `alarm=0`,
1 ile `alarm>0`) geçirir. Özet satırı yoksa (uzlaştırıcı `app-assignments.sh`'ı çağırmadan, girişte ya da
realm okumasında durduysa, ki orada düşüş de 1 olabilir), birden çoksa ya da çıkış uymuyorsa sonuç 2'dir
(`[app-assignments-alarm] not measured: …`): ölçülemedi, sapma sayılmaz. Zamanlayıcı sarmalayıcının
yalnız 0 ve 1'ini sonuç sayar; öbür her çıkış (2, zaman aşımının 124'ü, sinyalin 143'ü ya da başka) ölçülemedi
demektir.

İlk geceler (bilinen gürültü): üretimde ilk girişte `broker/read-token`'ı doğrudan almış kişiler
(§33.2'nin `NOTE`'u) `S1` (kişide sınıfsız client rolü), Java dönemi grup eşlemeleri `S2-fazla` olarak
görünür; ilk gecelerden `alarm>0` beklenir. Sıfırlama penceresine kadar gecelik
posta "rapor" kipindedir, eşik pencereden sonra 0'dır.

### 33.2 Varsayılan rol ve IdP belirteç ayarları: `KEYCLOAK_RECONCILE_ONLY=default-roles`

`default-roles-<realm>` herkeste olduğu için yalnız Keycloak'ın kendi rollerini taşır: `offline_access`,
`uma_authorization`, `account/view-profile`, `account/manage-account` (eksikse `NOTE`) ve hesap
konsolunun öbür rolleri (`account/*`: yalnız kişinin kendi hesabı; uyarısız kalır). Adım (operatör,
kuru koşu `KEYCLOAK_RECONCILE_CHECK=true`):

- `broker/read-token`'ı varsayılan rolden kaldırır (kişinin YTÜ/Microsoft
  girişinden saklanan belirteci okutur, hiçbir uygulama okumuyor). Varsayılan rolün içindeki bir
  bileşik rolde duruyorsa oradan kaldırır: production'da (23 Ekim önkontrolü) rol varsayılan rolün
  doğrudan içinde değil, içindeki Java dönemi realm rolü `USER`'ın composite'i olarak herkese geçiyor;
  `USER` varsayılan rolde ve öbür rolleriyle kalır (satır `KOD|default-roles-<realm>>realm/USER|broker|
  read-token|hayır|var`, `remove broker/read-token from the composite role realm/USER, …`);
- her IdP'de **Stored tokens readable** (`addReadTokenRoleOnCreate`) açıksa kapatır (açıkken Keycloak
  ilk girişle açılan her hesaba rolü doğrudan verir); **Store tokens** (`storeToken`) açıksa `WARNING`,
  değiştirmez (bölümün hâlâ geldiğini gösteren sandbox testinden sonra kapatılır);
- beklenen listede olmayan başka bir rolü `WARNING` ile bildirir, kaldırmaz; eksik Keycloak rolünü `NOTE`
  ile yazar, eklemez;
- `broker/read-token`'ı doğrudan taşıyan kişileri sayıyla, grupları yoluyla, varsayılan rolden
  ulaşılmayan bileşik rolleri adıyla bildirir; almaz (bir kerelik yetki sıfırlaması alır).

Satırlar `KOD|default-roles-<realm>|<istemci>|<rol>|evet|hayır|var|yok` ve
`KOD|idp:<alias>|-|<ayar>|false|<canlı>`; son satır `check: N change(s) pending; nothing was written` ya
da `applied N change(s)`. Sıra: kuru → uygula → kuru 0.

### 33.3 Tek seferlik başlangıç ataması: `KEYCLOAK_RECONCILE_ONLY=tohum-atamalar`

`config/app-assignments.json`'ın `initialAssignments`'ı: SkyForms
`skyforms:access` bütün en üst ekiplere (`/UYELER/<alan>/<ekip>`, alt ekipler miras alır); SkyNotify
`skynotify:access` + `skynotify:templates:read` bütün en üst ekiplerin `LIDERLER`/`KOORDINATORLER`
gruplarına ve `/UYELER/ARGE/ALGOLAB`'a. Kuru koşu (`KEYCLOAK_RECONCILE_CHECK=true`) her eksik ataması
için `YENI ATAMA <yol> <istemci> <rol> (<n> etkin üye)` yazar; grup ya da üst grubu rolü zaten
taşıyorsa atlar, hiçbir şeyi kaldırmaz. Uygulama önce yedeği yazar
(`KEYCLOAK_APP_ASSIGNMENTS_BACKUP_FILE`, varsayılan `/tmp/app-assignments-seed-<realm>-<UTC>.tsv`, 0600,
ilk satırda adı), sonra atar, en son realm özniteliği `skylab.app-assignments-seeded`'ı yazar. Bu
işaret varken ikinci `--apply` reddedilir (panelin bilerek kaldırdığı bir atamayı geri getirmesin):
**yalnız ilk kurulumda**. Ret (`PROBLEM`, çıkış 1, yazmaz): olmayan hedef, Privileged kök altı, varsayılan
grubu kapsayan hedef, realm'de olmayan istemci ya da rol. Geri alma:
`app-assignments.sh --restore <yedek>` (kuru varsayılan, `--apply` yedekteki atamaları kaldırır ve
işareti siler). Rutin uzlaştırmanın parçası değildir; sonrası panelden.

### 33.4 Tam uzlaştırmanın kuru koşusu

`KEYCLOAK_RECONCILE_CHECK=true` uzlaştırıcı kimliğiyle (`KEYCLOAK_RECONCILE_ONLY` boş) ve `core-roles`,
`default-roles` adımlarında her `kcadm create|update|delete`'i tutar: yerine `[reconcile] would kcadm
VERB YOL (-s …)` satırı (kişi kimliği maskeli; uzlaştırıcı sır yazmaz), adımların kendi satırları gerçek
koşunun yazacağını söyler, son satır `… is checked; nothing was written (N write(s) withheld).` Yeni
oluşacak bir kaynağın kimliği yer tutucudur, onun altı boş okunur. Yazdığını geri okuyan bir adım (ör.
kopyalayacağı akış) kuru koşuyu durdurabilir (çıkış 1): o değişiklik kuru koşuda görünmez ve gerçek
koşu biri bakmadan yapılmaz. Yayın wizard'ı kuru koşuyu planla karşılaştırır, eşleşirse gerçek koşuyu
yapar, sonra kuru koşu 0 olmalıdır.

### 33.5 Ana sitenin editörleri (Ek-2)

Ana sitenin `cms:access`'ini bugün taşıyan en üst ekip Leader grupları koda alınır (kimse kaybetmez,
yeni grup eklenmez): `config/site-editor-grants.sh`'ın `MAIN_SITE_TEAMS_E_SKYLAB` listesi, production
ölçümünün grup yollarından. `--site main` artık production'da da koşar (istemcinin kendisi elle
kurulu kalır: `site-clients.sh` reddeder). `frontend-arge`'ın eşlemeleri arge için karar verilene kadar koda
alınmaz; §33.1 onları `karar-bekliyor` sayar.

Harness `tests/role-groups.sh` (CI işi `role-groups`): sınıflama (panel ataması sapma değil, ekipteki
yönetici rolü ve alandaki uygulama rolü `PROBLEM`, Privileged beklentiler uzlaştırıcıdan), başlangıç
ataması (kuru 8 atama ve etkin üye sayıları, yedek 0600, işaret, ikinci `--apply` reddi, `--restore`),
retler ve okuma hatası, `default-roles` (kuru → uygula → kuru 0). Tam uzlaştırmanın kuru koşusu
`run-integration.sh`'ın `roles-noop` grubunda.

### 33.6 SkyCloud yöneticisi: `/ADMIN` ve `/UYELER/YK`

Karar: SkyCloud (Nextcloud) yöneticileri `/ADMIN` ve `/UYELER/YK`. `skycloud`
istemcisinin `admin` rolü yönetici rolüdür, kod alanındadır. `core-roles` operatör
adımı onu §25'teki SkyNotify rolleri gibi iki köke **bir kez** verir ve işaretler
(`skylab.seeded-group-mappings`); sonraki değişiklik panelden ya da konsoldan kalır, adım geri almaz.
`/ROLLER/SKYCLOUD-ADMIN`'in adlı kişileri yaprakta kalır (§26). Bir kerelik yetki sıfırlaması Java dönemi realm rolü composite'lerinden gelen `admin`'i kaldırmadan önce bu tohum koşulur.

- `skycloud` istemcisi production'da elle kuruludur, bu repoda yoktur: istemci de rolü de burada hiç
  oluşturulmaz. İstemci yoksa (sandbox) `WARNING: client skycloud does not exist in realm …; skipped
  SkyCloud's Privileged roles`, rol yoksa `Privileged roles of skycloud (1): unchanged; not in the realm,
  the application makes them, seeded once they exist: admin`.
- Yalnız `core-roles` adımında koşar; tam uzlaştırmada yoktur (elle kurulu istemci için yapacağı bir şey
  yok, istemcisiz realm'de her koşu uyarırdı).
- `skycloud:access` köklere verilmez: matriste en üst ekiplerin Leader gruplarındadır (§27).
- `app-assignments` denetimi (§33.1) iki kökteki `skycloud/admin`'i `evet` sayar; `role-groups.sh
  --audit` K4'ü Privileged kökteki her rolü zaten izinli sayar.

Kuru koşunun satırları (production, iki kök de rolü taşımıyorsa):

```text
[reconcile] Privileged roles of skycloud (1): unchanged
[reconcile] would kcadm create groups/<ADMIN kimliği>/role-mappings/clients/<skycloud kimliği> (body)
[reconcile] would kcadm create groups/<YK kimliği>/role-mappings/clients/<skycloud kimliği> (body)
[reconcile] would kcadm update roles-by-id/<admin kimliği> (-s attributes."skylab.seeded-group-mappings"=["<UTC> /ADMIN,/UYELER/YK"])
[reconcile] skycloud role admin: seeded once to /ADMIN,/UYELER/YK (granted to: /ADMIN, /UYELER/YK)
```

Kökün biri rolü zaten taşıyorsa onun eşleme satırı çıkmaz ve `granted to:` yalnız öbürünü sayar. İkinci
koşu: `group mappings of the skycloud Privileged roles: unchanged`. Harness `tests/role-groups.sh`
(kuru → uygula → ikinci koşu tohumsuz, YK alt grubundaki kişinin token'ında `admin`, sandbox atlanır).

### 33.7 Yönetim panelinin inscribed rolleri: `content:read` ve `content:write`

Yönetim panelinin Duyurular sayfası (core-frontend `src/lib/api/cms.ts`) inscribed'a panelin kendi
istemcisinin rolleriyle yazar: production'da `admin`, sandbox'ta `superadmin` (`ADMIN_PANEL_CLIENT_ID`).
[ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md)'ya göre News'i Privileged kökler yazar; DK okur, yazmaz ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md)). Kod alanı
beklentisi:

| Rol | Kökler |
| --- | --- |
| `content:read` | `ADMIN`, `YK`, `DK` |
| `content:write` | `ADMIN`, `YK` |

Bu eşlemeler production'da 2026-09-28'den beri vardır (panelden elle, aşağıdaki "Admin panelinden
verilecek roller" tablosu; DK'nın `content:write`'ını `dk-read-only.sh` `content:read`'e çevirdi). Kod
onları beklemediği için `app-assignments` denetimi `hayır|var` sayıyordu ve sıfırlama penceresi
(bir kerelik yetki sıfırlaması) kaldıracaktı; ADMIN ve YK duyuru yazamaz, DK okuyamazdı. Artık
`app-assignments` (§33.1) bunları `evet` sayar; DK'daki `content:write` `hayır` kalır.

`core-roles` operatör adımı iki rolü §33.6'daki SkyCloud rolü gibi köklere **bir kez** verir ve işaretler
(`skylab.seeded-group-mappings`); rolü zaten taşıyan köke eşleme yazmaz. Sonraki değişiklik panelden ya
da konsoldan kalır.

- Roller `config/inscribed-cms-roles.sh`'ındır (§12): burada oluşturulmaz. Rol yoksa `Privileged roles of
  admin (2): unchanged; not in the realm, the application makes them, seeded once they exist: …`,
  istemci yoksa `WARNING: client admin does not exist in realm …; skipped the admin panel's Privileged
  roles`.
- Yalnız `core-roles` adımında koşar, tam uzlaştırmada yoktur (rolleri o yapmıyor; tohum operatör
  oturumu ister).
- Liderler gruplarında panelin `content:*`'ı kod beklentisi değildir.

Production'da kökler eşlemeleri zaten taşıyorsa kuru koşunun satırları (kimlikler yerine açıklama):

```text
[reconcile] Privileged roles of admin (2): unchanged
[reconcile] would kcadm update roles-by-id/<content:read kimliği> (-s attributes."skylab.seeded-group-mappings"=["<UTC> /ADMIN,/UYELER/YK,/UYELER/DK"])
[reconcile] admin role content:read: seeded once to /ADMIN,/UYELER/YK,/UYELER/DK (granted to: none (every group already held it))
[reconcile] would kcadm update roles-by-id/<content:write kimliği> (-s attributes."skylab.seeded-group-mappings"=["<UTC> /ADMIN,/UYELER/YK"])
[reconcile] admin role content:write: seeded once to /ADMIN,/UYELER/YK (granted to: none (every group already held it))
```

Bir kök rolü taşımıyorsa önce onun `would kcadm create groups/<kök kimliği>/role-mappings/clients/<admin
kimliği> (body)` satırı çıkar ve `granted to:` onu sayar. İkinci koşu: `group mappings of the admin
Privileged roles: unchanged`. Harness `tests/role-groups.sh` (denetimde `evet`/`hayır`, kuru → uygula →
ikinci koşu tohumsuz, YK ve DK üyesinin token'ı, sandbox'ta `superadmin`).

## 34. Master konsolu: konsol grupları, sertleştirme ve passkey girişi

Karar (konsol listesi 2026-10-13): Keycloak konsoluna her kişi
**master realm'deki kendi ayrı hesabıyla** girer (Microsoft Entra'nın "yönetim işi için ayrı hesap"
önerisi). Yetki master'daki `/KONSOL` gruplarından gelir; master'ın `admin` realm rolü yalnız işletme
hesabında ve kişiye bağlı olmayan iki acil hesapta kalır (§35). e-skylab'da hiçbir kişi ve grup
`realm-management` rolü taşımaz (K3). Neden ayrı realm: Keycloak 26.7.4'te `manage-users` taşıyan biri
(core'un servis hesabı dahil) yönetim rolü taşıyan bir gruba istediği kişiyi üye ekleyebilir; e-skylab
içindeki bir konsol grubu, panel ya da core'un sırrı üzerinden herkese yöneticilik verdirebilirdi. core
ve panel master'a erişemez. master uzlaştırıcının dışındadır; ayarı operatör betiği yapar.

### 34.1 Konsol politikası

- Konsol yalnız kimlik sağlayıcı (IdP), client ve token ayarları ile acil durum (§35) içindir.
- Kişi, üyelik, grup açma, silme, adlandırma ve grup rol eşlemesi SKY LAB yönetim panelinden yapılır:
  core bunları denetim kaydına ve yetki postasına yazar. Konsoldan yapılan aynı değişiklik core'un
  kaydına girmez; yalnız Keycloak admin olaylarında (30 gün) görünür.
- Acil durumda konsoldan yapılan her üyelik ya da grup değişikliği aynı gün devir notuna ve ekip
  sohbetine yazılır (core konsol değişikliklerini kendiliğinden kaydedene kadar).
- Konsol hesabı kişiseldir, paylaşılmaz. e-skylab'daki günlük hesap konsol yetkisi taşımaz.

### 34.2 `config/master-console.sh` ne yapar

Kuru koşu varsayılan (`--check`), `--apply` yazar; her yazma yalnız canlı değer farklıysa yapılır,
ikinci `--apply` hiçbir şey yazmaz (admin olayı yok). Realm ayarlarında kuru koşu her alanı canlı ve
yeni değeriyle basar (`bruteForceProtected false -> true`). Realm yazmaları canlı realm temsilinin
üstüne birleştirilip tam gönderilir (kcadm `--merge`): Keycloak, kısmi bir realm PUT'unda olmayan CIBA,
PAR ve cihaz kodu ayarlarını varsayılana döndürür. Yalnız master'a yazar; e-skylab realm'lerine
dokunmaz. **Üyeliğe dokunmaz**: kimin hangi grupta olduğu veridir.

| Kalem | Uygulanan durum |
| --- | --- |
| Gruplar (`config/master-console.json`, `/ROLLER` dosyasının biçimi) | `/KONSOL` (rol taşımaz) ve yaprakları: `E-SKYLAB-YAZICILAR` = `e-skylab-realm` client'ının bütün rolleri, `SANDBOX-YAZICILAR` = `e-skylab-sandbox-realm`'in bütün rolleri; ikisinde de `impersonation` yok (`excluded_roles`): yazanlar başkasının yerine geçemez. Okuyucu grubu yok (S2: konsoldakilerin hepsi yazar). Yapraktaki fazla rol, `/KONSOL`'un kendi rolü, yaprak altındaki alt grup, dosyada olmayan `/KONSOL/*` grubu ve client'ın dosyada ne listelenen ne hariç tutulan rolü (Keycloak'ın yeni bir sürümle eklediği rol) `WARNING` olur, alınmaz. client yoksa (o realm o sunucuda yoksa) yaprak uyarıyla atlanır. `/KONSOL` ya da altı master'ın varsayılan grubuysa `PROBLEM`, hiçbir şey yazılmaz. |
| Giriş akışı `konsol-passkey` | Üst düzey akış: `auth-username-password-form`, ardından `webauthn-authenticator`, ikisi de `REQUIRED`. **Cookie adımı yok**: açık bir SSO oturumu iki faktörün yerine geçmez, konsol her girişte parola ve passkey ister. **Koşullu rol akışı yok** (spec §4.4): rol adı değişirse ikinci faktör sessizce atlanırdı. Elle değiştirilmiş akış geri kurulur (fazla adım ya da alt akış silinir, eksik adım sırasıyla yeniden eklenir, gereklilik `REQUIRED` yapılır). |
| Akışın bağlandığı client'lar | `security-admin-console`, `account-console` ve `account` (client akış ezmesi, `browser`). Hesap konsolları da bağlıdır: yalnız parolayla açılmış bir master Hesap Konsolu oturumu kişinin passkey'ini silebilirdi (Account REST, adım yükseltme yok); sonraki konsol girişinde parolayı bilen kendi passkey'ini kaydederdi. Master'da tarayıcıyla giriş yapılan (standard ya da implicit akış, yönlendirme adresi var, bearer-only değil) başka bir client bağlı değilse `WARNING` (client kimliğiyle). master'ın kendi tarayıcı akışı değişmez. |
| Passkey politikası ve kaydı | master'ın iki faktörlü WebAuthn politikası: `webAuthnPolicyResidentKey=required`, `webAuthnPolicyUserVerificationRequirement=required` (keşfedilebilir kimlik bilgisi + kullanıcı doğrulaması: passkey; e-skylab'ın passkey politikasıyla aynı iki değer). Keycloak bu politikayı yalnız tam haliyle yazar; betik onu canlı realm temsilinin üstüne birleştirip gönderir. Zorunlu eylem `webauthn-register` açık: passkey'i olmayan hesap parolasından hemen sonra bir tane kaydeder (bir kez). Eylem kayıtlı değilse `PROBLEM`, hiçbir şey yazılmaz: akış bağlansaydı passkey'i olmayan herkes konsoldan geri çevrilirdi. |
| Brute force | e-skylab'ınkiyle aynı değerler: `config/account-center-realm-security.json`'un brute force alanları (`bruteForceProtected=true`, `failureFactor=10`, `waitIncrementSeconds=60`, `maxFailureWaitSeconds=900`, `maxDeltaTimeSeconds=43200`, `quickLoginCheckMilliSeconds=1000`, `minimumQuickLoginWaitSeconds=60`, `permanentLockout=false`). Parola politikası master'a yazılmaz. |
| Olaylar | Kullanıcı ve admin olayları açık, ikisi de 30 gün (`eventsExpiration`, realm özniteliği `adminEventsExpiration`), admin olay ayrıntıları açık; uzlaştırıcının e-skylab'daki ayarıyla aynı (§0). Acil hesap postası master'ın `LOGIN` olaylarını okur. Dinleyiciler ve olay türleri yazılmaz. |

`--check` ayrıca **kişi adı basmadan** sayar (servis hesapları sayılmaz):

- master `admin` taşıyan kişi (doğrudan, grup ya da kompozit yoluyla); `KEYCLOAK_MASTER_ADMIN_MAX`'ı
  (varsayılan 3: işletme hesabı + iki acil hesap) geçerse `WARNING`;
- her yaprağın üyesi (doğrudan ya da alt gruptan); `KEYCLOAK_CONSOLE_WRITERS_MAX`'ı (varsayılan 6:
  13 Ekim'in konsol listesi) geçerse `WARNING`;
- bir `<realm>-realm` rolünü doğrudan ya da `/KONSOL/*` dışındaki bir gruptan taşıyan kişi; varsa
  `WARNING`;
- konsol kişileri (`admin` sahipleri ve yaprak üyeleri) ve aralarında passkey'i olmayanlar; varsa
  `WARNING` (bir sonraki girişte kaydederler). Kapatılmış (`enabled=false`) hesap giriş yapamaz;
  ayrı sayılır, passkey sayımına girmez; `admin` ve yaprak sayımlarına girmeye devam eder.

e-skylab tarafının sayımı (K3: `realm-management` taşıyan kişi ve grup 0) `KEYCLOAK_REALM=e-skylab
config/role-groups.sh --audit`'in `audit K3` satırıdır (§26); master oturumuyla aynı konteynerde koşar.

**Bilinen sınır: kcadm'in parola girişi.** Operatör betikleri ve wizard'lar master'a `admin-cli`'nin
parola girişiyle (direct grant) girer; o akış tarayıcı akışı değildir, passkey istemez. Bu bilinçlidir
(geri dönüş konsol açılmasa da çalışır), ama konsol yazıcısının parolası Admin REST'e passkey'siz
token alır. Telafi: master'ın uçları kenarda kapalıdır; yalnız konteynerin içinden ve erişimi
Cloudflare Access ile kısıtlı yönetim adından ulaşılır.

### 34.3 Konsol kişi listesinin değiştirilmesi

Liste master yöneticisinin elindedir; core ve panel değiştiremez.

**Ekleme.**
1. master'da kişiye ayrı bir hesap açılır (Users → Add user; master `admin` verilmez), geçici parola
   ve "Update Password" zorunlu eylemi.
2. Hesap `/KONSOL/E-SKYLAB-YAZICILAR`'a (gerekiyorsa `/KONSOL/SANDBOX-YAZICILAR`'a da) eklenir: Users
   → kişi → Groups → Join group (ya da rol-temizligi F1 wizard'ının konsol üyesi adımı).
3. Cloudflare Access'te yönetim adının politikasına kişinin e-postası eklenir.
4. Kişi ilk girişte parolasını değiştirir ve passkey kaydeder. Kayıt, parolayı bilen herkese açık
   bir ilk kullanım adımıdır: master yöneticisi kaydı kişinin kendisinin yaptığını aynı anda
   (yüz yüze ya da görüntülü) doğrular.
5. `master-console.sh --check`: yaprak üye sayısı bir artar, `without a passkey` sayısı yerinde kalır.

**Çıkarma.** Hesap gruptan çıkarılır ve kapatılır (`enabled=false`); Cloudflare Access'ten e-postası
çıkarılır; hesap 30 gün sonra silinir. **Passkey kaybı:** master yöneticisi kişinin `webauthn`
kimlik bilgisini siler (Users → kişi → Credentials); kişi sonraki girişte yenisini kaydeder (aynı
doğrulamayla). **Eşikler** büyüyen listeyle bilerek değiştirilir (`KEYCLOAK_CONSOLE_WRITERS_MAX`,
`KEYCLOAK_MASTER_ADMIN_MAX`); gerekçesi devir notuna yazılır.

### 34.4 Operatör sırası

Bu değişikliği taşıyan Keycloak sürümü yayımlandıktan sonra (Touch ID kapısı), konteynerde
(`docker exec -it "$(docker ps -q -f name=<keycloak servisi> | head -n 1)" bash`):

```bash
read -r -p 'master realm yöneticisi: ' OPERATOR_USER
/opt/keycloak/bin/kcadm.sh config credentials --config /tmp/kcadm-operator.config \
  --server http://localhost:8080 --realm master --user "$OPERATOR_USER"
/opt/keycloak/config/master-console.sh --kcadm-config /tmp/kcadm-operator.config
/opt/keycloak/config/master-console.sh --kcadm-config /tmp/kcadm-operator.config --apply
/opt/keycloak/config/master-console.sh --kcadm-config /tmp/kcadm-operator.config
rm -f /tmp/kcadm-operator.config
```

İlk kuru koşuda beklenen: brute force, passkey politikası ve olaylar için `would set …`; `would create
the flow konsol-passkey …`; üç client için `would bind the browser sign-in of …`; `/KONSOL` ve iki yaprak
için `would create …` ve `would map 20 role(s) …`. Sayımlar F1'den önce uyarı verir (master `admin`
sahibi eşiğin üstünde, konsol kişilerinin passkey'i yok); bunlar rol temizliğinin konsol adımının (F1) işidir.
Başka bir `WARNING` ya da `PROBLEM` `--apply`'dan önce incelenir. `--apply`'dan sonraki kuru koşu
`check: 0 change(s) pending` der. `--apply`'dan sonra her konsol girişi parola ve passkey ister;
passkey'i olmayan hesap (işletme hesabı dahil) ilk girişte kaydeder.

### 34.5 Geri dönüş

Konsola kimse giremiyorsa (ör. passkey töreni yönetim adının arkasında bozuldu) aynı konteynerde,
kcadm girişinden sonra önce kuru, sonra yazarak:

```bash
/opt/keycloak/config/master-console.sh --kcadm-config /tmp/kcadm-operator.config --remove-override
/opt/keycloak/config/master-console.sh --kcadm-config /tmp/kcadm-operator.config --remove-override --apply
```

Üç client'ın akış ezmesi kalkar (yalnız `konsol-passkey`'i gösteriyorsa), konsol master'ın kendi
tarayıcı akışıyla (yalnız parola) açılır. Akış, gruplar ve realm ayarları kalır; `--apply` (seçeneksiz)
ezmeyi geri koyar. kcadm girişi de olmuyorsa (operatör hesabı brute force kilidinde: en çok 15 dakika
bekleyin; ya da hesap bozuk) §35'teki geçici yönetici yolu kullanılır.

**Harness.** `tests/master-console.sh` (CI işi `master-console`, stok Keycloak, dev modu): eşik ve
dosya hataları girişten önce 2; temiz master'da kuru koşu her değişikliği adlandırır ve yazmaz;
`--apply` akışı, üç ezmeyi, brute force'u (e-skylab'ın değerleri), olayları, passkey politikasını ve iki
yaprağı (20'şer rol, `impersonation` yok) kurar; kuru koşu 0 değişiklik, ikinci `--apply` admin olayı
bırakmaz; master'ın CIBA, PAR ve cihaz kodu ayarları korunur; akışa eklenen Cookie adımı, `DISABLED`
passkey adımı, kalkan ezme, kapatılan `webauthn-register` ve silinen parola adımı geri kurulur,
fazlalar yalnız uyarılır, `/KONSOL` altında varsayılan grup ve kayıtlı olmayan `webauthn-register` 1
ile durur, hiçbir şey yazılmaz; sayımlar kişi adı basmaz, kapatılmış hesap passkey sayımına girmez;
kişilerin kendi token'larıyla yazıcı e-skylab'ı okur ve yazar, `impersonation` ve master'ı okuyamaz,
`view-*` okuyucu okur ve yazamaz; Chromium'da sanal authenticator'la (fiziksel anahtar yok) passkey'siz
hesap parolasından sonra kayda gider ve konsola ulaşır, açık SSO oturumunda konsol parola ve passkey'i
yeniden ister (`prompt=none` → `login_required`; aynı istek ezmesiz bir client'ta kod alır, oturum
canlıdır), kayıtlı passkey olmadan giriş reddedilir (`LOGIN_ERROR`), `view-*` okuyucu konsolu açar;
`--remove-override` önce kuru, sonra üç ezmeyi kaldırır, akış kalır, `--apply` geri bağlar.

## 35. Acil erişim (break-glass): genel kural

Bu bölüm kuralın kendisidir. Sunucu, kullanıcı adları ve kimlik bilgisinin saklandığı yer kulübün iç
runbook'undadır; bu herkese açık depoya yazılmaz.

**Ne zaman acil sayılır.**
- Panel ya da core çalışmıyor ve bekleyemeyecek bir üyelik ya da rol değişikliği gerekiyor (ör. ele
  geçirilmiş bir hesabın yetkisini almak).
- Keycloak'ın kendisi bozuk ya da konsol hesaplarıyla girilemiyor (passkey akışının bozulması dahil).

Sıradan iş acil değildir: panel beklenir.

**Kim.**
- Konsoldan yazanlar: `/KONSOL/E-SKYLAB-YAZICILAR` üyeleri, kendi konsol hesaplarıyla (§34).
- Sunucudan kurtarma yalnız sunucu yöneticisinin işidir: bütün düğümler dururken, aynı imaj ve
  ortamla ayrı, tek seferlik bir konteynerde `kc.sh bootstrap-admin` ile geçici bir yönetici açılır,
  iş bitince silinir. Master'da geçici yönetici kalmadığı (konsolun "temporary admin" uyarısı yok, `is_temporary_admin` taşıyan hesap yok) doğrulanır.

**Acil hesaplar.** master'da kişiye bağlı olmayan iki hesap, master `admin` rolüyle. İkisi de
passkey'le korunur (§34'teki akış). Parola ve passkey'i taşıyan anahtar mühürlü zarfta saklanır,
parolanın bir kopyası OpenBao'dadır. Değer elle kopyalanmaz; gerekiyorsa değeri taşıyan bir betik
kullanılır. OpenBao'ya insan girişi Keycloak'a bağlıdır: Keycloak bozukken OpenBao'daki kopyaya da
ulaşılamayabilir, asıl yedek zarftır.

**Kullanılınca.**
- Acil hesabın master'daki her girişi ADMIN'e posta olarak gider (master'ın `LOGIN`
  olaylarından okunur, bu yüzden master'da olaylar açıktır, §34).
- Aynı gün devir notuna ve ekip sohbetine ne yapıldığı yazılır.
- İş bitince kullanılan hesabın parolası değiştirilir ve yeni bir zarf hazırlanır; açılan zarf yenisi
  hazır olunca imha edilir.

**Yılda bir deneme.** Dönem devri haftasında her acil hesapla bir kez girilir (passkey dahil), salt
okur bir bakış yapılır, çıkılır; ADMIN'e postanın geldiği doğrulanır. Denemenin tarihi iç runbook'a
yazılır.

**Bilinçli sapmalar.**
- Microsoft Entra en az iki acil hesap ister (bizde iki) ve 90 günde bir deneme önerir; bizde deneme
  yılda bir, dönem devriyle.
- Sunucuda tek kişi vardır: Keycloak'ın kendisi bozulursa onarım sunucu yöneticisini bekler. Panel ve
  konsol üzerinden yapılabilen işleri konsol yazıcıları yürütür.

## 36. SkyMail'den SkyNotify'a ad taşıması ([ADR 0091](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md))

Bildirim servisinin Keycloak'taki adları tek pencerede SkyNotify olur. Bu sürümün uzlaştırıcısı ve
SPI'ı (1.29.0) yalnız yeni adları bilir; eski adlı nesneleri `config/skynotify-rename.sh` yerinde
taşır (README "SkyMail'den SkyNotify'a ad taşıması").

| Eski | Yeni |
| --- | --- |
| istemciler `skymail`, `skymail-backend`, `skymail-seed` | `skynotify`, `skynotify-backend`, `skynotify-seed` (uuid, gizli anahtar, service account korunur) |
| roller `skymail:*` | `skynotify:*` (id korunur) |
| gruplar `/ROLLER/SKYMAIL-*` | `/ROLLER/SKYNOTIFY-*` (`display_name_tr`, `description_tr` metinleriyle); ad kuralının 24 karakteri yüzünden `SKYMAIL-TEMPLATES-WRITE` → `SKYNOTIFY-TEMPLATE-WRITE` |
| kapsamlar `skymail-api-audience`, `account-erase-skymail` | `skynotify-api-audience`, `account-erase-skynotify` |
| eşleyiciler (ör. `account-api-skymail-audience`, `included.client.audience=skymail`) | `account-api-skynotify-audience`, `included.client.audience=skynotify` |
| SPI `sky-mail`, ortam `SKY_MAIL_*`, `/run/secrets/sky-mail/` | `skynotify`, `SKYNOTIFY_*`, `/run/secrets/skynotify/` |

Sıra (pencere sihirbazı):
1. Sandbox realm'i (S6): betik `--realm e-skylab-sandbox` önce kuru, sonra `--apply`. İmaj yayını
   yok; sandbox realm'inde uzlaştırıcı koşmaz.
2. Production realm'i (P4): eski imaj ayaktayken betik `--realm e-skylab` önce kuru, sonra
   `--apply`. Ardından tek Keycloak dağıtımı: yeni imaj, `SKYNOTIFY_*` ortamı ve
   `/run/secrets/skynotify/client.secret` bağlaması aynı anda; Touch ID yayın kapısı geçerli. İki
   realm aynı Keycloak'ta olduğundan girişler kısa süre etkilenir.
3. Uzlaştırıcı yeni imajla koşar; taşınmış realm'de yeni bir nesne kurmaz (eşleyiciler adıyla
   bulunur).

Betik eski imajda da koşar (kcadm, JDK ve Jackson yeter); sihirbaz onu çalışan konteynere kopyalar.
Kuru koşu her taşımayı ve taşınan her rolün kullanıcı ve grup sayısını basar; bir PROBLEM satırı
varsa hiçbir şey yazılmaz. Pencereden önce iki realm'de de salt okur kuru koşu önerilir: beklenmeyen
bir nesne (ör. `sky-mail` yazımı, yeni adın zaten var olması) pencereyi durdurmadan önce görülür.

Geri alma (spec §4 geri alma 3): aynı betik `--reverse --apply`, önce eski imaj ve `SKY_MAIL_*`
ortamı dönmeden. Nesneler ve metinler birebir eski hâline döner; id'ler değişmediği için eşlemeler
yerinde kalır.

SkyMail (§37) kurulduktan sonra `skymail` adı yeni üründedir: betik iki yönde de durur (yeni ad başka
nesnede). Bu geri alma yolu o andan sonra yoktur.

## 37. SkyMail: `skymail` giriş istemcisi, rolleri, `skymail-service` ve `skymail-exchange-worker` ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md), [ADR 0104](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md))

SkyMail YK'ya kişisel kulüp adresi (`ad.soyad@yildizskylab.com`, `info@`'nun takma adı) ve ortak
`info@` kutusunu veren üründür: `mail.yildizskylab.com` (sandbox `sandbox-mail.`). Ön yüz
(skymail-frontend, Next.js ve Auth.js) bir BFF'tir; arka uç (skymail-backend) her `/v1` isteğinde
token'ı Keycloak'ın userinfo'suna sorar, `aud`'un `skymail`'i adlandırmasını ister ve rolleri
`resource_access.skymail`'den okur. Keycloak'ta dört şey vardır; hepsini `config/reconcile-account-center.sh`
kurar ve her koşuda geri koyar.

**`skymail` (giriş istemcisi ve API audience'ı).**

| Alan | Değer |
| --- | --- |
| tür | gizli (`publicClient=false`, `clientAuthenticatorType=client-secret`); ad `SkyMail` |
| akışlar | yalnız authorization code (`standardFlowEnabled=true`), `pkce.code.challenge.method=S256`; `implicitFlowEnabled`, `directAccessGrantsEnabled`, `serviceAccountsEnabled` `false`; device grant, CIBA, token exchange kapalı; `frontchannelLogout=false` (Auth.js'te yok); onay ekranı yok |
| kapsam | `fullScopeAllowed=false`, rol kapsamı eşlemesi yok: token yalnız SkyMail'in kendi rollerini taşır (istemcinin kendi rolleri Keycloak'ın süzgecinden her zaman geçer); `realm_access` ve başka istemcinin rolü yok |
| varsayılan kapsamlar | `skymail-api-audience` (tek Audience mapper `skymail-audience`, `included.client.audience=skymail`, yalnız access token ve introspection; `config/skymail-api-audience-mappers.json`); `skymail-core-audience` (aynı biçimde `core-audience`, `included.client.audience=core`; `config/skymail-core-audience-mappers.json`); `basic` (`sub`), `roles` (`resource_access`), `profile` (userinfo'daki ad). `groups` yazan her kapsam yalnız `skymail`'den sökülür, `skymail`'in `groups` yazan mapper'ı silinir (arka uç grup okumaz; YK üyelerini core'dan alır) |
| adresler | `KEYCLOAK_SKYMAIL_UI_ORIGINS` (boşlukla ayrılmış kökenler; varsayılan production `https://mail.yildizskylab.com`, sandbox `https://sandbox-mail.yildizskylab.com http://localhost:3000`): her köken için `<köken>/api/auth/callback/keycloak` yönlendirmesi, web origin ve çıkış dönüşü (`post.logout.redirect.uris`); `rootUrl` ilk köken, `baseUrl` onun kök sayfası; arka kanal çıkışı ilk köken + `/api/auth/backchannel-logout`, `backchannel.logout.session.required=true`. Başka giriş silinir. `http://localhost` yalnız sandbox realm'inde kabul edilir, yoksa koşu hiçbir şey okumadan durur (çıkış 2) |

Beklenen token (YK üyesi): `azp` = `skymail`, `aud` ∋ `skymail`, `resource_access` yalnız
`{"skymail":{"roles":["skymail:addresses","skymail:manage","skymail:use"]}}` (ADMIN üyesi:
yalnız `skymail:addresses`), `realm_access` ve `groups` yok. Rolü olmayan kişi de `aud skymail` alır;
arka uç ona 403 verir.

**Roller.** `skymail` istemcisinde, açıklamalarıyla oluşturulur; Privileged rollerdir
(SkyNotify'ınkilerle aynı kalıp, §25): tam uzlaştırma oluşturur ve tohumsuz olanlar için
`WARNING: skymail roles not yet granted to the Privileged groups: …` yazar; operatörün `core-roles`
adımı bir kez tohumlar ve `skylab.seeded-group-mappings` ile işaretler; sonrası panelindir.

| Rol | Tohum | Not |
| --- | --- | --- |
| `skymail:use` | YK | kendi kulüp adresinin postaları ("Benim postalarım"); yazma rolü |
| `skymail:manage` | YK | `info@` ve sahipsiz posta (ekip kutusu), kulüp adresleri; yazma rolü |
| `skymail:read` | DK | her şeyi salt okur görür, hiçbir şey yazmaz ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md)'nin genel kuralı) |
| `skymail:addresses` | ADMIN, YK | yalnız kulüp adresleri (Adres ver, geri al, bırak, YK'dan çıkış sorusu, Exchange adımları, ayrılanın postasını halefe verme); posta okumaz; yazma rolü |

ADMIN'e posta okuyan rol verilmez (kutu kulübündür, YK yürütür); ADMIN yalnız adresleri yönetir
(`skymail:addresses`; Exchange Online'da alıcı yönetimi ile posta kutusu erişimi
ayrı izinlerdir). `/ROLLER` yaprağı açılmaz: rolleri kökler taşır (izinler yalnız gruplardan gelir: [ADR 0076](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0076-permissions-come-only-from-groups-and-the-console-uses-separate-master-accounts.md)), core'un haber
rolleri gibi; kök dışındaki biri için yaprak ayrı karardır.
`config/dk-read-only.sh` `skymail:use`, `skymail:manage` ve `skymail:addresses`'i yazma, `skymail:read`'i okuma rolü sayar;
`app-assignments` (sapma alarmı) tohumları kod alanı bilir: tohumdan sonra YK ve DK'daki eşleme
panelindir (S2-tohum, BİLGİ), DK'daki yazma rolü ve tohum kümesi dışındaki eşleme sapmadır (S2-fazla).

**`skymail-service` (servis hesabı).** `place-service` sözleşmesi (§20.2): gizli, yalnız client
credentials, `fullScopeAllowed=false`, redirect ve web origin yok; kişi girişi yok. Rol kapsamında ve
servis hesabında üç rol: SkyNotify'ın `skynotify:notifications:send`'i (`POST /v1/notifications`;
`services` sınıfı, artık `core` ve `skymail-service`; §20), SkyNotify'ın `protectedAPI` altındaki `/v1` uçlarının kapısı `skynotify:access`
(onsuz `POST /v1/notifications` 403; `shared` sınıfı, `core` ve `skymail-service`) ve
core'un `members:read`'i (`POST /v1/members/resolve`, `GET /v1/members/yk`; kim Member, YK'da, hesabı
açık; `services` sınıfı, `skymail-service` ve `skynotify-backend`; §20.1). Servis hesabında ayrıca istemcinin kendi
rolü `club-email:write` (bu imajdaki `sky-club-email` uzantısı, `docs/sky-club-email-api.md`;
§20.1; kendi rolü olduğu için rol kapsamı eşlemesi gerekmez). Keycloak yönetim rolü (`realm-management`)
yok. Token: `azp` = `client_id` = `skymail-service`, `aud` ∋ `skynotify` ve `core` (varsayılan `roles`
kapsamının audience resolve'undan; istemcinin kendisi `aud`'a girmez), `resource_access` yalnız
`{"core":{"roles":["members:read"]},"skymail-service":{"roles":["club-email:write"]},"skynotify":{"roles":["skynotify:access","skynotify:notifications:send"]}}`.

**`skymail-exchange-worker` (Exchange işçisi, [ADR 0104](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md)).** skymail-backend'in ikinci imajı
takma adları Exchange'e ekler ve kaldırır; RabbitMQ komutu adres taşımaz (claim check), işçi komutun
kaydını SkyMail'in `/v1` ucundan kendi token'ıyla okur: `GET /v1/exchange-commands/{id}`. Sözleşme
`skymail-service`'inkidir (`reconcile_service_only_client`): gizli, yalnız client credentials
(standard flow, implicit, direct access grants, device, CIBA, token exchange kapalı), `fullScopeAllowed=false`,
redirect ve web origin yok, `realm-management` rolü yok; `CORE_SERVICE_ONLY_CLIENTS`'tadır (servis
rolleri adımı kişi girişini kapalı tutar). Rol kapsamında ve servis hesabında tek rol: `skymail`
istemcisinin `skymail:exchange`'i (`SKYMAIL_API_SERVICE_ROLE_DEFINITIONS`, `services` sınıfı; uygulama
izni, [ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)'in `core-erasure` kalıbı: rol API'nin istemcisinde, çağıranın değil). Privileged rol
değildir (tohum, panel ataması yok); `skymail_name_free` dört rolü SkyMail'in sayar. Token: `azp` =
`client_id` = `skymail-exchange-worker`, `aud` ∋ `skymail` (varsayılan `roles` kapsamının audience
resolve'undan; `skymail-api-audience` eklenmez), `resource_access` yalnız
`{"skymail":{"roles":["skymail:exchange"]}}`, `realm_access` yok. Ayrı istemcidir: Exchange
yetkisini tutan işçinin sırrı yalnız komut kaydı okur, `skymail-service`'in SkyNotify/core/Kulüp e-postası
yetkileri işçiye geçmez.

**Eski adlar.** `skymail` adı [ADR 0091](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md)'den önce SkyNotify'ındı. Realm'de `skymail-backend` ya da
`skymail-seed` istemcisi, ya da `skymail` istemcisinde SkyMail'in rollerinin (Privileged roller,
`skymail:exchange` ve `core-erasure`'ın `skymail:account:erase`'i; `SKYMAIL_ROLE_NAMES`) dışında bir rol varsa (taşıma
yapılmamış realm) SkyMail'in bütün adımları hiçbir şey yazmaz ve
`WARNING: SkyNotify's old names are still in realm … SkyMail's clients … were not touched` der. Temiz
realm'de satır `SkyNotify's old client names in realm …: none (verified)`'dir. Eski adlar varken
`KEYCLOAK_RECONCILE_ONLY=skymail` adımı "reconciled" demez: son satırı `SkyMail not touched:
SkyNotify's old names are still in realm …; rename SkyNotify first (runbook §36)`, çıkış kodu 3'tür.
Tam uzlaştırma aynı satırı sonda bir kez daha yazar ama çıkış kodunu değiştirmez: öteki adımlar
uygulanmıştır, yayının tam uzlaştırması SkyMail'in henüz kullanamadığı bir realm yüzünden durmaz.

**Kim yazar.**
- Tam uzlaştırma (uzlaştırıcı kimliği, `manage-clients`): `skymail`'i diğer giriş istemcilerinden sonra,
  rollerini SkyNotify'ın Privileged rollerinden sonra, `skymail-service`'i ve `skymail-exchange-worker`'ı
  servis rolleri adımından önce kurar; servis rolleri adımı `skymail:exchange`'i oluşturur ve işçinin rol
  kapsamına eşler; servis hesabına rol veremez, uyarır.
- Operatörün `core-roles` adımı: üç rolü tohumlar. `service-roles` adımı: `skynotify:notifications:send`'i ve
  `skynotify:access`'i `service-account-skymail-service`'e verir ve kayıtlarını (`skylab.granted-service-accounts`)
  iki hesapla (`core`'unki ve SkyMail'inki) yazar;
  core'un `members:read`'ini de verir, kaydını iki hesapla (SkyMail'inki ve `skynotify-backend`'inki) yazar;
  istemcinin kendi `club-email:write`'ını da verir, kaydını tek hesapla yazar;
  `skymail:exchange`'i `service-account-skymail-exchange-worker`'a verir, kaydını tek hesapla yazar.
- Sandbox (uzlaştırıcı kimliği yok): hepsini `KEYCLOAK_RECONCILE_ONLY=skymail` operatör adımı yapar:
  istemci, roller (tohumuyla), servis istemcisi, core'un `members:read`'i (rolü yoksa oluşturur; satırın
  tamamı, `skynotify-backend` dahil),
  SkyNotify rolü (`skymail-service`'i adlandıran satırların tamamı, `core`'unki dahil), Exchange işçisi
  ve `skymail:exchange`'i.
  `KEYCLOAK_RECONCILE_CHECK=true` kuru koşudur.

**Beklenen satırlar (yeni realm).**
- Tam uzlaştırma: `client skymail: created`, `client skymail: updated (…)`, `client scope
  skymail-api-audience: created`, `client skymail addresses (https://mail.yildizskylab.com): updated
  (…)`, `Privileged roles of skymail (4): created (skymail:use, skymail:manage, skymail:read,
  skymail:addresses)`, `WARNING: skymail roles not yet granted to the Privileged groups: skymail:use
  skymail:manage skymail:read skymail:addresses …`, `client skymail-service: created`, `role scope of skymail-service: updated
  (+skynotify/skynotify:notifications:send; fullScopeAllowed is false)`, `WARNING:
  skynotify:notifications:send is not yet granted to service account service-account-skymail-service
  by the operator step …`; aynısı `skynotify:access` için (`role scope of skymail-service: updated
  (+skynotify/skynotify:access; fullScopeAllowed is false)` ve `WARNING: skynotify:access is not yet granted
  …`); aynısı core için: `client role members:read of core: created`, `role scope
  of skymail-service: updated (+core/members:read; fullScopeAllowed is false)`, `WARNING: members:read
  is not yet granted to service account service-account-skymail-service by the operator step …` (aynısı
  `service-account-skynotify-backend` için); istemcinin
  kendi rolü için: `client role club-email:write of skymail-service: created`, `role scope of skymail-service:
  unchanged (club-email:write is its own role: it always reaches its token)`, `WARNING: club-email:write is
  not yet granted to service account service-account-skymail-service by the operator step …`; işçi için:
  `client skymail-exchange-worker: created`, `client role skymail:exchange of skymail: created`, `role scope
  of skymail-exchange-worker: updated (+skymail/skymail:exchange; fullScopeAllowed is false)`, `WARNING:
  skymail:exchange is not yet granted to service account service-account-skymail-exchange-worker by the
  operator step …`. Realm'in `groups` yazan varsayılan kapsamı varsa `groups claim of skymail
  (none): updated (-default scope …)`.
- `core-roles` (production): `skymail role skymail:use: seeded once to /UYELER/YK (granted to:
  /UYELER/YK)`, aynısı `skymail:manage`; `skymail role skymail:read: seeded once to /UYELER/DK (granted
  to: /UYELER/DK)`. Kuru koşuda 2 eşleme yazımı (YK'ya iki rol tek istekte, DK'ya bir) ve 3 işaret yazımı.
  `skymail:addresses` (2026-12-06) ayrı tohum kümesidir: `skymail role skymail:addresses: seeded once to
  /ADMIN,/UYELER/YK (granted to: /ADMIN, /UYELER/YK)`; öbür üçü tohumlanmış bir realm'de yalnız bu satır,
  2 eşleme yazımı (ADMIN'e ve YK'ya birer) ve 1 işaret yazımı.
- `service-roles`: `would grant skynotify:notifications:send to service account
  service-account-skymail-service` ve kaydın iki hesapla yeniden yazılması (`would record the grant of
  skynotify:notifications:send (… service-account-core,service-account-skymail-service)`); `would grant
  members:read to service account service-account-skymail-service` ve `would record the grant of
  members:read (… service-account-skymail-service,service-account-skynotify-backend)` (`skynotify-backend`
  rolü henüz taşımıyorsa onun `would grant`'ı da); `would grant skynotify:access to service account
  service-account-skymail-service` ve `would record the grant of skynotify:access (…
  service-account-core,service-account-skymail-service)` (`place-service` olan realm'de kayıt onu da adlandırır,
  §20.2); `would grant club-email:write to service account
  service-account-skymail-service` ve `would record the grant of club-email:write (…
  service-account-skymail-service)`; `would grant skymail:exchange to service account
  service-account-skymail-exchange-worker` ve `would record the grant of skymail:exchange (…
  service-account-skymail-exchange-worker)`. Bu yayından önce koşmuş bir realm'de (production)
  rol ve rol kapsamı eşlemesi yayının tam uzlaştırmasıyla gelir (`role scope of skymail-service: updated
  (+skynotify/skynotify:access; …)`); operatör adımında yalnız henüz verilmemiş rollerin satırları yenidir
  (Kulüp e-postası ve SkyMail bildirimi yayınında `club-email:write`'ın ve `skynotify:access`'in ikişer satırı; işçinin
  yayınında `skymail:exchange`'in iki satırı, istemci, rol ve rol kapsamı eşlemesi o yayının tam
  uzlaştırmasından), başka `would grant` çıkarsa uygulamadan önce durulur.
- İkinci koşular: hepsi `unchanged`; servis hesabı satırı `unchanged (granted by the operator step at …)`.
- `skymail` adımının kuru koşusu yeni realm'de istemciyi "kurar" ama sonra rolleri ve servis rolünü
  `WARNING: client … does not exist` ile atlar (istemci kuru koşuda yok); uygulayan koşu
  `applied 13 grant change(s)` (üç rol için rol kapsamı ve servis hesabı; `club-email:write` için rolün
  oluşturulması, verilmesi ve kaydı; `skymail:exchange` için rolün oluşturulması, işçinin rol kapsamına
  eşlenmesi, verilmesi ve kaydı), ikinci koşu `applied 0 grant change(s)`.
  Adım `core`'un da tuttuğu satırı yönettiği için `NOTE: service account service-account-core also holds
  the skynotify roles …` satırı beklenendir.

**Sır ([ADR 0049](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0049-secrets-live-in-openbao-and-services-hold-references.md)) ve dağıtım.** Üç istemcinin sırrını Keycloak üretir; uzlaştırıcı okumaz, yazdırmaz
(harness sınar). Taşıma operatör adımıdır (`core-erasure` ve `core-news-publisher` kalıbı, §20.3): sır
admin API ile okunur ve yalnız borudan OpenBao'ya yazılır; Dokploy'a değer değil referans girer.
skymail-frontend: `KEYCLOAK_CLIENT_ID=skymail`, `KEYCLOAK_CLIENT_SECRET` (OpenBao referansı),
`KEYCLOAK_ISSUER` realm adresi, `AUTH_URL` sitenin adresi. skymail-backend: `KEYCLOAK_CLIENT_ID=skymail`
(audience ve roller), servis hesabı için `skymail-service`'in kimliği ve sırrı (adlarını arka ucun
bildirim bileti kesinleştirir). Exchange işçisi: `skymail-exchange-worker`'ın kimliği ve sırrı (adlarını
işçinin bileti kesinleştirir; sır yukarıdaki gibi borudan OpenBao'ya taşınır, işçinin Dokploy
ortamına referansı girer; ikisi de operatör adımıdır). Gece rotasyonu ([ADR 0050](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0050-secrets-rotate-nightly-and-database-logins-alternate.md)) `keycloak` sınıfını ad
listesiyle tanır; sırlar o listeye eklenmeden otomatik dönmez (rotasyon betiği).

**Doğrulama.** Admin Console → Clients → `skymail` → Client scopes → Evaluate → YK üyesi: access
token yukarıdaki biçimdedir; DK üyesi için `skymail:read`, ADMIN üyesi için yalnız `skymail:addresses`. `skymail-service` için kullanıcı
`service-account-skymail-service`, işçi için `service-account-skymail-exchange-worker`.

**Geri dönüş.** Admin Console → Clients → `skymail` (ya da `skymail-service`, `skymail-exchange-worker`) → Enabled kapalı: giriş
ya da token alınamaz. İstemci silinmez: kodda kaldıkça tam uzlaştırma yeniden kurar ve bir sonraki
yayın `enabled=true`'yu geri koyar. Kalıcı geri dönüş istemcileri ve satırlarını koddan çıkaran
sürümdür; tohumlanmış eşlemeler panelden kaldırılır.

Harness (`tests/skymail-client.sh`, `run-integration.sh`'tan): ilk tam koşu üç istemciyi ve rolleri
yukarıdaki sözleşmede kurar ve uyarır; sırlar çıktıda yok. `core-roles` sonrası YK üyesinin gerçek
girişi (PKCE, istemci sırrı) `aud skymail`, yalnız iki YK rolü, `realm_access` ve `groups` yok;
userinfo aynı `sub`'la cevap verir; Privileged dışı kişi rol almaz. `service-roles` sonrası
`skymail-service` token'ı yalnız `skynotify:access`, `skynotify:notifications:send`, core'un `members:read`'ini ve
kendi `club-email:write`'ını taşır (`aud` ∋ `core`); `members:read`'i ve `club-email:write`'ı başka kullanıcı,
grup, bileşik rol ya da varsayılan rol taşımaz (`members:read`'i yalnız `skynotify-backend`'in servis hesabı da
taşır, §20.1), öbür servis token'ları taşımaz (`members:read`'i `skynotify-backend`'inki de taşır); servis hesabının
`realm-management` rolü yoktur. `skymail-exchange-worker` token'ı `azp` = `client_id` = işçi, `aud` ∋
`skymail`, `resource_access` yalnız `skymail:exchange`, `realm_access` yok; rolü başka kullanıcı, grup,
bileşik rol ya da varsayılan rol taşımaz, öbür servis token'ları taşımaz; işçinin servis hesabında
başka istemci rolü ve `realm-management` rolü yoktur. `tests/sky-club-email-contract.sh` uzantının sözleşmesini aynı token'la sınar. Eski bir SkyNotify adı varken
`skymail` adımı yazmaz. İstemciler silinip `skymail` adımı koşulunca kuru koşu hiçbir şey yazmaz,
uygulayan koşu her şeyi uyarısız kurar, ikinci koşu 0 değişiklik ve 0 admin olayı.
`tests/check-app-assignments-drift.sh` sapma alarmının üç role bakışını Keycloak'sız sınar.

## 38. Birincil e-postası kulüp alan adında olan hesap: zorunlu değişim

[ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md)'ün 2026-12-03 eki (karar 7): kulüp alan adı (`yildizskylab.com` ve alt alan adları,
`ClubEmail.isClubDomain`) birincil e-posta olamaz. Kuraldan önce böyle kalmış hesapta değer silinmez;
kişi bir sonraki girişinde, başka her sayfadan önce "Birincil e-postanı değiştir" sayfasını görür.
Neden: birincil adresin hesap postaları (sıfırlama bağlantısı, kodlar, güvenlik bildirimleri) kulübün
ortak kutusuna düşer, oradaki herkes okur.

### Nasıl çalışır

SPI 1.31.0'daki `sky-club-primary` gerekli eylemi (`com.skylab.account.ClubPrimaryChange`).
`evaluateTriggers` her girişte (parola, passkey, giriş kodu, YTÜ, başka uygulamanın SSO girişi)
çalışır; birincil e-posta kulüp alan adındaysa eylemi kullanıcıya değil giriş oturumuna ekler. İşaret
yazılmaz; birincil alan dışına çıkınca tetik tutmaz, sayfa bir daha gelmez. Servis hesabına çıkmaz.
Keycloak 26.7.4 bir girişin gerekli eylemlerini (kullanıcınınkiler ve oturumunkiler birlikte) öncelik
sırasıyla koşar (`AuthenticationManager.getApplicableRequiredActionsSorted`); eylem realm'in en düşük
önceliğini alınca ilk gelir. Keycloak'ın kendi gerekli eylemleri gibi: `prompt=none` pasif giriş
`interaction_required` ile, doğrudan parola izni (direct grant) "Account is not fully set up" ile
biter; `kc_action` ondan sonra koşar. `kc_action` ile istenemez.

Sayfa:

- Seçenekler: Hesap Merkezi'nin seçtireceği adresler (`EmailResource.choosePrimary` = `APPLY`):
  Doğrulanmış YTÜ hesabının okul e-postası ve kanıtlı kişisel e-posta, ikisi de kulüp alan adı
  dışında. Seçilen adres Hesap Merkezi'nin yazımıyla (`PrimaryEmail.write`: kilit altında son
  sahiplik denetimi, `emailVerified=true`, `UPDATE_EMAIL` olayı) birincil olur, giriş sürer.
  Seçenekler ayrı bir formdadır: adres alanında Enter kodu gönderir, kod alanında Enter doğrular;
  Enter hiçbir zaman bir seçeneği seçmez.
- Yeni kişisel e-posta: adres → 6 haneli kod; ilk YTÜ girişi önerisinin kuralları ve bütçeleri
  (`SignInPersonalEmail`: üniversite ve kulüp alan adı reddi, oturum başına 3, adres başına saatte 3,
  IP sınıfı 100, realm 200; başka hesabın adresi bütçe düşüldükten sonra `email_taken`). Doğru kodda
  adres kanıtlı kişisel e-posta olur ve hemen birincil yapılır. Ret sırası: kişinin kendi birincili
  `own_address`; üniversite ve kulüp alan adı kimin olursa olsun `email_school_domain` /
  `email_club_domain` (kişinin kendi okul adresi de); kanıtlı kişisel e-postası `own_address`. Hesapta
  duran ama hiç kanıtlanmamış kişisel e-posta (`personalEmailVerifiedAt` yok) reddedilmez, koduna
  gider: kanıtlanınca birincil olur.
- "Şimdilik geç" yok: başka her POST (`skip`, boş, `cancel-aia`) sayfayı yeniden gösterir. Kulüp
  adresi sayfada hiç görünmez (yazılan kulüp adresi de geri basılmaz).
- Çıkış yolu "Farklı bir hesapla giriş yap" bağlantısıdır (Keycloak'ın `login-actions/restart`'ı,
  Microsoft'un "Use a different account"ı): bu girişi ve oturumunu bitirir, ilk ekrana döner; adım bu
  hesabın bir sonraki girişinde yine çıkar.

Adımdan önceki yollar kulüp kutusuna posta göndermez (`ClubPrimaryChange.due`, adım açık ya da kapalı):
- "Şifremi unuttum" (`sky-reset-credentials-choose-user`): kişi seçilmez, sayfa yine "gönderdik" der
  (olay `INVALID_EMAIL`, `reason=club_domain_primary`); form, SSO çerezi ve eylem jetonu yollarının hepsi.
- Giriş kodu: okul e-postasına (doğrulanmış YTÜ hesabı), yoksa kanıtlı kişisel e-postaya gider, ikisi de
  yoksa hiçbir yere; sayfa aynıdır. Kod kulüp adresini doğrulanmış saymaz.
- Sudo e-posta kodu: sunulmaz (`sudoEmailCodeAvailable=false`, gönderim `409`).
- Giriş kodu hiçbir yere gitmeyince olay `LOGIN_ERROR`, `sky_email_code=club_domain_primary`.
- Bağlantılı başka Keycloak postası (e-posta doğrulama, yöneticinin "eylemleri gönder" postası, IdP bağlama)
  gönderici düzeyinde gitmez (`SkyNotifyEmailSenderProvider`): ne SkyNotify ne SMTP; çağıran gönderildi
  sanır, günlükte tek satır `skynotify_withheld reason=club_domain_primary template=...`. Bağlantısız
  güvenlik bildirimleri gider.
- Destek: kulüp alanlı birincili olan, doğrulanmış YTÜ bağı ve kanıtlı kişisel e-postası olmayan, parolasını
  unutmuş kişi kendi başına giremez (sayfa yine "gönderdik" der). Yönetici kişinin kimliğini doğrulayıp
  Keycloak yönetim konsolunda birincil e-postayı kişinin kendi adresine çevirir; sonra "Şifremi unuttum"
  çalışır. Prod'da böyle hesap yok (2026-12-04 sayımı); yeni yazımları #204 engeller.

Olaylar: `CUSTOM_REQUIRED_ACTION`, `custom_required_action=sky-club-primary`, ayrıntı
`sky_club_primary` = `shown`, `code_sent`, `school`, `personal`, `added` (ve kodun hataları); seçimde
ayrıca `UPDATE_EMAIL` (`previous_email`, `updated_email`). Tema sayfası `sky-club-primary.ftl`
(`theme/src/login/ClubPrimary.tsx`), temasız realm için SPI'nın yedek şablonu
(`theme-resources/templates/sky-club-primary.ftl`).

### Uzlaştırıcı

Bayrak `KEYCLOAK_CLUB_PRIMARY_CHANGE` (§23 ve §24'ün ortak işlevi): `keep` (varsayılan) dokunmaz,
yalnız bildirir ve eylem ilk değilse uyarır; `on` eylemi kaydeder (imaj sunmuyorsa hiçbir şey yazmadan
durur), açar, `defaultAction=false` tutar ve önceliğini realm'in öteki bütün gerekli eylemlerinin
(açık ya da kapalı) altına koyar, geri okur; `off` kapatır. Tam uzlaştırmada en son gerekli eylem
adımı olarak (kayıt sonrası seçimler ve "açık kalsın mı?"dan sonra) ve tek başına
`KEYCLOAK_RECONCILE_ONLY=club-primary` operatör adımında çalışır. Uzlaştırıcı kimliğinin
`manage-realm` rolü yeter. Satırlar:

- `[reconcile] club-domain Primary e-mail required action: unchanged (not registered; KEYCLOAK_CLUB_PRIMARY_CHANGE=on registers and enables it)`
- `[reconcile] club-domain Primary e-mail required action: updated (registered and enabled)` (ilk `on`)
- `[reconcile] club-domain Primary e-mail required action order: updated (priority -> N, before every other required action)` (`on`)
- `[reconcile] club-domain Primary e-mail required action order: unchanged (priority N, before every other required action)`
- `[reconcile] WARNING: the club-domain Primary e-mail step does not run first (…); KEYCLOAK_CLUB_PRIMARY_CHANGE=on puts it first` (`keep`, sıra bozulmuşsa)
- `[reconcile] club-domain Primary e-mail required action: updated (enabled=true -> disabled)` (`off`)

### Üretim sırası

1. SPI 1.31.0'ı ve yeni tema sayfasını taşıyan imaj yayımlanır. Tema değiştiği için yayın Touch ID
   kapısından geçer. İmaj ve bayraksız tam uzlaştırmalar adımı açmaz.
2. Sandbox önce, §22'deki operatör oturumuyla:

   ```bash
   docker exec -e KEYCLOAK_ADMIN_URL=http://127.0.0.1:8080 -e KEYCLOAK_REALM=e-skylab-sandbox \
     -e KEYCLOAK_RECONCILE_ONLY=club-primary -e KEYCLOAK_RECONCILE_KCADM_CONFIG=/tmp/fbl-kcadm.config \
     -e KEYCLOAK_CLUB_PRIMARY_CHANGE=on "$kc" /opt/keycloak/config/reconcile-account-center.sh
   ```

   Beklenen: `updated (registered and enabled)` ve `order: … before every other required action`.
3. Canlı: aynı komut `KEYCLOAK_REALM=e-skylab` ile; sonra `docker exec "$kc" rm -f /tmp/fbl-kcadm.config`.
   Kulüp alanlı birincil hiç yoksa da açılır (yönetici yazımı ya da içe aktarma yeni bir tane bırakabilir).
4. Sonraki tam uzlaştırmalar (`keep`) eylemi olduğu gibi bırakır, sıra bozulursa uyarır.

### Geri dönüş

`KEYCLOAK_CLUB_PRIMARY_CHANGE=off` eylemi kapatır; Keycloak kapalı eylemi giriş oturumundaki listeden
de atlar, giriş sayfasız biter. 1.31.0'dan eski bir imaja dönülecekse ÖNCE `off` koşulur. Acil yol
(her imajda): Admin Console → Authentication → Required actions → "SKY LAB Primary e-mail off the
club domain" → Enabled kapalı. Yazılmış birincil ve kişisel e-postalar kalır (Hesap Merkezi'ndekiyle
aynı kayıt).

### Harness

`tests/club-primary-change.sh` (CI'da `club-primary-change` işi): stok Keycloak dev kipinde, SPI jar'ı,
üretimin User Profile'ı, Mailpit; sayfa SPI'nın yedek şablonudur. Sınananlar: `keep` kaydetmez,
kulüp alanlı birincil sayfasız girer, bilinmeyen bayrak durur; `on` uzlaştırıcı kimliğiyle kaydeder,
açar ve ilk sıraya koyar, ikinci `on` değiştirmez, geri itilince `keep` uyarır ve `on` düzeltir;
`on`'dan önce açılmış oturumun çerezle (parolasız SSO) girişi de sayfayı görür; parola
girişinden sonra sayfa kişinin kendi `CONFIGURE_TOTP`'sinden önce gelir, kulüp adresini göstermez,
seçenekler ayrı formdadır (adres formunun ilk düğmesi `send`, kod formununki `verify`), atlama yok (`skip`, boş, `cancel-aia` POST'ları sayfayı geri getirir, birincil değişmez); okul e-postası
seçilince doğrulanmış birincil olur (`UPDATE_EMAIL`, `school` olayı), sonraki giriş sayfasız; kanıtlı
kişisel e-posta seçilir, YTÜ bağı olmayan okul adresi sunulmaz; seçeneksiz kişide kulüp adresi
reddedilir ve geri basılmaz, yeni adrese kod gider, doğru kod adresi kanıtlı kişisel ve birincil
yapar; kulüp alanı dışındaki birincil sayfa görmez; `off` kapatır, kulüp alanlı birincil yine
sayfasız girer, `keep` kapalı bırakır. Kod hataları, bütçeler, araya giren sahiplik ve tetiğin
kendisi birim testindedir (`ClubPrimaryChangeTest`, `PersonalEmailOfferTest`); tema sayfası
`ClubPrimary.test.tsx`, `Template.test.tsx` ve görsel temeller (`sky-club-primary-{desktop,mobile}`).

## 39. API belge sayfası: `api-docs` giriş istemcisi ([ADR 0102](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0102-the-api-reference-lives-at-the-api-root-and-each-service-serves-its-own-openapi-document.md) karar 9)

API belge sayfası (`api.yildizskylab.com` kökü, sandbox `sandbox-api.`) statik bir sayfadır; "Dene"
düğmesi core ve SkyNotify uçlarını kişinin kendi token'ıyla çağırır. Sayfa sır tutmaz, bu yüzden
istemci public'tir (tarayıcı uygulamaları için OAuth 2.0, RFC 9700). İstemciyi
`config/reconcile-account-center.sh` (`reconcile_api_docs_client`) kurar ve her koşuda geri koyar.

| Alan | Değer |
| --- | --- |
| tür | public (`publicClient=true`); ad `API belge sayfası` |
| akışlar | yalnız authorization code (`standardFlowEnabled=true`), `pkce.code.challenge.method=S256`; `implicitFlowEnabled`, `directAccessGrantsEnabled`, `serviceAccountsEnabled` `false`; device grant, CIBA, token exchange kapalı; `frontchannelLogout=false`; onay ekranı yok (birinci taraf sayfa) |
| adresler | yönlendirme yalnız sayfanın kökü, tam eşleşme (`https://api.yildizskylab.com/`, sandbox realm'inde `https://sandbox-api.yildizskylab.com/`); çıkış dönüşü (`post.logout.redirect.uris`) aynı adres; web origin yalnız aynı köken (`+` değil); `rootUrl` köken, `baseUrl` kök sayfa. Başka giriş silinir |
| kapsam | `fullScopeAllowed=false`; rol kapsamında core'un ve `skynotify`'ın bütün rolleri, başka hiçbir şey: token kişinin bu iki API'deki kendi rollerini taşır, yeni hak doğmaz; `realm_access` ve başka istemcinin rolü yok. Servis hesabı rolleri de kapsamdadır ama kişide bulunmaz: uygulama izni isteyen uçlar kişinin token'ına 403 verir ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)) |
| varsayılan kapsamlar | `api-docs-api-audience` (iki Audience mapper: `core` ve `skynotify`, yalnız access token ve introspection; `config/api-docs-api-audience-mappers.json`): iki API'de rolü olmayan kişi de iki audience'ı alır. `api-docs-groups` (SPI'nin grup aşımı mapper'ı, eşik 30, tam yol, yalnız access token ve introspection; `config/api-docs-groups-mappers.json`): core ekip haklarını `groups`'tan okur; 30 yolu aşan kişide token `groups` yerine aşım işaretini (`_claim_names.groups`) taşır, core grupları Keycloak'tan okur ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md)), token [ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md)'in 4 KiB sınırında kalır. `basic`, `roles`, `profile`, `email` (core'un ilk istekte açtığı hesap adı ve adresi okur). `groups` yazan başka her kapsam (Keycloak'ın `microprofile-jwt`'si) yalnız `api-docs`'tan sökülür |
| `offline_access` | ne varsayılan ne isteğe bağlı kapsam: sayfa çevrimdışı token alamaz (`scope=offline_access` isteği `invalid_scope`) |
| token ömrü | realm'inki; istemciye özel süre yok |

Forms ve inscribed eklenmez: sahipleri sayfada yer alıp almayacağına karar verir. Yönetici token'ı
isteyen uçlar ([ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md), [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md)) sayfadan denenemez; sayfa için ayrı yetki açılmaz.

**Kim yazar.** Tam uzlaştırma (uzlaştırıcı kimliği, `manage-clients`) istemciyi core ve SkyNotify
rollerini oluşturan bütün adımlardan sonra, yönetim panelinin adımından önce kurar; kodla oluşturulan
ya da elle eklenen yeni bir core/SkyNotify rolü sonraki koşuda kapsama girer. Sandbox'ta (uzlaştırıcı
kimliği yok) `KEYCLOAK_RECONCILE_ONLY=api-docs` operatör adımı yapar; `KEYCLOAK_RECONCILE_CHECK=true`
kuru koşudur.

**Beklenen satırlar (yeni realm).** Kuru koşuda: `would kcadm create clients (-s clientId=api-docs
-s enabled=true -s protocol=openid-connect -s publicClient=true …)`, `client api-docs: created`,
`client api-docs (https://api.yildizskylab.com/): updated (…)`, `client scope api-docs-api-audience:
created`, `client scope api-docs-groups: created`, `groups claim of api-docs (only api-docs-groups):
…`, `role scope mappings of api-docs (every role of core, skynotify): updated (+core/… +skynotify/…)`,
`default client scopes of api-docs (basic roles profile email): …`; uygulayan koşuda ayrıca `client
scopes of api-docs without offline_access: updated (-optional:offline_access)` (kuru koşuda istemci
yok, realm'in varsayılan kapsamları henüz bağlanmamıştır). Operatör adımının son satırı `API docs
client is checked; nothing was written (N write(s) withheld).` ya da `API docs client is reconciled.`
İkinci koşu: hepsi `unchanged`.

**Beklenen token.** `azp` = `api-docs`, `aud` = `["core","skynotify"]`, `resource_access` yalnız
`core` ve `skynotify` (kişinin kendi rolleri), `groups` tam yollar (30'a kadar), `realm_access` yok;
ID token'da `groups` yok.

**Doğrulama.** Admin Console → Clients → `api-docs` → Client scopes → Evaluate → bir YK üyesi: access
token yukarıdaki biçimdedir. Sandbox'ta sayfanın "Dene" girişi `sandbox-api.` üzerinden yapılır.

**Geri dönüş.** Admin Console → Clients → `api-docs` → Enabled kapalı: giriş yapılamaz, sayfa yalnız
belge olarak kalır. İstemci silinmez: kodda kaldıkça tam uzlaştırma yeniden kurar ve bir sonraki yayın
`enabled=true`'yu geri koyar. Kalıcı geri dönüş istemciyi koddan çıkaran sürümdür.

Harness (`tests/api-docs-client.sh`, `run-integration.sh`'tan): ilk tam koşu istemciyi yukarıdaki
sözleşmede kurar; elle eklenen bir SkyNotify rolü sonraki koşuda kapsama girer; YK üyesinin gerçek
girişi (PKCE, sırsız) `aud` core ve skynotify, yalnız kendi core ve SkyNotify rolleri (SkyMail'inki
değil) ve grup yolları; rolü olmayan kişi iki audience'ı rolsüz alır. PKCE'siz istek, başka
yönlendirme, implicit akış, `offline_access`, parola, client credentials ve device grant reddedilir.
30 grup yolunda YK rolleriyle token en çok 4096 bayttır ve 30 yolu taşır; 31. yolda aşım işareti
gelir. Operatör adımının kuru koşusu hiçbir şey yazmaz, uygulayan koşu uyarısız kurar, ikinci koşu
0 değişiklik ve 0 admin olayı.
