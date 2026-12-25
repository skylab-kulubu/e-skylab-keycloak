# Keycloak olayları RabbitMQ'ya ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md))

İmajdaki `keycloak-to-rabbitmq` olay dinleyicisi (`rabbitmq-provider/`,
`keycloak-to-rabbit-3.8.0.jar`) Keycloak'ın kullanıcı ve yönetici olaylarından
**yalnız olay kataloğundakileri**, **yalnız kimliklerle** RabbitMQ'ya yayımlar
(giriş bilgisi olaylarında bir de türü: parola, doğrulama uygulaması, geçiş anahtarı).
Olay, onu doğuran Keycloak işleminde giden kutusuna yazılır ve broker onaylayana
dek orada bekler (3.6.0, aşağıda "Giden kutusu ve aktarıcı").
Tüketici core'dur: hesap olaylarında (`REGISTER`, `UPDATE_EMAIL`, `UPDATE_PROFILE`,
`DELETE_ACCOUNT`) ve yönetici `USER` olaylarında `usersync.Wake()` çağırır, verinin
kendisini Keycloak'tan okur ([ADR 0008](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0008-jit-local-users.md), core-backend #270). Olay yalnız
eşitlemeyi hızlandırır; 5 dakikalık tur kaçanı yine yakalar. Giriş bilgisi olayları
(3.7.0) ve giriş hesabı olayları (3.8.0) ayrıdır: eşitleme için değil, kişiye haber vermek içindir ve kaçanı
yakalayan bir tur yoktur.

## Ne yayımlanır

| Olay | Routing key | Ne zaman |
| --- | --- | --- |
| `REGISTER` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.REGISTER` | Kayıt (Keycloak'ın kendi kaydı, ilk YTÜ girişi, SPI'nin e-posta koduyla kaydı) |
| `UPDATE_EMAIL` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.UPDATE_EMAIL` | Birincil e-posta değişti |
| `UPDATE_PROFILE` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.UPDATE_PROFILE` | Ad, soyad ya da profil alanı değişti |
| `DELETE_ACCOUNT` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.DELETE_ACCOUNT` | Hesap konsolundan silme (bizde kapalı olmalı; gelirse core uyarı yazar) |
| `UPDATE_CREDENTIAL` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.UPDATE_CREDENTIAL` | Kişi parolasını koydu ya da değiştirdi, doğrulama uygulaması ya da geçiş anahtarı ekledi (aşağıda "Giriş bilgisi olayları") |
| `REMOVE_CREDENTIAL` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.REMOVE_CREDENTIAL` | Kişi doğrulama uygulamasını ya da geçiş anahtarını kaldırdı |
| `FEDERATED_IDENTITY_LINK` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.FEDERATED_IDENTITY_LINK` | Var olan hesaba kimlik sağlayıcının (YTÜ Microsoft) bir giriş hesabı bağlandı (aşağıda "Giriş hesabı olayları") |
| `REMOVE_FEDERATED_IDENTITY` | `KK.EVENT.CLIENT.<realm>.SUCCESS.<clientId>.REMOVE_FEDERATED_IDENTITY` | Kişi bağlı giriş hesabını kaldırdı |
| admin `USER` `CREATE`, `UPDATE`, `DELETE` | `KK.EVENT.ADMIN.<realm>.SUCCESS.USER.<CREATE\|UPDATE\|DELETE>` | Admin API'siyle kullanıcı yazımı |
| admin `GROUP` yalnız `DELETE` | `KK.EVENT.ADMIN.<realm>.SUCCESS.GROUP.DELETE` | Konsoldan ya da Admin API'siyle grup (alt grup dahil) silindi |
| admin `GROUP_MEMBERSHIP` `CREATE`, `DELETE` | `KK.EVENT.ADMIN.<realm>.SUCCESS.GROUP_MEMBERSHIP.<CREATE\|DELETE>` | Konsoldan ya da Admin API'siyle kullanıcı gruba eklendi ya da gruptan çıkarıldı |

- **Katalog kaynak başına işlem kümesidir** (`RabbitMqConfig.CATALOG_ADMIN_OPERATIONS`):
  `USER` → `CREATE`, `UPDATE`, `DELETE`; `GROUP` → yalnız `DELETE`;
  `GROUP_MEMBERSHIP` → `CREATE` (katıldı), `DELETE` (ayrıldı). `GROUP`
  `CREATE`/`UPDATE` çıkmaz: core her grup yazımında (öznitelik, rol, ad) `GROUP
  UPDATE` üretir, bağı olmadığı için `unrouted`'a düşer ve `unrouted` alarmı çalardı.
- **core `GROUP.DELETE` ile ne yapar**: olayı
  yalnız uyandırıcı olarak kullanır, silinen grubun (`resourcePath` =
  `groups/<id>`) tercih satırlarını temizler; veri yine Keycloak'tan okunur,
  24 saatlik tur kaçanı kapatır ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)). Bağ:
  `KK.EVENT.ADMIN.{keycloak_realm}.SUCCESS.GROUP.DELETE` → `core.keycloak`
  (production'da dinleyici açılmadan önce kurulu olmalı).
- **`GROUP_MEMBERSHIP` neden var**: üyelik değişikliği
  tüketiciye saatlik ya da gecelik tur yerine hemen ulaşsın. Olay uyandırıcıdır,
  kişinin üyeliklerini taşımaz: tüketici yalnız `resourcePath` =
  `users/<kullanıcı id>/groups/<grup id>`'yi alır, kişinin güncel üyeliklerini
  Keycloak'tan (ya da core'dan) okur; periyodik tur kaçanı kapatır ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)). Grubun adı ve yolu (`/UYELER/YK` gibi), kullanıcının adı ve
  e-postası gitmez: Keycloak dinleyiciye bütün grubu temsil, kullanıcı adını ve
  e-postayı ayrıntı olarak verir, sağlayıcı ikisini de yayımlamaz. Keycloak
  26.7.4 üyelik olayını yalnız `PUT`/`DELETE users/<id>/groups/<id>` uçlarında
  üretir (konsol da onları çağırır). `PUT` kişi grubun doğrudan üyesiyse olay
  üretmez (`isDirectMember`); yalnız alt grubundaysa doğrudan üyelik ekler ve
  `CREATE` üretir. `DELETE` kişi gruba ne doğrudan ne alt grup yoluyla bağlıysa
  olay üretmez (`isMemberOf`); kişi yalnız bir alt gruptaysa üst gruptan silme
  hiçbir üyeliği değiştirmez (`leaveGroup` doğrudan satır bulamaz) ama yine de
  `DELETE` üretir. Bu boş `DELETE` tüketici için zararsızdır: olay yalnız
  uyandırır, tüketici kişinin üyeliklerini yeniden okur ve aynısını bulur.
  Gruplarıyla açılan kullanıcı yalnız `USER.CREATE`, IdP eşleyicisinin
  girişte verdiği üyelik hiç admin olayı üretmez, grup silinince üyeler için
  ayrıca olay çıkmaz (onu `GROUP.DELETE` söyler); bunları periyodik tur kapatır. Bağ:
  `KK.EVENT.ADMIN.{keycloak_realm}.SUCCESS.GROUP_MEMBERSHIP.*` → `core.keycloak`
  (ops'un RabbitMQ topolojisi); production'da
  `KK_TO_RMQ_ADMIN_RESOURCES`'a eklenmeden önce kurulu olmalı (aşağıda "Ayarlar").
- Keycloak admin olaylarını realm'in admin olay kaydı (`adminEventsEnabled`)
  kapalıyken de dinleyicilere verir; entegrasyon testi silmeyi kayıt kapalıyken
  yapıp mesajı ölçer.

- Başka hiçbir tür çıkmaz: `LOGIN`, `CODE_TO_TOKEN`, `*_ERROR`, eskimiş `UPDATE_PASSWORD`, `UPDATE_TOTP` ve `REMOVE_TOTP`, admin `REALM`,
  `CLIENT`, `REALM_ROLE_MAPPING`, `CLIENT_ROLE_MAPPING`, `GROUP` `CREATE`/`UPDATE`, `USER ACTION` (eylem postası, parola sıfırlama)
  dinleyicide, kanal açılmadan düşer. Katalog koddadır
  (`RabbitMqConfig.CATALOG_*`); genişletmek kod, inceleme ve ADR işidir.
- Yalnız başarılı olaylar çıkar. Hatalı olayların türü zaten ayrıdır
  (`REGISTER_ERROR`); hata taşıyan admin olayı da düşer. Böylece
  `unrouted` kuyruğuna (alarmı olan kuyruk) yalnız gerçek bir bağ eksikliği düşer.
- `<clientId>` ve `<realm>` içindeki noktalar silinir (topic kelimesi tek
  parça kalsın diye); istemcisi olmayan olayda `UNKNOWN` yazılır.

## Giriş bilgisi olayları (3.7.0)

Parolası, doğrulama uygulaması ya da geçiş anahtarı değişen kişiye core haber versin diye
`UPDATE_CREDENTIAL` ve `REMOVE_CREDENTIAL` yayımlanır. Gövdede bir alan fazladır:

| `credentialType` | Ne | `UPDATE_CREDENTIAL` | `REMOVE_CREDENTIAL` |
| --- | --- | --- | --- |
| `password` | Parola | kondu ya da değişti (ilk parola ayrılmaz) | beklenmez: parola silme yolu yok |
| `otp` | Doğrulama uygulaması | eklendi | kaldırıldı |
| `webauthn-passwordless` | Geçiş anahtarı | eklendi | kaldırıldı |
| `webauthn` | Güvenlik anahtarı (ikinci adım) | eklendi | kaldırıldı |
| `other` | Listede olmayan tür (ör. kurtarma kodları) ya da türsüz olay | | |

Alan iki olayda her zaman vardır, başka olayda hiç yoktur. Değer Keycloak'ın `credential_type`
ayrıntısından gelir, listede değilse metni yazılmaz, `other` olur. Giriş bilgisinin kimliği,
etiketi (cihaz adı) ve modeli gitmez.

**Bir değişiklik tek olaydır.** Keycloak her değişiklik için eskimiş bir eş de üretir
(`UPDATE_PASSWORD`, `UPDATE_TOTP`, `REMOVE_TOTP`); katalogda olmadıkları için düşerler. Reddedilen
deneme (`*_ERROR`, hata taşıyan olay) de düşer.

| Yol | Olay |
| --- | --- |
| Hesap Merkezi (hesap SPI'si): parola, doğrulama uygulaması ekleme, geçiş anahtarı ekleme, ikisini kaldırma | bir olay |
| Keycloak'ın kendi sayfaları: parola, doğrulama uygulaması, geçiş anahtarı, giriş bilgisi silme işlemleri (`kc_action` ya da zorunlu adım) | bir olay |
| E-postayla parola sıfırlama; yöneticinin gönderdiği işlem postası | kişi yeni parolayı kaydedince bir olay; postanın kendisi olay değildir |
| Kayıtta ilk parola ya da ilk geçiş anahtarı | `REGISTER`'dan ayrı bir olay; "yeni hesap" ayıklaması tüketicinin işidir |
| Yöneticinin konsoldan ya da Admin API'siyle parola koyması, giriş bilgisi silmesi | yok: Keycloak bunu kullanıcı olayı değil yönetici olayı (`USER` `ACTION`) yazar, o da katalogda değildir |
| Admin API'siyle parolasıyla açılan kullanıcı | yalnız `USER` `CREATE` |
| Microsoft (YTÜ) hesabıyla giriş | yok: parola Keycloak'ta değildir |
| Geçiş anahtarının adını değiştirme, giriş, parola özetinin girişte yenilenmesi | yok |

**Sözleşme sürümü.** Alan ve tür eklemek eski tüketiciyi kırmaz: şema sürümü `:1` kalır
(alan çıkarmak ya da anlamını değiştirmek artırır), belge sürümü sağlayıcınınkidir. Türü tanımayan core
mesajı alır, onaylar ve yok sayar.

**Yayından önce bağ.** Katalog koddadır ve `KK_TO_RMQ_EVENT_TYPES` production'da ayarlı değildir:
bu imaj açılınca olaylar kendiliğinden çıkar. Önce iki bağ kurulur, sonra imaj yayınlanır; yoksa
mesajlar `unrouted`'a düşer ve alarmı çalar:

- `KK.EVENT.CLIENT.{keycloak_realm}.SUCCESS.*.UPDATE_CREDENTIAL` → `core.keycloak`
- `KK.EVENT.CLIENT.{keycloak_realm}.SUCCESS.*.REMOVE_CREDENTIAL` → `core.keycloak`

Olayları kapatmak gerekirse `KK_TO_RMQ_EVENT_TYPES=REGISTER,UPDATE_EMAIL,UPDATE_PROFILE,DELETE_ACCOUNT`.

## Giriş hesabı olayları (3.8.0)

Hesabına bir giriş hesabı (YTÜ Microsoft) bağlanan ya da bağı kaldırılan kişiye core haber versin
diye `FEDERATED_IDENTITY_LINK` ve `REMOVE_FEDERATED_IDENTITY` yayımlanır. Gövde ötekiler gibi yalnız
kimliklerdir; sağlayıcının adı ve bağlanan hesabın kullanıcı adı (okul adresi) gitmez.

| Yol | Olay |
| --- | --- |
| İlk Microsoft girişi yeni hesap açtı | yalnız `REGISTER` |
| İlk Microsoft girişi var olan hesaba bağlandı ("Zaten hesabın var mı?" ya da parolayla doğrulama) | bir `FEDERATED_IDENTITY_LINK` |
| Kişi açık hesabına bağladı (Hesap Merkezi ve kayıttan sonraki öneri, `kc_action=idp_link`) | bir `FEDERATED_IDENTITY_LINK` |
| Bağlı hesapla yeniden giriş | yok |
| Kişi bağı kaldırdı (hesap API'si, `DELETE /account/linked-accounts/{sağlayıcı}`) | bir `REMOVE_FEDERATED_IDENTITY`; istemcisi isteği yapan uygulama değil, Keycloak'ın `account` istemcisidir |
| Yöneticinin konsoldan ya da Admin API'siyle bağlaması, kaldırması | kullanıcı olayı yok: yönetici olayı `USER` `CREATE` / `DELETE`, `resourcePath` = `users/<id>/federated-identity/<sağlayıcı>` |

Kayıttan hemen sonraki bağlamayı "yeni hesap" sayıp ayıklamak tüketicinin işidir. Keycloak'ın akış
olayları (`IDENTITY_PROVIDER_FIRST_LOGIN`, `IDENTITY_PROVIDER_LINK_ACCOUNT`,
`FEDERATED_IDENTITY_OVERRIDE_LINK`) katalogda değildir: bağın kendisini söylemezler.

Önce iki bağ kurulur, sonra imaj yayınlanır (yukarıdaki kural):

- `KK.EVENT.CLIENT.{keycloak_realm}.SUCCESS.*.FEDERATED_IDENTITY_LINK` → `core.keycloak`
- `KK.EVENT.CLIENT.{keycloak_realm}.SUCCESS.*.REMOVE_FEDERATED_IDENTITY` → `core.keycloak`

Yalnız bu iki olayı kapatmak gerekirse
`KK_TO_RMQ_EVENT_TYPES=REGISTER,UPDATE_EMAIL,UPDATE_PROFILE,DELETE_ACCOUNT,UPDATE_CREDENTIAL,REMOVE_CREDENTIAL`.

## Zarf: CloudEvents 1.0, ikili kip (3.4.0)

Her mesaj bir CloudEvents 1.0 olayıdır, CloudEvents AMQP bağlamasının **ikili
kipinde** (binary content mode; [ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)): gövde olayın verisidir
(aşağıdaki düz JSON, 3.3.0'dakiyle aynı), `datacontenttype` AMQP
`content-type`'tır (`application/json`), öteki öznitelikler `cloudEvents_`
önekli uygulama başlıklarıdır (değerleri kanonik dize). RabbitMQ 4, AMQP 0-9-1
başlıklarını AMQP 1.0 tüketicisine `application-properties` olarak verir;
bağlamanın beklediği yer orası.

| Başlık | Değer |
| --- | --- |
| `cloudEvents_specversion` | `1.0` |
| `cloudEvents_id` | Keycloak'ın olay kimliği (gövdedeki `id`, `message-id`) |
| `cloudEvents_source` | Realm'in issuer adresi: `https://e.yildizskylab.com/realms/<realm>` (realm'in jetonlarındaki `iss`) |
| `cloudEvents_type` | Ters DNS: kullanıcı olayında `com.yildizskylab.keycloak.<tür>` (`…register`, `…update_email`, `…update_profile`, `…delete_account`, `…update_credential`, `…remove_credential`), admin olayında `com.yildizskylab.keycloak.admin.<kaynak>.<işlem>` (`…admin.user.create`, `…admin.group.delete`, `…admin.group_membership.create`) |
| `cloudEvents_time` | Olay zamanı, RFC 3339, UTC |
| `cloudEvents_subject` | Kullanıcı olayında `users/<id>`, admin olayında `resourcePath` (`users/<id>`, `groups/<id>`; `GROUP_MEMBERSHIP`'te `users/<id>/groups/<id>`) |
| `cloudEvents_dataschema` | `tag:yildizskylab.com,2026:schema:keycloak.user-event:1` ya da `…:keycloak.admin-event:1` (son sayı şema sürümü) |

Sözleşme makinece okunur: [`rabbitmq-provider/asyncapi.json`](../rabbitmq-provider/asyncapi.json)
(AsyncAPI 3.0, her mesajın örneğiyle). `AsyncApiContractTest` her örneği aynı
Keycloak olayından birebir üretir; CI (`static` işi) belgeyi, örnekleri
şemalarına ve CloudEvents kuralına karşı doğrular (`tests/asyncapi`). Platform
dizini e-skylab'da: `docs/events/README.md`.

Başlıklar gövdeye bir şey eklemez: 3.3.0'ı okuyan tüketici (gövdeyi okur,
başlıkları yok sayar) değişmeden çalışır.

## Gövde (olayın verisi)

Düz JSON nesnesi. Değeri olmayan alan gövdeye konmaz.

Kullanıcı olayı:

```json
{"id":"8c1f…","type":"REGISTER","realmId":"5b0e…","clientId":"account-center","userId":"0d4a…","time":1792656000000}
```

Giriş bilgisi olayı (`credentialType` yalnız bu iki türde):

```json
{"id":"c5a1…","type":"UPDATE_CREDENTIAL","realmId":"5b0e…","clientId":"account-center","userId":"0d4a…","time":1792656000000,"credentialType":"password"}
```

Admin olayı:

```json
{"id":"41aa…","realmId":"5b0e…","resourceType":"USER","operationType":"CREATE","resourcePath":"users/0d4a…","time":1792656000000}
```

Grup silme aynı biçimdedir; grubun adı ve yolu (`/Ekipler/…`) gitmez:

```json
{"id":"7d02…","realmId":"5b0e…","resourceType":"GROUP","operationType":"DELETE","resourcePath":"groups/9e3c…","time":1792656000000}
```

Grup üyeliği de aynı biçimdedir; yalnız kullanıcının ve grubun kimliği gider
(`asyncapi.json`'daki `group-membership-create` örneği):

```json
{"id":"a3e1f7c9-2d4b-4e8a-b6c0-1f5d9e3a7b28","realmId":"5b0e7c2d-1a3f-4b6e-9d8c-7e2f1a0b3c45","resourceType":"GROUP_MEMBERSHIP","operationType":"CREATE","resourcePath":"users/0d4a6b2e-3c1f-4e8a-9b7d-2f5c8e1a6d30/groups/9e3c1d7a-5b2f-4a6e-8c0d-3f1b7e9a2c54","time":1796385600000}
```

- **Yayımlanmayanlar:** IP adresi, `sessionId`, `details` (kayıtta kullanıcı
  adı ve e-posta, `UPDATE_EMAIL`'de eski ve yeni adres, giriş bilgisinin kimliği,
  etiketi ve modeli; yalnız türü `credentialType` olarak gider), admin temsili (admin
  olay ayrıntıları açık olduğu için Keycloak dinleyiciye bütün kullanıcıyı
  verir), admin olayının yazarı (`authDetails`: kim, hangi istemciden, hangi
  IP'den), Java tür bilgisi (`@class`, `__TypeId__` başlığı). Kuyruk, DLQ ve
  `unrouted` silme isteğinin ([ADR 0051](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0051-core-orchestrates-cross-service-erasure.md)) erişemeyeceği kopyalardır; kişisel veri
  oraya girmez ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)). Keycloak'ın kendi olay deposu 30 gün saklar
  ([ADR 0062](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0062-retention-periods-and-periodic-destruction.md)), o ayrı.
- **`id`:** Keycloak'ın olay kimliği (`Event.getId()`,
  `AdminEvent.getId()`): olay deposunda (`GET …/events`, `…/admin-events`)
  aynı kimlikle durur. Kimliksiz gelen olaya yeni bir UUID verilir.
- **AMQP özellikleri:** `message-id` = `id`, `app-id` = `Keycloak`,
  `content-type` = `application/json` (JSON UTF-8'dir; `content-encoding` yazılmaz:
  o alan gzip gibi bir içerik kodlaması içindir, 3.3.0'daki `UTF-8` kayıtlı bir kodlama
  değildi), `delivery-mode` = 2 (kalıcı),
  `timestamp` = olay zamanı, `headers` = yukarıdaki `cloudEvents_*`. Tüketici
  tekrarı bu kimlikle eler.
- Olay Keycloak işleminde giden kutusuna yazılır, broker'ın onayından sonra
  silinir (3.6.0, aşağıda). Teslim en az bir kezdir: aynı olay aynı kimlikle
  yeniden gelebilir, tüketici `(source, id)` ile eler.

## Giden kutusu ve aktarıcı (3.6.0)

Olay kaybolmasın diye işlem içi giden kutusu (transactional outbox) ve yayıncı onayı (publisher confirms)
kalıbı kullanılır ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)). core'un `core_event_outbox` aktarıcısıyla aynı kurallar.

**Yazım (isteğin işleminde).** Dinleyici katalogdaki olayı, onu doğuran Keycloak
işleminin JDBC bağlantısında tek `INSERT` ile `SKY_EVENT_OUTBOX` tablosuna yazar:
kayıt, e-posta, profil ya da giriş bilgisi değişikliği, Admin API yazımı commit olursa olay da
olur; geri alınırsa olay da gider. İstek ağa dokunmaz, broker'ı beklemez. Katalog
dışı olay (giriş dahil) tabloya hiç yazılmaz: **giriş giden kutusuna yazmaz.**
İşlem commit olunca aktarıcı uyandırılır (gecikme milisaniyeler).

- Yazım başarısızsa iş de geri alınır (değişiklik olaysız kalmaz) ve istek
  sunucu hatasıyla biter (3.6.1; istemci olmayan değişiklik için başarı yanıtı
  almaz). Keycloak 26.7.4'te dinleyicinin attığı hata isteğe ulaşmaz: olay
  kurucuları (`EventBuilder.sendNow`, `AdminEventBuilder.send`) onu `catch
  (Throwable)` ile yutar, geri almaya işaretli işlem de istek sonunda
  (`DefaultKeycloakSession.closeTransactionManager`) sessizce geri alınır; 3.6.0
  bu yüzden geri alınmış değişiklik için 2xx döndürebiliyordu. 3.6.1'de yazar,
  işleme commit'te hata veren bir hazırlık işlemi ekler (`enlistPrepare`, oturum
  başına bir kez): `DefaultKeycloakTransactionManager.commit` hazırlık işlemi
  atınca bütün ana işlemleri (JTA dahil) geri alır ve hatayı yeniden atar. Admin
  API kullanıcı güncellemesi commit'i kaynağın içinde yapar ve 500 döner; öteki
  istekler commit'i oturum kapanırken (`CloseSessionFilter`) yapar,
  `KeycloakErrorHandler` `ModelIllegalStateException` için 500 döner. Yanıttaki
  açıklama sabittir (olay, routing key, neden yok). PostgreSQL başarısız
  `INSERT`'ten sonra işlemi zaten iptal eder. Satır: `ERROR keycloak-to-rabbitmq
  could not write event <routing key> to the outbox (<neden>); its transaction is
  rolled back and the request fails`, sayaç
  `keycloak_to_rabbitmq_outbox_write_failures_total`. Keycloak'ın kendi olay deposu
  da aynı işlemde yazılır; veritabanı kapalıyken Keycloak zaten çalışmaz.

**Tablo.** Sağlayıcının Liquibase değişiklik seti
(`META-INF/sky-event-outbox-changelog.xml`, `JpaEntityProvider` `sky-event-outbox`);
Keycloak açılışta kendi göç adımında, DB kilidi altında uygular ve geçmişi
`DATABASECHANGELOG_SKY_EVENT_` tablosunda tutar. Varlık sınıfı yoktur: satırlar
Keycloak işleminin JDBC bağlantısında düz SQL'le yazılır ve okunur.
`KC_DB_SCHEMA` ayarlıysa tablo o şemadadır.

| Sütun | |
| --- | --- |
| `ID` | satırın kimliği (UUID) |
| `EVENT_ID` | Keycloak'ın olay kimliği: `message-id`, `cloudEvents_id`, gövdedeki `id` |
| `ROUTING_KEY`, `HEADERS`, `BODY`, `EVENT_TIME` | mesaj (başlıklar ve gövde JSON; yalnız kimlikler) |
| `CREATED_AT`, `ATTEMPTS`, `NEXT_ATTEMPT_AT`, `LAST_ERROR` | ms; son hatanın sözcüğü |

**Aktarıcı (arka plan, düğüm başına bir iş parçacığı:
`keycloak-to-rabbitmq-relay`).** Uyandırılınca ve 2 sn'de bir zamanı gelen en çok
50 satırı bir veritabanı işleminde alır (en eskisi önce, `FOR UPDATE SKIP LOCKED`:
iki Keycloak düğümü aynı satırı aynı anda yayımlamaz), hepsini tek confirm
kanalında art arda yayımlar (sıra garanti değildir, [ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)), onayları en
çok 5 sn bekler ve aynı işlemde:

- `basic.ack` gelen ve geri dönmeyen satırı siler;
- ötekini erteler: `ATTEMPTS + 1`, `NEXT_ATTEMPT_AT` 1 sn'den ikiye katlanarak en
  çok 5 dk, `LAST_ERROR`: `nack`, `returned` (`mandatory`: hiçbir kuyruğa gitmedi;
  topolojide `unrouted` alternatif exchange'i olduğu için olmaz), `timeout` (5 sn'de
  onay yok: bağlantı kesilir, yeniden açılır), `closed` (kanal kapandı: exchange
  yok 404, izin yok 403, bağlantı koptu), `blocked` (yayın sırasında broker
  engelledi).

Onaydan sonra silme kaybolursa (commit düşerse) satır aynı `EVENT_ID` ile bir daha
yayımlanır; tüketici tekrarı eler. Broker kapalıyken ya da bağlantıyı
engellerken (`connection.blocked`) aktarıcı veritabanına dokunmaz, satırlar bekler.
Bağlantı başarısız denemeden sonra en erken 5 sn, sonra 10, 20, 40 ve en çok 60 sn
sonra yeniden açılır. Keycloak dururken bekleyen satırlar tabloda kalır, sonraki
açılışta gider. Aktarıcının veritabanı işi Keycloak göçünü bitirince
(`PostMigrationEvent`) başlar; açılış bir şey beklemez.

Aktarıcının turunda beklenmeyen bir hata (`Error`: `LinkageError`,
`StackOverflowError`) iş parçacığını sessizce bitirmez (3.6.1): sayılır
(`keycloak_to_rabbitmq_relay_errors_total`), dakikada en çok bir `ERROR` satırı
(`keycloak-to-rabbitmq relay failed unexpectedly (<neden>); it carries on`) basılır
ve sonraki tur olağan beklemeden sonra başlar. İş parçacığı yine de biterse
`keycloak_to_rabbitmq_relay_running` 0'a düşer. Kanal açılıp `confirm.select`
başarısız olursa kanal kapatılır (bağlantının kanalını tutmaz).

**Vazgeçme yok.** Yalnız broker'ın onayladığı satır silinir. Aktarıcı hiçbir
satırdan vazgeçmez: onaylanmayan satır, ne kadar sürerse sürsün, en çok 5 dakikada
bir yeniden denenir (core'un `core_event_outbox`'ı gibi). Olay kaybı yerine alarm:
en eski bekleyen bir saati geçince bekçi uyarır
(`skylab_outbox_oldest_pending_seconds`).

**Kısa zaman aşımları:** bağlantı 2 sn, el sıkışma 3 sn, kanal RPC 3 sn, kapanış
1 sn, heartbeat 30 sn, onay 5 sn. İstemcinin otomatik kurtarması kapalıdır.

Entegrasyon testi (`tests/run-integration.sh`) broker çalışırken, duraklatılmışken
(`docker compose pause`: soketini okumayan, yanıtsız broker), bellek alarmıyla
bloklanmışken ve durdurulmuşken Admin API kullanıcı güncellemesinin 2 sn'nin altında
yanıtlandığını ölçer; olayların tabloda beklediğini, hiçbirinin düşmediğini, broker
dönünce tablonun boşaldığını ve durdurma sırasında Keycloak'ın kaydettiği her olayın
kuyruğa kendi kimliğiyle geldiğini denetler. Ardından tabloya hiçbir yeni satırın
geçemediği bir `CHECK` kısıtı ekleyip kullanıcı güncellemesinin ve grup üyeliğinin
5xx döndüğünü, değişikliğin geri alındığını ve sayacın arttığını denetler (3.6.1).

## Metrikler (3.6.0; aktarıcı metrikleri 3.6.1)

Sağlayıcı sayılarını Keycloak'ın kendi metriklerine verir (Micrometer, Keycloak'ın
genel kaydı; imajda `KC_METRICS_ENABLED=true`). Yönetim arayüzündedir:
`http://127.0.0.1:9000/metrics`, konteynerin içinden; yönetim portu Traefik'e
bağlı değildir ve imajda yalnız konteynerin 127.0.0.1'inde dinler
(`KC_HTTP_MANAGEMENT_HOST=127.0.0.1`): ortak Docker ağından da okunmaz. Etiketler sabit sözcüklerdir: olay, routing
key, realm ya da kişi yoktur. Sayaçlar düğüm başınadır, Keycloak yeniden
başlayınca 0'dan başlar (Prometheus sayacı; artış `increase()` ile okunur).

Giden kutusu, bütün SKY LAB giden kutularının ailesinde (core
`docs/outbox-metrics.md`), `outbox="sky_event_outbox"`:

| Metrik | Tür | Anlamı |
|---|---|---|
| `skylab_outbox_pending{outbox}` | gösterge | Son okumada bekleyen satır (30 sn'de bir okunur; ilk iyi okumadan önce `NaN`) |
| `skylab_outbox_oldest_pending_seconds{outbox}` | gösterge | En eski bekleyenin yaşı; bekleyen yoksa 0 |
| `skylab_outbox_read_errors_total` | sayaç | İki göstergenin başarısız okumaları |
| `skylab_outbox_last_read_timestamp_seconds` | gösterge | Son iyi okumanın Unix zamanı; öncesinde 0 |

Sağlayıcının kendileri:

| Metrik | Tür | Anlamı |
|---|---|---|
| `keycloak_to_rabbitmq_events_published_total` | sayaç | Broker'ın onayladığı olaylar |
| `keycloak_to_rabbitmq_publish_failures_total{reason}` | sayaç | Başarısız yayın denemeleri (`nack`, `returned`, `timeout`, `closed`, `blocked`); satır kalır, yeniden denenir |
| `keycloak_to_rabbitmq_outbox_write_failures_total` | sayaç | Giden kutusuna yazılamayan olaylar; her biri işlemini geri aldı ve isteğini sunucu hatasıyla bitirdi (3.6.1) |
| `keycloak_to_rabbitmq_relay_errors_total` | sayaç | Aktarıcı turunun beklenmeyen hataları (3.6.1); aktarıcı her birinden sonra sürdü |
| `keycloak_to_rabbitmq_relay_running` | gösterge | Aktarıcının iş parçacığı çalışırken 1 (3.6.1) |
| `keycloak_to_rabbitmq_blocked` | gösterge | Broker yayını engellerken 1 |
| `keycloak_to_rabbitmq_connected` | gösterge | Sağlayıcının broker'a açık bağlantısı varken 1. Sağlayıcı açılışta, ilk olayı beklemeden arka planda bağlanır. |
| `keycloak_to_rabbitmq_connect_failures_total` | sayaç | Başarısız bağlantı denemeleri, açılıştaki dahil: broker kapalı, ulaşılamıyor ya da TLS sertifikası geçmiyor. |

`skylab_outbox_given_up_total` yoktur: aktarıcı vazgeçmez (core
`docs/outbox-metrics.md`'de `core_event_outbox` gibi, neden "none"). 3.5.0'daki
`keycloak_to_rabbitmq_queued_events` (bellekteki kuyruk) ve
`keycloak_to_rabbitmq_events_dropped_total` kalktı: olay artık düşmez, giden
kutusunda bekler.

**Alarm eşikleri** (core'un giden kutularıyla aynı):
`skylab_outbox_oldest_pending_seconds > 3600` uyarı (bir olay bir saattir
bekliyor: broker kapalı, engelli, ulaşılamıyor ya da topoloji eksik);
`skylab_outbox_last_read_timestamp_seconds` birkaç dakikadan eskiyse ya da
`skylab_outbox_read_errors_total` artıyorsa göstergeler bayattır.
3.6.1'den: `keycloak_to_rabbitmq_relay_running == 0` (aktarıcı durdu; satırlar
birikir, yaş alarmı bir saat sonra da görür) ve
`increase(keycloak_to_rabbitmq_relay_errors_total[15m]) > 0` uyarı;
`increase(keycloak_to_rabbitmq_outbox_write_failures_total[15m]) > 0` istekleri
5xx ile düşüren yazım hatasıdır.

## Ayarlar (`KK_TO_RMQ_*`)

Sağlayıcı her ayarı önce Keycloak SPI seçeneğinden
(`spi-events-listener--keycloak-to-rabbitmq--<ad>`), yoksa ortamdan
(`KK_TO_RMQ_<AD>`) okur. Açılışta parolalar dışındaki her değeri INFO
satırında yazar (`keycloak-to-rabbitmq configuration: …`) ve hangi olayları
yayımlayacağını bir satırda söyler.

| Değişken | Varsayılan | Production | Not |
| --- | --- | --- | --- |
| `KK_TO_RMQ_URL` | `localhost` | RabbitMQ'nun olay ağındaki (`<events-network>`) servis adı (`<rabbitmq-service>`) | Ad "URL" ama değer yalnız ana makine adıdır; TLS'te sertifikanın SAN'ı bu addır ve her zaman doğrulanır |
| `KK_TO_RMQ_PORT` | TLS kapalıyken `5672`, açıkken `5671` | Geçişten sonra `5671` (düz değer; KV'deki `5672` referansının yerine) | Boş değer ayarlanmamış sayılır; TLS açıkken `5672` (düz AMQP'nin portu) Keycloak'ı açmaz |
| `KK_TO_RMQ_USERNAME` | `guest` | Sır deposu referansı (`<secret-store-reference>`) | Kullanıcı dönüşümlü olabilir; değer her zaman referanstan gelir |
| `KK_TO_RMQ_PASSWORD` | `guest` | Sır deposu referansı (`<secret-store-reference>`) | Kayda yazılmaz |
| `KK_TO_RMQ_VHOST` | `/` | `skylab` | |
| `KK_TO_RMQ_EXCHANGE` | `amq.topic` | `keycloak.events` | Topolojiyi ops kurar; Keycloak kullanıcısında `configure` izni yok |
| `KK_TO_RMQ_USE_TLS` | `false` | Geçişten sonra `true` | Yalnız `true` ya da `false` (boş: `false`); başka değer Keycloak'ı açmaz. Aşağıda "TLS (3.5.0)" |
| `KK_TO_RMQ_CA_CERT_FILE` | boş | Geçişten sonra konteynere bağlanan kök CA dosyasının yolu | Bir ya da daha çok sertifikalı PEM; doluysa trust store kullanılmaz |
| `KK_TO_RMQ_TRUST_STORE`, `KK_TO_RMQ_TRUST_STORE_PASS` | boş | — | Yalnız TLS ile ve `KK_TO_RMQ_CA_CERT_FILE` boşken (JKS); ikisi de boşsa JVM'in varsayılan güven deposu |
| `KK_TO_RMQ_KEY_STORE`, `KK_TO_RMQ_KEY_STORE_PASS` | boş | — | Yalnız TLS istemci sertifikasıyla (PKCS12) |
| `KK_TO_RMQ_EVENT_TYPES` | katalog: `REGISTER,UPDATE_EMAIL,UPDATE_PROFILE,DELETE_ACCOUNT,UPDATE_CREDENTIAL,REMOVE_CREDENTIAL,FEDERATED_IDENTITY_LINK,REMOVE_FEDERATED_IDENTITY` | ayarlanmaz | Virgüllü liste katalogu **daraltır**; boş değer hiçbir kullanıcı olayı göndermez; katalog dışı ad hata satırıyla yok sayılır |
| `KK_TO_RMQ_ADMIN_RESOURCES` | katalog: `USER,GROUP,GROUP_MEMBERSHIP` | Bugün `USER,GROUP`; `GROUP_MEMBERSHIP` bağı production'da kurulunca `USER,GROUP,GROUP_MEMBERSHIP` | Aynı kural (`USER`: yalnız kullanıcı olayları); işlemler kaynağın katalogdaki kümesidir, ayarlanmaz. Varsayılan bütün katalog olduğu için ayarsız açılan dinleyici `GROUP.DELETE` ve `GROUP_MEMBERSHIP` de yayımlar; bağı yokken o mesaj `unrouted`'a düşer (`unrouted` alarmı). Açık liste yeni kaynağı kendiliğinden almaz: `USER,GROUP` yazılı ortamda üyelik olayı, değer değişene kadar çıkmaz |

Production Keycloak bir Dokploy Application'dır: değerler env sekmesine
sır deposu referansıyla (`<secret-store-reference>`) birebir yazılır, repo compose'unun
varsayılanları uygulanmaz. Keycloak'ın olay ağına (`<events-network>`) da
üye olması gerekir ([ADR 0061](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0061-data-services-live-on-private-networks.md), Dokploy Networks alanı).

## TLS (3.5.0)

RabbitMQ bağlantıları TLS'le şifrelenir ([ADR 0071](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0071-cross-service-events-go-through-rabbitmq-and-core-orchestrates.md)). `KK_TO_RMQ_USE_TLS=true`
iken sağlayıcı:

- broker'ın zincirini `KK_TO_RMQ_CA_CERT_FILE`'daki CA'ya (PEM; bellekte parolasız
  güven deposu) göre doğrular; dosya boşsa eski JKS `KK_TO_RMQ_TRUST_STORE`'a,
  o da boşsa JVM'in varsayılan deposuna;
- sunucu adını **her zaman** doğrular: `KK_TO_RMQ_URL` sertifikanın SAN'ında
  olmalı (RabbitMQ Java istemcisinde ad doğrulaması ayrı bir anahtardır);
  sertifikada olmayan ad ya da IP ile bağlantı kurulmaz;
- port ayarlanmamışsa 5671'e bağlanır; yalnız TLS 1.3 ve 1.2 sunar (kodda sabit,
  JVM'in izin verdiği eski sürümler sunulmaz; broker'ın `ssl_options.versions`'ı da
  bu ikisidir);
- istemci sertifikası istemez (broker'da yok); `KK_TO_RMQ_KEY_STORE` (PKCS12) yine
  desteklenir.

Açılışta INFO satırı yazar: `keycloak-to-rabbitmq connects to <ad>:<port> with
TLS (TLSv1.3, TLSv1.2), verifying the server name <ad> and its chain against CA
file <yol>` (TLS kapalıyken `connects to <ad>:<port> without TLS`).

**Bozuk ayar Keycloak'ı açmaz; ulaşılamayan broker açar.** Ayar hatası her
açılışta aynıdır (deterministik): Keycloak onunla açılırsa bütün olaylar sessizce
düşerdi; açılmazsa yayın sihirbazı deploy anında yakalar ve geri alır. Bu yüzden
şunlar açılışı durdurur: CA dosyası yok, okunamıyor, sertifikasız ya da bozuk;
güven/anahtar deposu açılmıyor (`ERROR … the TLS settings are invalid (<neden>);
Keycloak does not start until they are fixed`, sırsız); `KK_TO_RMQ_USE_TLS`
`true`/`false` dışında; TLS açıkken port `5672`; port sayı değil ya da 1–65535
dışında. Broker'a ulaşılamaması (kapalı, ağ, süresi dolmuş ya da adı tutmayan
sertifika) ise açılışı durdurmaz, girişi bekletmez: sağlayıcı açılışta arka planda
bağlanmayı dener ve sonucu yazar, olaylar giden kutusunda bekler, bağlantı kurulunca
gider.

Açılış denemesinin ve sonraki bağlantıların satırları (sihirbaz ve bekçi bunları
arar):

- `INFO  keycloak-to-rabbitmq connected to the broker at start-up` (sonraki
  bağlantılarda `at start-up` olmadan);
- `WARN  keycloak-to-rabbitmq could not connect to the broker at start-up: <neden
  zinciri>; authentication remains available, events wait in the outbox until it
  connects, the next attempt not before 5 s` (3.6.0; süre 5 sn'den 60 sn'ye katlanır).
  Neden zinciri kısadır: dıştan içe `Tür: ileti`, aynı ileti bir kez, kök neden her
  zaman (ör. `SSLHandshakeException: PKIX path validation failed: … <-
  CertificateExpiredException: NotAfter: …`, `SSLHandshakeException: No subject
  alternative DNS name matching <ad> found. <- CertificateException`,
  `ConnectException: Connection refused`).

Metriklerde `keycloak_to_rabbitmq_connected` ve
`keycloak_to_rabbitmq_connect_failures_total` (yukarıda). `asyncapi.json`'ın sunucu
tanımı TLS'tir (`amqps`, 5671).

Entegrasyon testi broker'ı 5671'de TLS'le (atılabilir CA, SAN `rabbitmq`) ve
5672'de düz açar; Keycloak TLS'le bağlanır ve sözleşme aşaması broker'daki
bağlantının `ssl=true` olduğunu denetler. Düz yol `tests/sign-up-by-email-code.sh`'te
sınanır.

## Realm'de açma: `KEYCLOAK_RABBITMQ_EVENTS`

Dinleyici realm'in `eventsListeners` alanında olmadan hiçbir şey yayımlamaz.
Alanı reconciler (`config/reconcile-account-center.sh`, tam koşu) yönetir; elle
açılan dinleyici sürüklenir.

| Değer | Ne yapar |
| --- | --- |
| `keep` (varsayılan) | Yalnız raporlar: `realm event listener keycloak-to-rabbitmq: unchanged (on\|off; KEYCLOAK_RABBITMQ_EVENTS=on or off changes it)` |
| `on` | `keycloak-to-rabbitmq`'yu listeye ekler, öteki dinleyicilere (`jboss-logging`) dokunmaz |
| `off` | Yalnız `keycloak-to-rabbitmq`'yu çıkarır (geri alma) |

- Yazım yalnız alan değişecekse, tek realm PUT'uyla olur (manage-realm yeter).
- **Sandbox realm'i hiçbir broker'a bağlanmaz**:
  `KEYCLOAK_REALM=e-skylab-sandbox` ile `on` girişten önce reddedilir (çıkış 2,
  hiçbir şey okunmaz ya da yazılmaz). Sağlayıcının ayarı örnek başınadır ve tek
  Keycloak iki realm'i taşır; sandbox'ta açılan dinleyici olayları production
  broker'ına gönderirdi.
- Varsayılan `keep` olduğu için bu sürümün yayını production'da hiçbir şeyi
  açmaz; production realm'inde bugün yalnız `jboss-logging` var.

## Açılış sırası

1. Production broker ve Keycloak'ın iki RabbitMQ kullanıcısı hazır;
   `keycloak.events` exchange'i ve `core.keycloak` bağları topolojide.
2. Keycloak env sekmesine yukarıdaki `KK_TO_RMQ_*` referansları
   (`KK_TO_RMQ_ADMIN_RESOURCES=USER`; `USER,GROUP` ancak core'un grup silme bağı kurulunca), Keycloak
   olay ağında (`<events-network>`), bu imaj (3.3.0 ya da sonrası) yayında. Keycloak
   sürümü Touch ID kapısından geçer.
3. Reconciler `e-skylab` realm'i için bir kez, koşu başına
   `-e KEYCLOAK_RABBITMQ_EVENTS=on` ile koşar; dinleyici yalnız orada açılır.
   Değer Keycloak'ın kalıcı ortamına **yazılmaz**: production'da reconciler
   Keycloak konteynerinde `docker exec -e KEYCLOAK_REALM=…` ile koşar, kalıcı
   `on` sandbox koşusuna (`KEYCLOAK_REALM=e-skylab-sandbox`) da geçer ve onu her
   seferinde çıkış 2 ile durdurur. Kalıcılık gerekmez: sonraki `keep` koşuları
   girdiyi kaldırmaz, yalnız raporlar.
4. Duman testi: bir profil güncellemesi `core.keycloak` kuyruğuna bir mesaj
   düşürür, `unrouted` boş kalır.

**Geri alma:** reconciler `KEYCLOAK_RABBITMQ_EVENTS=off` ile koşar (dinleyici
kalkar, olay çıkmaz). `KK_TO_RMQ_*` değerleri kalabilir: dinleyici yokken olay
yayımlanmaz; 3.5.0'dan beri sağlayıcı açılışta bağlantıyı yine açar (boşta,
yalnız kalp atışı).

**3.6.0'dan 3.5.0'a dönüş:** eski imaj giden kutusunu tanımaz; `SKY_EVENT_OUTBOX`
ve `DATABASECHANGELOG_SKY_EVENT_` tabloları yerinde kalır, dokunulmaz. Dönüş
sırasında bekleyen satırlar ileri yayında aynı kimlikle gider (tüketici tekrarı
eler). Tabloları silmek gerekmez.

## Testler

- `rabbitmq-provider` birim testleri (imaj derlemesinde koşar): CloudEvents
  başlıkları ve `asyncapi.json`'daki her örneğin birebir üretilmesi
  (`AsyncApiContractTest`, örnekler bütün kataloğu kapsar), katalog,
  daraltma, boş liste, hata olayları, gövdenin alanları, giriş bilgisi olaylarının türü (listede
  olmayan tür `other`), eskimiş eşlerin ve reddedilen denemelerin gitmemesi, giriş bilgisinin
  kimliğinin, etiketinin ve modelinin gövdede bulunmaması, `message-id`, admin
  temsilinin ve yazarının gitmemesi, olayın işlemde yazılıp aktarıcının commit'ten
  sonra (geri almada hiç) uyandırılması, mesajın giden kutusu satırından birebir geri
  kurulması;
  `GROUP DELETE` yayımlanır, `GROUP` `CREATE`/`UPDATE`/`ACTION` yayımlanmaz,
  `KK_TO_RMQ_ADMIN_RESOURCES=USER` grup silmeyi kapatır; `GROUP_MEMBERSHIP`
  `CREATE` ve `DELETE` yayımlanır (yalnız `users/<id>/groups/<id>`, grubun adı
  ve yolu yok), öteki işlemleri ve hatalısı yayımlanmaz, `USER,GROUP` listesi
  üyeliği kapatır;
  giden kutusu yazımı (`OutboxWriterTest`): tek `INSERT`, Keycloak şeması, hata
  işlemi geri alır ve commit'i hata yapar (Keycloak 26.7.4'ün kendi işlem
  yöneticisiyle: değişiklik geri alınır, commit atar; oturum başına bir hazırlık
  işlemi); PostgreSQL'de `SKIP LOCKED`, öteki veritabanında standart SQL;
  yayıncı (`RabbitMqPublisherTest`): tek confirm kanalı, kalıcı ve `mandatory`
  mesaj, karışık partide her mesaja kendi sonucu (ack, nack, return), onaysız
  partide zaman aşımı ve bağlantının kesilmesi, kapanan kanal (404), bloklu broker'a
  yayın yok, parti ortasında blok, alarm sürerken kopan bağlantının yerine yenisi,
  yeniden bağlanma aralığı 5 sn'den 60 sn'ye, kapanıştan sonra açılan bağlantının
  kapatılması, `confirm.select` atınca kanalın kapatılması; aktarıcı (`OutboxRelayTest`): onaylanan satır silinir, başarısız
  satır nedeniyle ve artan aralıkla bekler, silmesi kaybolan satır aynı kimlikle
  yeniden gider, broker kapalı ya da bloklu iken veritabanına dokunulmaz ve dönünce
  hepsi gider, uyandırma hemen geçiş başlatır, göstergeler, 30 günlük satırdan
  vazgeçilmez ve onaylanınca gider, turdaki `Error` iş parçacığını bitirmez
  (sayılır, satırlar sonraki turda gider).
  TLS (`RabbitMqTlsTest`, JVM içinde, ağ ve Docker yok): iki sertifikalı PEM iki
  kök verir; doğru adla el sıkışma geçer ve AMQP başlığı TLS'ten akar, SAN'da
  olmayan adla ad doğrulaması, başka CA'yla zincir, süresi dolmuş sertifika
  düşer ve nedenleri WARN satırına girer; yalnız TLS 1.3 ve 1.2 sunulur (ad
  doğrulaması korunur), 1.2'lik sunucuyla 1.2 anlaşılır; boş, metin, bozuk,
  eksik CA dosyası ve dizin, bilinmeyen `use_tls` ve TLS'te 5672 Keycloak'ın
  `init`'ini durdurur; ulaşılamayan broker durdurmaz ve beklemez.
  Ayarlar (`RabbitMqConfigTest`): TLS'te varsayılan port 5671, TLS'siz 5672,
  ayarlanan port korunur, TLS'te 5672 ve `true`/`false` dışı `use_tls` reddedilir.
  Metrikler (`RabbitMqMetricsTest`): `skylab_outbox_*` aileleri ve her neden
  açılışta Prometheus çıktısında (göstergeler ilk okumadan önce `NaN`; vazgeçme ve
  düşme ailesi yok), bekleyen, yaş ve yayın hataları sayılır, çıktıda routing key, realm ya da kişi
  yok, kapanışta sayaçlar kayıttan çıkar.
- Gerçek PostgreSQL ve RabbitMQ (`OutboxPostgresBrokerTest`; ikisi ortam
  değişkeniyle verilince koşar, imaj derlemesinde atlanır): Liquibase değişiklik
  seti bir kez uygulanır, iki işlem aynı satırı almaz (`SKIP LOCKED`), broker
  kapalıyken satırlar bekler ve açılınca hepsi bir kez gider, silmesi kaybolan
  satır aynı `message-id` ile yeniden gelir (tüketici bir kez işler), yönlendirilemeyen
  mesaj geri döner, olmayan exchange kanalı kapatır, göstergeler ve 30 günlük
  satırdan vazgeçilmez (yayımlanır).
- `tests/run-integration.sh` RabbitMQ sözleşmesi (her grup): realm güncellemesi
  yayımlanmaz, Admin API'siyle açılan kullanıcı tek bir `USER CREATE` mesajı
  olarak gelir; gövde yalnız kimlik, `message-id` olay deposundaki kimlik,
  `cloudEvents_*` başlıkları (ikili kip),
  adres/ad/IP yok; alt grup açılıp adı değiştirilince kuyruk boş kalır, realm'in
  admin olay kaydı kapalıyken silinen alt grup tek bir `GROUP.DELETE`
  (`resourcePath` = `groups/<silinen id>`) olarak gelir; kullanıcı gruba
  eklenince tek bir `GROUP_MEMBERSHIP.CREATE`, çıkarılınca tek bir
  `GROUP_MEMBERSHIP.DELETE` gelir (`resourcePath` ve `cloudEvents_subject` =
  `users/<id>/groups/<id>`, `message-id` olay deposundaki kimlik, grubun ve
  kullanıcının adı yok); kanal sızıntısı yok. Ardından giden kutusu: broker
  çalışırken, duraklatılmışken, bellek alarmıyla bloklanmışken ve durdurulmuşken
  istekler 2 sn'nin altında, olaylar tabloda bekler, düşmez, broker dönünce tablo
  boşalır, durdurma sırasında kaydedilen her olay kendi kimliğiyle gelir.
- `tests/run-integration.sh`, `spi` grubu (3.7.0): Keycloak'ın kendi sayfaları, e-postayla parola
  sıfırlama, hesap SPI'si ve geçiş anahtarı töreni boyunca depolanan her `UPDATE_CREDENTIAL` ve
  `REMOVE_CREDENTIAL` broker'a kendi kimliğiyle ve türüyle tam bir kez gelir; eskimiş eşler,
  reddedilen denemeler ve Admin API'siyle konan parola gelmez; gövdede etiket, giriş bilgisi
  kimliği, adres ve IP yoktur. Aynı kuyrukta (3.8.0): kişinin hesap API'siyle kaldırdığı giriş
  hesabı tek bir `REMOVE_FEDERATED_IDENTITY` olarak gelir; Admin API'siyle bağlama ve kaldırma
  hiçbir giriş hesabı olayı üretmez.
- `tests/ytu-first-login.sh` (3.8.0): yeni hesap açan ilk giriş ve bağlı hesapla yeniden giriş
  `FEDERATED_IDENTITY_LINK` üretmez; var olan hesaba bağlanma ve `kc_action=idp_link` birer tane üretir.
- `tests/sign-up-by-email-code.sh`: e-posta koduyla kayıt ([ADR 0063](https://github.com/skylab-kulubu/e-skylab/blob/main/docs/adr/0063-email-code-sign-in-and-self-registration-ytu-optional.md)) tek bir
  `REGISTER` mesajı üretir (`KK.EVENT.CLIENT.e-skylab.SUCCESS.<istemci>.REGISTER`,
  `message-id` = depolanan `REGISTER` olayının kimliği); kayıttan sonraki
  `LOGIN`'ler broker'a gitmez; hiçbir mesajda adres, kullanıcı adı, ad ya da
  istemci IP'si yok.
- `tests/event-retention.sh`: reconciler `off` dinleyiciyi kaldırır, `on`
  geri koyar, `keep` yalnız raporlar; sandbox realm'inde `on` ve geçersiz değer
  reddedilir.
