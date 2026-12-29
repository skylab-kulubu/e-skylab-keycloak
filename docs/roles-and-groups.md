# Roller ve gruplar

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

## core'un kaynak rolleri ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md))

core'un kaynak rollerini ([ADR 0059](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0059-authorization-follows-the-microsoft-model.md): `event:manage`, `ticket:manage`, `certificate:manage`,
`users:manage` gibi 11 yeni rol, var olan `url:moderator`, `url:access` ve yarışma modülünün
`competition:manage`'ı) uzlaştırıcı her koşuda
`core` istemcisinde var eder ve admin panelinin adımından önce koşar. Yazma rolleri Privileged
gruplardan `ADMIN` ve `YK`'ya, DK'nın okuma rolü `global:read` yalnız `DK`'ya, denetim kaydının
`audit:read`'i üçüne (`/<AD>` ya da `/UYELER/<AD>`) **bir kez** verilir; rol özniteliği
`skylab.seeded-group-mappings` bunu kaydeder ve sonraki koşular SKY LAB admin panelinde değişen
eşlemelere dokunmaz, hiçbir eşlemeyi silmez. Gruba rol vermek kullanıcı yetkisi istediği için bunu
uzlaştırıcı kimliği değil operatör yapar: `KEYCLOAK_RECONCILE_KCADM_CONFIG` +
`KEYCLOAK_RECONCILE_ONLY=core-roles`; uzlaştırıcı işaretsiz rolleri uyarıyla bildirir. Rol listesinin
ayrıntısı runbook §19'dadır.
`competition:manage`, `competitor:manage`'ın yeni adıdır ([ADR 0068](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0068-competitions-belong-to-an-event-and-score-through-strategies.md); geçişte core ikisini eşdeğer
okur): Privileged gruplara değil, operatör koşusunda eski rolün o an bulunduğu her yere (gruplar,
kullanıcılar, kompozit roller, rol kapsamları) bir kez verilir; eski rol silinmez (runbook §19.1).
Haber rolleri `news:approve` (haber onayı: onaylar, geri gönderir, reddeder, yüzeyi daraltır, öne
çıkarır) ve `news:manage` (her ekibin ve kulübün haberini yazar, arşivler, geri getirir) aynı listede
yazma rolleridir: yalnız `ADMIN` ve `YK`'ya bir kez tohumlanır; DK'ya ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md)) ve Leader gruplarına
verilmez (liderin haber hakkı core'un liderlik cevabından gelir; [ADR 0099](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md), runbook §19).
`workspace:manage` (her ekibin çalışma alanını yönetir: toplantı, yoklama, görev, değerlendirme;
[ADR 0096](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0096-team-workspace-runs-team-meetings-tasks-and-reports-in-core-apart-from-events.md)) aynı listede yazma rolüdür:
yalnız `ADMIN` ve `YK`'ya bir kez tohumlanır. DK çalışma alanlarını `global:read` ile okur, bu rolü almaz;
Leader gruplarına da verilmez (lider kendi ekibini core'un liderlik cevabıyla yönetir; runbook §19).
`subject-request:manage` (kişisel veri başvurularının kaydını görür ve yönetir) da öyle: yalnız `ADMIN` ve
`YK`'ya bir kez tohumlanır. core bu kaydın okunmasını da yazma sayar; bu yüzden DK onu `global:read` ile de
okumaz ([ADR 0077](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0077-dk-reads-everything-and-writes-nothing.md), runbook §19).
Yıllık üyeliğin iki rolü vardır. `membership:manage` (kaydeder, iptal eder, yıl ayarını yapar) aynı
kalıptadır: yalnız `ADMIN` ve `YK`'ya bir kez tohumlanır. `membership:record` (kaydeder ve kayıtları okur,
iptal edemez) hiçbir gruba tohumlanmaz: kişi onu yalnız yetki paketi `/ROLLER/CORE-UYELIK-KAYIT`'a ("Üyelik
kaydı") üye olarak alır, üyelik panelden verilir. İkisi de yazma rolüdür: DK almaz, kayıtları `global:read`
ile okur. İkisi de yalnız kişiler içindir, servis hesabına verilmez (runbook §19, §26).

## Haber yayıncısı `core-news-publisher`

core'un haber yayıncısı `core-news-publisher` ([ADR 0099](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0099-news-is-written-and-approved-in-core-and-core-alone-publishes-it-to-inscribed.md)): core onaylanan haberi inscribed'ın
`news` koleksiyonuna bu istemcinin client-credentials token'ıyla yazar; inscribed'ın `news` yazma kuralı
`azp`'yi bu istemciye daraltır. Gizli, yalnız client credentials, `fullScopeAllowed=false`; kendi
rolleri `content:read` ve `content:write`; tek mapper `inscribed-roles` (rolleri düz `roles` claim'ine,
yalnız access token ve introspection); varsayılan kapsamlar tam olarak `basic` ve `skycms-audience`
(Keycloak'ın eklediği `service_account` tolere edilir), isteğe bağlı kapsam yok. Token: `azp` =
`client_id` = `core-news-publisher`, `aud` yalnız `skycms`, `roles` = `content:read`, `content:write`,
`resource_access` ve `realm_access` yok. İstemciyi tam uzlaştırma kurar; rolleri servis hesabına
operatörün `service-roles` adımı verir. Sandbox'ta (uzlaştırıcı kimliği yok) ikisini birden
`KEYCLOAK_RECONCILE_ONLY=news-publisher` operatör adımı yapar (kuru koşusu
`KEYCLOAK_RECONCILE_CHECK=true`). Sırrı Keycloak üretir, uzlaştırıcı okumaz; OpenBao'ya taşıma ve
rotator kaydı operatör adımıdır (runbook §20.3).

## Servis rolleri

core'un servis rollerini (`media:attach`: [ADR 0052](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0052-media-declares-a-purpose-and-the-owner-decides-reads.md), Forms'un core'a Media bağlaması ve anonim form
yüklemesi; `ticket:forms`: Forms'un cevap bildirimi, core `docs/form-response-tickets.md`; `url:forms`:
forma bağlı kısa linkler; `users:read`: kişi profili; `consent:record`: rıza kaydı, core
`docs/contact-consents.md`, runbook §20.2; Place'in servis istemcisi `place-service`'te de) uzlaştırıcı her koşuda `core` istemcisinde var eder;
`forms`'un `fullScopeAllowed`'ı kapalıysa rolleri onun kapsam eşlemesine ekler ve `aud: core`'u
veren varsayılan `roles` kapsamını doğrular, yoksa ekler (ikinci audience mapper eklenmez).
`place-service`'i (gizli, yalnız client credentials, `fullScopeAllowed=false`, redirect yok; sırrı
Keycloak üretir, uzlaştırıcı okumaz) uzlaştırıcı kimliği tam uzlaştırmada oluşturur; bu yalnız
production'dadır, sandbox'ta uzlaştırıcı kimliği ve `place-service` yoktur. Place'in giriş istemcisi
`place` dar kalır (runbook §20.2). `place-service` core'dan yalnız `consent:record`'u, SkyNotify'dan yalnız
`skynotify:access` ve `skynotify:mails:send`'i taşır (Place'in giriş postası); `skynotify:mails:write` verilmez. Roller `service-account-forms`'ta bulunur; servis hesabına rol vermek kullanıcı yetkisi istediği için bunu
operatör yapar (`KEYCLOAK_RECONCILE_KCADM_CONFIG` + `KEYCLOAK_RECONCILE_ONLY=service-roles`; eski adı
`media-attach` de çalışır). `KEYCLOAK_RECONCILE_CHECK=true` aynı adımı kuru koşar: yalnız eksikleri
`would …` diye yazar, hiçbir şey yazmaz. Adım önce her şeyi okur, okuma hatasında hiçbir şey vermez
(eksik varsayılan `roles` kapsamı hariç: onu okuma sırasında ve tam uzlaştırmada da ekler, runbook §20.1),
verdikten sonra rolün `skylab.granted-service-accounts` özniteliğine kaydeder; yalnız servis
hesaplarına ait rolleri (`services` sınıfı; kişilerin de taşıyabildiği `users:read` ve SkyNotify'ın
paylaşılan rolleri değil) taşıyan başka kullanıcı, grup, varsayılan rolü ya da onları içeren bileşik
rolü, servis hesabının listede olmayan rollerini bildirir ve hiçbir şey silmez. `forms` yalnız servis hesabıdır (Forms kişileri `skyforms`
ile giriş yaptırır; core ürünü `client_id == azp`'den okur): uzlaştırıcı `standardFlowEnabled`,
`implicitFlowEnabled`, `directAccessGrantsEnabled`'in kapalı olduğunu doğrular, değilse uyarır;
operatör adımı açık olanları kapatır (kuru koşuda `would set …`). `media:attach`'ın istemci listesi
core'un `MEDIA_SERVICE_CLIENTS`'ıyla aynı tutulur (runbook §20).
Aynı adım SkyNotify'ın servis hesabına (`skynotify-backend`) core'un `audience:read` rolünü (core #242,
haber ve duyuru kitlesi), `communication-preferences:read` rolünü (core #256, kimin takip
edilebileceği) ve `consent:audience:read` rolünü (rıza kaydının davet ve tanıtım kitlesi, runbook §20.2) ile `realm-management`'ın `view-users` ve `view-clients` rollerini (Admin REST'ten kişi okuma; production'da 2026-09-23'ten beri elle verilmişti), core'un servis hesabına SkyNotify'ın `skynotify:access` (`protectedAPI` altındaki `/v1` uçlarının kapısı; SkyMail'in `service-account-skymail-service`'ine de), `skynotify:mails:send`,
`skynotify:lists:read`, `skynotify:lists:write`, `skynotify:notifications:send` (skynotify-backend #79, `POST /v1/notifications`;
yalnız `service-account-core` ve SkyMail'in `service-account-skymail-service`'i, [ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md)), `skynotify:tracking:withdraw` (skynotify-backend #75, takibi
geri alma; yalnız `service-account-core`) ve `skynotify:news:send` (panelde onaylanan haberin
e-postası, `POST /v1/news_sends/approved`, ve kendi gönderiminin sonucu, `GET /v1/news_sends/{id}`; yalnız `service-account-core`) rollerini ve Forms'un `skyforms:responses:read-service`
rolünü (core Forms'un iç okuma uçlarını okur: form, yanıtlar, yanıtlayanlar, gecikmiş
değerlendirmeler; [ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md), [ADR 0075](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0075-domain-services-do-not-know-each-other-core-decides-notifications-and-forms-mail-moves-to-core.md); yalnız `service-account-core`, `aud forms` varsayılan `roles`
kapsamından; runbook §20.1), Template seed'in servis hesabına
(`skynotify-seed`) `skynotify:templates:system`'ı (yalnız o bir şablonu sistem şablonu yapar ya da
işareti kaldırır; skynotify-backend README) verir; SkyNotify'ın rollerinden yalnız
`skynotify:notifications:send`'i, `skynotify:tracking:withdraw`'u, `skynotify:news:send`'i ve `skynotify:templates:system`'ı, Forms'un rollerinden yalnız `skyforms:responses:read-service`'i oluşturur, öbürleri eksikse uyarır (runbook §20.1); listelenen servis istemcisinde varsayılan `roles` kapsamı yoksa ekler (runbook §20.1). SkyNotify'ın kendi
rolleri `skynotify:access`, `skynotify:templates:read`, `skynotify:lists:read`, `skynotify:mails:read`,
`skynotify:mails:send`, `skynotify:mails:write` ADMIN ve YK'ya (`access` ve `mails:read` DK'ya da), `skynotify:mails:approve` yalnız YK'ya
(onaycı YK kökü) aynı biçimde bir kez tohumlanır; uzlaştırıcı onları oluşturmaz, realm'de olanı
tohumlar. `skynotify:announcements:send` listeden çıktı (okuyan yok), var olan
eşlemeleri kalır (runbook §25).
`skynotify:audit:read` (maskeli içeriği kimin açtığını gösteren kayıt; skymail-frontend-rewrite 32) aynı
biçimde oluşturulur ve yalnız DK'ya bir kez tohumlanır: içeriği açabilen roller kendi açışlarının
kaydını okumaz (Purview Audit Reader, NIST AU-9(4); runbook §25).
DK her şeyi okur: `skynotify:access` ve `skynotify:mails:read` ADMIN ve YK'nın yanında
DK'ya da verilir; önceden tohumlanmış realm'de bunu operatörün `core-roles` adımındaki bir kezlik tohum
eki yapar (`SKYNOTIFY_PRIVILEGED_SEED_ADDITIONS`). İkisi de içerik açmaz, yazmaz (runbook §25).
`skynotify:suppressions:manage` (bastırma listesi, kalıcı ret kaydını kaldırma, bounce oranı; [ADR 0073](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0073-skymail-reads-bounces-from-its-own-sender-mailboxes-and-one-permanent-failure-suppresses.md))
ve `skynotify:unsubscribes:reactivate` (kimliği olmayan adresin çıkışını kişi isteyince ya da hata
olunca gerekçeyle geri alma; [ADR 0072](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0072-every-bulk-mail-honours-the-central-preference-and-skymail-keeps-a-per-stream-block-list.md)) aynı biçimde oluşturulur ve yalnız ADMIN ve YK'ya bir
kez tohumlanır; yazma rolleridir, DK almaz (`config/dk-read-only.sh` onları yazma rolü sayar). Forms'un
salt okur rolü `skyforms:read-all` (DK her formu ve cevabı okur, yazamaz; forms-backend henüz okumuyor)
aynı biçimde `forms` istemcisinde var edilir ve yalnız DK'ya bir kez verilir (runbook §28). Forms
koltuğu `skyforms:access` ADMIN, YK ve DK'ya, `skyforms:*` (bütün formları okuma) yalnız YK'ya bir kez
tohumlanır; ikisi de Forms'un rolüdür, oluşturulmaz. SkyCloud'un yönetici rolü `skycloud`
`admin` yalnız `core-roles` adımında ADMIN ve YK'ya aynı biçimde bir kez tohumlanır;
istemci production'da elle kuruludur, ne o ne rolü oluşturulur, istemci yoksa uyarıyla atlanır (runbook
§33.6). Yönetim panelinin istemcisindeki (`admin`, sandbox'ta `superadmin`) inscribed rolleri de yalnız
`core-roles` adımında aynı biçimde bir kez tohumlanır: `content:read` ADMIN, YK ve DK'ya, `content:write`
ADMIN ve YK'ya (panelin Duyurular sayfası bunlarla yazar; DK okur). Rolleri `inscribed-cms-roles.sh`
yapar, burada oluşturulmaz (runbook §33.7).

## DK salt okur

DK salt okurdur (grup-yonetimi 08; Entra'nın Global Reader + Reports Reader'ı: `global:read` +
`audit:read`). Uzlaştırıcı bir eşlemeyi hiç geri almadığı için DK'nın eskiden aldığı yazma rollerini
(core'un 13 yazma rolü, site istemcilerinin `cms:access`'i ve benzerleri) tek seferlik operatör
betiği `config/dk-read-only.sh` kaldırır: kuru koşu varsayılan, `--apply` yedeğin yolunu ilk satırda
yazar, önce yedeği yazar, sonra site yazma rolünün yerine `content:read` verir ve yazma rollerini
kaldırır; ikinci koşu 0 değişiklik; `--restore <yedek>` geri verir. Kişinin kendi uygulama rolleri
(`url:access`: kendi kısa linkleri; Forms koltuğu `skyforms:access` ve ekran rolleri) kalır. Okuma
rolleri yoksa (önce `core-roles`) ya da DK'nın altında varsayılan grup varsa yazmaz; DK'nın alt
gruplarındaki ve üst gruptan gelen yazma rollerini yalnız bildirir. Forms'un yönetici rolleri
(`skyforms:*`, `skyforms:feedback:*`) forms-backend `skyforms:read-all`'u okuyana kadar kalır; sonra
`--forms` yalnız onları kaldırır. Uzlaştırıcının adımı değildir; operatör
onayıyla, önce sandbox'ta koşulur (runbook §28). Harness `tests/dk-read-only.sh` tek başına çalışır.

## Uygulama rolü grupları ve Leader rolleri

Uygulama rolü grupları `/ROLLER/<UYGULAMA>-<ROL>` (Entra'nın uygulama rolü güvenlik grupları;
`config/role-groups.json`) ve en üst ekiplerin Leader gruplarına `skycloud:access` iki operatör
betiğiyle kurulur (Forms koltuğunu Leader gruplarına artık `leader-app-roles.sh` yazmaz: uygulama
rolüdür, panelindir): `config/role-groups.sh` ve `config/leader-app-roles.sh` (kuru koşu varsayılan, `--apply`
yazar, ikinci koşu 0 değişiklik; uzlaştırıcıda `KEYCLOAK_RECONCILE_ONLY=role-groups` ve
`leader-app-roles`). Hiçbiri üye eklemez ya da bir şey almaz; `role-groups.sh --audit` doğrudan rol
sahiplerini ve izinli yerler dışındaki grup eşlemelerini kişi adı basmadan sayar (runbook §26, §27).
Harness `tests/role-groups.sh` tek başına çalışır.

Grup yolu yaprağı (`group_path_app`, istemci ve rol yok): uygulama grubu token'ın `groups` claim'indeki
tam yoluyla tanır, yaprak rol taşımaz; tutarsa `WARNING` olur, alınmaz. Tek örneği
`/ROLLER/OPENBAO-ADMIN`: OpenBao'nun OIDC rolü `admin` bu yola bağlanır (bağlama OpenBao tarafında;
OpenBao yöneticiliği `/ADMIN`'den ayrı tutulur). Üyeliği panelden verilir.

## Keycloak konsolu (master realm)

Keycloak konsolu master realm'dedir: her kişi orada kendi ayrı hesabıyla girer (rol-temizligi 03;
Entra'nın ayrı yönetici hesabı). Operatör betiği `config/master-console.sh` (kuru koşu varsayılan,
`--apply` yazar, ikinci koşu admin olayı bırakmaz; master uzlaştırıcının dışındadır) `/KONSOL`
gruplarını (`config/master-console.json`: `e-skylab-realm` ve `e-skylab-sandbox-realm`'in bütün
rolleri, `impersonation` hariç), Cookie adımı olmayan `konsol-passkey` akışını (parola, sonra
passkey; `security-admin-console`, `account-console` ve `account`'a client ezmesiyle bağlı), passkey
politikasını, e-skylab'ın brute force değerlerini ve 30 günlük kullanıcı ve admin olaylarını kurar.
Üyeliğe dokunmaz; `admin` sahiplerini, yaprak üyelerini, `/KONSOL` dışından `<realm>-realm` rolü
taşıyanları ve passkey'i olmayan konsol kişilerini kişi adı basmadan sayar. `--remove-override` akış
ezmesini geri alır. Konsol politikası ve acil erişimin genel kuralı runbook §34 ve §35'te. Harness
`tests/master-console.sh` tek başına çalışır (Chromium'da sanal authenticator).

## Kod alanı ve panel alanı

Kod alanı ve panel alanı (Microsoft Entra'nın Enterprise app modeli): rol
tanımları, "atama gerekli" (`config/app-assignments.json`, tam olarak core'un uygulama rolleri;
`tests/check-app-assignments.sh` core'un kopyasıyla karşılaştırır), Privileged kökler, `/ROLLER`,
yönetici rolleri, servis hesapları ve varsayılan rol koddadır; uygulama rolünün ekip grubuna ya da
kişiye ataması panelindir ve uzlaştırıcı ona dokunmaz. Operatör adımları:
`KEYCLOAK_RECONCILE_ONLY=app-assignments` (her eşlemeyi `KOD|…` ya da `PANEL|…` satırıyla sınıflar,
yalnız okur), `default-roles` (`broker/read-token`'ı varsayılan rolden ve onun içindeki bileşik rollerden, ör.
`USER`, alır, IdP'lerde "Stored tokens readable"ı kapatır; kuru koşulu), `tohum-atamalar` (tek seferlik başlangıç ataması: bütün en üst
ekiplere SkyForms, Leader gruplarına ve ALGOLAB'a SkyNotify "onaya gönder"; yedekli, işaretli, ikinci
kez uygulanmaz). `KEYCLOAK_RECONCILE_CHECK=true` tam uzlaştırmanın ve `core-roles`'ın kuru koşusudur:
her yazma `would kcadm …` satırıdır, hiçbir şey yazılmaz. `skyforms`'un token'ı `skyforms-core-audience`
kapsamıyla `aud: core` taşır (Forms'un kişi seçicisi core'u kişinin token'ıyla çağırır); `skyapp`'inki de
`skyapp-core-audience` kapsamıyla (sky-app core'u kişinin token'ıyla çağırır: `/v1/users/me`, biletler,
SkyPass, yoklama; `skyapp` tam kapsamlıdır, `aud: core` yalnız core rolü olana audience-resolve'dan
geliyordu). Ayrıntı: runbook §33.
