# sky-club-email API v1 — SkyMail'in Kulüp e-postası yazımı

`sky-club-email`, SKY LAB Keycloak imajının içinde çalışan ayrı bir `RealmResourceProvider`
uzantısıdır (`spi/src/main/java/com/skylab/clubemail`). SkyMail, verdiği etkin kulüp adresini
kişinin hesabına **Kulüp e-postası** (`clubEmail` özniteliği) olarak buradan yazar, koşullu siler
ve her gece listeyle uzlaştırır ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md); e-skylab sözlüğünde "Club e-mail").
Hesaptaki başka hiçbir şeye dokunmaz. `sky-account` uzantısından ve onun bekçisinden bağımsızdır.

Taban adres: `https://e.yildizskylab.com/realms/e-skylab/sky-club-email/v1`
(entegrasyon: `http://localhost:18080/realms/e-skylab-test/sky-club-email/v1`). SkyMail
çağrısı kenardan geçmez, Docker DNS üzerinden yapılır ([ADR 0016](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0016-ingress-vs-internal-dns.md)).

## Genel bakış

- **Uygulama izni** ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)): yalnız `skymail-service`'in client credentials token'ı
  (`azp` = `client_id`, kullanıcısı istemcinin kendi servis hesabı) ve `skymail-service`'in kendi
  rolü `club-email:write` (`resource_access.skymail-service`; servis hesabı hâlâ tutmalı). Kişinin
  token'ı rolü taşısa da, başka servis hesabının token'ı da `403`; token yoksa `401`. İstemci
  `KC_SPI_REALM_RESTAPI_EXTENSION__SKY_CLUB_EMAIL__CLIENT_ID` ya da `SKY_CLUB_EMAIL_CLIENT_ID` ile
  değişir; çağıran istemci başına dakikada 600 istek.
- `PUT users/{sub}` `{"address": …}`: `204` (yazıldı ya da aynı; eski farklı değerin üstüne yazar),
  `?check=true` yazmaz. `404 user_not_found` (yok ya da servis hesabı), `422 invalid_address`,
  `409 address_taken` (başka hesabın kullanıcı adı, birincil, okul, kişisel ya da kulüp e-postası),
  `409 address_is_primary` / `address_is_personal` (kişinin kendi birincil ya da kişisel e-postası),
  `503 ownership_unavailable` (sahiplik kilidi alınamadı, `Retry-After`). Gövde bekçiden sonra ve en
  çok 1 KiB okunur: token'sız her istek `401`.
- `DELETE users/{sub}?address=…`: koşullu; `204` (silindi, yok ya da kişi yok),
  `409 club_email_changed` (değer başka, dokunulmaz).
- `GET users?after=&max=`: `[{"sub", "address"}]`, `after`'dan sonraki en çok `max` hesap, `sub`
  sırasıyla (keyset), servis hesapları hariç; boş sayfa son.
- Yazım ve silme `UserModel` ile tek öznitelik, e-posta sahipliği realm kilidi altında; hesap kilitten
  sonra önbellek atlanarak veritabanından okunur; değer küçük harf ASCII. sky-account'un User Profile bekçisinden geçmez: kayma anında da SkyMail'in
  yazımları sürer (bırakılan adres hesaptan kalkar). Günlükte `sub` ve sonuç var, adres yok.
- `skymail-service`'e Keycloak yönetim rolü verilmez.

Entegrasyon testi (`tests/sky-club-email-contract.sh`, `tests/run-integration.sh` `spi` grubu)
izni (401/403, rol geri alınınca eski token'ın reddi), her hata kodunu, `check`'in yazmamasını,
iki kişiye eşzamanlı iki yazımda tek kazananı, bir kişiye eşzamanlı silme ve yazımın yazımla
bitmesini, koşullu silmeyi, keyset sayfalı listeyi ve günlükte adres olmamasını gerçek Keycloak
üzerinde doğrular.

## İzin: Uygulama izni (Application permission)

| | |
| --- | --- |
| İzin türü | **Uygulama izni** ([ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md); Microsoft Graph "Permissions: Application") |
| Rol | `club-email:write`, `skymail-service` istemcisinin kendi rolü |
| Kimde | yalnız `service-account-skymail-service` (operatörün `service-roles` adımı verir) |
| Kişinin token'ı | **reddedilir** (`403`), rolü taşısa da |

Bekçi sırası:

1. Keycloak'ın kendi bearer doğrulaması (`AppAuthManager.BearerTokenAuthenticator`): imza,
   süre, iptal listesi, etkin istemci ve etkin kullanıcı. Token yoksa ya da doğrulanamazsa
   `401 invalid_token`; Content-Type ve gövde ne olursa olsun (gövde bekçiden sonra okunur, `415`
   ya da `400` token'sız çağırana dönmez). İstemci kapatılırsa token alınamaz ve var olanlar da
   `401` alır.
2. Uygulama izni: `azp` yapılandırılmış istemcidir (varsayılan `skymail-service`), `client_id`
   claim'i `azp`'ye eşittir (client credentials token'ı), token'ın kullanıcısı o istemcinin kendi
   servis hesabıdır, `resource_access.skymail-service.roles` `club-email:write`'ı taşır ve servis
   hesabı rolü hâlâ tutar (rol geri alınınca erişim token'ın süresini beklemeden biter). Biri
   tutmazsa her çağırana aynı `403 forbidden`.
3. İstek bütçesi: çağıran istemci başına dakikada 600 istek; aşılırsa `429 rate_limited` ve
   `Retry-After`.

`skymail-service`'e hiçbir Keycloak yönetim rolü (`realm-management`) verilmez; bu uç yalnız
`clubEmail`'i yazar.

Rol neden `skymail-service`'in kendi rolü: [ADR 0101](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0101-service-to-service-endpoints-are-public-v1-routes-guarded-by-application-permissions.md)'de rol, ucu sunan servisin istemcisindedir
(core'un `members:read`'i gibi). Burada ucu sunan Keycloak'ın kendisidir ve API'si için ayrı bir
istemcisi yoktur; Keycloak'ın yönetim istemcisine (`realm-management`) rol eklemek SkyMail'e
yönetim yetkisi veriyormuş gibi görünürdü. Rol bu yüzden çağıranın kendi istemcisindedir (News
publisher'ın `content:write`'ı gibi): rol kapsamı eşlemesi gerekmez, rol her zaman token'a girer.

## `PUT users/{sub}`

```
PUT /realms/e-skylab/sky-club-email/v1/users/{sub}
Authorization: Bearer <skymail-service client credentials token>
Content-Type: application/json

{"address": "ad.soyad@yildizskylab.com"}
```

Kulüp e-postasını yazar; farklı bir eski değer varsa üstüne yazar. `?check=true` aynı
denetimleri yapar, hiçbir şey yazmaz (SkyMail'in `dry-run` kipi).

- Gövde tam olarak `{"address": "<adres>"}`, UTF-8 JSON (Content-Type'a bakılmaz). Bekçiden sonra
  ve en çok 1 KiB okunur; başka alan, metin olmayan değer, bozuk JSON ya da 1 KiB'tan uzun gövde
  `400 invalid_request`. `check` yalnız `true` ya da `false` olabilir.
- Adres bir Kulüp e-postası olmalıdır: ASCII, tek `@`, yerel kısım `a-z 0-9 . _ + -` (en çok 64),
  alan adı tam olarak `SKY_CLUB_EMAIL_DOMAIN` (varsayılan `yildizskylab.com`; alt alan adı değil).
  Büyük/küçük harf ve baştaki/sondaki boşluk önemsizdir; değer küçük harfle yazılır. Unicode
  benzeri (tam genişlik harf, ideografik nokta, sıfır genişlikte boşluk) ya da başka alan adı
  `422 invalid_address`.
- Yazım `UserModel` ile tek öznitelik, isteğin işleminde; önce e-posta sahipliği yazımlarının
  ortak realm kilidi alınır (`EmailAddressOwnership`, en çok 5 sn bekler), hesap ondan sonra
  okunur ve Keycloak'ın kullanıcı önbelleğinden değil: önbellekteki kayıt atılır, hesap
  veritabanından yeniden okunur. Bir düğümün yerel önbelleği başka düğümün yazımından önceki
  hâli tutabilir (yayın başlarken yan yana iki kopya, her biri kendi yerel önbelleğiyle); karar hep
  taze kopyadan verilir. Böylece aynı adresin iki hesaba eşzamanlı iki yazımından ikincisi
  birincinin değerini, aynı hesaba eşzamanlı silme ve yazımdan sonra gelen öncekinin sonucunu görür.

| Cevap | Ne zaman |
| --- | --- |
| `204` | yazıldı, zaten aynıydı ya da (`check=true`) yazılabilir |
| `400 invalid_request` | gövde ya da `check` sözleşme dışı |
| `404 user_not_found` | `{sub}` bir kişi değil (yok ya da servis hesabı) |
| `409 address_taken` | adres başka bir hesabın beş yuvasından birinde: kullanıcı adı, birincil (`email`), okul (`schoolEmail`), kişisel (`personalEmail`) ya da kulüp e-postası (`clubEmail`); harf duyarsız |
| `409 address_is_primary` | adres kişinin kendi birincil e-postası (kuraldan önceki veri) |
| `409 address_is_personal` | adres kişinin kendi kişisel e-postası (kuraldan önceki veri; [ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md): kulüp alan adında kişisel ya da birincil duran adres Kulüp e-postası olarak yazılamaz) |
| `422 invalid_address` | Kulüp e-postası değil |
| `503 ownership_unavailable` | sahiplik kilidi alınamadı ya da sahiplik denetimi koşamadı; hiçbir şey yazılmadı, `Retry-After: 5` |

## `DELETE users/{sub}?address=…`

Kulüp e-postasını yalnız hesaptaki değer `address` ise (harf duyarsız) siler: SkyMail'in silmek
istediği değerden sonra yazılmış bir değer silinmez. `address` doğrulanmaz, karşılaştırılır
(alan adı dışında elle yazılmış bir değer de adıyla silinebilir); zorunludur, en çok 320 karakter,
kontrol karakteri içermez. Silme de aynı realm kilidini alır.

| Cevap | Ne zaman |
| --- | --- |
| `204` | silindi, zaten yoktu ya da `{sub}` bir kişi değil |
| `400 invalid_request` | `address` yok ya da geçersiz |
| `409 club_email_changed` | hesaptaki değer başka; dokunulmadı (SkyMail uzlaştırır) |
| `503 ownership_unavailable` | sahiplik kilidi alınamadı; hiçbir şey silinmedi, `Retry-After: 5` |

## `GET users?after=&max=`

Kulüp e-postası olan hesaplar, servis hesapları hariç, `sub` sırasıyla anahtar kümesi (keyset)
sayfalarıyla: `after` verilen `sub`'dan sonraki en çok `max` hesap (yoksa ilk sayfa); her hesabın
bütün değerleri, değere göre sıralı:

```json
[{"sub": "0b5a…", "address": "ad.soyad@yildizskylab.com"}]
```

Sonraki sayfa: `after=<son girdinin sub'ı>`. Boş sayfa listenin sonudur. Sayfa sırası kayıt eklenip
silinse de kaymaz (ofset yok). `max` varsayılan 100, en çok 500; `after` en çok 255 karakter,
kontrol karakteri içermez; aykırısı `400 invalid_request`. Değer hesapta durduğu gibi döner. Bir
hesap elle birden çok değer taşıyorsa hepsi o hesabın sayfasında gelir; sayfa o zaman `max`'tan
çok girdi taşıyabilir (hesap sayısı `max`'ı aşmaz).

## Hatalar

RFC 7807 (`application/problem+json`, `Cache-Control: no-store`): `type`
`tag:yildizskylab.com,2026:sky-club-email:<code>`, İngilizce `code`, Türkçe `detail`. Cevapta,
günlükte ve olaylarda adres, token ya da gövde yoktur. Keycloak günlüğüne yalnız `sub` ve sonuç
yazılır (`sky-club-email: put <sub> written|unchanged|checked`, `… refused <code>`,
`delete <sub> removed|absent|no_account`). Yönetim olayı ve kullanıcı olayı üretilmez: atamanın
ve bırakmanın izi SkyMail'in denetim kaydındadır ([ADR 0100](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0100-skymail-gives-yk-members-a-club-address-as-an-alias-of-info-and-runs-as-its-own-product.md), [ADR 0062](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0062-retention-periods-and-periodic-destruction.md)).

## User Profile bekçisi ile ilişki

`clubEmail` User Profile'da kimseye düzenlenemez (`edit: []`). sky-account, User Profile
kişinin `clubEmail`'i düzenlemesine izin verecek biçimde kayarsa kişinin bütün yazımlarını
`503 protected_attribute_editable` ile durdurur (`UserProfileGuard`). Bu uç o bekçiden geçmez,
kaymada da yazar: SkyMail'in yazımları değerleri doğruya çeker ve bırakılan adresi hesaptan
kaldırır; durdurulsalar bırakılmış bir adres kayma süresince giriş adı olarak kalırdı. Yazım
`UserModel` ile yapıldığı için User Profile izinlerine bağlı değildir, kayma onu güvensiz yapmaz.
Kaymayı uzlaştırıcı düzeltir; sky-account'un 503'ü ve uyarısı onu görünür kılar.

## Yapılandırma

| Ayar | Varsayılan | Ne |
| --- | --- | --- |
| `--spi-realm-restapi-extension--sky-club-email--client-id` (env `KC_SPI_REALM_RESTAPI_EXTENSION__SKY_CLUB_EMAIL__CLIENT_ID`), yoksa `SKY_CLUB_EMAIL_CLIENT_ID` | `skymail-service` | servis hesabı uca girebilen istemci; rol (`club-email:write`) bu istemcinin kendi rolüdür |
| `SKY_CLUB_EMAIL_DOMAIN` | `yildizskylab.com` | kulübün alan adı (sky-account ile ortak); bozuksa Keycloak açılmaz |

Rolü `config/reconcile-account-center.sh` oluşturur (`SKYMAIL_SERVICE_ROLE_DEFINITIONS`) ve
operatörün `KEYCLOAK_RECONCILE_ONLY=service-roles` adımı verir (sandbox'ta
`KEYCLOAK_RECONCILE_ONLY=skymail`); runbook §20.1 ve §37.

Entegrasyon testi: `tests/sky-club-email-contract.sh` (`tests/run-integration.sh`, `spi` grubu).
