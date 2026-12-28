# Beklenen uzlaştırma satırları

`config/` altında realm'i değiştiren her PR, uzlaştırıcının o değişiklik için yazacağı satırları burada bir
dosyayla taşır. İnceleyen, kodun yanında realm'de ne olacağını okur; CI satırları test realm'inde üretip
dosyayla karşılaştırır (`.github/workflows/realm-lines.yml`, `tests/expected-reconcile-lines.sh`).

**Dosyanın adı konudur, PR numarası değil:** `config/beklenen/core-haber-rolu.txt`. Numara PR açılmadan
bilinmez, denetimin de ona ihtiyacı yok: PR'ın eklediği ya da değiştirdiği `.txt` dosyalarına bakar. Her PR
kendi dosyasını ekler, başkasınınkini değiştirmez.

```
# Serbest açıklama.
== tam
[reconcile] would kcadm create clients/<id>/roles (-s name=ornek:oku -s description=Örnek)
[reconcile] client roles of core (18 resource roles): created (ornek:oku)
== core-roles
...
```

Bölümler yayının koştuğu adımlardır: `tam` (bütün uzlaştırma), `core-roles`, `service-roles`, `role-groups`,
`leader-app-roles`. Kimlikler `<id>`, kuru koşuda henüz oluşmamış nesneler `<yeni>`, zamanlar `<zaman>` diye
yazılır. Satırların sırası önemsizdir.

## Dosyayı yazmak

Satırları elle yazma: PR'ı dosyasız aç, `Realm lines` koşusu düşer ve içeriği koşu özetine yazar. Oku,
beklediğin buysa dosyaya koy. Beklemediğin satır kodda bir hatadır.

## Kural ne zaman bağlar

| PR | Sonuç |
| --- | --- |
| `config/`'e dokunmaz (Dependabot dahil) | Denetim koşmaz |
| `config/`'e dokunur, realm değişmez | Dosya gerekmez, geçer; dosya varsa düşer |
| Realm değişir, dosya üretilenle aynı | Geçer |
| Realm değişir, dosya yok ya da farklı | Düşer |
| Realm değişir, dosya yok, dal bu kuraldan önce açılmış (dalda bu belge yok) | Uyarıyla geçer |

`Realm lines` zorunlu kontrol değildir; `gate` onu beklemez. Kırmızıysa PR birleştirilmez.

## Yayında

Birden çok PR birlikte yayınlanınca dosyaların toplamı her zaman aynı metni vermez: iki PR'ın rolleri tek
`created (a, b)` satırında birleşir. Yayının tam listesi aynı betikle üretilir:
`gh workflow run realm-lines.yml` (`main`'in `production`'a göre satırları). Yayınlanmış dosyalar silinebilir;
denetim yalnız eklenen ve değişene bakar.

Test realm'i production'ın kopyası değildir: `tests/fixture-realm.json` ve betiğin eklediği istemci, rol ve
gruplardır. Production'da elle değiştirilmiş bir ayarı ve sandbox realm'ine özgü farkı görmez; onları yayının
kendi kuru koşusu görür. Yeni bir istemciye dayanan adım eklersen istemciyi betikteki realm'e de ekle, yoksa
adım atlanır ve satırı çıkmaz.
