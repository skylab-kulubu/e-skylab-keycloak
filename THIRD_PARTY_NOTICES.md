# Üçüncü taraf bildirimleri

Depo kökündeki `LICENSE` (MIT) SKY LAB'in yazdığı kod içindir. Aşağıdakiler başka bir kaynaktan türetilmiştir ya da başka yazarlarındır ve kendi lisanslarıyla gelir; MIT lisansı bunlara uygulanmaz.

## `rabbitmq-provider/` (Apache License 2.0)

`rabbitmq-provider/` modülünün tamamı [aznamier/keycloak-event-listener-rabbitmq](https://github.com/aznamier/keycloak-event-listener-rabbitmq) projesinin `2f9fdbaa7bed27aecdd4d305c57f33e2d357a61c` commit'inden türetilmiştir. SKY LAB değişiklikleri dahil modül Apache License 2.0 altındadır: lisans metni `rabbitmq-provider/LICENSE`, kaynak ve değişiklikler `rabbitmq-provider/NOTICE.md` dosyasındadır.

## Parola kara listesi (MIT)

`password-blacklists/skylab-yaygin-parolalar.txt`, `password-blacklists/build.mjs` ile şu listelerden üretilir (ayrıntı: `password-blacklists/README.md`):

- [SecLists](https://github.com/danielmiessler/SecLists) `Passwords/Common-Credentials/100k-most-used-passwords-NCSC.txt` ve `Passwords/Common-Credentials/Language-Specific/Turkish_Pwdb_common-password-list-top-150.txt`, commit `fcde9140df969b1e4d7bb056122646dace4ed4cc`:

```text
MIT License

Copyright (c) 2018 Daniel Miessler

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

- Türkçe liste [Pwdb-Public](https://github.com/ignis-sec/Pwdb-Public) kaynaklıdır:

```text
MIT License

Copyright (c) 2020 Ata Hakçıl

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Ekip ve okul logoları

`theme/src/assets/teams/` altındaki logolar ve `theme/src/login/YtuMark.tsx` içindeki YTÜ işareti sahiplerinin markasıdır (kulüp ekipleri, Google Developer Groups, Yıldız Teknik Üniversitesi); MIT lisansı bunları kapsamaz.
