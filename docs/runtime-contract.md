# Çalışma zamanı sözleşmesi

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

- Keycloak `26.8.3`, etiket ve digest birlikte sabitlenmiş tek bir imaj
  referansı olarak kullanılır.
- Keycloak ve iki sağlayıcı derlemesi Java 21 kullanır.
- Maven, Node.js, PostgreSQL ve RabbitMQ derleme/test imajları digest ile
  sabitlenmiştir.
- `kc.sh build` ile PostgreSQL için optimize edilmiş bir Keycloak imajı
  üretilir.
- Yönetim arayüzü (port 9000: `/health`, `/metrics`; parolasız) yalnız konteynerin
  `127.0.0.1`'inde dinler (`KC_HTTP_MANAGEMENT_HOST=127.0.0.1`); okuyanlar konteynerin
  içinden okur. Portu makineye açan yerel ve test compose dosyaları onu `0.0.0.0` yapar.
- `/opt/keycloak/providers` altında tam olarak bir SKY LAB SPI (`1.31.0`),
  kaynaktan derlenen bir SKY LAB giriş teması (`2.0.1`) ve bir RabbitMQ olay
  sağlayıcısı (`3.8.0`; yalnız olay kataloğu, kişisel verisiz gövde, CloudEvents ikili kip, Keycloak işleminde giden kutusu (`SKY_EVENT_OUTBOX`, sağlayıcının Liquibase değişiklik seti; yazım başarısızsa istek 5xx ile biter ve değişiklik geri alınır) ve publisher confirms'lu arka plan aktarıcısı, giden kutusu metrikleri `/metrics`'te, PEM CA ve sunucu adı doğrulamalı TLS:
  [`docs/keycloak-events-to-rabbitmq.md`](keycloak-events-to-rabbitmq.md)) bulunur.
- `account-api:v1`, PAR, geçiş anahtarları ve WebAuthn imaj derlenirken açıkça
  etkinleştirilir.
- `/` adresi (Keycloak'ın karşılama sayfası) Admin Console'a yönlenmez, e-SKY LAB
  tanıtım sayfasını gösterir: `/opt/keycloak/themes/e-skylab-welcome` klasör
  teması, imajdaki `KC_SPI_THEME__WELCOME_THEME=e-skylab-welcome` ile seçilir
  (çalışma zamanı seçeneği; Dokploy'da ayar gerekmez).
- Realm ve istemci ayarları `config/reconcile-account-center.sh` ile sürekli
  uzlaştırılır; tek seferlik realm içe aktarımına güvenilmez.
- Sistem e-postaları `skynotify` sağlayıcılarıyla SkyNotify üzerinden gönderilir;
  SkyNotify kapalı ya da ulaşılamazken realm'in kendi SMTP'si devreye girer.
- Üretim yalnız
  `ghcr.io/skylab-kulubu/e-skylab-keycloak` deposundan imaj çeker ve doğrulanmış
  bir `KEYCLOAK_IMAGE_DIGEST` kabul eder. Çalışma zamanı, ön kontrol ve
  uzlaştırıcı aynı `repository@sha256:digest` değerini kullanır.
- Üretim mevcut ortak PostgreSQL 18 servisine bağlanır. Compose ayrı bir
  PostgreSQL servisi veya veri diski oluşturmaz.
- Yönlendirilmiş HTTP başlıkları yalnız
  `KEYCLOAK_PROXY_TRUSTED_ADDRESSES` izin listesindeki vekillerden kabul edilir.

Giriş teması [`theme/`](../theme/) içinden Keycloakify `11.16.0` ile yeniden
derlenir. Birim, imaj, gerçek Keycloak ve Chromium testleri; WebAuthn alanlarını,
yeniden denemeyi, “beni hatırla” aktarımını, AIA ekranlarını, klavye kullanımını,
kontrastı ve azaltılmış hareket tercihlerini korur. Giriş sayfası, erişim
anahtarı teklifi ve Keycloak'ın diğer bütün sayfaları (parola yenileme, doğrulama
uygulaması, erişim anahtarı kaydı, hata, bilgi, çıkış onayı, kimlik sağlayıcı bağlama…)
tek bir tasarım sistemini paylaşır: renkler, köşe yarıçapı ve yazı tipi
`@skylab-kulubu/skylcn-ui` token'larından gelir, `theme/src/login/legacy-login.css`
bunları giriş rollerine bağlayan tek stil dosyasıdır. `Template.tsx` her sayfayı
giriş sayfasının `LegacyFrame` çerçevesinde (solda sayfa, geniş ekranda sağda
animasyonlu SKY LAB logolu tanıtım paneli, KVKK altbilgisi, dil seçimi) çizer ve bütün metinler `i18n.ts` içinden gelir
(önce Türkçe, sonra İngilizce).

`https://e.yildizskylab.com/` adresini doğrudan açan kişi Keycloak'ın
karşılama sayfası yerine e-SKY LAB'in tanıtım sayfasını görür: e-SKY LAB nedir,
hangi uygulamalarda kullanılır, bugün nasıl giriş yapılır, okul şifresi ve
Microsoft'tan alınan bilgiler ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md)'ün güven metni), Hesap Merkezi ve KVKK
Aydınlatma Metni bağlantıları. Sayfa `theme/src/welcome/` içindeki React
bileşenlerinden (`AnimatedSkyLabLogo`, `YtuMark` giriş temasıyla ortak) derleme
sırasında bir kez durağan HTML'e çevrilir (`npm run build-welcome-theme`); betik,
form ve Admin Console bağlantısı yoktur, Keycloak'ın verdiği değerlerden yalnız
`resourcesPath` kullanılır. Stil dosyası giriş temasının token'larını, yazı
tipini ve `legacy-login.css`'ini aynen içe alır, yalnız sayfa düzenini ekler.
Sayfa Keycloak'ın yalnız `/` yolunu kullanır; `/realms`, `/resources` (kaynaklar
`/resources/<sürüm>/welcome/e-skylab-welcome/` altında), `/admin` ve `/js`
değişmez. Giriş düğmelerinin metni değişince (e-postayla kod, kayıt) bu sayfa da
değişir.

İlk fiziksel doğrulama Touch ID üzerinde tamamlanmıştır. Face ID, Android
Credential Manager, Windows Hello ve mobil WebView yüzeyleri sürüm sonrası
uyumluluk kapsamındadır; test edilmiş gibi gösterilmez.
