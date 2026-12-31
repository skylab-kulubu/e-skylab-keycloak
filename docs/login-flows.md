# Giriş akışları

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

## Parolalı girişte dört tanımlayıcı

Parolalı girişte kullanıcı adı alanı kullanıcı adını, birincil e-postayı, YTÜ bağlantılı
hesabın okul e-postasını ya da kodla kanıtlanmış kişisel e-postayı alır. Bunu SPI'daki
`sky-username-password-form` (`com.skylab.authenticator.SkyUsernamePasswordFormFactory`) yapar:
Keycloak'ın `UsernamePasswordForm`'u, yalnız araması değişmiş; parola denetimi, brute force,
devre dışı hesap, hata mesajları ve passkey yolu Keycloak'ındır. İki kişiyi gösteren ya da
kanıtlanmamış bir adres, yanlış parolayla aynı cevabı alır. YTÜ bağlantılı okul adresi, başkasının
doğrulanmamış birincil e-postasıyla aynıysa YTÜ bağlantılı kişiyi gösterir. Uzlaştırıcı onu realm tarayıcı
akışı `browser plus passkey`'de `auth-username-password-form`'un yerine, aynı alt akışa ve
aynı önceliğe koyar; `KEYCLOAK_PASSWORD_FORM=auth-username-password-form` geri alır. Ayrıntı ve
geri dönüş sırası:
[`docs/v2-identity-reconcile-runbook.md`](v2-identity-reconcile-runbook.md) §15.

## YTÜ hesabını bağlarken okul adresi başka hesaptaysa

Bir adres iki hesapta kanıtlıysa girişte kimseyi göstermez. Hesap Merkezi'nden ("YTÜ hesabını
bağla", `kc_action=idp_link`) yapılan bağlama bu yüzden, bağlanacak okul adresi başka bir hesapta
kanıtlıysa reddedilir: o hesabın doğrulanmış birincili, YTÜ bağlantılı okul e-postası, damgalı kişisel
e-postası ya da kullanıcı adıysa, ya da aynı Microsoft hesabı ona bağlıysa. Doğrulanmamış bir birincil
bağlamayı engellemez; adresi yalnız yazmış biri gerçek sahibini durduramaz.

- **Yarış.** Veritabanında bir özniteliğin ya da Microsoft hesap kimliğinin tekliği yoktur.
  `YtuLinkGuard` denetimi yazmadan önce iki dar kilit alır (`OwnershipKeys`: PostgreSQL transaction
  advisory lock): önce okul adresi, sonra Microsoft hesabı. Sıra her yolda aynıdır, sorgu önbelleksizdir,
  kilit commit'e dek tutulur. İki hesap aynı anda aynı adresi bağlarsa ikincisi bekler, birincinin
  satırını görür ve reddedilir. Yalnız aynı adresle ya da aynı Microsoft hesabıyla gelenler birbirini
  bekler. Adresi yazan öbür yollar (`sky-account`'un e-posta uçları, kulüp e-postası) realm satırından
  sonra aynı adres kilidini alır. PostgreSQL dışındaki veritabanında (geliştirme H2'si) dar kilitlerin
  yerine realm satırı kilitlenir. Admin REST ve toplu içe aktarma kilit almaz.
- **Süre dolarsa.** Kilit beş saniyede alınamazsa hiçbir şey yazılmaz. Hesap Merkezi
  `kc_action_status=error` alır ve yeniden denetir; ilk YTÜ girişi 503 sayfasında "Şu an
  tamamlanamadı. Sayfayı yenileyip yeniden dene." der, yenilenen sayfa kaldığı yerden sürer. Olay
  kaydına adres ya da Microsoft kimliği eklenmez.
- **İlk girişin iki isteği.** Keycloak hesabı bir istekte açar, bağlantıyı sonraki istekte yazar; ilk
  isteğin kilitleri arada biter. `BrokerLinkCommitGuard` bağlantı yazılırken aynı kilitlerle denetimi
  yineler; kilit beş saniyede alınamazsa kişiye yeniden giriş yapması söylenir (Keycloak o isteğin
  kodunu tükettiği için yenilemek işe yaramaz). Arada aynı YTÜ hesabı başka hesaba bağlandıysa
  bağlantı geri alınır ve kişi aynı metni görür. Bu, "hesabın var mı" sorusu kapalı realm'de de
  çalışır. Açılmış hesap bağlantısız ve adresi doğrulanmamış kalır; kişinin sonraki YTÜ girişi
  bağlantının olduğu hesabı açar. Kilit alınamadığı için bağlantı hiç yazılmadıysa sonraki YTÜ girişi
  "Bu hesap zaten var" sayfasına gelir. O hesabın parolası olmayabilir; sayfadaki "E-postana gelen
  kodla gir" giriş sayfasına götürür, kod hesabı açar ve adresini doğrular.
- **Var olan hesabı seçen kişi.** "Evet, giriş yap ve bağla" ile seçilen hesaba, okul adresi üçüncü
  bir hesapta kanıtlıysa bağlantı yazılmaz. Kişi hesabını yazdığı sayfaya aynı metinle döner.
- **Kapanmayan yollar.** Öbür hesaptaki doğrulanmamış birincil, bağlamadan sonra giriş koduyla ya da
  Keycloak'ın doğrulama postasıyla doğrulanabilir; o adım kilidi almaz. Bunu yalnız o posta kutusunun
  sahibi yapabilir. Adres o zaman iki hesapta da kanıtlı olur ve girişte kimseyi göstermez. İlk
  girişin profil sayfası `@` içeren kullanıcı adını yalnız Microsoft'tan geldiyse kabul eder; "hesabın
  var mı" sorusu kapalıyken o sayfa Keycloak'ın kendi sayfasıdır ve bu kural orada yoktur.
- **Kime söylenir.** Ret yalnız o adresle YTÜ'de az önce giriş yapmış kişiye görünür; öbür hesabın
  kim olduğunu söylemez.
- **Cevap.** `SkyIdpLinkAction` uygulamaya `kc_action_status=school_email_in_use` ile döner. Bu değeri
  bilmeyen uygulama onu başarısız bağlama sayar. Kayıt sonundaki YTÜ adımında açılan hesap durur;
  sonraki sayfa ("Girişini kolaylaştır") aynı metni gösterir ve kişi kayda devam eder.
- **Onay sayfası** hangi SKY LAB hesabına bağlandığını ad ve e-postayla gösterir.
- **Dokunulmayanlar.** Bağlı hesabın YTÜ girişi ve önceden aynı adresi paylaşan hesaplar olduğu gibi
  çalışır. İlk YTÜ girişinde "Yeni hesap aç" cevabı beklerken aynı YTÜ hesabı başka yerde bağlandıysa
  ikinci hesap açılmaz, aynı metin gösterilir.

## Parola sıfırlama ve OTP doğrulaması

Parola sıfırlamada ("Şifremi unuttum") da aynı dört tanımlayıcı geçer. Bunu SPI'daki
`sky-reset-credentials-choose-user` (`com.skylab.authenticator.SkyResetCredentialChooseUser`)
yapar: Keycloak'ın `reset-credentials-choose-user`'ı, yalnız araması parolalı girişinki. Sayfa her girdide
aynı "e-posta gönderildi" cevabını verir; bağlantı her zaman kişinin birincil e-postasına gider,
yazılan adrese değil. Keycloak'ın yerleşik `reset credentials` akışı değiştirilemediği için
uzlaştırıcı onu bir kez `sky reset credentials` adıyla kopyalar, adımı kopyada değiştirir, sonra
realm'i kopyaya bağlar; `KEYCLOAK_RESET_CHOOSE_USER=reset-credentials-choose-user` Keycloak'ın
adımını geri koyar. Ayrıntı ve geri dönüş sırası: runbook §17.

OTP'li kişi parolayı sıfırlarken kayıtlı doğrulayıcısının kodunu girer (Microsoft SSPR ve
Google gibi): uzlaştırıcı kopyanın "Reset - Conditional OTP" alt akışında Keycloak'ın `reset-otp`'si
(yeni doğrulayıcı kurdurur) yerine `auth-otp-form`'u koyar; koşul (`conditional-user-configured`)
aynen kalır, OTP'siz kişiye kod sorulmaz, OTP kaydı silinmez. `KEYCLOAK_RESET_OTP_STEP=reset`
Keycloak'ın adımını geri koyar. Ayrıntı: runbook §17.1.

## Birincil e-postası olmayan eski YTÜ hesapları

Faz 2'den önce YTÜ girişiyle açılan hesapların birincil e-postası (`email`) yoktur:
`MicrosoftMapper` ilk girişte adresi siler. Operatör `config/fill-missing-primary-from-school.sh`
ile bu hesaplara bir kereye mahsus okul adresini birincil yapar.
Yalnız dört koşulun hepsi sağlanırsa yazar: `email` boş, OBS bağlantısı var, `schoolEmail`
dolu ve geçerli bir adres, adres başka hiçbir hesabın `email`, `schoolEmail` ya da
`personalEmail` değeri değil. Yazılan: `email` = kırpılmış, küçük harfli okul adresi,
`emailVerified=true`; hesabın geri kalanı okunduğu gibi kalır, posta gönderilmez, her yazma bir
UPDATE USER admin olayı bırakır. Koşulu tutmayanlar yalnız sayılır (`noObsLink`, `noSchoolEmail`,
`invalidSchoolEmail`, `taken`); `--skipped-list` onları `0600` izinli yeni bir dosyaya yazar.
Varsayılan kuru koşu, `--apply`; `--realm` yalnız `e-skylab` ya da `e-skylab-sandbox`; kcadm
prompt düzeni ya da `--kcadm-config`. Seçim kodu betiğin içindedir ve imajın JDK'sı ile
derlenir; imaj yayını gerekmez. Production sunucusunda operatör sihirbazıyla koşar. Harness `tests/fill-missing-primary-from-school.sh` tek başına
çalışır.

## İlk YTÜ girişi ve broker akışları

Faz 2'den sonra ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md)) ilk YTÜ girişiyle açılan hesap
okul adresini doğrulanmış birincil e-posta olarak alır; boş birincil kalmaz. Bunu SPI'daki
`sky-ytu-first-login` (`com.skylab.authenticator.SkyYtuFirstLogin`) yapar: first broker login
akışının ilk adımıdır, `MicrosoftMapper`'ın boşalttığı aracı e-postasına `schoolEmail`'i
(kırpılmış, küçük harf; yalnız `std.yildiz.edu.tr` ve `yildiz.edu.tr` alan adlarında) yazar. Adres
kimsede yoksa ya da bir hesabın doğrulanmış `email`'i veya (e-postayla giriş açıkken) kullanıcı
adıysa yazılır; ikincisinde
Keycloak'ın hazır "var olan hesap" yolu (onay, sonra yeniden kimlik doğrulama) ikinci hesap
açılmasını önler. Adres başka bir hesabın `schoolEmail`'i, `personalEmail`'i ya da doğrulanmamış
`email`'iyse, ya da IdP `syncMode=FORCE` iken Keycloak'ın bildiği bir adres ya da aracı kullanıcı
adıysa yazılmaz (OBS FORCE'a alınmadan önce adım `off` ile kapatılır) ve profil
sayfası koruma kapalıyken bugünkü gibi çıkar. Bağlama
kipinde ve e-postası gelen kimlikte hiçbir şey yapmaz.
`MicrosoftMapper` değişmedi: bağlı hesapların birincil adresi hiçbir YTÜ girişinde değişmez.
Uzlaştırıcı Keycloak'ın yerleşik `first broker login` akışını bir kez `sky first broker login`
adıyla kopyalar, adımı "review profile"dan önce REQUIRED ekler, profil sayfasını yalnız eksik
alan varsa gösterir (`update.profile.on.first.login=missing`), bağlantıyla doğrulamayı
(`idp-email-verification`) kapatır ([ADR 0044](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0044-two-e-mails-per-person-either-signs-in-primary-is-chosen.md)), sonra realm'in first broker login bağlamasını
kopyaya çevirir. Bu yalnız açıkça istenince olur: `KEYCLOAK_YTU_FIRST_LOGIN=on` açar, `off` realm'i
yerleşik akışa geri bağlar; varsayılan `keep` bağlamayı olduğu gibi bırakır (tam uzlaştırma
özelliği açıp kapatmaz, bağlı kopyayı yalnız onarır). Kendi ilk giriş akışı seçili olan bir IdP
realm bağlamasını görmez; uzlaştırıcı kimliği IdP okuyamadığı için OBS'yi bir kez operatör oturumu
(`KEYCLOAK_RECONCILE_ONLY=first-broker-login`) realm bağlamasına bırakır. Üretimdeki OBS'nin elle
yapılmış `first broker login for obs` geçersiz kılması da yalnız biçimi yerleşik akışla aynıysa
kaldırılır (adı OBS'ye not edilir, akış silinmez); `off` onu geri yazar. Ayrıntı, üretim sırası ve geri dönüş: runbook §22. Harness
`tests/ytu-first-login.sh` tek başına çalışır (stok imaj, SPI jar'ı, taklit YTÜ kiracısı).
Üretimde elle yapılmış iki broker akışı da koddadır (keycloak-yayin 02, operatör adımı
`KEYCLOAK_RECONCILE_ONLY=broker-flows`, kuru koşusu `KEYCLOAK_RECONCILE_CHECK=true`): OBS'nin post broker
login akışı `post-broker-passkey-offer` yalnız passkey teklifini (REQUIRED) taşır, hiç çalışmayan
"cond 2fa" alt akışı (tek koşulu DISABLED) kaldırılır; bağsız `first broker login + http ` kopyası,
hiçbir realm bağı, IdP, istemci geçersiz kılması ya da üst akış onu göstermiyorsa silinir. Bağlıysa ya da alt
akışta etkin bir koşul varsa adım hiçbir şey değiştirmeden durur (exit 1). Runbook §22.

## Kayıt sonrası seçenekler (SPI 1.27.0)

SPI 1.27.0, gerçek e-posta kaydından sonra isteğe bağlı YTÜ bağlama ve native erişim anahtarı/parola
önerilerini ekler. Özgün uygulamanın OIDC callback'i korunur; native YTÜ yetkisi olmayan RP açıklama
ve atlama yolunu kullanır. `KEYCLOAK_AFTER_SIGN_UP=keep` varsayılandır; kayıt ve yayın ayrı kapıdır.
Akış, güvenlik, uzlaştırıcı ve geri dönüş: [Kayıt sonrası seçenekler](after-sign-up-credentials.md).

## Kalıcı e-posta kodu hata sınırı (SPI 1.26.0)

SPI 1.26.0, e-posta giriş ve mevcut hesaba bağlama kodlarında hesap başına kalıcı ardışık yanlış
kod sayacını ekler: 100 sınırı gün değişiminde ve yeniden başlatmada korunur; gerçek başarılı LOGIN
sıfırlar. Genel ekran/HTTP, günlük bütçeler ve TOTP koşulları korunur. Bakım reseti, UserProfile
API yerine aynı kullanıcı kilitli SQL ile yapılır. Mimari, test ve yayın sırası:
[Kalıcı e-posta kodu hata sınırı](email-code-consecutive-failures.md). Kayıt açılmadan önce
tüm örnekler yeni SPI'ye geçmeli ve yeni alarm şablonu seed edilmiş olmalıdır.

## Mevcut hesaba bağlama (SPI 1.25.0)

SPI 1.25.0, yeni Microsoft hesabını mevcut SKY LAB hesabına kanıtla bağlamak için
`sky-existing-account-prompt` ekler. `KEYCLOAK_EXISTING_ACCOUNT_PROMPT=on` yalnız etkin
SKY LAB first-broker kopyasında soru, native parola/passkey + TOTP veya current-primary'ye altı
haneli link kodu sunar; varsayılan `keep` kurulmamış özelliği açmaz. Primary ve doğrulama durumu
korunur; native/A6 callback'leri PostgreSQL'de aynı Microsoft subject'in çift hesaba bağlanmasını
engelleyen dar transaction guard'ını paylaşır. `off` yeni adımları geri alır ve pending kanıtları
iptal eder. Ayrıntı, veritabanı şartı ve yayın kapıları:
[`docs/broker-existing-account.md`](broker-existing-account.md), runbook §31.
Gerçek PostgreSQL 17/Keycloak harness'i `tests/existing-account-link.sh` ve CI'daki
`email-code-and-account-link` işinin adımıdır; test fixture'ları üretim JAR'ına girmez.

## Kişisel e-posta önerisi (SPI 1.18.0)

Bilet 21'den sonra (SPI 1.18.0) aynı ilk girişin sonunda bir kez kişisel e-posta önerisi çıkar:
"Mezun olunca okul adresin kapanabilir. Kişisel e-postanı ekle." Adres kutusu, [Kod gönder],
[Şimdilik geç]. `sky-ytu-first-login` okul adresini yeni hesabın birincili olarak yazdığında
(adres kimsede yokken) giriş oturumuna SPI'daki `sky-personal-email-offer` gerekli eylemini
(`com.skylab.account.PersonalEmailOffer`) ekler; realm'de eylem kayıtlı ve açık değilse eklemez.
Sayfa gelmeden önce eylem yeniden bakar: hesabı bu oturum açmış olmalı
(`BROKER_REGISTERED_NEW_USER`), birincil hâlâ o doğrulanmış okul adresi olmalı, kişinin
`personalEmail`'i ve `personalEmailOfferSkippedAt` işareti olmamalı; değilse giriş sayfasız
sürer. Bu yüzden bağlanan hesapta, A6'da, YTÜ'süz girişte ve ikinci kez çıkmaz. Kod, Hesap
Merkezi'nin `email/change-request`'iyle aynı ortak parçadan geçer
(`PersonalEmailVerification`: adres kuralı, aynı `sky-personal-email-confirm` postası ve SkyNotify
eşlemesi, kanıt kaydı; `PendingEmailChanges`: 6 hane, 10 dakika, 5 yanlışta ölür, tek kullanım,
yalnız tuzlu özet). Kod deposundaki kayıt kullanıcıya değil, yalnız bu giriş oturumunun bir
kimlik doğrulama notunda duran rastgele bir tutamağa bağlıdır; kod başka oturumda ya da Hesap Merkezi'nde
çalışmaz. Gönderim sınırı: giriş oturumu başına 3, adres başına saatte 3, IP sınıfı (IPv4 /24,
IPv6 /64) başına saatte 100, realm genelinde saatte 200 (saat dilimleri); anahtarlar realm'e özel,
realm'in HS512 anahtarından türetilmiş bir alt anahtarla HMAC'tir: IP ve adres saklanmaz, sınıf yalnız
HMAC olarak saat bitene dek bellekte durur. Başka hesabın kullanıcı adı, `email`, `schoolEmail`, `personalEmail`'i ya da `clubEmail`'i olan
adres Hesap Merkezi'ndeki gibi `email_taken` ile reddedilir ve bütçeler bu denemeden önce düşülür;
kişinin kendi okul adresi, üniversite alan adı (`yildiz.edu.tr` ve her alt alan adı, Unicode
benzerleri dahil: alan adı IDNA `toASCII` biçiminde karşılaştırılır) ve kulüp alan adı
(`yildizskylab.com` ve her alt alan adı, aynı karşılaştırma) bütçe harcamadan reddedilir
(`email_school_domain`, `email_club_domain`). Doğru kodda `personalEmail` + `personalEmailVerifiedAt` yazılır,
birincil okul adresi kalır, giriş uygulamaya döner. "Şimdilik geç" `personalEmailOfferSkippedAt`
yazar (User Profile'da, yalnız yönetici düzenler). Olaylar `CUSTOM_REQUIRED_ACTION`,
`sky_personal_email_offer` ayrıntısı: `shown`, `code_sent`, `added`, `skip` (ve hatalar). Tema
sayfası `sky-personal-email-offer.ftl` (`theme/src/login/PersonalEmailOffer.tsx`); temasız realm
için SPI'nın kendi yedek şablonu vardır. Uzlaştırıcı: `KEYCLOAK_PERSONAL_EMAIL_OFFER=on` eylemi
kaydeder ve açar, `off` kapatır (geri dönüş), varsayılan `keep` dokunmaz. Ayrıntı: runbook §23.

## Bu cihazda oturumum açık kalsın mı? (SPI 1.19.0)

SPI 1.19.0'dan sonra her YTÜ girişinin sonunda "Bu cihazda oturumum açık kalsın mı?" sorusu çıkar
(Microsoft'un federasyonlu girişten sonraki "Stay signed in?" sorusunun karşılığı). [Evet, açık kalsın] oturumu beni-hatırla oturumu yapar (realm'in beni-hatırla
süreleri, kalıcı çerez); [Hayır] olağan oturum bırakır, tarayıcı kapanınca biter. Sayfa ortak
bilgisayarda Hayır'ı seçmeyi söyler ve beni-hatırla sürelerini realm'den gün olarak yazar. YTÜ
düğmesi IdP'ye giden bir bağlantıdır: parola formundaki "Beni hatırla" kutusu oraya taşınmaz, bağlı
bir hesabın sonraki YTÜ girişlerinde de realm'e bağlı hiçbir akış çalışmaz. Her girişte çalışan tek
şey realm'in gerekli eylemleridir; soru bu yüzden SPI'daki `sky-stay-signed-in` gerekli eylemidir
(`com.skylab.authenticator.SkyStaySignedIn`). `evaluateTriggers` onu giriş OBS üzerinden geldiyse
kullanıcıya değil giriş oturumuna ekler. Cevap Keycloak'ın kendi `REMEMBER_ME` kimlik doğrulama
notudur; Keycloak kullanıcı oturumunu gerekli eylemlerden sonra bu notla açar
(`AuthenticationProcessor.attachSession`), parola formundaki kutu da aynı notu yazar. Realm'de
beni-hatırla kapalıyken, IdP'ye `prompt=none` ile iletilen pasif girişte (gerekli eylem orada
`interaction_required` olur), `kc_action`'da ve canlı bir oturumun içindeki yeniden kimlik
doğrulamada (`prompt=login`, `max_age`: Keycloak o oturumu olduğu gibi tutar) sorulmaz. Aynı girişte
bir kez sorulur. Olay `CUSTOM_REQUIRED_ACTION`, ayrıntı `sky_stay_signed_in` = `yes` ya da `no`.
Parola ve geçiş anahtarı girişindeki "Beni hatırla" kutusu değişmedi. Tema sayfası
`sky-stay-signed-in.ftl` (`theme/src/login/StaySignedIn.tsx`); temasız realm için SPI'nın yedek
şablonu vardır. SPI 1.22.0'dan sonra soru e-postaya gelen kodla girişte de çıkar. Uzlaştırıcı: `KEYCLOAK_STAY_SIGNED_IN=on` eylemi kaydeder, açar ve realm'in bütün
gerekli eylemlerinden sonraya koyar (kişisel e-posta önerisinden sonra); `off` kapatır (geri dönüş);
varsayılan `keep` dokunmaz, sıra bozulmuşsa uyarır. Ayrıntı: runbook §24.

## Yeniden kimlik doğrulamanın YTÜ'ye iletilmesi (SPI 1.20.0)

SPI 1.20.0'dan sonra Keycloak'ın yeniden kimlik doğrulaması YTÜ'ye iletilir. Keycloak açık bir
oturumu olan kişiden yeniden kimlik doğrulama istediğinde (istemcinin `max_age`'i aşıldı, bir
`kc_action` taze giriş istiyor ya da istemci `prompt=login` gönderdi) YTÜ düğmesi ve
`kc_idp_hint=OBS` Microsoft'a `prompt=login` gönderir; Microsoft kimlik bilgisi ister, açık bir
Microsoft oturumu artık girişi sessiz geçirmez. Microsoft Entra'nın federasyondaki IdP'ye taze
giriş isteğini iletmesinin (`promptLoginBehavior`) karşılığıdır. Bunu SPI'daki
`com.skylab.broker.SkyMicrosoftIdentityProviderFactory` yapar: Keycloak'ın yerleşik `microsoft`
sağlayıcısının yerine aynı kimlikle kaydolur (Keycloak aynı kimlikte özel fabrikayı yerleşiğe
yeğler), bu yüzden OBS'nin ayarına dokunulmaz. Keycloak'ın kendi kararı kullanılır:
`CookieAuthenticator`'ın yazdığı `FORCED_REAUTHENTICATION` notu. Oturumsuz ilk girişte ve geçerli
SSO'da istek değişmez; IdP'de ayarlı ya da istemcinin gönderdiği bir `prompt` olduğu gibi gider.
`SKY_FORWARD_REAUTHENTICATION=false` (ya da SPI seçeneği
`spi-social--microsoft--forward-reauthentication`) Keycloak'ın kendi davranışını geri getirir
(geri dönüş, yeniden başlatmayla; runbook: `docs/keycloak-26.7.4-upgrade-runbook.md` §8); varsayılan
`true`, başka bir değer ERROR loglanır ve `false` sayılır, sunucu yine açılır. İstemcinin
`prompt`'u (boş ya da `none` dahil) Keycloak'ın kuralıyla olduğu gibi gider, ikinci bir `prompt`
eklenmez. Harness
`tests/microsoft-reauthentication.sh` tek başına çalışır (stok imaj, SPI jar'ı, `microsoft` tipinde
OBS; Microsoft'a gidilmez, yalnız Keycloak'ın yönlendirmesi okunur); optimize imajda
`run-integration.sh`'ın `login` grubu da aynı yönlendirmeye bakar.

## E-postayla devam et: giriş kodu (SPI 1.21.0)

SPI 1.21.0'dan sonra "E-postayla devam et": herkes e-postasına gelen 6 haneli kodla girebilir
([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md); e-skylab sözlüğünde "Login code"). Bunu SPI'daki `sky-email-code`
(`com.skylab.account.EmailCodeAuthenticator`) yapar: kişi e-posta adresini ya da kullanıcı adını yazar,
kod hesabın birincil e-postasına (birincili olmayan YTÜ hesabında okul adresine) gider, hangi
tanımlayıcı yazılmış olursa olsun (parolalı girişin `LoginIdentifiers` kuralı). Adres sayfası her
girdide aynıdır; hiçbir hesaba çıkmayan, iki kişiye çıkan ya da kapalı bir hesaba çıkan girdi de aynı
kod sayfasını ve hiç postalanmayan bir kodu alır, posta istekten sonra arka planda gider (yanıt süresi
aynı). Kod 6 hane, 10 dakika, 5 yanlışta ölür, tek kullanım, yalnız isteyen giriş oturumunda (tarayıcı
ve sekme) çalışır, yalnız tuzlu özeti saklanır (`LoginCodes`, Hesap Merkezi'nin koduyla ortak
`SingleUseCodes`); yeni kod eskisini geçersiz kılar, "yeniden gönder" 60 saniye sonra açılır.
SPI 1.22.1'e geçişte önceki sürümden kalan 8 haneli kodlar kabul edilmez; kişi "Kodu yeniden gönder"
ile bir kez yeni kod ister. Hata hesabın varlığına göre değişmez. Yanlış kod
Keycloak'ın kaba kuvvet sayacına kişinin hatası olarak yazılır; kilitli ya da kapalı kişi doğru kodla da
giremez. Doğru koddan sonra realm'in koşullu OTP'si gelir: TOTP'si olan kişiye TOTP yine sorulur
([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md)). Gönderim sınırı: giriş oturumu başına saatte 5, IP sınıfı başına saatte 100, adres başına
15 dakikada 3 ve günde 10, realm genelinde günde 500 (`SKY_EMAIL_CODE_DAILY_LIMIT`). Adres sınırını aşan
istekte posta gitmez, ekran aynı kalır, oturumun eski kodu da yerini postalanmayan yeni koda bırakır
(güvenlik incelemesi B3: kalan deneme sayısı iki tanımlayıcının aynı hesaba çıktığını söylemesin); genel sınır giriş
kodunu durdurmaz, yarısında ve dolduğunda `/ADMIN` grubunun etkin ve adresi olan üyelerine posta
(`SKY_EMAIL_CODE_ALARM_GROUP`, `off` ile yalnız `sky_email_code_budget` log satırı) gider. Hesap başına
günde yaklaşık 10 yanlış kod (`SKY_EMAIL_CODE_WRONG_CODES_PER_ACCOUNT`, güvenlik incelemesi; eşzamanlı oturumlar birkaç deneme aşabilir): tavana
ulaşan hesaba gün bitene kadar kod postalanmaz, ekran aynı kalır, önceden gönderilmiş kod artık
denetlenmez (denemesi yanlış sayılır); günün ilk böyle hesabı aynı alarm grubuna posta, her biri
`sky_email_code_wrong_ceiling` log satırı yazar. Sayfa hiçbir zaman "hesap yok" demez: kimseye
postalanmamış bir kodun tutturulması süresi dolmuş kod gibi görünür (olayda `no_account`). Koddan
sonraki OTP Admin Console'da kapatılırsa OTP'li kişi kodla giremez (`otp_unguarded`, güvenlik
incelemesi). Posta SkyNotify'ın `keycloak.login-code` şablonuyla (SkyNotify
yoksa SPI'nın FreeMarker kopyası) çıkar: konuda kod yok, bağlantı yok. Olaylar: başarılı giriş
Keycloak'ın `LOGIN` olayı, ayrıntısı `sky_method=email_code`; her ret `LOGIN_ERROR`, ayrıntısı
`sky_email_code` (`wrong_code`, `rate_limited`, `rate_limited_address`, `account_locked`, …), IP'siz
ve yazılan tanımlayıcı olmadan (olaylar jboss-logging ile sunucu günlüğüne de düşer). Uzlaştırıcı
`KEYCLOAK_EMAIL_CODE_LOGIN=on` realm'in tarayıcı akışında parola alt akışının yanına ALTERNATIVE
`sky email code` alt akışını kurar (`sky-email-code`, koşullu OTP, passkey önerisi), `off` onu
DISABLED yapar (geri dönüş), varsayılan `keep` dokunmaz; operatör adımı
`KEYCLOAK_RECONCILE_ONLY=email-code-login`. Ayrıntı, üretim sırası ve geri dönüş: runbook §29. Harness
`tests/login-by-email-code.sh` tek başına çalışır (stok imaj, SPI jar'ı, SkyNotify fixture'ı, Mailpit).
Giriş teması: ilk ekrandaki e-posta düğmesi, Keycloak adımı `auth.authenticationSelections`'ta
sunuyorsa (`sky-email-code-display-name`) koda geçer, sunmuyorsa bugünkü parola görünümünü açar;
`sky-email-code.ftl` sayfası (`theme/src/login/EmailCode.tsx`) adres ve kod aşamalarını, 60 saniyelik
yeniden gönderme sayacını, `one-time-code` alanını, "Parolanla gir"i ve passkey'i taşır. SPI 1.22.0'dan
sonra "Bu cihazda oturumum açık kalsın mı?" kodla girişte de sorulur (kod sayfasında "Beni hatırla"
yok) ve son sayfa olduğu için `LOGIN` olayının `sky_method=email_code` ayrıntısını korur.

## E-postayla kayıt (SPI 1.23.0)

SPI 1.23.0'dan sonra aynı kapıdan e-postayla kayıt ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md); e-skylab sözlüğünde
"Self-registration"); realm başına, varsayılan kapalı. Ayar `sky-email-code` yürütmesinin Keycloak
yapılandırmasındadır (`sign-up`, yapılandırma adı `sky email code sign-up`); Keycloak'ın hazır kayıt
sayfası (`registrationAllowed`) kapalı kalır. Açıkken hiçbir hesaba çıkmayan bir e-posta adresine kayıt
kodu gider (`purpose=signup`, aynı sayfa, aynı bütçeler; genel sınır dolunca yalnız kayıt kodları durur,
yanlış kayıt kodları adres başına aynı günlük tavana sayılır). Doğru kod ayrı bir tema sayfası
(`sky-email-code-sign-up.ftl`, `theme/src/login/EmailCodeSignUp.tsx`) açar: adres salt okunur, ad ve soyad,
KVKK yalnız bilgilendirir. "Hesabı aç" hesabı User Profile ile açar (`ProfileSignUpAccounts`, yönetici
bağlamı, realm'in ad ve adres doğrulamaları): adres doğrulanmış birincil ve kanıtlı kişisel adres
(`personalEmailVerifiedAt`), kullanıcı adı formdaki ad ve soyaddan `ad.soyad` olarak (`SignUpUsernames`: Türkçe/aksanlı harfler ASCII'ye, Hesap Merkezi'nin
`[a-z0-9._]{3,30}` alfabesi, çakışmada sayı), parola, grup ve realm varsayılanı dışında rol yok,
`REGISTER` olayı (`register_method` ve `sky_method` `email_code`; RabbitMQ'ya kimlikleriyle gider,
[`docs/keycloak-events-to-rabbitmq.md`](keycloak-events-to-rabbitmq.md)); kişi girer, oturum notu
`sky-email-code.signed-up` kayıt sonrası sorular ([after-sign-up-credentials.md](after-sign-up-credentials.md)) içindir. YTÜ alan adındaki adres hesap açmaz, YTÜ
girişine (OBS) yönlendirilir. Adres bu arada bir hesaba eklendiyse ikinci hesap açılmaz, kod o hesapla
girer; aynı adresin iki kaydı tek hesap açar (adres başına bir dakikalık kilit ve veritabanının tekil
e-postası). Tema "Hesap aç"ı yürütme seçimiyle birlikte `sky-email-code-intent=sign-up` göndererek
açar; hesabı olan kişi koddan sonra "Bu adresle zaten hesabın vardı, giriş yaptın." görür. Parola formu
sayfası kaydın açık olduğunu `skyEmailCodeSignUp` ile söyler. Uzlaştırıcı `KEYCLOAK_EMAIL_CODE_SIGN_UP=on`
ayarı açar, `off` kapatır (geri dönüş), `keep` dokunmaz; aynı operatör adımı
(`KEYCLOAK_RECONCILE_ONLY=email-code-login`). Canlıda Sudo e-posta kodu ve çift hesap
koruması olmadan açılmaz; kayıt sonrası sorular, hoş geldin sayfası ve ardışık yanlış kod sayacı da açılmadan önce yayında olmalıdır. Ayrıntı: runbook §30. Harness `tests/sign-up-by-email-code.sh` tek başına
çalışır.

## Silme sürerken giriş (SPI 1.28.0)

Silme sürerken giriş (SPI 1.28.0): core'un `disable_identity` adımı kişiyi yine yalnız
`{"enabled":false}` gövdesiyle kapatır ve isteğe `X-Sky-Account-Erasure: disable_identity`
başlığını ekler. Global olay dinleyicisi `sky-account-erasure-mark` aynı istek ve işlemde kapalı
kişiye yönetilmeyen `skyAccountErasureDisabledAt` özniteliğini (kapatma anı) yazar; başlıksız
kapatma (yönetici, Admin Console, kcadm) işaret koymaz, kişiyi yeniden açan güncelleme işareti
siler, işaret `delete_identity` ile kişiyle birlikte gider. "E-postayla devam et" her kapalı kişiye
aynı kod sayfasını gösterir; kişi işaretliyse istekten sonra, arka planda, giriş kodunun gideceği
adrese SkyNotify'ın `account.deletion-in-progress` şablonuyla "hesap silinme sürecinde" postası
gider, aynı adrese saatte en çok bir kez. Posta ad taşımaz ve `erase_after_send: true` ile gider:
kişinin SkyNotify'daki silme komutu çoktan koşmuş olabilir, SkyNotify satırı gönderince siler. Yönetici kapattığı hesapta davranış aynıdır (posta yok).
Başlığı göndermeyen core'da hiçbir şey değişmez. Harness: `tests/login-by-email-code.sh`.
