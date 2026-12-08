# Keycloak sistem e-postaları SkyNotify üzerinden ([ADR 0045](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0045-keycloak-system-mail-is-templated-and-sent-by-skymail.md))

Keycloak'ın doğrulama, parola sıfırlama, e-posta değişikliği ve YTÜ bağlama
postaları kulübün posta alanı olan SkyNotify'ın sistem şablonlarıyla yazılır ve
SkyNotify tarafından gönderilir. Metin değişikliği artık Keycloak sürümü
gerektirmez. SkyNotify kapalı, ulaşılamaz ya da postayı reddediyorsa posta
Keycloak'ın kendi SMTP'siyle, değişmemiş stok şablonuyla yine de çıkar; güvenlik
postaları SkyNotify'ı beklemez.

SPI iki sağlayıcı kaydeder (`e-skylab-spi`, `com.skylab.mail`):

| Sağlayıcı | SPI | Kimlik | Görevi |
| --- | --- | --- | --- |
| `SkyNotifyEmailTemplateProviderFactory` | `emailTemplate` | `skynotify` | Keycloak'ın hangi şablonu istediğini yakalar, üretimi stok `freemarker` sağlayıcısına bırakır |
| `SkyNotifyEmailSenderProviderFactory` | `emailSender` | `skynotify` | Postayı SkyNotify'a POST eder, başarısızlıkta Keycloak'ın `default` göndericisine devreder |

İkisi de `order()` değeriyle Keycloak'ın kendi sağlayıcılarının önüne geçer;
derleme seçeneği gerekmez. Devre dışıyken davranış birebir stok davranıştır.

SPI 1.29.0'dan ([ADR 0091](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md)) önce sağlayıcı kimliği `sky-mail`, ortam `SKY_MAIL_*`, gizli anahtar
bağlaması `/run/secrets/sky-mail/client.secret` idi. Yeni imaj eski adları okumaz: production'da
imaj, `SKYNOTIFY_*` ortamı ve `/run/secrets/skynotify/client.secret` bağlaması (Dokploy →
Advanced → Volumes) aynı dağıtımda değişir. Eski ortamla açılan yeni imajda gönderici kapalı
kalır ve postalar SMTP'den çıkar.

## Genel bakış

Keycloak'ın doğrulama, parola sıfırlama, e-posta değişikliği ve YTÜ bağlama
postaları kulübün posta alanı SkyNotify'ın sistem şablonlarıyla yazılır ve SkyNotify
tarafından gönderilir ([ADR 0045](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0045-keycloak-system-mail-is-templated-and-sent-by-skymail.md)). SPI iki sağlayıcı kaydeder: `skynotify` şablon
sağlayıcısı stok `freemarker` sağlayıcısını sararak Keycloak'ın hangi şablonu
istediğini ve bağlantı ile ömrünü oturum üzerinde kaydeder, üretimi olduğu gibi
devreder; `skynotify` göndericisi bu kaydı alıp
`POST {SKYNOTIFY_BASE_URL}/v1/mail_tasks/single` ile `template_key`, alıcı ve
`body_variables` gönderir. İkisi de `order()` ile Keycloak'ın kendi
sağlayıcılarının önüne geçer, derleme seçeneği gerekmez.

Şablon eşlemesi `keycloak.verify-email`, `keycloak.reset-password`,
`keycloak.update-email`, `keycloak.idp-link`, `keycloak.personal-email-confirm`
ve eşlenmeyen her posta için `keycloak.generic`'tir. SkyNotify Go `text/template`
kullandığından eksik değişken `<no value>` basar; bu yüzden `link`,
`linkExpirationMinutes`, `code`, `codeExpirationMinutes`, `firstName`, `username`,
`realmDisplayName` ve `subjectKey` her postada, bilinmiyorsa boş string olarak
gönderilir. Kişisel e-posta postası link değil kod taşır ve sky-account'un
`EmailResource.TEMPLATE` sabitiyle eşlenir. SMTP test
postası realm'in kendi ayarlarını kanıtladığı için SkyNotify'a hiç uğramaz.

Yetki, `keycloak-mailer` gizli service account istemcisinin client credentials
token'ıdır (`skynotify:access` + `skynotify:mails:send`); token süresi dolmadan
30 saniye öncesine kadar bellekte önbelleklenir. Yalnız `201` gönderildi
sayılır: 404 (şablon anahtarı yok ya da arşivlenmiş), başka 4xx, 5xx, zaman
aşımı, token hatası ve kapalı sağlayıcı dahil her durum Keycloak'ın kendi SMTP
göndericisine, üretilmiş stok gövdeyle devreder ve tek satır
`skynotify_fallback reason=<sabit sözcük> template=<anahtar>` günlüğü düşer;
satır adres, bağlantı, token ya da gizli anahtar taşımaz.

Yapılandırma ortamdan gelir: `SKYNOTIFY_ENABLED` (varsayılan `false`),
`SKYNOTIFY_BASE_URL`, `SKYNOTIFY_CLIENT_ID`, `SKYNOTIFY_CLIENT_SECRET_FILE`
(varsayılan `/run/secrets/skynotify/client.secret`), `SKYNOTIFY_TOKEN_URL`
(varsayılan realm issuer'ından türetilir) ve `SKYNOTIFY_TIMEOUT_MILLISECONDS`
(varsayılan 5000 toplam, bağlantı bütçesi en çok 2000). Biçimi bozuk bir değer
fabrikayı başarısız eder; gizli anahtar dosyası eksik ya da boşsa sağlayıcı
kapalı tarafa düşer (tek `skynotify_disabled reason=…` uyarısı) ve postalar
SMTP'den çıkmaya devam eder.

Operatör `keycloak-mailer` istemcisini `config/create-mailer-client.sh` ile
oluşturur, Keycloak'ın ürettiği gizli anahtarı üretim sunucusunda
`/opt/weblab/account-center-keycloak/credentials/mailer-client.secret`
dosyasına (`root:root`, `0640`; Keycloak süreci uid 1000, gid 0 ile çalışır ve
dosyayı grup üzerinden okur) yazar ve bu dosya salt okunur olarak
`/run/secrets/skynotify/client.secret` yoluna bağlanır. Production Keycloak bir
Dokploy uygulamasıdır ve bu Compose dosyasını kullanmaz: bağlama ve `SKYNOTIFY_*`
değişkenleri Dokploy'da elle tanımlanır. Anahtar her token isteğinde okunur; döndürme dosyanın içeriğini
yerinde güncellemekle yapılır. Eşleme tablosu, değişkenler, ortam, geri düşüş
sözcükleri ve operatör adımları
[`docs/keycloak-mail-via-skynotify.md`](keycloak-mail-via-skynotify.md)
belgesindedir.

## Neden iki sağlayıcı

Keycloak'ın `EmailSenderProvider` arayüzü göndericiye şablon kimliği değil,
üretilmiş konu ve gövde verir; o noktada postanın hangi şablon olduğu
kaybolmuştur. Bu yüzden `skynotify` şablon sağlayıcısı stok `freemarker`
sağlayıcısını sarar: Keycloak'ın çağırdığı yöntemden (veya genel `send(...)`
aşırı yüklemelerindeki `.ftl` adından) SkyNotify şablon anahtarını ve değişkenleri
çıkarır, bunları iki sağlayıcının da paylaştığı `KeycloakSession` üzerinde bir
özniteliğe koyar ve üretimi olduğu gibi devrederek devam eder. Gönderici bu
kaydı oturumdan alır (tek seferlik), SkyNotify'a gönderir; stok üretim zaten
yapılmış olduğu için geri düşüş gönderecek bir gövdeye her zaman sahiptir.

Devir noktası thread-local değil oturum özniteliğidir: oturum tam olarak bir
postanın kapsamıdır, istekle birlikte atılır ve birim testinde sunucu
çalıştırmadan doğrulanabilir.

## Şablon eşlemesi

Şablon anahtarları SkyNotify'da `system: true` sistem şablonlarıdır.

| Keycloak çağrısı | Keycloak gövde şablonu | SkyNotify `template_key` | `subjectKey` |
| --- | --- | --- | --- |
| `sendVerifyEmail` | `email-verification.ftl` | `keycloak.verify-email` | `emailVerificationSubject` |
| `sendPasswordReset` | `password-reset.ftl` | `keycloak.reset-password` | `passwordResetSubject` |
| `sendEmailUpdateConfirmation` | `email-update-confirmation.ftl` | `keycloak.update-email` | `emailUpdateConfirmationSubject` |
| `sendConfirmIdentityBrokerLink` | `identity-provider-link.ftl` | `keycloak.idp-link` | `identityProviderLinkSubject` |
| `send(...)` | `sky-personal-email-confirm.ftl` (`EmailResource.TEMPLATE`) | `keycloak.personal-email-confirm` | çağıranın konu anahtarı (`skyPersonalEmailConfirmSubject`) |
| `send(...)` | `sky-login-code.ftl` (`EmailCodeAuthenticator.MAIL_TEMPLATE`) | `keycloak.login-code` | `skyLoginCodeSubject` (kayıt kodunda `skySignUpCodeSubject`) |
| `send(...)` | `sky-account-erasure-notice.ftl` (`AccountErasureNotice.MAIL_TEMPLATE`) | `account.deletion-in-progress` | `skyAccountErasureNoticeSubject` |
| `SkyNotifyNotice.sendLoginCodeAlarm` (şablon sağlayıcısız, düz metin yedekli) | — | `keycloak.login-code-alarm` | `skyLoginCodeAlarmHalfSubject` / `skyLoginCodeAlarmFullSubject` / `skyLoginCodeAlarmCeilingSubject` |
| `sendExecuteActions` | `executeActions.ftl` | `keycloak.generic` | `executeActionsSubject` |
| `sendEvent`, `sendOrgInviteEmail`, `sendVerifiableCredentialOffer`, eşlenmemiş her `send(...)` | ilgili `.ftl` | `keycloak.generic` | Keycloak'ın konu anahtarı |
| `sendSmtpTestEmail` | `email-test.ftl` | — (SkyNotify'a gitmez) | — |

Eşlenmeyen bir posta sessizce kaybolmaz: `keycloak.generic` şablonuyla, gerçek
Keycloak konu anahtarını `subjectKey` değişkeninde taşıyarak gider. SMTP test
postası realm'in kendi SMTP ayarlarını kanıtlamak içindir; SkyNotify'a hiç
uğramaz, bekleyen bir kayıt varsa da temizlenir.

E-postayla girişin kodu (eskylab-login-ux 08) de genel `send(...)`'tan geçer ve
`EmailCodeAuthenticator.MAIL_TEMPLATE` sabitiyle eşlenir; `code`, `codeExpirationMinutes` ve
`purpose` (`login`; kayıtta `signup`, ileride `link`) taşır. Kayıt kodu (eskylab-login-ux 09) hesabı
olmayan bir adrese gider: şablon sağlayıcıları bir kişi için çizdiğinden, posta yalnız bellekte duran bir
yer tutucu kişiyle (adres ve giriş sayfasının dili, hiçbir yere yazılmaz) gönderilir; konu anahtarı
`skySignUpCodeSubject`, `firstName` ve `username` boş, SMTP yedeğindeki FreeMarker kopyası `purpose`'a
göre kayıt metnini yazar. Posta istekten sonra arka planda, kendi
oturumunda gönderilir; oturuma isteğin adresi (URI) verilir, token uç noktası ondan türetildiği için
SkyNotify yolu arka planda da çalışır. Genel günlük sınırın operatör alarmı alarm grubunun (varsayılan `/ADMIN`) her üyesine ayrı bir
tek posta olarak gider (`keycloak-mailer`'ın `skynotify:mails:send` yetkisiyle; SkyNotify'ın grup
gönderimi `skynotify:mails:write` isterdi): metni kodda kurulduğu için şablon sağlayıcısına uğramaz,
SkyNotify mesajı oturuma doğrudan yazılır (`SkyNotifyNotice`) ve SkyNotify yoksa göndericiye verilen düz
metin SMTP'den çıkar; SkyNotify şablonu yarı, dolu ve yanlış kod tavanı (güvenlik incelemesi K2: günün
ilk hesabı tavana ulaştığında) durumlarını `subjectKey`'den ayırır. Sayılar (tavan, hesap sayısı) her
postaya giden dokuz değişkende yoktur: SkyNotify metni bunları sabit cümleyle söyler, düz metin yedeği
ve sunucu günlüğü (`sky_email_code_wrong_ceiling accounts=… ceiling=…`) sayıları taşır. Giriş kodu 8
hanedir (Hesap Merkezi'nin kodu 6).

Hesap Merkezi'nin kişisel e-posta kodu (K3c) genel `send(...)` aşırı
yüklemesinden geçer. Eşleme, sky-account'un postayı gönderdiği sabitin kendisini
(`EmailResource.TEMPLATE`) okur; iki ad ayrı ayrı yazıldığında bir kez ayrışmış ve
posta kodsuz olarak `keycloak.generic`'e düşmüştü. Ad eşlemesi tema dizinini
(`html/`, `text/`), büyük-küçük harfi ve `.ftl` uzantısını yok sayar. Bu posta
link değil 6 haneli bir kod taşır: `code` ve `codeExpirationMinutes`.

## Gövde değişkenleri

SkyNotify konuyu ve gövdeyi Go `text/template` ile üretir; eksik bir değişken
`<no value>` basar. Bu yüzden her posta dokuz değişkeni **her zaman** taşır,
Keycloak bilmiyorsa boş string olarak:

| Değişken | Kaynağı |
| --- | --- |
| `link` | Keycloak'ın eylem bağlantısı (olmayan postalarda boş) |
| `linkExpirationMinutes` | Bağlantının dakika cinsinden ömrü (ondalık metin, yoksa boş) |
| `code` | Kişisel e-posta kodu (6 rakam) ya da e-postayla giriş ve kayıt kodu (8 rakam); yalnız `keycloak.personal-email-confirm` ve `keycloak.login-code`, diğerlerinde boş |
| `codeExpirationMinutes` | Kodun dakika cinsinden ömrü (`10`; kod taşımayan postalarda boş) |
| `purpose` | Kodun amacı: `login` (giriş), `signup` (kayıt, eskylab-login-ux 09; ileride `link`); yalnız `keycloak.login-code`, diğerlerinde boş |
| `firstName` | `user.firstName` |
| `username` | `user.username` |
| `realmDisplayName` | Realm görünen adı, yoksa Keycloak'ın kuralıyla baş harfi büyütülmüş realm adı |
| `subjectKey` | Keycloak'ın konu anahtarı (konular SkyNotify'da sabit Türkçe metindir) |

İstek gövdesi:

```json
POST {SKYNOTIFY_BASE_URL}/v1/mail_tasks/single
{
  "template_key": "keycloak.verify-email",
  "recipient_email": "...",
  "recipient_full_name": "...",
  "body_variables": {
    "link": "...", "linkExpirationMinutes": "60", "code": "", "codeExpirationMinutes": "", "purpose": "",
    "firstName": "...",
    "username": "...", "realmDisplayName": "...", "subjectKey": "emailVerificationSubject"
  }
}
```

`recipient_email` Keycloak'ın o posta için çözdüğü adrestir; e-posta değişikliği
onayı gibi adres geçersiz kılan postalarda yeni adrese gider.
`recipient_full_name` ad ve soyaddan, ikisi de yoksa kullanıcı adından üretilir.

## Yetkilendirme

Gönderici, realm'in token uç noktasından `keycloak-mailer` gizli istemcisiyle
client credentials akışıyla token alır (HTTP Basic). Service account'un
`skynotify:access` ve `skynotify:mails:send` rolleri ve aynı roller scope
mapping'inde olmalıdır; token `resource_access.skynotify.roles` içinde ikisini de
taşır. Token bellekte, süresi dolmadan 30 saniye öncesine kadar önbelleklenir;
SkyNotify isteği reddederse önbellek hemen boşaltılır. Token hiçbir günlüğe,
hiçbir `toString()` çıktısına girmez.

## Ortam değişkenleri

Hepsi fabrika ilklendirmesinde bir kez okunur ve doğrulanır.

| Değişken | Varsayılan | Anlamı |
| --- | --- | --- |
| `SKYNOTIFY_ENABLED` | `false` | `true` olmadıkça hiçbir şey doğrulanmaz, her posta SMTP'den çıkar |
| `SKYNOTIFY_BASE_URL` | — (etkinken zorunlu) | SkyNotify API kökü; HTTPS, sorgu/parça ve kimlik bilgisi taşımaz. Paylaşılan bir API host'unda düz bir yol taşıyabilir (`/api/skynotify`); nokta segmenti, kodlanmış karakter, boş segment ve sondaki `/v1` reddedilir. Uç nokta köke `/v1/mail_tasks/single` eklenerek kurulur |
| `SKYNOTIFY_CLIENT_ID` | `keycloak-mailer` (compose) | Gizli service account istemcisi |
| `SKYNOTIFY_CLIENT_SECRET_FILE` | `/run/secrets/skynotify/client.secret` | Gizli anahtarın salt okunur bağlandığı mutlak dosya yolu |
| `SKYNOTIFY_CLIENT_SECRET` | — | Yalnız `SKY_HARNESS=1` ile (entegrasyon koşumu); başka yerde yok sayılır |
| `SKYNOTIFY_TOKEN_URL` | realm issuer'ından türetilir | Sabitlemek isteyen operatör için; `/protocol/openid-connect/token` ile bitmelidir |
| `SKYNOTIFY_TIMEOUT_MILLISECONDS` | `5000` | Toplam istek bütçesi, 1000–15000 arası. Bağlantı bütçesi bunun ve 2000 ms'nin küçüğüdür |

Biçimi bozuk bir değer (HTTPS olmayan adres, aralık dışı süre, olanaksız istemci
kimliği) operatör hatasıdır ve fabrikayı `IllegalStateException` ile
başarısızlığa uğratır. Gizli anahtar dosyasının eksik ya da boş olması ise
**kapalı tarafa düşer**: sağlayıcı devre dışı kalır, başlangıçta tek bir
`skynotify_disabled reason=secret_file_missing` (veya `…_empty`) uyarısı düşer ve
her posta SMTP'den çıkmaya devam eder. Posta sunucusunun hiç açılmaması, geri
düşen bir posta sunucusundan kötüdür.

`SKYNOTIFY_ENABLED` varsayılanı `false` olduğu için iyileştirilmiş imaj derlemesi
(`kc.sh build`, her fabrikayı çalışma zamanı ortamı olmadan ilklendirir) hiçbir
şey doğrulamaz ve gizli anahtara ihtiyaç duymaz.

## Geri düşüş

201 dışındaki her yanıt gönderilmemiş sayılır. Özellikle **404**: SkyNotify o
durumda kuyruk kaydı yazmaz, posta "gönderildi" sayılırsa sessizce kaybolur.
Her geri düşüş, Keycloak'ın `default` göndericisine üretilmiş konu ve gövdeyle
devreder ve tek satır günlük düşer:

```
skynotify_fallback reason=<sabit sözcük> template=<şablon anahtarı>
```

| `reason` | Ne oldu | Günlük düzeyi |
| --- | --- | --- |
| `disabled` | Sağlayıcı kapalı ya da gizli anahtar dosyası açılışta yoktu | DEBUG |
| `not_mapped` | Bu sağlayıcının şablonlamadığı bir posta (SMTP test postası) | DEBUG |
| `config` | Realm issuer çözülemedi, çağrılacak token uç noktası yoktu | WARN |
| `token` | Client credentials token'ı alınamadı | WARN |
| `template_missing` | SkyNotify 404: şablon anahtarı yok ya da arşivlenmiş | WARN |
| `refused` | Başka bir 4xx ya da 201 olmayan bir 2xx | WARN |
| `unavailable` | SkyNotify 5xx | WARN |
| `timeout` | İstek bütçesi içinde yanıt gelmedi | WARN |
| `transport` | SkyNotify'a ulaşılamadı | WARN |
| `response` | 201 geldi ama kullanılabilir bir görev kimliği yoktu | WARN |

Sözcük dağarcığı kapalıdır ve satırda başka hiçbir şey yoktur: adres, bağlantı,
token ya da gizli anahtar günlüğe hiçbir yoldan giremez. Birim testleri bunu
her `reason` için ayrı ayrı doğrular.

## Operatör adımları

1. **Mailer istemcisi.** `keycloak-mailer` gizli service account istemcisini
   imajdaki idempotent betikle oluşturun (K2; ayrıntı ve runbook §6 için
   [`docs/v2-identity-reconcile-runbook.md`](v2-identity-reconcile-runbook.md)):

   ```bash
   docker compose -f docker-compose.yml run --rm --no-deps -it \
     --entrypoint /opt/keycloak/config/create-mailer-client.sh \
     keycloak-config --admin-user <admin> --apply
   ```

   Betik `skynotify` istemcisinin rollerini oluşturmaz; yoksa uyarır. SkyNotify
   tarafında `skynotify:access` ve `skynotify:mails:send` var olduktan sonra betiği
   yeniden çalıştırın.

2. **Gizli anahtar dosyası.** Anahtarı Keycloak üretir, hiçbir betik yazdırmaz.
   Kabuk geçmişi ve terminal kaydı kapalıyken bir kez okuyup üretim sunucusuna
   yazın:

   ```bash
   install -d -m 0750 -o root -g root /opt/weblab/account-center-keycloak/credentials
   umask 077
   kcadm.sh get clients/<client-uuid>/client-secret -r e-skylab \
     | jq -r .value > /opt/weblab/account-center-keycloak/credentials/mailer-client.secret
   chown root:root /opt/weblab/account-center-keycloak/credentials/mailer-client.secret
   chmod 0640 /opt/weblab/account-center-keycloak/credentials/mailer-client.secret
   ```

   Dosya salt okunur olarak `/run/secrets/skynotify/client.secret` yoluna
   bağlanır. Keycloak konteynerde uid 1000, **gid 0** ile çalışır (ek grubu
   yoktur), bu yüzden dosyayı grup üzerinden okur: `root:root` sahipliği ve
   `0640` izni bunu verir. `root:1000` vermez. 1000 bir kullanıcı kimliğidir,
   sürecin grubu değildir; 2026-09-24'te production'da sağlayıcı bu yüzden
   `skynotify_disabled reason=secret_file_missing` dedi. `0600` de vermez.
   Dosyanın sonundaki satır sonu kırpılır.

   Anahtar her token isteğinde dosyadan okunur; döndürme için dosyanın içeriğini
   **yerinde** güncelleyin (aynı inode), Keycloak'ı yeniden başlatmak
   gerekmez. Dosyayı silip yerine yenisini koymak bağlamayı kopardığı için
   yeniden başlatma gerektirir.

3. **Etkinleştirme.** Production Keycloak bir **Dokploy uygulamasıdır**; bu
   depodaki `docker-compose.yml`'yi kullanmaz, dolayısıyla oradaki varsayılanlar
   ve bağlama production'a ulaşmaz. Dokploy'da:
   - Advanced → Volumes → Bind Mount: host yolu
     `/opt/weblab/account-center-keycloak/credentials/mailer-client.secret`,
     bağlama yolu `/run/secrets/skynotify/client.secret` ("File Mount" değil:
     o, anahtarı Dokploy veritabanına kopyalar);
   - Environment: `SKYNOTIFY_ENABLED=true`,
     `SKYNOTIFY_BASE_URL=https://api.yildizskylab.com/api/skynotify` ve
     `SKYNOTIFY_CLIENT_ID=keycloak-mailer` (Compose varsayılanı burada yoktur);
   - Deploy. Compose ile çalışan ortamlarda aynı değerler `.env`'e yazılıp
     `keycloak` servisi yeniden başlatılır. Açılışta `skynotify_enabled client=keycloak-mailer`
   satırını arayın; `skynotify_disabled reason=…` görürseniz dosya bağlaması ya
   da izinleri eksiktir.

4. **Realm SMTP'si kalır.** Geri düşüş realm'in kendi SMTP ayarlarını kullanır;
   `emailTheme` ve SMTP yapılandırması olduğu gibi bırakılır. SkyNotify kapalıyken
   davranış stok Keycloak davranışıdır.

## SkyNotify tarafı

Sistem şablonları SkyNotify'da `system: true` işaretlidir ve arşivlenemez; arşiv
denemesi `409` döner. Yanlışlıkla arşivlenmiş ya da silinmiş bir şablonu geri
getirmek için SkyNotify'ın tohumlama çağrısı yeniden çalıştırılır:
`PUT /v1/templates/by-key/:key`. Bu çağrı şablonu anahtarıyla yeniden yazar, yani
tohumlamayı yinelemek bozulmuş bir sistem şablonunu onarır. Gönderici bu arada
404'ü `template_missing` olarak görür ve postaları SMTP'den çıkarmaya devam eder.

## Doğrulama

Birim testleri (`spi/src/test/java/com/skylab/mail`) şablon eşlemesini, altı
değişkenin her zaman gönderildiğini, 201/404/4xx/5xx/zaman aşımı sınıflamasını,
token önbelleğini ve yenilenmesini, gizli anahtar dosyasının okunmasını, kapalı
tarafa düşmeyi ve günlüklerin hiçbir hassas değer taşımadığını doğrular.

Entegrasyon koşumunda (`tests/run-integration.sh`, `skynotify` fixture'ı) gerçek
`keycloak-mailer` service account'u gerçek bir token alır, doğrulama postası
eşlenen şablon anahtarı ve altı değişkeniyle bir kez gönderilir, fixture'ın 404
ve 500 döndüğü iki durumda geri düşüş tetiklenir ve posta fixture'ın SMTP
havuzuna yine de ulaşır.

> **`SKYNOTIFY_BASE_URL` API'nin kökü olmalı, arayüzün değil.** `https://notify.yildizskylab.com`
> SkyNotify'ın tek sayfalık uygulamasıdır ve her yola HTML döndürür; oraya yapılan
> `POST /v1/mail_tasks/single` 200 + HTML alır. Gönderici yalnız 201'i gönderildi saydığı için
> bu hatada her posta sessizce SMTP yedeğine düşer, SkyNotify hiçbir şey görmez. Doğru değer
> core'un `SKYNOTIFY_URL`'siyle aynı kök: `https://api.yildizskylab.com/api/skynotify`
> (kimliksiz istek 403 döner — API'nin orada olduğunu gösterir).
>
> 2026-09-23'e kadar gönderici yol taşıyan bir kökü reddediyordu; bu değerle Keycloak
> `SKYNOTIFY_BASE_URL must carry no path.` diyerek açılmadı (Swarm eski görevi ayakta tuttu).
> SPI artık düz bir yolu kabul ediyor.

## SkyMail'den SkyNotify'a ad taşıması ([ADR 0091](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0091-skymail-is-renamed-skynotify-and-the-name-skymail-goes-to-the-club-mailbox.md), SPI 1.29.0)

Bildirim servisinin Keycloak'taki her adı SkyNotify'dır: istemciler `skynotify`,
`skynotify-backend`, `skynotify-seed`; roller `skynotify:*`; gruplar `/ROLLER/SKYNOTIFY-*` (ekip
kodu kuralının 24 karakteri yüzünden `SKYMAIL-TEMPLATES-WRITE` → `SKYNOTIFY-TEMPLATE-WRITE`);
kapsamlar `skynotify-api-audience` ve `account-erase-skynotify`; Hesap Merkezi'nin eşleyicisi
`account-api-skynotify-audience`; SPI sağlayıcıları `skynotify`, ortam `SKYNOTIFY_*`, gizli
anahtar bağlaması `/run/secrets/skynotify/`. Uzlaştırıcı yalnız yeni adları bilir: eski adlı bir
nesneyi taşımaz, eşleyiciyi adıyla aradığı için taşınmamış bir realm'de yenisini yanına kurar.
Bu yüzden yeni imaj, taşıma betiği koştuktan sonra dağıtılır. Kapsam dışı: User Profile'daki
`skyMail` özniteliği ("SkyMail adresi (eski)").

Var olan realm'lerdeki nesneleri `config/skynotify-rename.sh` yerinde taşır (kcadm; JDK ve
Keycloak'ın Jackson kütüphaneleri yeter, betik eski imajda da koşar). İstemcinin uuid'i, gizli
anahtarı ve service account kullanıcısı (adı istemciyle değişir), rol, grup ve kapsam id'leri
korunur; bu yüzden her rol eşlemesi yerinde kalır. Audience eşleyicilerindeki
`included.client.audience` ve nesnelerin metinleri (Türkçe ek ünlü uyumuyla: SkyMail'e →
SkyNotify'a) değişir. Varsayılan kuru koşudur ve her taşımayı, taşınan her rolün kullanıcı ve
grup sayısını basar; `--apply` yazar, sonra yeniden okur: taşınacak nesne kalmamalı, eski adlı
service account kalmamalı, rol id'si başına sayılar önceki gibi olmalı. Bir nesne hem eski hem
yeni adı taşıyorsa, yeni ad başka nesnede varsa, kuralın geri çeviremeyeceği bir yazım
(`sky-mail`, `Skymail`) ya da 255 karakteri aşan metin çıkarsa hiçbir şey yazmadan durur.
`--reverse` geri almadır (aynı nesneler eski adlara, birebir). `--realm` yalnız `e-skylab` ya da
`e-skylab-sandbox`. Pencerede sandbox realm'i için imaj yayını olmadan, production realm'i
için eski imaj ayaktayken ve yeni imajın tek dağıtımından hemen önce koşar. Harness
`tests/skynotify-rename.sh` stok Keycloak imajında tek başına çalışır.
