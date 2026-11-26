# Lab 9: Meetings App (Spry) на Google Cloud

> **Я здаю за маршрутом «без акаунта в Google Cloud»** (розділ *What you submit (in case no GCP account)*):
> Terraform перевірено через `terraform init` + `terraform validate`, застосунок запущено локально так,
> як його запускає Cloud Run, а демо Part 4 виконано в Colab-ноутбуці без білінгу.

```
lab9/
  README.md                       ця сторінка: що здаю, таблиця витрат, відповіді
  terraform-init-validate.txt     вивід terraform init і terraform validate у gcp/
  local-cloudrun-check.txt        образ Cloud Run на PORT=8080 + PostgreSQL: health, читання з БД
  01-frontend-calendar.png        фронтенд завантажився, календар показує зустріч із PostgreSQL
  02-api-meetings-json.png        GET /api/meetings з того самого бекенду
  owid-co2-countries.csv          дані для дашборду Looker Studio (OWID CO₂, лише країни)
gcp/                              Terraform для Google Cloud (окремий workspace meetings-gcp)
gcp/bootstrap/                    Part 0: service account для Terraform, Workload Identity Federation
docs/adr/0008-google-cloud.md     Part 1: сервіс GCP для кожної частини, рішення щодо БД і пошти
docs/gcp.md                       як розгорнути на GCP, що лишилось на AWS, як зупинити БД
```

## Що я здаю (чекліст)

| # | Вимога | Де |
| --- | --- | --- |
| 1 | Коміт із `gcp/` і ADR у `docs/adr/` + вивід `terraform init` і `terraform validate` | PR `lab9-gcp` → `<посилання на коміт/PR>`; [gcp/](../gcp/), [ADR 0008](../docs/adr/0008-google-cloud.md), [terraform-init-validate.txt](terraform-init-validate.txt) |
| 2 | Застосунок, готовий для Cloud Run, локально: образ без Lambda-адаптера, `docker run -e PORT=8080 -p 8080:8080`, поруч локальний PostgreSQL; скріншот, де фронтенд завантажився і API-виклик читає з БД | [01-frontend-calendar.png](01-frontend-calendar.png), [02-api-meetings-json.png](02-api-meetings-json.png), [local-cloudrun-check.txt](local-cloudrun-check.txt) |
| 3 | Таблиця витрат Part 3 для мого проєкту з припущеннями free tier | [нижче](#part-3) |
| 4 | Посилання на мою копію Colab-ноутбука (Anyone with the link can view, з виводами) | `<посилання на копію ноутбука>` ([інструкція](#part-4-colab)) |
| 5 | Публічний дашборд Looker Studio над OWID CO₂ | `<посилання на дашборд>` ([інструкція](#looker-studio)) |
| 6 | Три речення (Markdown чи зображення; час і залізо; коли платити за Document AI) | [нижче](#три-речення) |

---

## Part 0 — проєкт GCP, який можна автоматизувати

Без акаунта проєкт не створено, але все, що для нього потрібно, описано кодом у
[gcp/bootstrap/main.tf](../gcp/bootstrap/main.tf) (застосовується один раз власником проєкту з ноутбука):

- **Project ID:** `spry-havronska-2026` (6–30 символів, літери/цифри/дефіси, починається з літери;
  незмінний і не перевикористовується). Перед усім іншим — **budget alert** $5/міс з порогами 50/90/100 %.
- **Service account для Terraform** `terraform-meetings` з ролями з лаби: Cloud Run Admin, Cloud SQL Admin,
  Artifact Registry Administrator, Secret Manager Admin, Service Usage Admin, Service Account User.
  Чесно: моїй конфігурації потрібні ще три (пояснення в ADR 0008): Service Account Admin (створити
  `meetings-api`), Project IAM Admin (`cloudsql.client` видається лише на рівні проєкту), Firebase Admin.
  Жодних Owner/Editor.
- **Окремий service account для API** `meetings-api` (у [gcp/run.tf](../gcp/run.tf)): лише
  `cloudsql.client` і доступ до **одного** секрету. Default compute service account не використовується.
- **Жодних JSON-ключів.** На ноутбуці: `gcloud auth application-default login`. В HCP Terraform: workload
  identity pool `hcp-terraform` з OIDC-провайдером `app.terraform.io` і умовою, що пускає лише workspace
  `meetings-gcp` організації `ooad-havronskasoph`. Для GitHub Actions: pool `github`, провайдер
  `token.actions.githubusercontent.com`, умова за **числовими** ID (`repository_id == 1410434467`,
  `repository_owner_id == 245693313`, гілка `main`) і роль Workload Identity User на `github-deploy`.

## Part 1 — сервіс GCP для кожної частини

Повна таблиця keep / replace / drop і відповіді — у [ADR 0008](../docs/adr/0008-google-cloud.md). Коротко:

- **База даних:** Cloud SQL for PostgreSQL 16, db-f1-micro, 10 GB SSD. Код і міграції Alembic не
  змінюються. Працює, поки існує (~$9.37/міс); після лаби — `terraform destroy`. Firestore дав би $0, але
  вимагав би переписати весь шар даних (join зустрічей і учасників, міграції). Залишити Aurora на AWS і
  ходити до неї з GCP — ~30 мс на кожен запит до БД, egress і VPN між хмарами (~$110/міс).
- **Пошта:** звіт лишається на AWS, тож SES. Якщо переносити: SES із Cloud Run через федерацію (без
  AWS-ключа) або Mailgun/SendGrid з ключем у Secret Manager, доступним лише service account звіту.
- **Що не переношу:** Cognito (паролі не експортуються, усі мусили б скидати), парсер порядку денного на
  Bedrock (кредит trial не покриває Claude на Vertex), тижневий звіт (п'ять сервісів AWS, читає Aurora).

## Part 2 — ядро на Google Cloud

| Крок | Що зроблено |
| --- | --- |
| 1. `gcp/` | Окрема коренева конфігурація, свій стан у другому HCP workspace `meetings-gcp`, провайдери `google`/`google-beta` 8.x. API вмикаються з Terraform ([gcp/main.tf](../gcp/main.tf)). `terraform init` і `validate` — [вивід](terraform-init-validate.txt). |
| 2. БД | [gcp/database.tf](../gcp/database.tf): Cloud SQL db-f1-micro, 10 GB SSD, us-central1, БД і користувач `meetings`. Пароль генерує `random_password` і кладе в Secret Manager, у репозиторії його немає. **Дані:** міграції на порожній БД (Cloud Run job `meetings-migrate`: `alembic upgrade head && python -m app.seed`), а не `pg_dump` з Aurora: Aurora лишається джерелом правди для середовища AWS. |
| 3. API | `back/Dockerfile` тепер слухає `$PORT` (uvicorn), Mangum винесено в опційний extra `lambda`, який ставить лише `Dockerfile.lambda`. [gcp/run.tf](../gcp/run.tf): Cloud Run як `meetings-api`, приєднане підключення Cloud SQL (Unix-сокет `/cloudsql/...`), `DB_PASSWORD` із Secret Manager, min instances 0, неавтентифікований доступ лише за наявності Cognito pool ID (API сам перевіряє токени; це precondition у Terraform). |
| 4. Фронтенд | [gcp/hosting.tf](../gcp/hosting.tf) + [front/firebase.json](../front/firebase.json): Firebase Hosting, `/api/**` переписується на Cloud Run-сервіс, тобто одне джерело і жодного CORS. `make gcp-frontend`. |
| 5. README | [README.md](../README.md#deploy-to-google-cloud-core-only-site-api-database) і [docs/gcp.md](../docs/gcp.md): як розгортати, що лишилось на AWS, як зупинити БД. |

**Локальна перевірка (маршрут без акаунта):** `make gcp-local` збирає `back/Dockerfile`, запускає PostgreSQL 16,
виконує команду migration job на порожній БД, стартує бекенд **як Cloud Run** (`docker run -e PORT=8080 -p 8080:8080`)
і віддає зібраний SPA на http://localhost:5000. Результат: `/api/health` → `{"status":"ok"}`, `/api/meetings`
повертає зустріч із БД, у контейнері немає `mangum` ([local-cloudrun-check.txt](local-cloudrun-check.txt)).
Бекенд-тести (46) і ruff проходять; Lambda-образ досі збирається з Mangum.

![Фронтенд на :5000, дані з PostgreSQL через бекенд на :8080](01-frontend-calendar.png)

---

<a id="part-3"></a>
## Part 3 — мінімальне розгортання на обох хмарах і його ціна

Ціни: on-demand list prices у USD, AWS us-east-1, GCP us-central1, 730 год/міс, без податків. Ціни Cloud
SQL я звірила з https://cloud.google.com/sql/pricing 24.11.2026 (db-f1-micro $0.0105/год, **IPv4 addresses
while idle $0.01/год**); решта — з таблиці лаби. Ці самі вхідні дані вводяться в Google Cloud Pricing
Calculator і AWS Pricing Calculator (обидва без акаунта).

### Мій проєкт, ніхто не користується (місяць)

| Частина | AWS (як розгорнуто в Labs 4–7) | Google Cloud (gcp/) |
| --- | --- | --- |
| Фронтенд + CDN + HTTPS | CloudFront Free plan + WAF → $0 | Firebase Hosting, безкоштовна квота → $0 |
| API | Lambda arm64 512 MB, idle → $0 | Cloud Run, scaled to zero → $0 |
| Обчислення БД | Aurora Serverless v2, на паузі → $0 | Cloud SQL db-f1-micro працює: 730 × $0.0105 → **$7.67** |
| Сховище БД | ~1 GB × $0.10 → $0.10 | 10 GB SSD × $0.17 → $1.70 |
| Секрети | Secrets Manager, 1 секрет → $0.40 | Secret Manager, 1 версія (6 безкоштовно) → $0 |
| Реєстр образів | ECR ~0.3 GB × $0.10 → $0.03 | Artifact Registry 3 × ~106 MB < 0.5 GB → $0 |
| Логи, міграції | копійки | Cloud Logging у free tier; job виконується секунди → $0 |
| **Разом** | **≈ $0.53** | **≈ $9.37**; зупинений інстанс ≈ $9.00 (див. пастку нижче), видалений → $0 |

Відмінність від еталону лаби ($0.30 на AWS): у моєму стеку пароль Aurora лежить у Secrets Manager ($0.40).

### Чотири профілі трафіку

Припущення (однакові для обох хмар): **ніхто** — 0 запитів; **демо на парах** — 10 сесій × 2 год,
~2 000 запитів/міс; **office hours** — 8 год × 22 дні, ~50 000 запитів/міс; **зайнято цілодобово** —
1 запит/с без перерви = 2.63 млн запитів/міс по ~100 мс. Aurora: коли прокинулась, тримає мінімум 0.5 ACU
по $0.12/ACU-год і засинає через 5 хв після останнього з'єднання (+5 хв «хвоста» на кожну сесію).

| Рядок | Ніхто | Демо (10 × 2 год) | Office hours (176 год) | Цілодобово |
| --- | --- | --- | --- | --- |
| **AWS:** Aurora compute | $0 | 20.8 год × 0.5 ACU × $0.12 = $1.25 | 177.8 год × 0.5 × $0.12 = $10.67 | 730 × 0.5 × $0.12 = **$43.80** |
| AWS: Lambda | $0 | $0 (free tier) | $0 | 1.63 млн понад 1 млн × $0.20/млн = $0.33; 131k GB-s < 400k безкоштовних |
| AWS: сховище, секрет, ECR | $0.53 | $0.53 | $0.53 | $0.53 |
| **AWS разом** | **$0.53** | **$1.78** | **$11.20** | **$44.66** |
| **GCP:** Cloud SQL compute (працює завжди) | **$7.67** | $7.67 | $7.67 | $7.67 |
| GCP: Cloud SQL storage | $1.70 | $1.70 | $1.70 | $1.70 |
| GCP: Cloud Run | $0 | $0 | $0 | 0.63 млн запитів понад 2 млн × $0.40 = $0.25; 263k vCPU-s − 180k безкоштовних = 83k × $0.000024 = $1.99; пам'ять 131k GiB-s < 360k → разом $2.24 |
| GCP: Hosting, AR, секрети, логи | $0 | $0 | $0 | $0 (2.63 млн відповідей × ~2 KB ≈ 5.3 GB < 10.8 GB/міс безкоштовного трафіку Hosting) |
| **GCP разом (Cloud SQL працює)** | **$9.37** | **$9.37** | **$9.37** | **$11.61** |
| GCP: Cloud SQL зупиняють поза використанням, публічна IP (як у gcp/) | 1.70 + 730 × $0.01 = $9.00 | 0.21 + 1.70 + 710 × $0.01 = $9.01 | 1.85 + 1.70 + 554 × $0.01 = $9.09 | $11.61 |
| GCP: те саме, але лише приватна IP (немає плати за idle IPv4) | $1.70 | $1.91 | $3.55 | $11.61 |
| GCP: Firestore замість Cloud SQL (~10 читань документів на запит) | $0 | $0 | $0 (≈23k читань/день < 50k) | 26.3 млн читань − 1.5 млн = 24.8 млн × $0.03/100k = $7.44 + Cloud Run $2.24 = $9.68 |
| **Дешевше** | **AWS** | **AWS** | **GCP** (трохи) | **GCP** (у ~4 рази) |

**Яка хмара дешевша для кожного профілю і який рядок це вирішує?** Ніхто і демо — AWS, office hours
і цілодобово — GCP. Усе вирішує **один рядок: обчислення бази даних**. Aurora платить лише за години,
коли прокинулась, але дорого ($0.06/год при 0.5 ACU); Cloud SQL платить завжди, зате дешево ($0.0105/год).
Точка беззбитковості: $7.67 / $0.06 ≈ **128 год активної Aurora на місяць** лише за compute, або
($9.37 − $0.53) / $0.06 ≈ **147 год** за повними сумами: менше → AWS, більше → GCP (office hours — 178 год).
API, CDN, реєстр і секрети на обох хмарах майже нічого не коштують при нашому трафіку.

**Де на GCP аналог пастки з Lab 4 (Aurora дорожча за інстанс, якщо щось не дає їй заснути)?**
1. **Зупинений Cloud SQL не безкоштовний.** Із публічною IPv4 зупинений інстанс платить $0.01/год за
   «IPv4 address while idle», тобто $7.30/міс + $1.70 за диск = $9.00, майже як працюючий ($9.37).
   «≈ $1.70 зі зупиненим інстансом» з таблиці лаби справджується лише з приватною IP. Реальний $0 — лише
   **видалений** інстанс.
2. **Cloud Run, який не масштабується до нуля:** `min_instance_count ≥ 1` або instance-based billing
   (`cpu_idle = false`) тарифікують кожну секунду існування інстансу, навіть без запитів. У нас стоїть
   `min 0` і `cpu_idle = true`.
3. **Firestore:** рахунок іде за кодом. Сторінка, що читає 500 документів за візит, вичерпає 50 000
   безкоштовних читань за день після 100 візитів.
4. Дрібніше: трафік API через rewrite Firebase Hosting рахується в його 360 MB/день; автоматичні бекапи
   Cloud SQL (у `gcp/` вимкнено) тарифікують сховище.

---

<a id="part-4-colab"></a>
## Part 4 — демо без білінгу (Colab)

Ноутбук: https://colab.research.google.com/drive/1caTV05Qpv9GfUPXKDUCq0nkN4IwW0NmP

1. Відкрити → **File → Save a copy in Drive** → працювати в копії.
2. Runtime: CPU (за замовчуванням) або T4 (**Runtime → Change runtime type**). GPU не обов'язковий. Якщо
   «Cannot connect to GPU backend» — лишитися на CPU.
3. У клітинці з промптом замінити текст промпту на мій (нижче). **Назви ключів звірити з еталонною
   відповіддю в ноутбуці** (клітинка, з якою порівнюється результат) і за потреби перейменувати, бо
   перевірка йде саме за ними. На CPU кожен перезапуск клітинки ~3.5 хв, тож спочатку звірити ключі.
4. **Runtime → Restart session and run all** на свіжому runtime. Має завершитися без помилок і без
   ручних вставок. Записати час секцій 4 і 5 та тип runtime.
5. **Share → General access: Anyone with the link → Viewer**. Перевірити, що виводи збережені
   (**Edit → Notebook settings**: *Omit code cell output when saving* має бути **вимкнено**), **File → Save**.

### Мій промпт: рахунок → JSON

Вставляється в `MY_PROMPT` (секція 5). Поля задає схема ноутбука (`Invoice`: `invoice_number`, `date`,
`due_date`, `seller`, `buyer`, `items[description, qty, unit_price]`, `subtotal`, `vat`, `total`), тож
промпт не повторює форму, а каже, **що** покласти в кожне поле.

```text
You extract data from ONE invoice. The answer format (JSON schema) is fixed; fill it like this:

- invoice_number: the value after "Invoice No.", exactly as printed.
- date: the invoice date (the line "Date"), written as YYYY-MM-DD.
- due_date: the line "Due date", written as YYYY-MM-DD.
- seller: the party after "From:". ONE plain string: the whole line exactly as printed, the
  company name and its address separated by commas, e.g. "Acme Ltd, 1 Main St, Kyiv".
  Never an object, never JSON inside the string.
- buyer: the party after "Bill to:", written the same way as seller.
- items: one object per row of the items table, top to bottom:
  description exactly as printed, qty as a whole number, unit_price from the "Unit price"
  column (not the "Amount" column). The Subtotal, VAT and Total lines are NOT items.
- subtotal: the Subtotal amount.
- vat: the VAT amount in money, not the percentage.
- total: the final TOTAL amount, including VAT.

Rules:
1. Copy text exactly as printed: do not translate, shorten, reorder or correct spelling.
2. Numbers are plain numbers with a dot for decimals: no currency signs, no thousands
   separators. "$1,250.00" becomes 1250.00.
3. Never invent or calculate a value that is not printed. If a field is missing from the
   invoice, use "" for text and 0 for a number.
```

Перша версія (з `seller`/`buyer` як об'єкти `{name, address}` і власними назвами ключів) дала 7/9 і для A,
і для B: схема змусила модель покласти об'єкт у рядок, і `seller`, `buyer` не збіглися з еталоном. Звідси
правило «ONE plain string» і опис кожного поля замість власного шаблону. Модель на обох входах читає
«Kozelny**s**ka» замість «Kozelny**t**ska»: це помилка розпізнавання, промптом її не виправити, не
підказуючи відповідь.

### Три речення

Заповнити після **Run all** своїми результатами (приклад формулювання; цифри — з виводу):

> На цьому рахунку краще спрацював вхід **[Markdown / зображення]**: **[з Markdown модель отримала вже
> розпізнаний текст і таблицю, тож помилялась лише у форматі чисел / із зображення вона сама бачила
> розташування колонок і не плутала суми, які OCR склеїв]**, і збіглося **[N з M]** полів з еталоном
> проти **[K з M]**. Секції 4 і 5 зайняли **[X хв]** і **[Y хв]** на **[безкоштовному CPU runtime / T4 GPU]** у Colab.
> За Document AI я б платила, коли документів тисячі на місяць і потрібні стабільна точність, координати
> полів і SLA (OCR $1.50 за 1 000 сторінок, Form Parser $30), а відкрита модель на 2B параметрів — для
> кількох документів, де можна перевірити результат очима.

### Looker Studio

Дані: [owid-co2-countries.csv](owid-co2-countries.csv) — це `owid-co2-data.csv`
(https://raw.githubusercontent.com/owid/co2-data/master/owid-co2-data.csv) без агрегатів (World, континенти,
групи доходу: порожній `iso_code` або `OWID_*`), з 1950 року, 5 колонок: `country`, `iso_code`, `year`,
`co2` (млн т), `co2_per_capita` (т на особу). 16 948 рядків, 220 країн до 2025 року включно. Вимоги до
дашборду — із секції 2 ноутбука:

1. https://lookerstudio.google.com → **Порожній звіт** → **Додати дані → Завантаження файлу** → цей CSV;
   `iso_code` → тип **Географічні → Країна**.
2. **Лінійна діаграма:** вимір `year`, розбивка `country`, показник `co2`, фільтр `country` = Ukraine, Poland, Germany.
3. **Геодіаграма:** `iso_code` / `co2_per_capita`, фільтр `year = 2025`.
4. **Стовпчаста діаграма:** `country` / `co2`, за спаданням, 10 стовпців, фільтр `year = 2025` (агрегатів у файлі вже немає).
5. **Елемент керування:** спадний список на `country`.
6. Назва звіту: «CO₂ emissions — Sofia Havronska».
7. **Поділитися → Керувати доступом → Будь-хто, хто має посилання, може переглядати**.

**Що я помітила в даних:** викиди CO₂ України впали з 707 млн т у 1990 році до 139 млн т у 2025-му
(−80 %), причому лише за 2022 рік — на третину (211 → 143 млн т) через повномасштабне вторгнення; тепер
Польща викидає вдвічі більше за Україну (284 млн т), а в топ-10 2025 року з Європи лишилася тільки Німеччина.

### Що ще з Part 4 (думки)

**Коли спеціалізований Document AI кращий за загальну LLM, а коли ні?** Document AI кращий для великого
потоку однотипних документів (рахунки, форми): детермінований результат із координатами і впевненістю для
кожного поля, таблиці, рукопис, передбачувана ціна за сторінку і SLA, без промпт-інжинірингу і без ризику
prompt injection з тексту документа. LLM краща, коли формат вільний і потрібне розуміння, а не
розпізнавання: як порядок денний у Lab 6 (листи, нотатки, «до п'ятниці» → дата), коли схему треба
змінювати щотижня, або документів мало. Часто найкраще разом: OCR дає текст, LLM його структурує.

**Зв'язок з Lab 8 (Athena + Glue на платежах):** JSONL у S3 → **Cloud Storage**; Glue crawler і каталог +
Athena → **BigQuery** (зовнішня таблиця над GCS або завантаження з автодетектом схеми); CTAS у Parquet
→ не потрібен або **Dataflow**-шаблон *Text Files on Cloud Storage to BigQuery*; Kinesis + Lambda → Pub/Sub
+ Dataflow streaming; QuickSight → **Looker Studio**. Більше не треба керувати: crawler'ами й розділами
(`MSCK REPAIR`/partition projection), конвертацією в Parquet заради ціни (BigQuery сам зберігає колонками),
бакетом результатів Athena і workgroups. Оплата та сама за ідеєю: за прочитані байти ($6.25/TiB, перший TiB
на місяць безкоштовний).

---

## Part 5 — сертифікації

Мені найближча **Associate Cloud Engineer** (Google, $125, 2 год): це саме Parts 0–2 цієї лаби (проєкти,
IAM, Cloud Run, Cloud SQL, Terraform). Для бонусу курсу (+10) реалістичний варіант — **OCI Multicloud
Architect Associate** (безкоштовний ваучер через Bridge): інші сертифікації зараховуються лише з письмовим
погодженням викладача до іспиту. Безкоштовна підготовка: Google Skills, AWS Educate. Сертифікат — це
словник і фільтр у резюме, а не заміна досвіду, і він спливає за 2–3 роки.

## Обговорення на парі (мої відповіді)

- **Lock-in.** Без змін переїхали код застосунку, схема і міграції PostgreSQL, SPA. Переписано точку входу
  (uvicorn замість Mangum), міграції (job замість Lambda-дії) і всю інфраструктуру. Lock-in не в compute
  (контейнер) і не в даних (PostgreSQL), а в керованих сервісах навколо: Cognito, SES, Bedrock, конвеєр звіту.
- **Multicloud.** Наш поділ (вхід і парсер на AWS, ядро на GCP) — це стан міграції, а не цільова
  архітектура: кожен запит до Cognito/парсера перетинає хмари, дві системи IAM, два рахунки, дві системи логів,
  egress в обидва боки. Виправданий лише тоді, коли на іншій хмарі є щось незамінне.
- **Scale to zero.** Відмовлятися від SQL заради ~$9/міс варто, коли доступ до даних простий (ключ →
  документ) і трафік малий або нерівномірний. Погано — коли є зв'язки й звіти (зустрічі ↔ учасники,
  тижневий звіт), бо переписування коштує більше, ніж кілька років Cloud SQL. Для нашого застосунку — Cloud SQL,
  а для студентського середовища, яке простоює, — видаляти його.

## Прибирання

У хмарі нічого не створено. Створено HCP Terraform workspace `meetings-gcp` (порожній стан, $0).
Локально: `make gcp-local-down` прибирає контейнери. Якщо колись розгортати по-справжньому:
`terraform -chdir=gcp destroy`, наступного дня перевірити Billing → Reports.
