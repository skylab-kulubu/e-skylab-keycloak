# Uzlaştırıcı

README'nin ayrıntı belgelerinden biri; özet ve belge listesi: [README](../README.md).

## Olay dinleyicisi

Realm'in `eventsListeners` alanında uzlaştırıcı yalnız `keycloak-to-rabbitmq`'yu yönetir:
`KEYCLOAK_RABBITMQ_EVENTS=on` ekler, `off` çıkarır, varsayılan `keep` yalnız raporlar;
`e-skylab-sandbox` realm'inde `on` reddedilir (RabbitMQ R07,
[`docs/keycloak-events-to-rabbitmq.md`](keycloak-events-to-rabbitmq.md)).

## Çalışma biçimi, oturum JVM'i ve passkey temizliği

Uzlaştırıcı her adımda önce canlı durumu okur, yalnız farklı olan alanları
yazar ve `[reconcile] <adım>: unchanged|updated (...)` satırı basar;
değişiklik gerektirmeyen koşu hiçbir admin olayı üretmez (entegrasyon testi
üçüncü koşuda bunu doğrular). İmajda `jq` bulunmadığından JSON
karşılaştırmaları imajdaki JDK ile çalışma anında derlenen
`config/ReconcileJson.java` ile yapılır. Tam bir koşu iki yüze yakın kcadm ve ReconcileJson
çağrısı yapar; her çağrı kendi JVM'ini açtığında production'da yaklaşık 8,5 dakika sürüyordu. Bu
yüzden kcadm çağrıları (okumalar ve yazmalar) ve ReconcileJson çağrıları koşu başına bir kez açılan tek JVM'de
(`config/ReconcileSession.java`) koşar: her çağrı kendi `main`'inin yapacağı gibi çalışır,
stdout/stderr baytları, sıraları ve çıkış kodu aynı kalır (harness tam kuru koşuyu ve gerçek koşuyu
iki yolla da koşturup bayt bayt, gerçek koşunun bıraktığı realm'i de karşılaştırır). Oturumun aldığı
kcadm komutları `get`, `create`, `update`, `delete`, `add-roles`, `remove-roles`, `get-roles`
(`SESSION_KCADM_COMMANDS`); giriş (`config`), `set-password` ve `KCADM_BIN` ile verilen kcadm her
çağrıda kendi JVM'ini açar. `KEYCLOAK_RECONCILE_SESSION`: `on`
(varsayılan; oturum başlayamazsa çağrı başına JVM, stderr'de `[reconcile] ` öneki olmayan tek
`Reconciliation session not started (…)` satırıyla), `off` (çağrı başına JVM, eski davranış ve geri
dönüş, runbook §7) ya da `required` (oturum başlayamazsa koşu durur; harness). Oturum yalnız
sınıfları denetlenmiş kcadm sürümlerinde açılır (26.4, 26.7 ve 26.8, `config/reconcile-session.sh`'te `SESSION_KCADM_VERSIONS`);
Keycloak yükseltmesinde harness'in `required` koşusu durur ve liste denetimden sonra genişletilir.
Oturum koşu ortasında durursa (JVM ölümü, yazılamayan çıktı) koşu yeni istek göndermeden exit 1 ile
biter; son satır nedeni söyler. O sırada bir yazma sürüyorsa Keycloak'a ulaşıp ulaşmadığı bilinmez
(kendi JVM'i öldürülen bir `kcadm.sh` yazmasında olduğu gibi); bütün yazmalar yakınsar, aynı koşu
yeniden (gerekirse `KEYCLOAK_RECONCILE_SESSION=off` ile) işi tamamlar. Oturum kodu `config/reconcile-session.sh`'tedir; çok okuyan operatör
betikleri de onu aynı değişkenle kullanır: `config/app-assignments.sh` (production'da `--check`
oturumsuz 18 dakikaydı), `role-groups.sh`, `dk-read-only.sh`, `master-console.sh` ve yalnız kcadm
çağıranlar (`site-clients.sh`, `site-editor-grants.sh`, `inscribed-cms-roles.sh`,
`skyapp-cms-editor.sh`, `sandbox-site-clients.sh`, `sandbox-admin-local-client.sh`,
`create-place-client.sh`, `forms-skynotify-grants.sh`, `leader-app-roles.sh`). Bunlarda da kcadm
okumaları, yazmaları ve ReconcileJson oturuma gider; testleri her betiğin koşusunu (yazan koşular
dahil) iki yolla koşturup bayt bayt karşılaştırır. Yalnız kcadm çağıran bir betik tek başına
kopyalanıp koşulursa (yanında `reconcile-session.sh` yoksa) eskisi gibi çağrı başına JVM açar. Passkey relying party id geçişinden
önce kayıtlı passkey'ler bir daha doğrulanamaz; `config/cleanup-legacy-passkeys.sh`
(varsayılan kuru koşu, yalnız sayı basar) geçiş anından önce oluşturulmuş
`webauthn-passwordless` kimlik bilgilerini `--apply --notices-off` ile siler; önce core-backend'de
hesap güvenliği bildirimleri kapatılır ([neden ve sıra](v2-identity-reconcile-runbook.md#5-geçiş-sonrası-eski-passkey-temizliği)). Geçiş anını
realm özniteliği `skylab.passkeyRpIdSwitchedAt` verir; `--cutover` yalnız bu
andan önceki bir zaman olabilir (sonrası reddedilir, çünkü geçişten sonra
kaydedilen passkey'ler geçerlidir), silme hataları sayılır ve özet
basıldıktan sonra sıfır dışı çıkılır. Üretim sırası,
ön kontrol SQL'i, duyuru metni ve temizlik adımı
[`docs/v2-identity-reconcile-runbook.md`](v2-identity-reconcile-runbook.md)
belgesindedir.

## Beklenen satırlar

Realm'i değiştiren PR, kuru koşunun yazacağı satırları `config/beklenen/<konu>.txt` ile taşır; CI onları test
realm'inde üretip karşılaştırır. Kural ve biçim: [config/beklenen/README.md](../config/beklenen/README.md).

## Uzlaştırıcının kimliği

Sürekli uzlaştırma yalnız servis amaçlı `account-center-config` istemcisiyle
kimlik doğrular (`realm-management` rolleri yalnız `manage-clients`,
`view-clients`, `manage-realm`, `view-realm`; kullanıcı yetkisi yoktur). Tek istisna, operatörün
kendi kcadm oturumuyla tek başına koştuğu admin paneli adımıdır ([Admin panelinin istemcisi](clients-and-operator-scripts.md#admin-panelinin-istemcisi-adr-0058)).
`account-center-config` istemcisinin oluşturulması veya gizli anahtarının döndürülmesi ayrı ve
denetlenebilir bir başlangıç adımıdır; ana yönetici bilgileri normal Compose
yığınına girmez.

Keycloak 26.8.2'den beri Admin REST API yalnız kendisi için verilmiş token'ı kabul eder: `aud`
realm'in Admin API adresini, `scope` `kc-admin-api`'yi taşımalıdır (yerleşik `kc-admin-api` istemci
kapsamı; RFC 9700). Keycloak'ın göçü bu kapsamı yalnız `admin-cli` ve `security-admin-console`'a
verir. Admin REST API'yi kendi istemci kimliğiyle (client credentials) çağıran istemcilere
uzlaştırıcı onu varsayılan istemci kapsamı olarak verir (`reconcile_admin_api_audience`,
`ADMIN_API_CALLER_CLIENTS`): `account-center-config`, `core`, `skynotify-backend`, OpenBao
döndürücüsünün `secret-rotator`'ı ve gece sapma alarmının salt okur istemcisi `sapma-okuyucu`
(`config/app-assignments-alarm.sh` onunla okur; realm'de yoksa atlanır). Listede olmayan bir istemci Admin REST
API'den 401 alır. Yükseltmeden sonraki ilk koşuda uzlaştırıcının kendi token'ı da reddedilir; bu
yüzden adım önce bir kez operatör oturumuyla tek başına koşar (`KEYCLOAK_RECONCILE_ONLY=admin-api`,
`KEYCLOAK_RECONCILE_KCADM_CONFIG`; `KEYCLOAK_RECONCILE_CHECK=true` ile kuru koşu). Uzlaştırıcı
kimliği kurulamazsa ilk okumada bunu söyleyen satırla durur. `config/bootstrap-reconciler.sh`
kapsamı `account-center-config`'e kendisi de verir. Sandbox realm'inde uzlaştırıcı kimliği
olmadığından adım her seferinde operatör oturumuyla koşar.

## Kullanılmayan istemcilerden kalan kayıtlar

`KEYCLOAK_RECONCILE_ONLY=retired-clients`, kullanılmayan istemcilerden kalan kayıtları temizleyen operatör
adımıdır. Yalnız betikte adıyla listelenen kayıtlara dokunur (`RETIRED_AUDIENCE_MAPPERS`: hedefi realm'de
olmayan audience eşleyicisi; `RETIRED_ADMIN_CLIENTS`: kapalı servis istemcisinin hesabına doğrudan verilmiş
`realm-management` rolleri). İstemcileri silmez, realm'de olmayan istemciyi atlar; iki realm'de de koşabilir.

1. Kuru koşu: `KEYCLOAK_RECONCILE_KCADM_CONFIG` ve `KEYCLOAK_RECONCILE_CHECK=true`. Her yazımı adlandırır,
   hiçbir şey yazmaz.
2. Gerçek koşu: `KEYCLOAK_RECONCILE_CHECK` olmadan. İkinci koşu hiçbir şey değiştirmez.

Adım açık bir istemciye dokunmaz ve gruptan ya da bileşik rolden gelen rolü kaldırmaz. Bunlardan biri varsa
onu uyarıda ve son satırda adlandırır, öteki kayıtları yine işler ve 3 ile çıkar; kuru koşu da aynı sonucu
verir. Audience eşleyicisinin hedefi realm'de artık varsa ya da eşleyici değiştirilmişse kayıt kullanımda
sayılır: uyarıyla bırakılır, çıkış kodunu değiştirmez.

Uzlaştırıcının kimliği bir servis hesabının yönetici rollerini değiştiremediği için adım yalnız operatör
oturumuyla koşar. Harness: `tests/retired-clients.sh`.
