# Keycloak 26.7.4 → 26.8.2

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md). Yedek, geri
yükleme provası ve uzlaştırıcı kimliğinin kurulumu için genel yol:
[keycloak-26.7.4-upgrade-runbook.md](keycloak-26.7.4-upgrade-runbook.md).

## Neden

26.7.x kolu 26.7.5'te bitti. Giriş sayfasında stored XSS (CVE-2026-107889, `kcSanitize` +
`fixURLs`) yalnız 26.8.2'de, `manage-users` taşıyan yöneticinin yönetici rolü taşıyan gruba katılarak
`realm-admin` olması (CVE-2026-94000) 26.8.1'de düzeltildi. Kaynaklar: Keycloak'ın
[upgrading guide](https://www.keycloak.org/docs/latest/upgrading/#migration-changes) (26.7.5, 26.8.0,
26.8.1, 26.8.2 bölümleri) ve GitHub sürüm notları.

## Bu depoda değişenler

- Taban imaj `quay.io/keycloak/keycloak:26.8.2` (etiket ve digest; 2026-12-07 derlemesi, aynı Keycloak
  revizyonu `26018f2a`), SPI ve RabbitMQ sağlayıcısı
  `keycloak.version` 26.8.2'ye karşı derlenir. SPI ve tema kodu değişmedi.
- **Admin REST API audience (26.8.2):** Admin REST API artık yalnız `aud`'unda realm'in Admin API
  adresi ve `scope`'unda `kc-admin-api` olan token'ı kabul eder; Keycloak'ın göçü bu kapsamı yalnız
  `admin-cli` ve `security-admin-console`'a verir. Uzlaştırıcı onu kendi istemci kimliğiyle Admin REST
  API çağıranlara varsayılan istemci kapsamı olarak verir (`account-center-config`, `core`,
  `skynotify-backend`, `secret-rotator`); ayrıntı: [reconciler.md](reconciler.md#uzlaştırıcının-kimliği).
  `config/bootstrap-reconciler.sh` kapsamı uzlaştırıcı kimliğine de verir.
- Uzlaştırıcı oturumu (`config/ReconcileSession.java`) kcadm 26.8'de de açılır: yönetici CLI'ın
  kaynaklarında 26.7.4 → 26.8.2 arasında yalnız özel truststore'un self-signed kabulü ve yapılandırma
  dosyasının her yazımda 0600 yapılması değişti; oturumun dokunduğu sınıflar aynı.
- `tests/login-code-persistent-checks.sh`: brute force kayıtları artık veritabanında (aşağıda); başarılı
  girişin sayaç sıfırlaması aşaması, önceki aşamaların bıraktığı Keycloak kilidini önce temizler.
- `tests/admin-api-audience.sh` (entegrasyon, roles-noop grubu): realm'i yükseltme sonrası hâline getirir
  (çağıranlarda `kc-admin-api` yok, birinde opsiyonel) ve yayın yolunu sınar: uzlaştırıcı kimliği ilk
  okumada durur ve `admin-api` adımını söyler, core'un token'ı 401; adımın kuru koşusu beş yazımı adlandırır
  ve yazmaz; gerçek koşu kapsamı verir, core'un token'ı 200; ikinci koşu ve kuru koşusu yazmaz.

## Production yayın sırası

1. Keycloak veritabanının şifreli dökümü (`ops/wizards/sablonlar/yayin-oncesi-dokum.sh`). Geri
   dönüşün tek yolu budur.
2. Eski Keycloak durur, yenisi sonra başlar (aynı veritabanında iki sürüm birlikte koşmaz; Swarm
   güncelleme sırası `stop-first`, hata eylemi `rollback` değil). 26.8.2 açılışta şemayı göç ettirir;
   `login-failures` özelliği ve 26.8.2'nin istemci kaydı politikası göçü kayan güncellemeyi desteklemez.
   Dokploy'daki imaj alanı sabit digest olmalı.
3. `/health/ready`, açılış günlüğünde Liquibase göçünün bittiği ve hata olmadığı görülür.
4. Her realm için (`e-skylab`, `e-skylab-sandbox`) operatör oturumuyla
   `KEYCLOAK_RECONCILE_ONLY=admin-api` (önce `KEYCLOAK_RECONCILE_CHECK=true`). Bu adıma kadar core,
   SkyNotify, OpenBao döndürücüsü ve uzlaştırıcı kimliği Admin REST API'den 401 alır.
5. Tam uzlaştırma (kuru koşu, sonra gerçek koşu).
6. Doğrulama: core'un Admin REST okuması (panelde kişi kartı, son girişler), SkyNotify'ın alıcı
   çözümü, OpenBao döndürücüsünün Keycloak kalemleri (sonraki gece koşusu ya da kuru koşu).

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
