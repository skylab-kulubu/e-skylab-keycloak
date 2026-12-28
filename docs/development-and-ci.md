# Yerel geliştirme, test ve CI

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

Gereksinimler: Docker, `bash`, `curl`, `jq`, `openssl` ve Node.js (sky-account
sözleşmesindeki TOTP kodları `tests/totp-code.mjs` ile üretilir).

```bash
docker build --platform linux/amd64 -t account-keycloak:test .
KEYCLOAK_TEST_IMAGE=account-keycloak:test bash tests/run-integration.sh
```

Harness tek koşuda bütün aşamaları sırayla koşar (varsayılan `INTEGRATION_GROUP=all`).
CI aynı betiği altı paralel işte koşar
(`integration (roles-noop|spi|login-rollback|login|erasure|roles)`, sonra hepsini bekleyen
`integration`; gruplar `theme` işini beklemez; en uzunlar listede önde, kuyrukta önce koşucu
alsınlar). Uzlaştırma oturumunun bayt eşitliği (oturumla ve çağrı başına JVM ile; çağrı başına
JVM'li tam uzlaştırma ~5,5 dk) tam koşuda (`all`) bir `roles-noop` aşaması; CI'da yarıları iki
grupta (`login`: kuru koşu, `login-rollback`: gerçek koşu, bıraktığı realm, yazarken kaybolan
oturum), veritabanının o anki kopyasıyla açılan ikinci bir Keycloak'a karşı, grubun kendi aşamaları
sürerken koşar:
her grup kendi Keycloak'ını açar, ortak realm önekini (bootstrap, ilk uzlaştırma,
drift, ikinci uzlaştırma) koşar, sonra kendi aşamalarını. Önceki bir grubun
aşamalarına dayanan grup önce o aşamaların yazdığı durumu kurar (sözleşmelerini
değil). Grupların içeriği `tests/run-integration.sh`'ın başında; her aşama değişimi
CI günlüğüne `[harness <grup> +12m34s] <aşama>` diye geçer. Tek grup yerelde:

```bash
INTEGRATION_GROUP=login KEYCLOAK_TEST_IMAGE=account-keycloak:test bash tests/run-integration.sh
```

Testlerin kendi `kcadm` yazmaları (fikstür, bozma, temizlik) her çağrıda yeni JVM açmaz: konteynerde
açık kalan tek JVM `kcadm`'in kendi sınıflarını koşturur (`tests/kcadm-resident.sh`,
`KCADM_RESIDENT=0` kapatır; `erasure` grubu iki yolu çağrı çağrı karşılaştırır). Uzlaştırma ve
operatör betikleri, sahte okuma hataları ve oturum karşılaştırmaları üretimdeki gibi `kcadm.sh` ile
koşar.

**CI'ın iki boyu (`ci.yml`; `mode` karar verir, `scope (full|fast)` işi hangisi olduğunu söyler).**
`main`'e açılan PR'lar *hızlı kümeyi* koşar: `static` (sürüm sabitleri, iş akışı
bağlantıları, tema sözleşmeleri, imaj derlemesi ve içindeki SPI/RabbitMQ Maven testleri,
operatör betiklerinin statik denetimleri), `theme` ve kısa sözleşme işleri; her biri yalnız
okuduğu yollar değiştiyse (`theme/`, `spi/`, ya da `theme/`, `spi/`, `docs/`, `*.md`
dışındaki her şey). Uzun Keycloak işleri ve `integration (<grup>)` grupları PR'da koşmaz.
`main`'e açılan PR'da `tests/` ve `config/` yolları "her şey" sayılmaz: yalnız o yolu
(doğrudan veya dolaylı, yorum satırları hariç) okuyan ya da çalıştıran işler koşar
(`tests/affected-jobs.sh --pull-request`; harness Playwright dosyaları `theme/tests/` de). Bu,
hızlı kümenin kısa işleri ve PR süresine (15 dk) sığan tam takım işleri (`role-groups`,
`first-login-and-sign-up`, `site-editors`, `client-scripts`, `master-console-and-dk`; her biri
~10 dk) içindir. Tek başına Keycloak'a karşı koşan kısa sözleşme betikleri, aynı yollarda koşanlar
bir işte olmak üzere ~10 dakikalık işlerde toplanır (`site-editors`, `client-scripts`,
`master-console-and-dk`, `operator-scripts` işlerinde yan yana, her satırın başında testin adıyla:
`tests/side-by-side.sh`; ötekilerde arka arkaya) (2026-12-05): kuruluş aynı anda 20
iş koşturuyor ve tam koşunun 23 kısa işi entegrasyon gruplarından önce kuyruğa girip koşucuları
alıyordu (koşu 47418764319'da gruplar 12-20 dk bekledi). 15 dakikayı aşan tam takım işleri (`PR_DEFERRED`: `integration (<grup>)` grupları) PR
etkilese de PR'da koşmaz; adları
`scope` günlüğüne, koşu özetine ve PR'ın kontrol sayfasına uyarı (`::warning::`) olarak yazılır,
`main` push'unun tam koşusunda koşarlar (yayından önce).
PR'da da koşsunlar istenirse PR'a `full-ci` etiketi konur. Hiçbir iş akışının ulaşmadığı bir
`tests/` ya da `config/` dosyası PR'ın koşabileceği bütün işleri koşturur; izlenen her dosya ya
bir işe ulaşır ya da `LOCAL_ONLY` listesindedir (`check-fresh-runner.sh` denetler). Hızlı
`production` koşusu (terfi) tam takım işi koşturmaz: ağacı zaten tam test edildi. Bu koşuların
makbuzları yayın kanıtı sayılmaz (bulucu yalnız tam push, gece ve elle koşularına bakar).
*Tam takım* `main` push'unda (ağacı zaten tam test edilmediyse), her gece (01:23 UTC), elle (`gh workflow run ci.yml --ref <dal>`)
ve `full-ci` etiketli PR'larda (etiket PR açılırken/push'ta okunur; etiket eklenince
`full-ci.yml` dalın başında hemen elle bir tam koşu başlatır; bu koşunun `gate`'i aynı commit'teki
en yeni `gate` olur ve PR'ın birleşim (merge) commit'ini değil dalın başını test eder) koşar. `ci.yml` `labeled` olayında
koşmaz: başka bir etiketin koşusu atlanmış (`skipped`) bir `gate` bırakırdı, GitHub atlanan zorunlu
kontrolü geçmiş sayar ve aynı commit'in kırmızı `gate`'ini örterdi. `main` push'u, `production`'a
açılan PR'lar ve `production` push'u, ağaçlarını tamamen yeşil bir tam koşu zaten test ettiyse
hızlı kümeyi koşar (aynı ağaç iki kez tam test edilmez; yayın aday imajı o koşudan terfi ettirir):
`main` push'unda bu, elle tam koşusu yeşil olan bir PR dalı `main`'e değişmeden squash edildiğinde
olur (dal `main`'in güncel ucundan ise ağaç aynıdır); `production`'da yayın PR'ı ve yayın push'u,
`main` push koşusundan sonra. Ağacı tam test edilmemişse (`main`'de olağan durum, `production`'da
hotfix) tam takımı koşar; gece ve elle koşular her zaman tam. Kanıtı `tests/find-green-full-ci-run.sh` bulur: yalnız push, gece ya da elle koşuları
sayılır (PR koşusu GitHub'ın merge commit'ini test eder), `scope (full)` ve her iş başarılı
olmalı. Tek zorunlu kontrol `gate`: bir iş düşer ya da iptal olursa kırmızı; tam koşuda atlanan
iş de kırmızı; `mode`'un seçimini olayla karşılaştırır, terfi eden bir production koşusunda
bulucuyu yeniden koşar. Aynı PR'a yeni push eskisini iptal eder; `main`'e yeni push da `main`'in eski push koşusunu
iptal eder (yalnız en yeni ağaç yayınlanır, eskisi ara ağaçtır). Grup anahtarında olay adı var:
push koşusu gece/elle/PR koşusunu iptal etmez. Bir dalın yeni elle koşusu (`full-ci` etiketininki
dahil) o dalın eski elle koşusunu iptal eder (dalın en yeni başını test eder). `production` push'u
ve gece koşusu hiç iptal edilmez.

**Maven önbelleği.** Maven çalıştıran her iş (SPI ve RabbitMQ sağlayıcısı derlemeleri ve
keycloakify'ın tema jar'ı: `npm run build-keycloak-theme` `mvn` koşar) yerel Maven deposunu
(`~/.m2/repository`) Actions önbelleğinden alır (`.github/actions/maven-repository`; anahtar
pom'lar, temanın lockfile'ı ve işin ne derlediği; yeni anahtar en yeni eski önbellekten başlar).
Maven Central GitHub koşucularına 429 (Too Many Requests) döndürüyor; her şeyi yeniden indiren
işler rastgele düşüyordu (2026-12-03..05 düşen işlerin çoğu). SPI'yı kullanan sözleşme işleri
jar'ı önbellekle bir kez derleyip betiğe yolunu verir (`*_SPI_JAR`; betikler jar'ı Dockerfile'ın
Maven imajında boş depoyla derlemez). Sağlayıcıların birim testleri her koşuda `static` işinin
imaj derlemesinde (`mvn verify`) koşar; sözleşme işleri onları yeniden koşmaz. keycloakify `mvn`'i
kendi boş deposuyla (`node_modules/.cache/keycloakify/.m2`) koşar; eylem
`KEYCLOAKIFY_USE_DEFAULT_MAVEN_REPO=true` ile `~/.m2/repository`'yi kullandırır (yoksa tema her
işte `maven-clean-plugin`'i Central'dan çekiyordu). Önbelleği yalnız `main` üstündeki koşular (push,
gece, `main`'in elle koşusu) kaydeder; PR ve dalın elle koşusu (`full-ci` etiketi) `main`'inkini
okur, kaydetmez. İmaj derlemesi de Central'a gitmez: `static`
işi `image` türü önbelleği alır (yeni anahtarda sağlayıcıların `dependency:go-offline`'ı önce
koşucuda), kopyasını Dockerfile'a `maven-repository` derleme bağlamı olarak verir; Dockerfile onu
salt okur ikinci depo olarak okur (`maven.repo.local.tail`). `candidate` ve haftalık `all` aynı
önbelleği yalnız okur. Bağlam verilmeyen yerel derlemede bu aşama boştur.

**Test edilen baytlar terfi eder.** Tam koşuda `candidate` imajı bir kez derler, `docker save`
ile kaydeder ve `keycloak-ci-candidate` artifact'i olarak 14 gün saklar (SHA-256'sı ve imaj
kimliği işin çıktısıdır). Her `integration (<grup>)` işi bu tarball'ı indirir, SHA-256'sını ve
yüklenen imajın kimliğini doğrular, kendi grubunu koşar ve geçerse `keycloak-ci-tested-<grup>`
makbuzuna grubu, ağacı, imaj kimliğini ve SHA-256'yı yazar.

`release.yml` hiçbir şey derlemez ve test etmez. `keycloak-build` yayının güncel `production`
commit'ini gösterdiğini denetler, aynı ağacın tamamen yeşil tam `ci.yml` koşusunu bulur
(production `main`'in squash'ı olduğu için commit değil ağaç karşılaştırılır), o koşunun
adayını ve bütün makbuzlarını indirir; `tests/run-integration.sh`'ın `INTEGRATION_GROUPS`
satırındaki her grubun makbuzunun bu ağacı, bu imaj kimliğini ve tarball SHA-256'sını birebir
söylediğini, tarball'ın SHA-256'sını ve yüklenen imajın kimliğini doğrular. `keycloak-package`
aynı tarball'ı o koşudan indirir, fiziksel WebAuthn kapısını (`keycloak-production` ortamının
değişkenleri, exact production commit'i) koşar ve tarball'ın kendisini paketler;
`keycloak-publish` önceki gibi onu `keycloak-build`'in çıktılarına karşı doğrulayıp yayımlar: önce
`sha-<40>`, production commit'inin ve CI'ın test ettiği main commit'inin `sha-<7>`'si. Var olan bir
`sha-<7>` taşınmaz: başka baytları gösteriyorsa production commit'ininkinde iş durur, main
commit'ininkinde uyarı verilir ve o etiket atlanır (eski bir `main` ağacı yeniden derlenip
yayımlanabilir; ad ilk derlemede kalır). Etiketin var olup olmadığı üç denemede okunamazsa (ağ ya da
kayıt defteri hatası) "yok" sayılmaz, iş durur. `production` etiketi en son, özetler karşılaştırılıp imaj
imzalandıktan sonra, yeniden itilmeden imzalı özetin kendisinden oluşturulur; daha önce duran bir iş
onu önceki imajda bırakır.
Tam koşu bir PR dalında (`full-ci` etiketi) ya da `production` push'unda koştuysa test edilen commit
`main`'in geçmişinde yoktur; o zaman `main`'de aynı ağaca sahip commit'in `sha-<7>`'si basılır: imaj o
ağaçtan derlendi ve o ağaçta test edildi (aynı ağacın başka bir derlemesi bayt olarak aynı çıkmaz).
Böyle bir commit yoksa yalnız production commit'inin `sha-<7>`'si basılır.
`latest` ve sürüm etiketlerini (`vX.Y.Z`, `vX.Y`, `vX`) yalnız `surum.yml` ekler ([ADR 0103](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0103-products-are-versioned-with-semver-and-a-release-tags-the-image-built-once-on-main.md)):
yayın sihirbazı production'da koşan özeti doğruladıktan sonra `vX.Y.Z` GitHub Release'ini açar,
`surum.yml` e-skylab'ın ortak `surum-etiketi` iş akışıyla aynı imaja etiketleri ekler, derlemez.
`release.yml` artık `v*` git etiketiyle koşmaz; `Extract and validate version` yalnız Dockerfile'daki
Keycloak sürümünü (aday kaydı için) okur. `pr.yml` PR başlığını (Conventional Commits) denetler,
`tarama.yml` `production` ve `latest`'i haftada bir Trivy ile tarar; üçü de ortak iş akışlarını tam
commit SHA'sıyla sabitlenmiş olarak çağırır ve sır geçirmez. İmaj şimdilik yalnız linux/amd64 ve
SBOM'suz: aday, makbuzlar ve WebAuthn kanıtı tek amd64 arşive bağlı.
`keycloak-package` Touch ID kapısından, `keycloak-publish` GHCR girişinden hemen önce yayının
hâlâ güncel `production` commit'ini gösterdiğini (`git ls-remote`) yeniden denetler: yeniden
koşturulan eski bir yayın `:production`'ı ezemez. Yayınlar tek tek koşar
(`concurrency: keycloak-release`, koşan iptal edilmez). Hotfix'te (ağaç `main`'de test
edilmedi) `production` push'unun kendi `ci.yml` koşusu tam koşar; yeşil olunca yayın yeniden
koşturulur (`gh run rerun <run> --failed`).
`keycloak-package` ve `keycloak-publish` (GHCR'a itme ve Dokploy kancası) `keycloak-production`
ortamında koşar; ortamın dağıtım politikası `production` dalını (ve eskiden kalma `v*`
etiketlerini) kabul eder; `release.yml` artık yalnız `production` push'unda koşar. Dokploy kancası (`DOKPLOY_DEPLOY_HOOK`) bu ortamın sırrı olacak şekilde taşınır
(`ops` sihirbazı; taşınana kadar ortam işi depo sırrını okur). `tests/check-fresh-runner.sh`
bunu ve iş akışı düzenini (izinler açık yazılı, yalnız `keycloak-publish` ve `surum.yml`'nin `etiket` işi paket yazar, yalnız
`keycloak-publish` sır okur, ortak iş akışı yalnız e-skylab'dan tam SHA'yla,
`pull_request_target` yok) dürüst gerilemelere karşı denetler; güvenlik sınırı değildir: bir
dalın kendi iş akışı bu denetimden kaçar. Sınır ortam politikası, ruleset'ler ve paketin erişim
ayarıdır; GHCR'a itme bugün `GITHUB_TOKEN` ile yapıldığından ortama bağlı değil.

CI adayının ömrü 14 gün: Touch ID kanıtı beklenirken yayın (`gh run rerun <run> --failed`, Touch
ID adımı yeniden koşar) adayın kalan ömrü boyunca yeniden denenebilir. Paket artifact'i Touch ID
geçtikten sonra oluşur ve 3 gün yaşar; 3 gün yalnız paket ile `keycloak-publish`'in yeniden
denenmesi arasındaki sınırdır, daha geçse yayın koşusu baştan başlatılır. Ağacın tam koşusu 14 günden eskiyse (adayı silinmişse
bulucu onu kanıt saymaz) `gh workflow run ci.yml --ref production` ile yenisi alınır: `production`'ın
ağacını test eder (`main` o zamana kadar ayrışmış olabilir).

Tek Keycloak'ta bütün aşamaların sırayla koşusu (`INTEGRATION_GROUP=all`) artık ne CI'da ne
yayında var; `.github/workflows/integration-all.yml` onu haftada bir (pazartesi 03:17 UTC, main)
ve elle (`gh workflow run integration-all.yml`) koşar. Yalnız test eder: secret, ortam, kayıt
defteri ya da dağıtım yok. `.github/workflows/cluster.yml` `spi` grubunu iki düğümlü kümede koşar
(`INTEGRATION_NODES=2`) ve `start-first` deploy'u oynatır; ne zaman koştuğu ve neyi kanıtladığı:
[cluster-and-health.md](cluster-and-health.md#denetimler).

Yalnız yerel imaj derlemesi için üretim sözleşmesini devralmayan bağımsız
Compose tanımını kullanın:

```bash
docker compose -f docker-compose.build.yml build
```

## Tema sayfalarını önizleme ve ekran görüntüsü temel çizgileri

Tema geliştirme sunucusu her Keycloak sayfasını gerçek Keycloak olmadan
gösterir; `?page=<sayfa>.ftl` ve `&lang=en` sorgu parametreleri
`theme/src/devKcContext.ts` içindeki sahte verilerle sayfayı açar:

```bash
cd theme
npm ci --ignore-scripts
npx vite            # http://localhost:5173/?page=login-config-totp.ftl
```

Tanıtım sayfası (`/`) derlenip gerçek Keycloak'ta (stok imaj, geliştirme
kipi, derlenen tema salt okunur bağlı) şöyle açılır ve denetlenir:

```bash
(cd theme && npm run build-welcome-theme) && bash tests/check-welcome-theme.sh
bash tests/welcome-page.sh   # Docker; stok Keycloak 26.8.3, port 18096
```

`theme/tests/browser/visual.spec.ts`, her sayfanın masaüstü (1280×800) ve
mobil (390×844) ekran görüntüsünü Türkçe ve azaltılmış hareketle alır ve
`theme/tests/browser/visual.spec.ts-snapshots/` altındaki temel çizgilerle
karşılaştırır (izin verilen fark en fazla %1 piksel). Temel çizgiler yalnız
Playwright'ın resmi Linux imajında (`mcr.microsoft.com/playwright:v<sürüm>-jammy`,
`theme/tests/browser/fonts.conf` ile sabitlenmiş yazı tipleri) üretilir; CI ve
yayın iş akışlarındaki `theme` işleri aynı imajda çalışır. Görsel test yalnız
`SL_VISUAL_BASELINE_ENV=1` tanımlıyken (bu imajda) koşar; başka makinelerde
`npm run test:browser` onu atlar. Yerelde karşılaştırmak ya da tasarım
değişikliğinden sonra temel çizgileri yenilemek için Docker ile şu betiği
kullanın:

```bash
# Karşılaştır (CI ile aynı): farklar theme/test-results/ altına yazılır
bash theme/scripts/update-visual-baselines.sh --check

# Bilinçli bir tasarım değişikliğinden sonra temel çizgileri yeniden üret
bash theme/scripts/update-visual-baselines.sh
```

Betik `@playwright/test` sürümünü `theme/package.json` içinden okur, tema
kaynaklarını salt okunur bağlar ve yalnız ekran görüntülerini geri yazar; bir
görüntü bile alınamazsa mevcut temel çizgilere dokunmaz.
Yenilenen PNG dosyaları incelenip değişiklikle birlikte commit edilmelidir; bir
sayfanın tasarımı değişmeden temel çizgisi değişiyorsa bu bir gerilemedir.
Apple Silicon üzerinde betik varsayılan olarak `linux/amd64` imajını
öykünerek çalıştırır (`VISUAL_BASELINE_PLATFORM` ile değiştirilebilir).

## Doğrulama sırası

Doğrulama sırası şu şekildedir:

1. Sürüm, sabit imajlar, Compose ve yayın sınırları denetlenir.
2. Tema birim, Chromium ve ekran görüntüsü testlerinden geçirilip JAR olarak
   derlenir.
3. Aday Keycloak imajı bir kez oluşturulur.
4. PostgreSQL, RabbitMQ, OIDC, PAR/PKCE, oturum, AIA, tema, sky-account API ve
   olay yayını sözleşmeleri gerçek servislerle sınanır; v2 kimlik adımları
   (passkey RP ID, brute force, parola politikası, User Profile, token
   `aud`/`sky_authorization`, Admin REST'in `account-center` token'ını
   reddetmesi, `keycloak-mailer`, `core-erasure` (erase kapsamı başına tek rol ve
   `aud`, core token'larının değişmemesi), admin panelinin dar token'ı ve Standard
   Token Exchange'i, sapma onarımı, değişiklik üretmeyen üçüncü
   koşu, relying party id geçişi etrafında passkey temizliği kuru koşusu ve
   `--apply` uygulaması) aynı koşuda doğrulanır.
5. Commit'e bağlı fiziksel WebAuthn kanıtı doğrulanır.
6. Test edilen aynı imaj baytları paketlenir; yayın aşamasında yeniden derleme
   yapılmaz.
