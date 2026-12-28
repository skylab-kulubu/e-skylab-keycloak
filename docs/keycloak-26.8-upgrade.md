# Keycloak 26.7.4 → 26.8.3

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md). Yedek, geri
yükleme provası ve uzlaştırıcı kimliğinin kurulumu için genel yol:
[keycloak-26.7.4-upgrade-runbook.md](keycloak-26.7.4-upgrade-runbook.md).

## Neden

26.7.x kolu 26.7.5'te bitti. Giriş sayfasında stored XSS (CVE-2026-107889, `kcSanitize` +
`fixURLs`) 26.8.2'de, `manage-users` taşıyan yöneticinin yönetici rolü taşıyan gruba katılarak
`realm-admin` olması (CVE-2026-94000) 26.8.1'de düzeltildi.

26.8.3 (15 Aralık 2026) bir güvenlik sürümüdür. Kapattığı açıkların listesi ve ayrıntısı Keycloak'ın
sürüm notlarındadır; bu depoyu en çok ilgilendirenler passkey girişi (CVE-2026-114461) ile dış kimlik
sağlayıcıyla ilk giriş akışı (CVE-2026-127227) üzerinedir ve aşağıdaki SPI uyarlamasını gerektirir.
Production 17 Aralık 2026'da 26.7.4'ten doğrudan 26.8.3'e geçti; 26.8.2 production'da hiç çalışmadı.

Kaynaklar: Keycloak'ın
[upgrading guide](https://www.keycloak.org/docs/latest/upgrading/#migration-changes) (26.7.5, 26.8.0,
26.8.1, 26.8.2, 26.8.3 bölümleri) ve GitHub sürüm notları.

## Bu depoda değişenler

- Taban imaj `quay.io/keycloak/keycloak:26.8.3` (etiket ve digest; 2026-12-15 derlemesi), SPI ve
  RabbitMQ sağlayıcısı `keycloak.version` 26.8.3'e karşı derlenir. Tema kodu değişmedi.
- **Seçilen kişi değişmez (26.8.3, CVE-2026-114461):** akış bir kişiyi seçtikten sonra o kişi ancak
  akış baştan başlayınca düşer. `context.clearUser()` artık bütün akışı sıfırlar (bütün auth notları
  dahil) ve akış en baştan yeniden koşar. SPI bu çağrıyı hiçbir yerde kullanmaz:
  - Var olan hesaba bağlama adımı (`SkyExistingAccountPrompt`) kimseyi bir etken kanıtlamadan seçmez.
    Parola sayfası Keycloak'ın kendi formunu çözülmüş hedefin kullanıcı adıyla koşar: yanlış parola
    kimseyi seçmez, kaba kuvvet sayımı, sahte hash ve hata metinleri Keycloak'ındır; sayfada ve
    denenen kullanıcı adında yalnız kişinin kendi yazdığı kalır. Hedefin kullanıcı adı Keycloak'ın
    aramasında başka bir kişiyi bulursa (başkasının e-postasına eşit bir kullanıcı adı) parola sayfası
    bilinmeyen girdi gibi davranır, giriş formu gibi. Parola gönderildiğinde biri seçiliyse, yazılan
    adres ne olursa olsun akış baştan başlar. Hedef, Keycloak'ın kendi adımlarının okuduğu
    `EXISTING_USER_INFO` notuna ancak bütün etkenler kanıtlanınca yazılır. Bir etken bir kişiyi
    seçtikten sonra "başka hesap", "yeni hesap" ya da başka bir adres seçilirse akış baştan başlar;
    broker bağlamı, sayfanın aşaması, yazılan adres ve bir kez gösterilen hata yeniden yazılır
    (Keycloak'ın kendi yeniden doğrulama formu da broker bağlamını böyle korur).
  - Parola sıfırlamanın kişi seçme adımı (`SkyResetCredentialChooseUser`) kimseyi seçmediğinde akış
    sürer; seçilmiş ama posta gönderilemeyecek kişide (kapalı hesap, Birincil e-postası kulüp alanında)
    akış giriş sayfasında "e-posta gönderildi" mesajıyla biter. Keycloak'ın kendi adımı da böyle yapar.
    Biri seçiliyken yazılan girdi başka bir kişiyi gösterirse de aynı mesajla biter; Keycloak'ın adımı
    burada hata sayfası verir, bu da girdinin birine ait olduğunu belli ederdi.
  - Kullanıcı adı/parola formu (`SkyUsernamePasswordForm`) bilinmeyen girdide kimseyi temizlemez;
    26.8.3'te yanlış paroladan sonra da kimse seçilmez.
- **Admin REST API audience (26.8.2):** Admin REST API artık yalnız `aud`'unda realm'in Admin API
  adresi ve `scope`'unda `kc-admin-api` olan token'ı kabul eder; Keycloak'ın göçü bu kapsamı yalnız
  `admin-cli` ve `security-admin-console`'a verir. Uzlaştırıcı onu kendi istemci kimliğiyle Admin REST
  API çağıranlara varsayılan istemci kapsamı olarak verir (`account-center-config`, `core`,
  `skynotify-backend`, `secret-rotator`, gece sapma alarmının `sapma-okuyucu`'su); ayrıntı:
  [reconciler.md](reconciler.md#uzlaştırıcının-kimliği).
  `config/bootstrap-reconciler.sh` kapsamı uzlaştırıcı kimliğine de verir.
- **Yönetim arayüzü yalnız konteynerin içinde:** parolasız `/health` ve `/metrics` (port 9000) imajda
  `KC_HTTP_MANAGEMENT_HOST=127.0.0.1` ile yalnız konteynerin loopback adresinde dinler; okuyan her araç
  (yayın araçları, RabbitMQ bekçisi, geri yükleme provası) zaten konteynerin içinden `127.0.0.1:9000`'i
  okur. Seçenek `http-management-host`, çalışma zamanı seçeneği; verilmezse `http-host`'tan (0.0.0.0)
  gelir. Portu makineye açan `docker-compose.yml`, `examples/docker-compose.yml` ve
  `tests/docker-compose.integration.yml` onu `0.0.0.0` yapar (yalnız yerel ve test);
  `tests/check-version-consistency.sh` ikisini de denetler. İmajda HEALTHCHECK yok
  ([neden](cluster-and-health.md)); Swarm da Keycloak'ın sağlığını ağdan sormaz.
- Uzlaştırıcı oturumu (`config/ReconcileSession.java`) kcadm 26.8'de de açılır: yönetici CLI'ın
  kaynaklarında 26.7.4 → 26.8.2 arasında yalnız özel truststore'un self-signed kabulü ve yapılandırma
  dosyasının her yazımda 0600 yapılması değişti; oturumun dokunduğu sınıflar aynı. 26.8.2 → 26.8.3
  arasında yönetici CLI'ın kaynağı değişmedi (yalnız sürüm numaraları).
- Birim testleri: erişim anahtarı sayacı 26.8.3'te karşılaştırıp değiştiren güncellemeyle yazılır
  (`updateStoredCredential(eski, yeni)`); e-posta doğrulayıcısı realm'in e-posta göndericisine Unicode
  alan adı ayarını sorar. Test düzenekleri bu iki çağrıyı tanır.
- `tests/login-code-persistent-checks.sh`: brute force kayıtları artık veritabanında (aşağıda); başarılı
  girişin sayaç sıfırlaması aşaması, önceki aşamaların bıraktığı Keycloak kilidini önce temizler.
- `tests/admin-api-audience.sh` (entegrasyon, roles-noop grubu): realm'i yükseltme sonrası hâline getirir
  (çağıranlarda `kc-admin-api` yok, birinde opsiyonel) ve yayın yolunu sınar: uzlaştırıcı kimliği ilk
  okumada durur ve `admin-api` adımını söyler, core'un token'ı 401; adımın kuru koşusu altı yazımı adlandırır
  ve yazmaz; gerçek koşu kapsamı verir, core'un token'ı 200; ikinci koşu ve kuru koşusu yazmaz.

## Production yayın sırası

1. Keycloak veritabanının şifreli dökümü (`ops/wizards/sablonlar/yayin-oncesi-dokum.sh`). Geri
   dönüşün tek yolu budur.
2. Eski Keycloak durur, yenisi sonra başlar (aynı veritabanında iki sürüm birlikte koşmaz; Swarm
   güncelleme sırası `stop-first`, hata eylemi `rollback` değil). 26.8.3 açılışta şemayı göç ettirir;
   `login-failures` özelliği ve 26.8.2'nin istemci kaydı politikası göçü kayan güncellemeyi desteklemez.
   26.8.3 ayrıca her realm'de `aes-generated` anahtar sağlayıcılarına saklı anahtarın boyunu yazar
   (`secretSize`; anahtar ve kimliği değişmez).
   Dokploy'daki imaj alanı sabit digest olmalı.
3. `/health/ready`, açılış günlüğünde Liquibase göçünün bittiği ve hata olmadığı görülür.
4. Her realm için (`e-skylab`, `e-skylab-sandbox`) operatör oturumuyla
   `KEYCLOAK_RECONCILE_ONLY=admin-api` (önce `KEYCLOAK_RECONCILE_CHECK=true`). Bu adıma kadar core,
   SkyNotify, OpenBao döndürücüsü, gece sapma alarmı ve uzlaştırıcı kimliği Admin REST API'den 401
   alır.
5. Tam uzlaştırma (kuru koşu, sonra gerçek koşu).
6. Doğrulama: core'un Admin REST okuması (panelde kişi kartı, son girişler), SkyNotify'ın alıcı
   çözümü, OpenBao döndürücüsünün Keycloak kalemleri (sonraki gece koşusu ya da kuru koşu), sapma
   alarmının sonraki gece koşusu.

## Geri dönüş

26.8 göçü eski imajla uyumlu değildir (ör. `IDENTITY_PROVIDER.ORGANIZATION_ID` sütunu silinir, oturum
tablolarına sütun ve dizin eklenir); Keycloak veritabanı geri göçünü desteklemez. Eski imaj göç etmiş
veritabanına başlatılmaz: yeni Keycloak durdurulur, döküm temiz bir veritabanına geri yüklenir ve eski
digest ona başlatılır. Dökümden sonraki yazılar (yeni hesaplar, değişen ayarlar, oturumlar) kaybolur.
Bu yüzden Dokploy'un Rollback düğmesi, eski digest'i yeniden deploy etmek ya da Swarm'ın kendiliğinden
geri alması bu yayında geri dönüş değildir.

## Bizi etkileyen davranış değişiklikleri

- **Brute force kayıtları veritabanında** (26.8.0, `login-failures:v2` varsayılan): geçici kilit
  yeniden başlatmada sürer ve düğümler arasında ortaktır. Ayar değişmedi.
- **Gruba katılım (CVE-2026-94000):** yönetici rolü (`realm-management`) taşıyan bir gruba kişi eklemek,
  çağıranın o rolleri atayabilmesini ister; yoksa 403. Hedefimizde böyle grup yok (`role-groups`
  denetimi).
- **Audience eşleyicisi yalnız var olan ve açık istemciyi `aud`'a koyar** (26.8.0): eşleyicinin
  gösterdiği istemci silinir ya da kapatılırsa o `aud` sessizce düşer. Yayında her realm'de
  `included.client.audience` hedeflerinin (core, forms, skycms, skymail, skynotify, account-center)
  var ve açık olduğu denetlenir.
- **Yönetici e-postasıyla parola güncelleme** (26.8.0): yalnız yöneticinin gönderdiği UPDATE_PASSWORD
  postası tamamlanınca e-posta artık doğrulanmış işaretlenmez.
- **SMTP StartTLS zorunlu** (26.8.1): realm SMTP'sinde StartTLS açıksa sunucu STARTTLS sunmazsa gönderim
  düşer (açık metne dönmez). SkyNotify birincil yol; realm SMTP yedektir.
- **Protocol mapper yönetimi** (26.8.2) `manage-realm` ister: uzlaştırıcı kimliği taşıyor.
- **Realm'in varsayılan istemci kapsamları** (26.8.3) `manage-realm` ister: uzlaştırıcı kimliği taşıyor.
- **Protocol mapper'lar istemci bütün olarak yazılınca denetlenir** (26.8.3): bir istemciyi bütün
  olarak güncellemek onun bütün mapper'larını denetler; geçersiz bir mapper istemcinin her
  güncellemesini 400 ile durdurur. Yayındaki kuru uzlaştırma bunu yazmadan önce gösterir.
- **İstenen kimlik doğrulama düzeyi** (26.8.3): `acr` istenen istemcide düzey artık her akışta
  uygulanır; koşulu olmayan bir akışta etkin giriş en az düzey 1'e ulaşır ve `acr` bunu söyler.
  İstemcilerimiz zorunlu `acr` istemez.
- **E-posta adresleri** (26.8.3): realm'in SMTP ayarı varken ve "Allow UTF-8" kapalıyken Keycloak'ın
  e-posta doğrulayıcısı ASCII dışı alan adını reddeder. Üniversite ve kulüp alan adlarının Unicode
  benzerleri (tam genişlik harf, ideografik nokta) böylece hiç saklanmaz ve posta almaz; SPI onlara yine
  o alan adının cevabını verir (`email_school_domain`, `email_club_domain`, kayıtta `club_domain` olayı).
- **`jboss-logging` olay satırları** (26.8.3): değerlerdeki ters bölü `\\` olarak yazılır. Bu depoda
  bu satırları ayrıştıran kod yok.
- **IdP gizli anahtarı** (26.8.1): `clientId`, `tokenUrl`, `tenantId` gibi alanları değiştiren güncelleme
  gerçek secret ister; uzlaştırıcı bu alanları değiştirmez.
- **Full scope allowed** kullanımdan kalkıyor (26.8.0): bu anahtarı açık istemciler her token'da bir
  WARN satırı basar.
- **Varsayılan açık özellikler:** SCIM API (realm başına ayrıca açılır; açılmadı) ve Client Secret
  Rotation.
- **kcadm:** yapılandırma dosyası her kimlik yazımında 0600 yapılır; özel truststore'da yalnız içe
  aktarılmış self-signed sertifika kabul edilir.

## Bakılıp bizi etkilemeyenler

- CVE-2026-107889 sunucunun FreeMarker `kcSanitize`'ındadır. Giriş temamız keycloakify ile istemcide
  çizilir ve onun JavaScript `kcSanitize`'ını kullanır: DOMPurify `href`'i yalnız mutlak
  `http(s)://`, `mailto:`, `tel:` ile başlıyorsa bırakır, `fixURLs` bu öneki değiştiremez (çift
  kodlanmış karakter başvurularıyla denendi). Tema değişmedi.
- Organizations, SAML, X.509, Kerberos, CIBA, dinamik istemci kaydı, Authorization Services ve
  Standard Token Exchange (yalnız admin panelinin istemcisinde açık, panel henüz kullanmıyor) bu
  sürümün kırıcı değişikliklerinden etkilenecek biçimde kullanılmıyor.
- 26.8.3: PAR, cihaz yetkilendirmesi ve CIBA parametre sınırları (kullanılmıyor; CIBA her istemcide
  kapalı), "Link only" kimlik sağlayıcıları (yok), istemci kaydı uç noktasının bearer token denetimi
  (kullanılmıyor), SCIM listeleri (SCIM açık değil). Oturum notu mapper'larımız yalnız `AUTH_TIME` ve
  `sky.embed` notlarını okur; 26.8.3'ün kapattığı `FEDERATED_*` ve `keycloak.userModel` notlarını
  değil. YTÜ girişi Keycloak'ın Microsoft sağlayıcısıdır; OIDC sağlayıcısının `email_verified`
  değişikliği onu etkilemez.
