# İstemciler ve operatör betikleri

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

## `keycloak-mailer` istemcisi

Keycloak postalarını SkyNotify'dan gönderen gizli `keycloak-mailer` service-account istemcisini (standard flow ve
direct grant kapalı, `fullScopeAllowed=false`, `roles` varsayılan kapsamı,
`skynotify` istemcisinin `skynotify:access` ve `skynotify:mails:send` rolleri service
account'ta ve scope mapping'de) operatör, imajdaki idempotent
`config/create-mailer-client.sh` betiğiyle oluşturur (varsayılan kuru koşu,
`--apply`; yönetici parolası kcadm'ın kendi prompt'una yazılır,
`KEYCLOAK_MAILER_ADMIN_PASSWORD` yalnız `SKY_HARNESS=1` ile kabul edilir;
`skynotify` rolleri yoksa uyarır, asla oluşturmaz). Uzlaştırıcı kimliğine kullanıcı
yetkisi verilmediği için uzlaştırıcı bu istemciyi yalnız doğrular: yoksa
uyarı ve çalıştırılacak komut, bayraklar yanlışsa hata, service account
rolleri okunamıyorsa uyarı. Gizli anahtarı Keycloak üretir; hiçbir betik
yazdırmaz, ops `kcadm get clients/{id}/client-secret` ile okur (runbook §6).

## Kimlik korumaları

Uzlaştırıcının kimliği kullanıcı ve kimlik sağlayıcısı yetkisi taşımadığı için
üç kimlik korumasını operatör `config/identity-guardrails.sh` ile uygular
(aynı kuru koşu / `--apply` / kcadm prompt düzeni,
`KEYCLOAK_GUARDRAILS_ADMIN_PASSWORD` yalnız `SKY_HARNESS=1` ile): `core`
istemcisinin dört `certificate:*` rolü yoksa oluşturulur (core artık rol
oluşturmaz, yalnız okur); YTÜ Microsoft IdP'si `OBS`'nin `department mapper`
eşlemesi `syncMode=FORCE` olur ve SPI'daki `microsoft-department-mapper`
bölümü her girişte Microsoft Graph'tan yeniler; `service-account-core`'dan
`realm-management/manage-clients` kaldırılır, diğer rolleri kalır ([ADR 0048](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0048-skyapp-to-web-handoff-lives-in-keycloak.md):
bu rol core'a her istemcinin yönlendirme adreslerini ve gizli anahtarlarını
yeniden yazma gücü verir). Entegrasyon testi kuru koşu → uygulama → yazmayan
ikinci koşuyu ve core token'ının rolleri okuyup rol oluşturamadığını doğrular
(runbook §8).

## Eski birincil adresin kişisel e-posta olarak devralınması (A1c)

A1c için operatör `config/adopt-legacy-personal-email.sh` ile v2'den önce
konmuş, okul adresi olmayan ve Keycloak'ın link ile doğruladığı birincil
adresleri bir kereye mahsus kişisel e-posta olarak devralır (aynı kuru koşu /
`--apply` / kcadm prompt düzeni, `KEYCLOAK_LEGACY_EMAIL_ADMIN_PASSWORD` yalnız
`SKY_HARNESS=1` ile; çıktı yalnız sayı). Kayıt `email/confirm`'ünkiyle aynıdır
ve aynı SPI koduyla (`PersonalEmailProof`) yazılır; birincil değişmez.
Doğrulanmamış, okul alan adındaki, başkasında olan ya da iki kişiye düşecek
adresler yalnız sayılır. Entegrasyon testi ayrı bir realm'de kuru koşu →
uygulama → yazmayan ikinci koşuyu doğrular (runbook §10).

## Hesap silme istemcisi `core-erasure` ([ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md))

Hesap silmede ([ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md)) core, SkyNotify, CMS, Forms ve SkyMail'e ayrı bir gizli service
account istemcisinden, `core-erasure`'dan aldığı token'larla gider. Operatör
istemciyi, dört isteğe bağlı `account-erase-*` kapsamını ve dört erase rolünü
(`skynotify:account:erase`, `cms:account:erase`, `skyforms:account:erase`,
`skymail:account:erase`)
imajdaki idempotent `config/create-erasure-client.sh` ile kurar (aynı kuru koşu /
`--apply` / kcadm prompt düzeni, `KEYCLOAK_ERASURE_ADMIN_PASSWORD` yalnız
`SKY_HARNESS=1` ile). İstemcide `fullScopeAllowed=false` ve doğrudan scope
mapping yoktur; bir rol token'a yalnız onu eşleyen kapsam istendiğinde girer,
böylece bir servise giden token başka bir servisin erase rolünü taşımaz.
Varsayılan kapsamlar `basic` (`sub`) ve `roles`'tür. Uzlaştırıcı istemciyi yalnız
doğrular. Secret'ı OpenBao'ya ve core'un ortamına operatör sihirbazı
taşır (runbook §11).

## inscribed CMS rolleri ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md))

CMS inscribed'a geçerken ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md)) operatör site istemcilerinde (`frontend-main`,
`frontend-arge` ve admin panelinin istemcisi: `admin`, sandbox'ta `superadmin`)
inscribed'ın rollerini imajdaki idempotent `config/inscribed-cms-roles.sh` ile kurar
(varsayılan `--check`, `--apply`; kcadm prompt düzeni ya da `--kcadm-config`):
`content:read`, `content:write`, `schema:sync` rolleri; iki sitede ayrıca `cms:access`
(ilk ikisini içeren bileşik rol; sitelerin editör arayüzü ona bakar) ve `client:admin`;
istemcinin kendi rollerini düz `roles` claim'i olarak yalnız access token'a yazan
`inscribed-roles` mapper'ı; access token'da tam yollu `groups` yoksa `inscribed-groups`;
service account'lara `content:read` + `schema:sync`. Hiçbir gruba ya da kişiye rol
vermez: grup → istemci rolü eşlemeleri SKY LAB admin panelinden yapılır; betik hangi
grubun hangi rolü taşıdığını raporlar, kişiye doğrudan atamayı uyarır, varsayılan rol
ya da grupta CMS rolünü sorun sayar. `--post-cutover` (yalnız geçiş gecesi)
`frontend-main` service account'undan `cms:access`'i alır. Başka bir `roles` ya da tam
yolsuz `groups` yayıcısını raporlar, dokunmaz. Uzlaştırıcı bunu doğrulamaz. Üretimde
operatör sihirbazı koşar; harness
`tests/inscribed-cms-roles.sh` tek başına çalışır (runbook §12).

## Sandbox site istemcisi `frontend-arge`

Sandbox realm'inde (`e-skylab-sandbox`) site istemcisi yoktu; sandbox arge girişsiz
çalışıyor, editörü denenemiyordu. Operatör `frontend-arge`'ı imajdaki idempotent
`config/sandbox-site-clients.sh` ile kurar (varsayılan `--check`, `--apply`; kcadm prompt
düzeni ya da `--kcadm-config`). İstemci production'dakinin biçimindedir: gizli, standard
flow ve service account açık, implicit ve direct grant kapalı, `fullScopeAllowed=false` (uzlaştırıcı
production'dakini de daraltır, runbook §21);
redirect `https://sandbox-arge.yildizskylab.com/*`, web origin ve post-logout adresi aynı
host (istemcideki başka adresler korunur). Access token'a `skycms` audience'ı, realm'de
`core` istemcisi varsa uzlaştırıcının biçimindeki `frontend-arge-core-audience` kapsamı ve
tam yollu `groups` gelir. `e-skylab-sandbox` dışındaki her realm'i girişten önce reddeder;
`skycms` istemcisi yoksa hiçbir şey yazmaz. `frontend-main` kurulmaz: sandbox'ta ana site
uygulaması yok. CMS rolleri ardından `inscribed-cms-roles.sh` ile gelir. Sunucuda
operatör sihirbazı ikisini koşar; secret'ı
OpenBao'ya arge'nin kurulum sihirbazı taşır. Harness
`tests/sandbox-site-clients.sh` tek başına çalışır (runbook §13).

## Place istemcisi ([ADR 0060](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0060-place-login-mode-is-configurable-and-roles-come-from-keycloak.md))

Place'in backend'i ([ADR 0060](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0060-place-login-mode-is-configurable-and-roles-come-from-keycloak.md)) e-skylab girişini kendisi yürütür: realm `e-skylab`'ın gizli
istemcisi `place`'tir. Operatör istemciyi idempotent `config/create-place-client.sh` ile kurar
(varsayılan `--check`, `--apply`; kcadm prompt düzeni ya da `--kcadm-config`): yalnız standard
flow, PKCE `S256` zorunlu, `fullScopeAllowed=false`, front-channel logout kapalı, dönüş adresi
tam olarak `https://place-api.yildizskylab.com/api/auth/eskylab/callback`, web origin yok;
`place:admin` ve `place:moderator` client rolleri (kimseye verilmez, admin panelinden verilir);
`schoolEmail`'den `school_email` claim'i ve `resource_access.place.roles` (ID token, access token,
userinfo). Place grup okumaz ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md)): grup verisi yazan varsayılan ya da isteğe bağlı
kapsamlar (`microprofile-jwt` dahil) istemciden ayrılır. `school_email`'in tek kaynağı
istemcinin kendi mapper'ıdır: bu claim'i yazan kapsamlar da (production'da elle eklenmiş
mapper'ıyla `profile`) yalnız `place`'ten ayrılır; realm kapsamı ve öteki istemciler
değişmez. `e-skylab` dışındaki her realm'i girişten önce reddeder. Uzlaştırıcı bu istemciyi
yönetmez; imaj yayını gerekmez. Sunucuda
operatör sihirbazı koşar ve secret'ı doğrudan OpenBao'ya taşır.
Harness `tests/place-client.sh` tek başına çalışır (runbook §14).

## Forms → SkyNotify izinleri

Forms (forms-backend) SkyNotify'dan tek tek posta gönderir (`POST /v1/mail_tasks/single`); SkyNotify
token'daki `resource_access.skynotify.roles`'ta `skynotify:access` ve `skynotify:mails:send` (ya da daha
geniş `skynotify:mails:write`) arar. Bu yetki iki realm'de de elle verilmişti, sandbox'ta hiç
yoktu: her sandbox Forms postası 403 `server.forbidden` aldı. Operatör `config/forms-skynotify-grants.sh`
ile `service-account-forms`'a eksik olanı verir (varsayılan `--check`, `--apply`; kcadm prompt
düzeni ya da `--kcadm-config`; `KEYCLOAK_REALM` yalnız `e-skylab` ya da `e-skylab-sandbox`):
`skynotify:access`, ve `skynotify:mails:write` tutmuyorsa `skynotify:mails:send`; `forms`'un
`fullScopeAllowed`'ı kapalıysa aynı roller kapsam eşlemesine. Hiçbir şey silinmez, SkyNotify rolü
oluşturulmaz; `skynotify:mails:write` NOTE olarak kalır. Uzlaştırıcının kimliği kullanıcı yetkisi
taşımadığı için bu bir operatör betiğidir; imaj yayını gerekmez (betik `--kcadm-config` ile
dışarıdan da koşar). Harness `tests/forms-skynotify-grants.sh` tek başına çalışır.

## Admin panelinin istemcisi ([ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md))

Admin panelinin istemcisini (`admin`, sandbox'ta `superadmin`; [ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md)) uzlaştırıcı daraltır.
İstemci iki realm'de de elle kurulmuş ve gizlidir; uzlaştırıcı onu yerinde benimser, id'sine,
secret'ına, adreslerine ve kendi mapper'larına dokunmaz. Access token'ın `aud`'u tam olarak
`core`, `forms`, `skycms` olur (üçü de `admin-panel-api-audience` varsayılan kapsamındaki sabit
audience mapper'larından, `config/admin-panel-api-audience-mappers.json`), `realm_access`
kalkar, `resource_access` yalnız `core`, `forms` ve istemcinin kendi rollerini taşır: "Full scope
allowed" kapanır, rol kapsamında `core` ve `forms` istemcilerinin her rolü bulunur, başka istemci
ya da realm rolü bulunmaz. `groups` ve inscribed'ın düz `roles` claim'i kalır. Standard Token
Exchange açılır: panelin sunucusu token'ı `audience=core|forms|skycms` ile tek audience'lı bir
token'a çevirebilir; başka bir audience reddedilir. Exchange yalnız daraltır: `aud` tek API olur,
`resource_access` yalnız o API'nin rollerini taşır; `sub`, `azp`, `sid`, `groups`, düz `roles` ve
profil claim'leri aynen kalır, yeni claim eklenmez, token panelin token'ından uzun yaşamaz. Bu
sözleşme ve core, forms-backend ve inscribed'ın token'dan okuduğu claim'ler
`tests/admin-panel-exchanged-token.jq`'dadır (runbook §16). Sıra canlı paneli bozmaz: önce audience ve
API rolleri, en son tam kapsamın kapanması. `core` ya da `forms`'ta uzlaştırıcı dışında
oluşturulan bir rol panelin token'ına bir sonraki koşuda girer. SkyNotify'ın token'ı aynı exchange'ten,
ama ancak istek onun için ayrılmış iki isteğe bağlı kapsamı adlandırırsa çıkar
(`admin-panel-skynotify-audience`, `admin-panel-skynotify-roles`): `aud` yalnız `skynotify` olur,
`resource_access` yalnız kişinin kendi SkyNotify rollerini taşır; panelin kendi token'ı değişmez ve
büyümez (runbook §16, "SkyNotify için token"). Adım en son koşar. İstemci yoksa
uyarıyla atlanır; public ise koşu ona hiçbir şey yazmadan hata verir (gizliye çevirmek panelin
secret'la girmesini gerektirir; o panelin işidir). Sandbox realm'inde uzlaştırıcı kimliği yoktur: operatör aynı adımı
kendi kcadm oturumuyla tek başına koşar (`KEYCLOAK_RECONCILE_KCADM_CONFIG` +
`KEYCLOAK_RECONCILE_ONLY=admin-panel-client`; tam uzlaştırma operatör oturumuyla koşmaz).
Sunucuda operatör sihirbazı koşar
(runbook §16).

## Giriş istemcilerinin daraltılması

Giriş istemcilerini (`frontend-main`, `frontend-arge`, `skynotify`; [ADR 0058](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0058-admin-panel-keeps-tokens-on-its-server.md), [ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md)) de uzlaştırıcı
uygulamalarının çağırdığı API'lere daraltır (`reconcile_login_clients`). Üçü production'da elle ve tam
kapsamla kurulmuştu: token kişinin bütün audience'larını, realm rollerini ve başka istemcilerin
rollerini taşıyordu. Ne gerektiği uygulamaların `origin/main`'inden ölçüldü (2026-10-05): siteler (ana
site ve editörü, arge) inscribed'a (`aud` `skycms`, tenant `azp`, istemcinin kendi rollerinden düz
`roles`, koleksiyon kurallarında tam yollu `groups`) ve görsel yüklemede core `POST /v1/media`'ya (`aud`
`core`, rol ya da grup gerekmez) gider; SkyNotify arayüzü yalnız SkyNotify'a gider, SkyNotify de kendi
rollerini (`resource_access.skynotify`) ve Keycloak userinfo'dan `sub`, ad ve e-postayı okur, grup okumaz
(posta listelerinin grupları kendi servis hesabıyla okunur). Sözleşme: audience'lar varsayılan
kapsamlardaki sabit Audience mapper'larından gelir (sitelerde `frontend-<site>-core-audience` ve ortak
`skycms-audience`, SkyNotify'da `skynotify-api-audience` → `aud` `skynotify` ve `skynotify-core-audience` →
`aud` `core`, arayüzün core `GET /v1/users/me/shell` çağrısı için); rol kapsamında realm rolü ve
başka istemcinin rolü yoktur (istemcinin kendi rolleri, yani `cms:access`, `content:*`, `client:admin`,
`skynotify:*`, her zaman geçer); "Full scope allowed" kapanır. Siteler tam yollu `groups`'u tutar;
SkyNotify'ın token'ında `groups` olmaz: `groups` yazan varsayılan ya da isteğe bağlı kapsamlar (realm'in
`groups` kapsamı, `microprofile-jwt`) yalnız `skynotify`'dan ayrılır, `skynotify`'ın kendi grup mapper'ı
silinir. Ortak `skycms-audience` kapsamı `site-clients.sh`'in kurduğu biçime getirilir: production'daki
tek mapper'ı hiçbir audience adlandırmıyordu ve sitelerin `skycms`'i yalnız audience-resolve'dan, yani
tam kapsamdan geliyordu; tam kapsam kapanmadan önce sabit audience gelmeseydi editör 401 alırdı. Sıra
uygulamaları bozmaz: önce audience'lar, en son tam kapsamın kapanması. Secret'a, sitelerin adreslerine,
bayraklara ve istemcilerin kendi mapper'larına dokunulmaz; eksik istemci uyarıyla atlanır. `skynotify`'ın
adreslerini ise adım yönetir ([ADR 0090](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0090-product-hostnames-are-english-proper-names-stay-old-names-are-deleted.md)): geri dönüş
`https://notify.yildizskylab.com/api/auth/callback/keycloak`, web origin, çıkış dönüşü ve `rootUrl`
`https://notify.yildizskylab.com` (sandbox realm'inde `sandbox-notify.` ve yerel geliştirme için
`http://localhost:3000`); eski `iletisim.` ve `mail.` satırları silinir. Geri dönüşte
`KEYCLOAK_SKYNOTIFY_UI_ORIGINS` kökenleri ezer (runbook §21). Sitelerin editör kapısı
(`@skylab-kulubu/inscribed-auth` 0.3.1) `cms:access`'i token'daki herhangi bir istemcide aradığı için
tam kapsamda başka bir sitenin `cms:access`'i bu sitenin editörünü açıyordu (inscribed yazmayı yine
reddediyordu); daraltmadan sonra her site yalnız kendi `cms:access`'ine bakar. Keycloak kapsamdaki
rollerin bileşenlerini de açar ve istemcinin kendi rolleri hep kapsamdadır: `skyapp-cms-editor.sh`
SkyApp'in CMS rollerini `frontend-main`'in `cms:access` ve `client:admin`'ine bağladıktan sonra bir
editörün ana site token'ı o `skyapp` rollerini ve `aud skyapp`'i de taşır (hiçbir servis okumaz;
inscribed sitenin kendi düz `roles`'una bakar). Sandbox realm'inde
operatör adımı tek başına koşar (`KEYCLOAK_RECONCILE_KCADM_CONFIG` +
`KEYCLOAK_RECONCILE_ONLY=login-clients`; kuru koşusu `KEYCLOAK_RECONCILE_CHECK=true`). Harness
`tests/login-clients.sh` tek başına çalışır
(runbook §21).

## Yerel admin paneli istemcisi `admin-local`

Admin paneli (core-frontend) yerelde `next dev` ile `http://localhost:3000`'te sandbox'a karşı
geliştirilir. Sandbox panelinin istemcisi `superadmin` localhost dönüşünü kabul etmez ve öyle kalır
(adresleri ve secret'ı yayındaki sandbox panelinindir). Yerel geliştirme için ayrı istemciyi,
`admin-local`'ı, idempotent `config/sandbox-admin-local-client.sh` kurar (varsayılan `--check`,
`--apply`, `--revoke`; kcadm prompt düzeni ya da `--kcadm-config`). İstemci public'tir: secret yok,
core-frontend PKCE `S256` ile girer ve secret'ı yalnız `OAUTH2_CLIENT_SECRET` doluysa gönderir;
yalnız standard flow, dönüş adresi tam olarak `http://localhost:3000/api/auth/callback`, web origin
`http://localhost:3000`, çıkış dönüşü `http://localhost:3000/*`; başka adres silinir. Token'ı
uzlaştırıcının daralttığı panel token'ıdır: `fullScopeAllowed=false`, rol kapsamında `core` ve
`forms`'un her rolü ve panel istemcisinin kendi rolleri; varsayılan ve isteğe bağlı kapsamlar
`superadmin`'inkiler, ek olarak `admin-panel-api-audience` (`aud` core, forms, skycms; kapsam
uzlaştırıcınındır, burada yazılmaz, yoksa koşu hiçbir şey yazmadan durur); `superadmin`'in rollerini
düz `roles` claim'ine yazan `inscribed-roles` mapper'ı; tam yollu `groups` bir varsayılan kapsamdan
gelmiyorsa `groups` mapper'ı. `superadmin` yalnız okunur. İki fark istemci adından gelir: `azp`
`admin-local`'dır ve kişi panelin bir rolünü taşıyorsa `aud`'da `superadmin` de bulunur. `superadmin`'in
SkyNotify için iki isteğe bağlı kapsamı da betiğin bir sonraki koşusunda kopyalanır; giriş onları
istemediği için token değişmez.
`superadmin`'de bunların dışında kalan bir mapper NOTE olarak bildirilir, kopyalanmaz. Public
istemci Standard Token Exchange yapamaz: panelin sunucusu token değiştirdiğinde (BFF) istemci
gizliye döner ve secret geliştiriciye şifreli ulaştırılır. `e-skylab`'ı adıyla, `e-skylab-sandbox`
dışındaki her realm'i girişten önce reddeder. Sunucuda
operatör sihirbazı koşar; harness
`tests/sandbox-admin-local-client.sh` tek başına çalışır.

## Etkinlik siteleri

Etkinlik siteleri (ARTLAB, YıldızJam, SkyDays) da canlıdaki inscribed'ın tenant'larıdır ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md)
eki, 2026-10-03). Site istemcilerini (`frontend-artlab`, `frontend-yildizjam`, `frontend-skydays`)
idempotent `config/site-clients.sh` kurar; realm açıkça verilir (`KEYCLOAK_REALM=e-skylab` ya da
`e-skylab-sandbox`; başkası ve boş değer girişten önce reddedilir). İstemciler gizli, PKCE `S256`,
`fullScopeAllowed=false`, servis hesabı açık; dönüş adresi birebir
`https://<site>/api/auth/callback/keycloak` (sandbox'ta `sandbox-<site>`), localhost yok; `aud`'a
`skycms` ortak `skycms-audience` kapsamından, `core` site başına `frontend-<site>-core-audience`
kapsamından gelir; tam yollu `groups`, `groups`'u başka biçimde yazan kapsam (ör.
`microprofile-jwt`) yalnız bu istemciden ayrılır. Elle yapılmış `frontend-main` ve `frontend-arge`
yalnız raporlanır; tek istisna ana sitenin sandbox'ı: `site-clients.sh --site main` yalnız
`e-skylab-sandbox`'ta `frontend-main`'i aynı biçimde `https://sandbox.yildizskylab.com` için kurar
(production'da reddedilir). `site-editor-grants.sh --site main` ise production'da da koşar: ana sitenin
`cms:access`'ini bugün taşıyan en üst ekip Leader grupları koddadır (`MAIN_SITE_TEAMS_E_SKYLAB`).
Ardından `inscribed-cms-roles.sh --client frontend-<site>` rolleri kurar (servis
hesabına yalnız `content:read` + `schema:sync`) ve `config/site-editor-grants.sh` `cms:access`'i
`ADMIN` ve `YK` gruplarına, sahip lab takımının ve etkinliğin organizasyon takımının
(`/UYELER/ORGANIZASYON/<ETKİNLİK>`) `LIDERLER`/`KOORDINATORLER` gruplarına, `client:admin`'i
`ADMIN` ve `YK`'ya, `content:read`'i `DK`'ya (DK okur, yazmaz) verir; kişiye vermez, hiçbir şeyi geri
almaz. Operatör
sihirbazı üçünü koşar, secret'ı OpenBao'ya taşır. Harness
`tests/site-clients.sh` tek başına çalışır (runbook §18). `site-clients.sh --shared-scope`
yalnız ortak `skycms-audience` kapsamını kurar ya da onarır, hiçbir site istemcisine dokunmaz
(`--site` ile birlikte verilemez). Production'daki kapsam elle yapılmıştı ve tek mapper'ı
`audience-mapper` hiçbir audience adlandırmıyordu (2026-09-21 realm dökümü): `skycms`'i yalnız
bir `skycms` rolü taşıyanın token'ına audience-resolve koyuyordu. Kapsamda yalnız `skycms`'i
adlandıran (ya da hiç adlandırmayan) başka bir Audience mapper'ı, kapsamın kendi mapper'ı
yerindeyken silinir; başka audience adlandıran mapper PROBLEM'dir ve kalır.

## SkyApp CMS editörlüğü

SkyApp de ana sitenin haber ve takım sayfalarını düzenler ([ADR 0056](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0056-cms-is-stock-inscribed-cms-backend-is-retired.md)): uygulama
inscribed'ın ortak `news`/`teams` koleksiyonlarına kişinin kendi `skyapp` token'ıyla doğrudan
yazar; köprü sunucu ve SkyApp tenant'ı yoktur. İdempotent `config/skyapp-cms-editor.sh`
(`KEYCLOAK_REALM` açıkça; varsayılan `--check`, `--apply`) `skyapp`'te `content:read`,
`content:write`, `cms:access` (ilk ikisinin composite'i; uygulamanın düğmeleri
`resource_access.skyapp.roles`'e bakar) ve `client:admin` rollerini kurar; bunları hiçbir gruba
vermez, `frontend-main`'in `cms:access`'ine ve `client:admin`'ine composite olarak bağlar. Böylece
Site editor tek yerden (panelde `frontend-main`) atanır. `skyapp`'e ortak `skycms-audience`
kapsamını ve `inscribed-roles` mapper'ını ekler; tam yollu `groups`'u doğrular. `skyapp`'in
bayraklarına, adreslerine ve öteki kapsamlarına dokunmaz; `skyapp` rolünün doğrudan atanmasını
uyarır, `frontend-main` rollerini doğrudan (grupsuz) taşıyan kişi ve servis hesaplarını sayar.
Kaynak her iki realm'de `frontend-main`'dir (sandbox'ınki #65'ten beri var); `skyapp`'in CMS
rollerini içeren başka her rol, başka bir `roles`/`groups` yayıcısı ya da mapper adı çakışması PROBLEM'dir ve
eksik önkoşul gibi hiçbir şey yazılmadan koşuyu durdurur (çıkış 1). `--revoke`, `skyapp`'in CMS
rollerine başka rollerden giden her bağı alır (`frontend-main`'in ikisi ve varsa başka istemci ya
da realm rolünden gelenler): sonraki token yenilemesinde kimse bir composite üzerinden SkyApp
rolü almaz. `skyapp` rolünün bir gruba ya da kişiye doğrudan atanması `--revoke`'la gitmez; betik
bunu WARNING olarak gösterir, panelden kaldırılır. `--drop-covered-direct` (varsayılan
`--check`, `--apply` ile yazar; `--revoke` ile verilemez) yalnız kurulumdan sonra kalan doğrudan
atamaları temizler: bir `skyapp` CMS rolünün gruba ya da kişiye doğrudan atamasını, o grup (ya da üst
grubu) veya kişi (doğrudan, bir grubu ya da composite üzerinden) aynı rolü içeren bir
`frontend-main` rolünü (`cms:access`, `client:admin`) zaten taşıyorsa kaldırır. Kapsama her ilke
ve her rol için yalnız `frontend-main`'den hesaplanır, yani kimsenin rolü değişmez; kapsanmayan
atama WARNING olarak kalır. `skyapp`'in CMS rollerinden biri başka bir rol içeriyorsa bu modda
PROBLEM'dir ve hiçbir şey yazılmaz. Önce `inscribed-cms-roles.sh --client
frontend-main` ve `skycms`'i access token'a yazan bir `skycms-audience` kapsamı gerekir
(`site-clients.sh --shared-scope` kurar ya da onarır); eksik önkoşulda hiçbir şey yazmaz. Harness
`tests/skyapp-cms-editor.sh` tek başına çalışır.

## SkyMail: kulüp adresleri ve ortak info@ kutusu ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md))

`skymail` adı [ADR 0091](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md) ile yeni posta ürününe geçti: `mail.yildizskylab.com` (sandbox
`sandbox-mail.`), ön yüz `skymail-frontend`, arka uç `skymail-backend`. Keycloak tarafını uzlaştırıcı
kurar (runbook §37):

| Nesne | Ne |
| --- | --- |
| `skymail` | Giriş istemcisi; gizli BFF (Auth.js sunucuda kod değişimini ve yenilemeyi istemci sırrıyla yapar, token tarayıcıya gitmez). Yalnız authorization code, PKCE `S256` zorunlu; implicit, parola, servis hesabı, device, CIBA, token exchange ve front-channel çıkış kapalı. `fullScopeAllowed=false`, rol kapsamı eşlemesi yok: token yalnız SkyMail'in kendi rollerini `resource_access.skymail`'de taşır; `realm_access` ve `groups` yok. Adresler: her köken için `<köken>/api/auth/callback/keycloak` yönlendirmesi, web origin ve çıkış dönüşü; `rootUrl` ilk köken (`KEYCLOAK_SKYMAIL_UI_ORIGINS` değiştirir; `http://localhost:3000` yalnız sandbox'ta). |
| `skymail-api-audience` | `skymail`'in varsayılan kapsamı: tek Audience mapper, `aud` += `skymail` (yalnız access token ve introspection). skymail-backend `aud`'u `skymail`'i adlandırmayan token'ı reddeder. `basic`, `roles`, `profile` de varsayılan kapsamdır (userinfo'daki ad). |
| `skymail-core-audience` | `skymail`'in varsayılan kapsamı: tek Audience mapper `core-audience`, `aud` += `core` (yalnız access token ve introspection). BFF core'un `GET /v1/users/me/shell` ucunu kişinin token'ıyla çağırır; skymail-backend `aud`'un `skymail`'i içermesine bakar, yalnız `skymail` olmasını istemez. |
| `skymail-service` | SkyMail'in servis hesabı: gizli, yalnız client credentials, `fullScopeAllowed=false`. Rol kapsamında ve servis hesabında SkyNotify'ın `skynotify:notifications:send`'i (yeni posta bildirimi; `aud skynotify` varsayılan `roles` kapsamından), `skynotify:access`'i (SkyNotify'ın `protectedAPI` altındaki `/v1` uçlarının kapısı; yoksa `POST /v1/notifications` 403, ortak-kutu 19 ve 35) ve core'un `members:read`'i (Member/YK okuma ve ada göre Member araması, ortak-kutu 11 ve 25); servis hesabında ayrıca kendi `club-email:write`'ı (Kulüp e-postası yazımı, `sky-club-email`, ortak-kutu 30; kendi rolü olduğu için rol kapsamı eşlemesi gerekmez). Keycloak yönetim rolü (`realm-management`) yok. |
| `skymail-exchange-worker` | SkyMail'in Exchange işçisi ([ADR 0104](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md)): `skymail-service` sözleşmesi (gizli, yalnız client credentials, `fullScopeAllowed=false`, redirect ve web origin yok, `realm-management` rolü yok). Rol kapsamında ve servis hesabında yalnız `skymail`'in `skymail:exchange`'i; token `azp` = `client_id` = `skymail-exchange-worker`, `aud` ∋ `skymail` (varsayılan `roles` kapsamından), `resource_access` yalnız `{"skymail":{"roles":["skymail:exchange"]}}`. |

| Rol (`skymail` istemcisinde) | Kime (bir kez tohum) | Ne açar |
| --- | --- | --- |
| `skymail:use` | YK | "Benim postalarım": kişinin kendi kulüp adresinin postaları |
| `skymail:manage` | YK | "info@ / Sahipsiz" ekip kutusu (oku, yanıtla, ata, `info@` adına gönder) ve kulüp adresleri |
| `skymail:read` | DK | Her şeyi salt okur görür (her YK üyesinin görünümü ve ekip kutusu), hiçbir şey yazmaz ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md)) |
| `skymail:addresses` | ADMIN, YK | Yalnız kulüp adresleri (Adres ver, geri al, bırak, YK'dan çıkış sorusu, Exchange adımları, ayrılanın postasını halefe verme); posta okumaz: ekip kutusu ve kimsenin "Benim postalarım"ı açılmaz (Exchange Online'da alıcı yönetimiyle posta kutusu erişiminin ayrı izinler olması gibi) |
| `skymail:exchange` | Tohum yok: yalnız `service-account-skymail-exchange-worker` (doğrudan, `service-roles` adımı) | Uygulama izni ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md), [ADR 0104](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0104-skymail-alias-commands-go-to-an-exchange-worker-over-rabbitmq-as-claim-checks-with-least-privilege.md)): Exchange işçisi canlı bir Exchange komutunun kaydını okur, `GET /v1/exchange-commands/{id}`. Kişiye, gruba, bileşik ya da varsayılan role girmez |

ADMIN'e posta okuyan SkyMail rolü verilmez, yalnız `skymail:addresses`; `/ROLLER` yaprağı da yoktur
(rolleri ADMIN, YK ve DK kökleri taşır, [ADR 0076](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0076-permissions-come-only-from-groups-and-the-console-uses-separate-master-accounts.md)). Roller Privileged rollerdir: tam uzlaştırma oluşturur, operatörün `core-roles` adımı bir kez
tohumlar (`skylab.seeded-group-mappings`), sonrasını panel yönetir. Uygulama ataması sapma alarmı
(`app-assignments`) bu tohumları kod alanı sayar; `config/dk-read-only.sh` `skymail:use`,
`skymail:manage` ve `skymail:addresses`'i yazma, `skymail:read`'i okuma rolü sayar. `skynotify:notifications:send`'i, `skynotify:access`'i,
core'un `members:read`'ini ve kendi `club-email:write`'ını `skymail-service`'e (`members:read`'i SkyNotify'ın servis hesabı `skynotify-backend`'e de: silme komutu kişinin core'da silinip silinmediğini `POST /v1/members/resolve` ile sorar, skynotify-backend #180), `skymail:exchange`'i Exchange işçisinin servis hesabına `service-roles` adımı verir. Sandbox'ta (uzlaştırıcı kimliği yok) hepsini birden
`KEYCLOAK_RECONCILE_ONLY=skymail` operatör adımı yapar (önce `KEYCLOAK_RECONCILE_CHECK=true`).

`skymail` istemcisinde oluşturulan her rol uzlaştırıcının SkyMail rol listesine (`SKYMAIL_ROLE_NAMES`) de girer; yoksa sonraki koşu realm'i SkyNotify'ın eski adlarını taşıyor sayar ve SkyMail adımlarını atlar. `core-erasure`'ın SkyMail silme rolü `skymail:account:erase` (`create-erasure-client.sh` oluşturur) bu listededir.

Eski adlar korunur: realm'de SkyNotify'ın eski istemcisi (`skymail-backend`, `skymail-seed`) ya da
`skymail` istemcisinde SkyMail'inki olmayan bir rol varsa (ad taşıması yapılmamış realm) SkyMail
adımları hiçbir şeye dokunmaz ve uyarır. SkyMail kurulduktan sonra `config/skynotify-rename.sh` iki
yönde de durur (yeni ad başka nesnede): eski adlara geri dönüş artık bu betikle yapılamaz. Üç
istemcinin sırrını Keycloak üretir, uzlaştırıcı okumaz; OpenBao'ya taşıma operatör adımıdır (runbook §37).

## API belge sayfası istemcisi `api-docs` ([ADR 0102](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0102-the-api-reference-lives-at-the-api-root-and-each-service-serves-its-own-openapi-document.md))

API belge sayfasının (`api.yildizskylab.com`, sandbox `sandbox-api.`) "Dene" girişi. Uzlaştırıcı kurar
(runbook §39): public, yalnız authorization code ve PKCE `S256`; implicit, parola, servis hesabı,
device, CIBA ve token exchange kapalı. Yönlendirme ve çıkış dönüşü yalnız sayfanın kökü, web origin
yalnız aynı köken. `fullScopeAllowed=false`, rol kapsamında core'un ve `skynotify`'ın bütün rolleri:
token kişinin bu iki API'deki kendi rollerini taşır, yeni hak doğmaz. `aud` core ve `skynotify`
(`api-docs-api-audience`), gruplar tam yol ve 30'u aşınca aşım işareti (`api-docs-groups`), `offline_access`
yok, token ömrü realm'inki. Sandbox'ta `KEYCLOAK_RECONCILE_ONLY=api-docs` operatör adımı yapar (önce
`KEYCLOAK_RECONCILE_CHECK=true`).

## SkyApp'in yerel geliştirme istemcisi (yalnız sandbox)

SkyApp'in web sürümü yerelde (`flutter run -d chrome --web-port 8080`, `http://localhost:8080`) sandbox'a
karşı geliştirilir: giriş `e-skylab-sandbox` realm'inde `skyapp` istemcisiyle, API çağrıları
`sandbox-api.yildizskylab.com`'a. Production realm'inde localhost adresi olmaz; production'daki `skyapp`
burada kurulmaz ve değişmez. İstemciyi `KEYCLOAK_RECONCILE_ONLY=sandbox-skyapp` operatör adımı kurar (önce
`KEYCLOAK_RECONCILE_CHECK=true`); adım `e-skylab-sandbox` dışındaki her realm'i hiçbir şey okumadan reddeder.
Sözleşme: public, yalnız authorization code ve PKCE `S256`; implicit, parola, servis hesabı, device, CIBA ve
token exchange kapalı. Yönlendirme ve çıkış dönüşü yalnız `http://localhost:8080/` (tam eşleşme), web origin
yalnız `http://localhost:8080` (Keycloak token ve yenileme isteklerinin CORS cevabını buna göre verir).
Production'daki gibi tam kapsam ve realm'in varsayılan/isteğe bağlı kapsamları (`offline_access` dahil);
`aud` core ve `skynotify`, production'daki `skyapp`'in aldığı kapsamlardan (`skyapp-core-audience`,
`skynotify-api-audience`). Sandbox'ta Hesap Merkezi (`account-center` istemcisi) olmadığı için
`skyapp-account-center-audience` verilmez: realm'de olmayan bir istemciyi gösteren audience olmaz. Önceki
koşuların bıraktığı bu kapsamı adım `skyapp`'ten çıkarır ve başka hiçbir istemci ya da realm varsayılanı
kullanmıyorsa siler; kullanan varsa uyarıyla bırakır. Realm'e `account-center` istemcisi eklenirse kapsam
yeniden verilir. Elle eklenen adresi sonraki koşu geri alır. Harness: `tests/sandbox-skyapp-client.sh`.

API'nin kenarındaki CORS listesi production ve sandbox için ortaktır, bu yüzden oraya localhost eklenmez.
Yerel web sürümünün API'ye ulaşması uygulama tarafında iki iş ister: Keycloak adresinin, realm'in, dönüş
adresinin ve API adresinin derleme ayarıyla (ör. `--dart-define`) sandbox'a çevrilebilmesi ve API
isteklerinin geliştirme sunucusunun vekili (proxy) üzerinden aynı kökenden gitmesi. Keycloak'ın token ve
yenileme isteklerinin CORS izni yukarıdaki web origin'den gelir, vekil gerekmez.
