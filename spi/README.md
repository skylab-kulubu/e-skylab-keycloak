# SKY LAB Keycloak sağlayıcıları (`e-skylab-spi`)

Keycloak'ın kendisini çatallamadan (fork) SKY LAB'e özgü giriş, hesap, posta ve
yetki davranışlarını ekleyen Java modülü. Tek bir JAR (`e-skylab-spi-1.31.0.jar`)
olarak derlenir ve imajda `/opt/keycloak/providers/` altına konur; `kc.sh build`
onu optimize imaja katar. Ayrı bir GitHub deposu yoktur: kaynak yalnız bu dizindedir.

Keycloak kimlik deposu olarak kalır. Sağlayıcılar Keycloak'ın kendi servislerini
(bearer doğrulama, brute-force koruması, parola ve OTP politikaları, credential
sağlayıcıları, olay kaydı, User Profile) kullanır; ikinci bir kullanıcı deposu yoktur.

| | |
| --- | --- |
| Maven koordinatı | `com.skylab:e-skylab-spi:1.31.0` |
| Java | 21 (`maven.compiler.release`) |
| Keycloak API'si | `keycloak-server-spi`, `keycloak-server-spi-private`, `keycloak-services`, `keycloak-model-jpa` 26.8.3 (`provided`) |
| Test | JUnit 5.13.4, Mockito 5.20.0 (birim) + depo kökündeki `tests/` harness'i (gerçek Keycloak) |

## Sağlayıcılar

`src/main/resources/META-INF/services/` altındaki kayıtlar (Keycloak'ın
`ServiceLoader` ile yüklediği her şey):

| Keycloak SPI'ı | Sağlayıcı kimliği | Sınıf | Ne yapar | Ayrıntı |
| --- | --- | --- | --- | --- |
| `AuthenticatorFactory` | `sky-username-password-form` | `authenticator.SkyUsernamePasswordFormFactory` | Parolalı girişte kullanıcı adı, birincil, okul, kişisel ve kulüp e-postasını kabul eder | [Giriş akışları](../docs/login-flows.md#parolalı-girişte-dört-tanımlayıcı-k4) |
| `AuthenticatorFactory` | `sky-reset-credentials-choose-user` | `authenticator.SkyResetCredentialChooseUser` | "Şifremi unuttum"da aynı tanımlayıcılarla kişiyi bulur | [Giriş akışları](../docs/login-flows.md#parola-sıfırlama-k4b-ve-otp-doğrulaması) |
| `AuthenticatorFactory` | `sky-ytu-first-login` | `authenticator.SkyYtuFirstLogin` | İlk YTÜ girişinde okul adresini doğrulanmış birincil e-posta yapar | [Giriş akışları](../docs/login-flows.md) |
| `AuthenticatorFactory` | `sky-email-code` | `account.EmailCodeAuthenticatorFactory` | "E-postayla devam et": giriş kodu ve e-postayla kayıt | [Giriş akışları](../docs/login-flows.md#e-postayla-devam-et-giriş-kodu-spi-1210) |
| `AuthenticatorFactory` | `sky-existing-account-prompt`, `sky-broker-review-profile`, `sky-existing-account-proven` | `account.SkyExistingAccountPromptFactory` (+ `$Review`, `$Proven`) | Yeni Microsoft hesabını mevcut SKY LAB hesabına kanıtla bağlar | [broker-existing-account.md](../docs/broker-existing-account.md) |
| `AuthenticatorFactory` | `passkey-offer-authenticator` | `passkey.PasskeyOfferAuthenticatorFactory` | Girişten sonra erişim anahtarı (passkey) teklifi | [Giriş akışları](../docs/login-flows.md) |
| `AuthenticatorFactory` | `sky-after-login` | `passkey.SkyAfterLoginAuthenticatorFactory` | Kayıt sonrası seçeneklerin giriş sonu adımı | [after-sign-up-credentials.md](../docs/after-sign-up-credentials.md) |
| `RequiredActionFactory` | `sky-personal-email-offer` | `account.PersonalEmailOffer` | İlk YTÜ girişinin sonunda bir kez kişisel e-posta önerisi | [Giriş akışları](../docs/login-flows.md#kişisel-e-posta-önerisi-spi-1180) |
| `RequiredActionFactory` | `sky-stay-signed-in` | `authenticator.SkyStaySignedIn` | "Bu cihazda oturumum açık kalsın mı?" | [Giriş akışları](../docs/login-flows.md) |
| `RequiredActionFactory` | `sky-sign-up-credentials` | `passkey.SignUpCredentialsRequiredAction` | Kayıttan sonra isteğe bağlı YTÜ, passkey ve parola | [after-sign-up-credentials.md](../docs/after-sign-up-credentials.md) |
| `RequiredActionFactory` | `idp_link` (yerleşiğin yerine) | `passkey.SkyIdpLinkAction` | YTÜ bağlama onayında hesabı gösterir; okul adresi başka hesaptaysa uygulamaya `school_email_in_use` ile döner | [Giriş akışları](../docs/login-flows.md#ytü-hesabını-bağlarken-okul-adresi-başka-hesaptaysa) |
| `IdentityProviderMapper` | `microsoft-department-mapper` | `mapper.MicrosoftMapper` | YTÜ Microsoft girişinde `department` özniteliğini Microsoft Graph'tan yeniler | [Kimlik korumaları](../docs/clients-and-operator-scripts.md#kimlik-korumaları) |
| `SocialIdentityProviderFactory` | `microsoft` (yerleşiğin yerine) | `broker.SkyMicrosoftIdentityProviderFactory` | Keycloak'ın yeniden kimlik doğrulama isteğini Microsoft'a `prompt=login` olarak iletir; başka hesapta kanıtlı okul adresinin bağlanmasını reddeder | [Giriş akışları](../docs/login-flows.md#yeniden-kimlik-doğrulamanın-ytüye-iletilmesi-spi-1200) |
| `EmailTemplateProviderFactory` | `skynotify` | `mail.SkyNotifyEmailTemplateProviderFactory` | Hangi postanın istendiğini kaydeder, üretimi stok `freemarker`'a bırakır | [keycloak-mail-via-skynotify.md](../docs/keycloak-mail-via-skynotify.md) |
| `EmailSenderProviderFactory` | `skynotify` | `mail.SkyNotifyEmailSenderProviderFactory` | Sistem postasını SkyNotify'dan gönderir, olmazsa realm SMTP'sine düşer | [keycloak-mail-via-skynotify.md](../docs/keycloak-mail-via-skynotify.md) |
| `EventListenerProviderFactory` | `sky-email-code-failures` | `account.LoginCodeFailuresListenerFactory` | Başarılı girişte kalıcı ardışık yanlış kod sayacını sıfırlar | [email-code-consecutive-failures.md](../docs/email-code-consecutive-failures.md) |
| `EventListenerProviderFactory` | `sky-account-erasure-mark` | `account.AccountErasureMarkListenerFactory` | core'un silme sırasındaki kapatmasını hesaba işaretler | [Giriş akışları](../docs/login-flows.md#silme-sürerken-giriş-spi-1280) |
| `ProtocolMapper` | `sky-authorization-mapper` | `account.SkyAuthorizationMapper` | `sky_authorization.<istemci>.roles` claim'i (yalnız istemci rolleri) | [Hesap Merkezi istemcisi](../docs/account-center-client.md) |
| `ProtocolMapper` | `sky-session-lifetime-mapper` | `account.SkySessionLifetimeMapper` | `sky_session_started`, `sky_session_expires` claim'leri | [Hesap Merkezi istemcisi](../docs/account-center-client.md) |
| `ProtocolMapper` | `sky-group-overage-mapper` | `mapper.SkyGroupOverageMapper` | 30 grubun üstünde liste yerine Entra tarzı işaret (Group overage) | [Hesap Merkezi istemcisi](../docs/account-center-client.md#group-overage-mapperı) |
| `RealmResourceProviderFactory` | `sky-account` | `account.SkyAccountResourceProviderFactory` | Hesap Merkezi'nin self-servis REST uçları | [sky-account-api.md](../docs/sky-account-api.md) |
| `RealmResourceProviderFactory` | `sky-handoff` | `handoff.SkyHandoffResourceProviderFactory` | SkyApp'ten web'e oturum açık geçiş (Web handoff) | [sky-handoff-api.md](../docs/sky-handoff-api.md) |
| `RealmResourceProviderFactory` | `sky-club-email` | `clubemail.SkyClubEmailResourceProviderFactory` | SkyMail'in Kulüp e-postası (`clubEmail`) yazımı | [sky-club-email-api.md](../docs/sky-club-email-api.md) |

Sınıf adları `com.skylab.` önekiyle kısaltıldı. Sağlayıcıların kendi sayfaları
`src/main/resources/theme-resources/` altındadır (FreeMarker şablonları ve Türkçe/İngilizce
mesajlar); giriş teması aynı sayfaları kendi tasarımıyla çizer, temasız bir realm bu yedek
şablonları kullanır.

## REST uç uzantıları

Üçü de `RealmResourceProvider`'dır; adresleri `/realms/{realm}/<kimlik>/v1` biçimindedir.

| Uzantı | Taban yol | Kim çağırır | Sözleşme |
| --- | --- | --- | --- |
| `sky-account` | `/realms/{realm}/sky-account/v1` | Yalnız Hesap Merkezi BFF'si (`account-center` kişi token'ı) | [docs/sky-account-api.md](../docs/sky-account-api.md) |
| `sky-handoff` | `/realms/{realm}/sky-handoff/v1` | SkyApp (`skyapp` token'ı); yönetim uçları `/ADMIN` grubu ve admin panelinin istemcisi | [docs/sky-handoff-api.md](../docs/sky-handoff-api.md) |
| `sky-club-email` | `/realms/{realm}/sky-club-email/v1` | Yalnız `skymail-service`'in servis hesabı (Uygulama izni `club-email:write`) | [docs/sky-club-email-api.md](../docs/sky-club-email-api.md) |

Hatalar RFC 7807 (`application/problem+json`) biçimindedir; parola, kod, sır ve token günlüğe
yazılmaz.

## Ortam değişkenleri

Sağlayıcılar ayarı Keycloak ortamından okur; hepsinin güvenli bir varsayılanı vardır.

| Değişken | Varsayılan | Anlam |
| --- | --- | --- |
| `SKY_ACCOUNT_YTU_IDP_ALIAS` | `OBS` | YTÜ Microsoft kimlik sağlayıcısının alias'ı |
| `SKY_CLUB_EMAIL_DOMAIN` | `yildizskylab.com` | Kulüp alan adı (Kulüp e-postası, kişisel e-posta ve kayıt kuralları) |
| `SKY_CLUB_EMAIL_CLIENT_ID` | `skymail-service` | `sky-club-email`'i çağırabilen istemci |
| `SKY_HANDOFF_ADMIN_GROUP`, `SKY_HANDOFF_ADMIN_CLIENT` | `/ADMIN`, `admin` | Handoff hedeflerini yöneten grup ve istemci |
| `SKY_EMAIL_CODE_DAILY_LIMIT` | realm başına günde 500 | Giriş kodu genel bütçesi |
| `SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT` | 10 | Hesap başına günlük yanlış kod tavanı |
| `SKY_EMAIL_CODE_ALARM_GROUP` | `/ADMIN` | Bütçe alarm postasının grubu (`off`: yalnız günlük satırı) |
| `SKY_FORWARD_REAUTHENTICATION` | `true` | Yeniden kimlik doğrulamayı Microsoft'a iletme (`false`: Keycloak'ın davranışı) |
| `SKYNOTIFY_ENABLED`, `SKYNOTIFY_BASE_URL`, `SKYNOTIFY_CLIENT_ID`, `SKYNOTIFY_CLIENT_SECRET_FILE`, `SKYNOTIFY_TOKEN_URL`, `SKYNOTIFY_TIMEOUT_MILLISECONDS` | `false`, boş, `keycloak-mailer`, `/run/secrets/skynotify/client.secret`, issuer'dan, `5000` | Sistem postası SkyNotify üzerinden ([ayrıntı](../docs/keycloak-mail-via-skynotify.md)) |
| `SKY_HARNESS` | yok | Yalnız test harness'i: operatör betiklerinin parolayı ortamdan almasına izin verir |

`KC_SPI_REALM_RESTAPI_EXTENSION__SKY_CLUB_EMAIL__CLIENT_ID` ve
`KC_SPI_REALM_RESTAPI_EXTENSION__SKY_HANDOFF__ADMIN_GROUP` / `..._ADMIN_CLIENT` gibi Keycloak SPI
seçenekleri aynı ayarları verir ve ortam değişkeninin önüne geçer.

## Derleme

Normalde imaj derlemesi SPI'yı da derler ve test eder (`Dockerfile`'ın `providers` aşaması,
`mvn verify`). Yalnız JAR gerekiyorsa, depo kökünden Java 21 ve Maven 3.9 ile:

```bash
mvn -B -f spi/pom.xml verify
```

Çıktı `spi/target/e-skylab-spi-1.31.0.jar`'dır. Bazı testler uzlaştırıcının
`config/ReconcileJson.java` kaynağını derler; bu yüzden komut depo içinden koşulur (CI de
`mvn -B -f spi/pom.xml verify` koşar).

## Testler

- **Birim testleri** `src/test/java` altındadır (JUnit 5 + Mockito); `mvn verify` koşar.
- **Gerçek Keycloak sözleşmeleri** depo kökündeki `tests/` altındadır: `sky-account-contract.sh`,
  `sky-handoff-contract.sh`, `sky-club-email-contract.sh`, `login-by-email-code.sh`,
  `ytu-first-login.sh`, `microsoft-reauthentication.sh`, `group-overage-mapper.sh` ve
  ötekiler. Çoğu `tests/run-integration.sh` gruplarında, bir kısmı stok Keycloak imajı +
  bu JAR ile tek başına koşar. Ayrıntı: [docs/development-and-ci.md](../docs/development-and-ci.md).

## Keycloak sürüm uyumu

- Modül Keycloak'ın iç API'lerine (`keycloak-services`, `keycloak-server-spi-private`,
  `keycloak-model-jpa`) karşı derlenir; bu API'ler sürümler arasında değişebildiği için JAR
  yalnız derlendiği Keycloak sürümüyle (bugün **26.8.3**) çalıştırılır.
- `pom.xml`'deki `keycloak.version`, `Dockerfile`'daki Keycloak imajı ve
  `rabbitmq-provider/pom.xml` aynı sürümü söylemelidir; `tests/check-version-consistency.sh`
  bunu CI'da denetler.
- Keycloak yükseltmesi bu üçünü birlikte değiştirir, ardından tam CI ve yükseltme runbook'u
  ([docs/keycloak-26.8-upgrade.md](../docs/keycloak-26.8-upgrade.md), yedek ve geri dönüş için
  [docs/keycloak-26.7.4-upgrade-runbook.md](../docs/keycloak-26.7.4-upgrade-runbook.md)) izlenir.
- SPI sürümü (`pom.xml` `version`) her davranış değişikliğinde artar; `Dockerfile`'daki JAR adı
  aynı sürümü taşır ve sürüm denetimi ikisini karşılaştırır.
