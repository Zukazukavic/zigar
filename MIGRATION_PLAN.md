# План переноса на Zig

## Сверка состояния перед 2.2

Записи ниже содержат историю промежуточных рабочих наборов и не всегда
описывают текущий runtime. На базе `c0d590d5` PR #15, #16 и #17 вмержены;
Windows CI PR #17 прошёл на `3cfa442` (run 48577077647), PR #16 — на
`5247e43` (run 48379634117), оба без проверки на физическом GPU.
Подшаг 2.1a не является полноценным residency manager:
Evict/MakeResident, resource recording leases, DMA promotion и оставшаяся
дублирующая Rust-логика относятся к отдельному 2.1b. Защита slotfree от
переполнения не закрывает lifetime записанных или повторно используемых
command lists и поколений shader-visible descriptor heap.

Приоритет 2.2 ещё не выполнен. В `src/bcpack_avx2.zig` `symbol` и обход
активных lanes скалярные, хотя scheduler использует векторные операции;
`decode` сначала создаёт полный буфер records, а затем собирает BC-блоки.
AVX2 включается после runtime-проверки, scalar fallback остаётся. Zig XMA
содержит IMDCT FFT core, тогда как битовый поток и остальной декодер остаются
в Rust. `VirtualAlloc2` уже вызывается из Rust в `xmem.rs`; это само по себе
не доказывает наличие fallback для отсутствующего API или zero-copy.

Проверочная поставка BCPack: benchmark измеряет синтетические lanes и
полный декодер, для последнего печатает median, p95 и диапазон 40 измерений,
а также throughput по входным и выходным байтам. Игрового корпуса в дереве
нет; эти измерения не являются FPS. Тесты охватывают повреждённые данные,
историю, выравнивание и параллельные декодеры. Для усечённого rANS выход
не меняется, но ошибки mode/control в существующем BC6/BC7 могут оставить
частично записанный выход; общей транзакционной гарантии нет.

Эксперимент восьмипоточного rANS и fusion, проверявшийся в PR #17, удалён
из runtime после повторных замеров: устойчивого ускорения полного декодера
не установлено, а двухпроходный write-through значительно замедлял его.
Старый AVX2, scalar fallback и Rust-референс сохранены. 2.2a (новый SIMD и
fusion) остаётся в backlog, проверочную поставку нельзя считать его
завершением. Измерения и ограничения приведены в описании PR.

Поставка 2.2b (отдельный PR) меняет путь кадра XMA2 в HLE-голосе: `Voice`
держит буферы bits и PCM, `xma::read_frame_into` и
`xma::read_frame_across_into` пишут кадр в буфер вызывающего, и `Decoder::decode`
наполняет сохранённый PCM. По счётчику аллокатора в тесте это 0 аллокаций и
0 байт на кадр против 2 аллокаций и ~2117 байт на кадр при owned-буферах
(Linux x86-64, один поток, синтетический кадр; тот же счётчик включён шагом
`XMA2 frame buffer benchmark` в Windows CI). Побитовое совпадение кадров,
сэмплов, `next` и отказов проверено тестами на синтетических потоках, шуме,
повреждённых заголовках и чтении через границу двух буферов. Разница по времени
в том же микробенчмарке (медиана 12,7–13,2 против 12,8–13,5 мкс на кадр) в пределах шума;
разброс прогонов перекрывает минимумы, поэтому ускорением это не называется;
FPS не измерен.

Rust-декодер остаётся единственным: внешнего аудиопаритета нет — игровых
XMA2-потоков и эталонного PCM в дереве и в FFmpeg FATE нет, а `LARP_XMA_DUMP`
только собирает контексты из игры. Поэтому 2.2b не заявляет перенос XMA2 и не
удаляет Rust; она убирает аллокации в уже рабочем пути и закрепляет его
тестами. PR #18 вмержен (`ebdace3`), Windows CI 48593779819 зелёный на
`51d35aa`; на MSVC счётчик даёт те же числа: 0,00 аллокаций на кадр против
2,00 и 2117 байт.

Вопрос производительности самого декода XMA закрыт и повторного открытия не
требует: кадр — 512 сэмплов при 48 кГц, это 10,67 мс звука, а полный путь кадра
(чтение плюс декод) — 12,7-13,5 мкс/кадр на Linux и 18,0-18,1 мкс/кадр на
Windows CI, то есть 0,12-0,17% одного ядра. Приоритетом оптимизация декода
не является; сделана только аллокационная гигиена.

Текущий шаг — 2.2a-π: производительность BCPack на shipped-таблицах, а не на
uniform-синтетике (прошлый SIMD/fusion эксперимент мерил uniform-корпус и
потому не нашёл ничего). Сначала измерение: `bcpack_stage_split` и
`bcpack_bucket_window_probe`. Расширение окна `bucket_of` по этому замеру
отклонено: см. «Измерения». 2.2c системный ABI и совместимый fallback
VirtualAlloc2 (`crates/larp-hle/src/modules/xmem.rs`) — отдельный PR. Подмена
placeholder или адресных ограничений обычным VirtualAlloc требует отдельного
доказательства; 2.1b в эти изменения не входит.

Статус: `[ ]` не начат; `[~]` частичный перенос или Rust-адаптер в runtime;
`[x]` отдельный подмодуль завершён и проверен указанными тестами. Статус `[x]`
не означает, что весь исходный Rust-файл перенесён. Карта охватывает все Rust
исходники в `apps`, `crates`, `xtask`; существующие Zig-модули перечислены отдельно.

## Целевые границы языков

- Цель — Zig 75–85%, Rust 5–10% и специализированные модули на Odin, Slang,
  Nim и Elixir. Rust остаётся для CLI, системной интеграции и FFI. Старую
  реализацию удалять только после переноса поведения и проверок.
- C/C++ и нативные заголовки остаются внешними зависимостями; C# launcher и
  текущие шейдеры сохраняются до проверенной замены. Шейдеры замены в
  `shaders/replace/` запланированы на Slang при доступности исходников.
  Vulkan-связанные части не переносить по прежнему указанию пользователя.
- Горячие пути проектировать без аллокаций и с измерениями. Lock-free,
  асинхронный PSO и замещающий pipeline требуют корректности для каждого
  случая: нельзя обещать zero-stutter или применять неподходящий pipeline.

## Полиглотная архитектура: целевое распределение (проект, не текущая реализация)

Инвентаризация дерева: `crates/` — 10 Rust-крейтов; `apps/larp/` — CLI и
хук-интеграция; `launcher/` — Windows Forms на C#; `xtask/` — обслуживание
репозитория и perf-анализ; `scripts/` — три PowerShell-скрипта. В
`shaders/replace/` в репозитории сейчас только README, исходники замен
передаются отдельно через `LARP_SHADERS_DIR`. В `crates/larp-gpu/src/` есть
два HLSL-файла; их не удалять без проверенного и разрешённого аналога.
Этот обзор — карта исходников и зависимостей, не доказанный полный аудит
каждой строки, производительности, безопасности и утечек.

Целевые доли Zig 75–85%, Rust 5–10% — ориентир, не метрика корректности;
C/C++ остаются нативными библиотеками, заголовки и внешние зависимости не
переписываются. Статистика GitHub определяется байтами, а не FPS.

| Область / конкретные модули | Целевой язык | Основание и критерий перехода |
|---|---|---|
| `crates/larp-core/src/pad.rs` и `src/pad.zig` | Zig + Rust ABI | Расчёт клавиш уже в Zig; Rust держит публичные типы и callback. Профилировать таблицы; тесты всех 256 значений. |
| `larp-core/config.rs`, `policy.rs`, `logging.rs` | Rust | Явно оставленный системный конфиг/реестр и интеграция с существующим tracing; не являются GPU hot path. |
| `larp-formats/texture.rs`, `bcpack*.rs`, `xma.rs` | Zig, тонкий Rust ABI | Изолированные buffer-to-buffer операции, фиксированная память и SIMD дают управляемый профиль; сверять байты, размеры, ошибки и измерять скорость. AVX2-планировщик перенесён в отдельный AVX2 object; scalar и остальной декодер пока остаются частично в Rust. |
| `larp-formats/gfx.rs`, `larp-game/sgd5.rs`, `larp-pe/{image,implib}.rs` | Nim + C ABI | Выбран Nim: возможна генерация C и обычная Windows-сборка без Haskell RTS; проверить ABI, аллокатор, обработку повреждённых данных и скорость. Алгебраические типы сами по себе не доказывают надёжность. |
| `larp-shader/{dxbc,dxil,native,ir,structure,resource,io}.rs`, `gfx10/` | Nim для синтаксиса/AST, Zig для горячего декодирования | Разделить валидирующий фронтенд от критичных по скорости проходов; передавать срезы с явно оговорённым временем жизни. Проверить лишние копии, throughput и идентичность IR. |
| `larp-shader/emit/`, `larp-shader/bvh.rs`, `spill.rs` | Zig; Odin только для выделенной математики | Генерация и трансформации могут использовать Zig; перенос только чистой математики в Odin — после измерения стоимости ABI. Сверять побайтный DXIL, интерфейсы и кэш-ключи. |
| `larp-gpu/{host,device,resource,queue,queues,fence,barriers,object,allocators,heaps,staging,slotfree}.rs` | Zig | DX12 вызовы и владение объектами/фенсами требуют явного ABI и lifetime; нельзя сбрасывать память до завершения GPU. Реальные проверки на Windows/GPU обязательны. Vulkan-связанный код остаётся неприкосновенным. |
| `larp-gpu/pipeline/`, `pipeline.rs`, `shader_cache.rs`, `drivercache.rs` | Zig | Очередь уже асинхронная и приоритизированная. Lock-free и pinning проверяются на гонки, starvation, отказ, Windows-топологию и задержки; совместимый fallback PSO возможен только при доказанных root signature/форматах/сайд-эффектах. |
| `larp-gpu/{bvh,primitive,hud_layout,planes,gbuffer,postfx}.rs` и изолированные math-хелперы | Odin после выделения чистых вычислений; Zig для GPU API | Математика остаётся без владения COM; потребуются тесты численной точности и benchmark, перенос сам по себе не ускоряет кадр. |
| Остальные `larp-gpu/src/*.rs`, `larp-hle/src/`, `larp-loader/src/`, системные перехватчики `larp-game/` | Zig, Rust ABI пока нужен | Системные контракты, синхронизация и ошибки сохраняются; без измерений нельзя обещать ускорение или нулевые статтеры. |
| `apps/larp/src/main.rs`, CLI, конфиг и реестр | Rust | Clap, запуск и тонкий интеграционный каркас; тяжёлые обработчики и вычисления — Zig/Nim/Odin. |
| `launcher/Launcher.cs`, `Ui.cs`, `tests/` | Elixir/OTP для отдельного супервизора; UI пока C# | BEAM полезен для изоляции процессов, но замена UI и упаковки — отдельный проект; Windows runtime, логирование, тесты и UX должны остаться рабочими. Взаимодействие процессов требует IPC, а не zero-copy C ABI. |
| `shaders/replace/` и `apps/larp/build.rs` | Slang для доступных собственных замен, DXIL на выходе; Rust/Powershell build glue временно | Файлов шейдеров в этом дереве нет. До перехода нужны права на исходники, compiler pin, эквивалентность DXIL/root signature/heap layouts и сравнение на реальном GPU. |
| `xtask/src/cpu*`, `perf/*`, `policy.rs`, `main.rs` | Odin; Rust оболочка временно | Утилиты не влияют напрямую на FPS; сохранить CLI, форматы отчётов, Win32 dbghelp и проверки политики. |
| `scripts/*.ps1`, C/C++/C# SDK и заголовки, `.github/workflows/` | PowerShell / нативный C ABI / YAML | Не переписывать внешние SDK; сборку расширять только после фиксации и проверки toolchain для каждого нового языка. |
| `larp-tracy/src/lib.rs`, `larp-pipeline/{cache,lib}.rs` | Zig с Rust ABI на переходный период | Сохранить совместимость с профайлером, ключами кэша, отказами I/O и форматами хранения. |

Nim, Odin, Slang и Elixir в текущем CI не установлены. Их ввод — отдельные
проверяемые задачи: стабильные версии, Windows x64, лицензии, размещение
runtime, ABI/владение, повторяемая упаковка и тесты до переключения релиза.
Elixir не является нативным C ABI компонентом в том же смысле, что Zig/Odin;
запуск через процессы потребует протокола и сериализации. Zero-copy допустим
только там, где действительно разделяются память и срок жизни буферов.

## Текущий крупный блок: AVX2 и очереди PSO

- [~] Зафиксированы тесты семантики очереди PSO: повышение приоритета,
  удаление устаревших записей и захват другим потоком; это не перенос PSO.
- [~] Windows workflow проверяет эти тесты и микробенчмарк BCPack, разбивку
  BCPack по стадиям и зонд окна `bucket_of`, счётчик аллокаций XMA2-кадра и
  тесты `modules::audio`; при каждом push сохраняет собранный исполняемый файл
  и найденные DLL/PDB, а также собирает отдельный ZIP с runtime из
  оригинального релиза.
- [x] AVX2-планировщик BCPack и построение его model tables перенесены в
  `src/bcpack_avx2.zig`; старый Rust AVX2 удалён, остался C ABI и runtime
  CPU/OS detection. Сборка отдельного object с `baseline+avx2` не поднимает
  минимальный CPU для остального приложения. Режимы без AVX2 и scalar Rust
  пока не перенесены полностью. Сравнение до удаления: 61 тест форматов,
  включая повреждённые потоки, и Windows benchmark; на штатных таблицах
  отношения Zig/Rust составили 0,95–1,00. На однородных моделях первые
  четыре опубликованных результата 0,84–0,89. Измерения шумные и не
  доказывают отсутствие регрессии на каждом CPU или нагрузке.
- [~] Незавершённый прототип `src/pso_scheduler.zig`: для requested FIFO
  используется sequence-tagged MPMC ring, для bump — отдельный LIFO стек
  фиксированных слотов с hazard pointers и отложенным retirement. Worker pool
  паркуется через futex; прямой вызов драйвера на submit не выполняется.
  Прототип пока не используется `make.rs`: bounded bump/fifo могут вернуть
  Defer, spillover с владением `Arc<Pending>`, retry, результат PSO и
  извещение ожидающих отсутствуют. Зелёные тесты прототипа не означают, что
  semantics старой очереди сохранены на уровне приложения или COM lifetime.
- [ ] Полный перенос PSO/очередей и DX12 требует проверяемых стратегий для
  requested/queued/claimed, насыщения bounded-очереди, сохранения приоритета,
  жизни COM/ресурсов и зависимых compute/bake. Универсального совместимого
  default PSO нет; пропуск compute/bake может потерять необходимые данные.
- [~] `src/xma.zig` держит IMDCT core; 2.2b убирает аллокации на кадр в
  Rust-пути (`read_frame_into` и сохранённые буферы `Voice`) и добавляет её
  тесты, но битовый поток и декодер остаются Rust: внешнего аудиопаритета нет.
- [ ] Остальные XMA2, память, перехватчики и языки этапа 2 не перенесены.

## Приоритеты и ограничения

1. Измерить и оптимизировать независимые расчёты размещения и времени жизни
   памяти; сохранить интерфейс и проверку на переполнение. Не заменять защиту
   GPU fence/COM или порядок освобождения предположениями.
2. Изучить очереди PSO `crates/larp-gpu/src/pipeline/make.rs`: там уже есть
   фоновая компиляция, приоритет и ожидания. Перепроектирование требует проверки
   семантики приоритета, отмены, повторного создания, времени жизни ресурсов,
   насыщения очереди и гонок. Lock-free не гарантирует отсутствие статтеров.
3. Трансляция шейдеров и кэши — только после проверок идентичности вывода и
   производительности на реальных нагрузках. Фиктивный PSO не всегда совместим
   с root signature, форматами и состоянием; использовать его без доказательства
   корректности нельзя.
4. Vulkan-связанные участки пока не переносить. Для остальных Rust-модулей
   выбирать порядок по пользе и возможности проверить совместимость, не
   увеличивая долю языка искусственным кодом.

Полных измерений FPS, статтеров, GPU и утечек нет; локальный микробенчмарк не
доказывает ускорение игры. `zig build test -Doptimize=ReleaseFast -Dcpu=native`
используется для локальных измерений. Публикуемые бинарники не должны
автоматически использовать `native`: они должны запускаться на других CPU.

## Завершённые изолированные подмодули

- [x] `src/texture_residency.zig` — расчёт resident-объёма mip-цепочки без
  динамической аллокации; сравнение с Rust для разных описаний, Zig Debug и
  ReleaseFast. Контейнер Layout и остальной `texture.rs` остаются на Rust.

- [x] `src/pe_version.zig` — безаллоцирующий разбор версии Agility и PE32+
  экспорта; проверен на синтетическом PE, обрезанных и изменённых заголовках.
  `agility.rs` сохраняет системный код и Rust fallback вне zig-texture.

## Карта исходных модулей Rust

Для каждого файла после пути указан предполагаемый целевой язык/слой;
это план, не утверждение, что код уже перенесён. Тесты и build.rs остаются
на Rust как инфраструктура до готовности эквивалентной сборки.

- [ ] `apps/larp/build.rs` → Rust инфраструктура/ABI на переходе
- [~] `apps/larp/src/agility.rs` → Rust системный каркас + Zig для чистых операций
- [ ] `apps/larp/src/census.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/copyback.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/heap_events.rs` → Zig + Rust ABI
- [~] `apps/larp/src/hooks.rs` → Zig + Rust ABI
- [~] `apps/larp/src/host_name.rs` → Rust системный каркас + Zig для чистых операций
- [ ] `apps/larp/src/inspect.rs` → Zig + Rust ABI
- [~] `apps/larp/src/main.rs` → Rust системный каркас + Zig для чистых операций
- [ ] `apps/larp/src/mips.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/mods.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/pieces.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/precompile.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/run.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/shader.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/subrender.rs` → Zig + Rust ABI
- [ ] `apps/larp/src/translate.rs` → Zig + Rust ABI
- [ ] `crates/larp-core/build.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-core/src/config.rs` → Rust конфиг/политика/интеграция
- [ ] `crates/larp-core/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-core/src/logging.rs` → Rust конфиг/политика/интеграция
- [~] `crates/larp-core/src/pad.rs` → Zig + Rust ABI
- [ ] `crates/larp-core/src/policy.rs` → Rust конфиг/политика/интеграция
- [ ] `crates/larp-formats/build.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-formats/src/bcpack/avx2.rs` → Zig кодек + Rust ABI
- [~] `crates/larp-formats/src/bcpack.rs` → Zig кодек + Rust ABI
- [ ] `crates/larp-formats/src/gfx.rs` → Nim парсер + Rust ABI
- [ ] `crates/larp-formats/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [~] `crates/larp-formats/src/texture.rs` → Zig кодек + Rust ABI
- [ ] `crates/larp-formats/src/xma/tables.rs` → Zig кодек + Rust ABI
- [~] `crates/larp-formats/src/xma.rs` → Zig кодек + Rust ABI
- [ ] `crates/larp-formats/tests/texture_copy_parity.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-game/src/hooks.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-game/src/mips.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/prompts/font.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/prompts/hook.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/prompts/playstation.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/prompts.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/settings.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/sgd5.rs` → Nim парсер + Rust ABI
- [ ] `crates/larp-game/src/subrender.rs` → Zig + Rust ABI
- [ ] `crates/larp-game/src/subrender_table.rs` → Zig + Rust ABI
- [ ] `crates/larp-gpu/build.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-gpu/src/aftermath.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/allocators.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/askwhy.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/barriers.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/bufobj/rings.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/bufobj/seen.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/bufobj.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/bvh.rs` → Odin чистая математика + Zig DX12
- [ ] `crates/larp-gpu/src/byteviews.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/capture.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cardmem.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cardzones.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/console.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/constcheck.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/copyback/buffers.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/copyback/readbacks/tests.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/copyback/readbacks.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/copyback.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/copystat.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cpus.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cpusample/modules.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cpusample/tally.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cpusample/tests.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cpusample/unwind.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cpusample.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/cullfirst.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/descriptor/host.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/descriptor/stage.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/descriptor.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/device.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/dlss.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/dlssfg.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/draw.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/drivercache.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/dxgi.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/fence.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/ffx.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/fillclose.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/finals.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/formatviews.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/frame.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/framewaits.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/fsr.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/fsrfg.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/gbuffer.rs` → Odin чистая математика + Zig DX12
- [ ] `crates/larp-gpu/src/halves.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/hdr.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/heapcount.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/heapfeed.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/heaps.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/host/meter.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/host/scatter.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/host/wait_test_support.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/host.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/hostcaps.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/hostmem.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/hud_layout.rs` → Odin чистая математика + Zig DX12
- [ ] `crates/larp-gpu/src/hudless.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/indirect.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-gpu/src/list/wait_tests.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/list.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/loopreport.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/made.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/memline.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/memory.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/mips.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/mvfg.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/nullviews.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/nvapi.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/nvprofile.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/object.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/output_mode.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/overlay/font.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/overlay/perf.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/overlay.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pager.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/passes.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/passrec.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/perf_flags.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pickwatch.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pieces.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/blobs/hardware_test.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/blobs/tests.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/blobs.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/created/retry_tests.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/created/tests.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/created.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/host.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/make.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline/precompile.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pipeline.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/pix.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/planes.rs` → Odin чистая математика + Zig DX12
- [ ] `crates/larp-gpu/src/poolheap.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/posfetch.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/postfx.rs` → Odin чистая математика + Zig DX12
- [ ] `crates/larp-gpu/src/primitive.rs` → Odin чистая математика + Zig DX12
- [ ] `crates/larp-gpu/src/query.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/queue.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/queues.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/reflex.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/regions.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/resource.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/root.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/rootsize.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/rrdecode.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/rt.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/safecopy.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/sampler.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/shader_cache.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/shader_replace.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/shadow.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/sharpen.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/shows.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/signature.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/skinstat.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/slotfree.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/sparse.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/staging.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/stall.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/streamed.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/streamline.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/submitzones.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/tablefill.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/tableslots.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/tdr.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/texevents.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/texheap.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/texlevels.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/texture.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/titleviews.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/vendor.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/vmcalls.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/watch.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/wcdemand.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/wcheap.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-gpu/src/writers.rs` → Zig DX12/ресурсы; Vulkan не трогать
- [ ] `crates/larp-hle/src/firstperson.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/host.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-hle/src/modules/apu.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/audio.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/bink.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/d3d12x.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/display.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/dsp.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/dstorage/destinations.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/dstorage/same.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/dstorage/stats.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/dstorage/store.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/dstorage.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/files.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/binds.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/menumouse.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/mnk.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/mouse.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/playstation.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/script.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/sdl.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput/stats.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/gameinput.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/kernel.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/lifecycle.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/media.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/mod.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/net.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/placement.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/speech.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/storage.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/waits.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xasync.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xg.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xgame.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xgameruntime.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xgamesave.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xgameui.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xmem.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xnetworking.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xpackage.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xstore.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xsystem.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/modules/xuser.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/mouselook.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/rainrange.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/registry.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/runtime.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/settings/file.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/settings/menu.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/settings.rs` → Zig + Rust ABI
- [ ] `crates/larp-hle/src/vehicle.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/after.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/callhook.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/console_insn.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/crash.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/detour.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/hooks.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-loader/src/prepare.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/relocate.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/replay.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/resolve.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/stacks.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/threads.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/thunks.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/tls.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/tls_watch.rs` → Zig + Rust ABI
- [ ] `crates/larp-loader/src/windows.rs` → Zig + Rust ABI
- [ ] `crates/larp-pe/src/image.rs` → Nim PE-парсер + Rust ABI
- [ ] `crates/larp-pe/src/implib.rs` → Nim PE-парсер + Rust ABI
- [ ] `crates/larp-pe/src/layout.rs` → Nim PE-парсер + Rust ABI
- [ ] `crates/larp-pe/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-pipeline/src/cache.rs` → Zig + Rust ABI
- [ ] `crates/larp-pipeline/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-shader/src/bvh.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/dxbc.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/dxil.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/emit/alike.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/bitcode/opt.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/bitcode/pairs.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/bitcode.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/buffer_tests.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/alike.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/batched_lane_reads.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/chosen_samplers.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/code.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/counted_views.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/defrag_scan.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/exchanged_adds.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/half_wave_lds.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/idle_lds_reads.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/no_lens_flare.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/no_screen_gradient_dm.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/no_vignette.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/ordered_views.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/own_barriers.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/rules.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/stripped_gone.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash/whole.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/by_hash.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/container.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/counted.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/halves.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/host.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/intersect.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/lanes.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/levers.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/lower.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/made.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/mod.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/own_bits.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/postfx.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/rayquery.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/rect.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/sampler.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/shader.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/sites/table.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/sites.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/threading.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/validator.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/emit/wave.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/gfx10/fields.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/gfx10/mod.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/gfx10/opcodes.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/gfx10/sp3.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/io.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/ir/tests.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/ir.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-shader/src/native.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/resource.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/src/spill.rs` → Zig; изолированная математика Odin по измерениям
- [ ] `crates/larp-shader/src/structure.rs` → Nim парсер/AST + Zig горячий декодер
- [ ] `crates/larp-shader/tests/page_boundaries/dispatch.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-shader/tests/page_boundaries/dxil.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-shader/tests/page_boundaries/page_boundary_input.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-shader/tests/page_boundaries.rs` → Rust инфраструктура/ABI на переходе
- [ ] `crates/larp-tracy/src/lib.rs` → Rust инфраструктура/ABI на переходе
- [ ] `xtask/src/cpu/symbols.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/cpu.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/main.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/perf/json.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/perf/mod.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/perf/parse.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/perf/render.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/perf/run.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/policy.rs` → Odin; Rust CLI/Win32 на переходе
- [ ] `xtask/src/posfetch.rs` → Odin; Rust CLI/Win32 на переходе

## Zig-модули (часть интегрирована через C ABI)

- [~] `src/bcpack.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/bcpack_bc6.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/bcpack_bc7.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/bcpack_lanes.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/frontend.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/main.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/pad.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/texture.zig` — для tiled-строк до 256 элементов объединяет план и копирование на стеке без heap; крупнее — существующий heap-путь. Остальные Rust-текстуры не перенесены.
- [~] `src/texture_layout.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/xma.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.

## Измерения

- Resident bytes, Linux x86-64, ReleaseFast, три запуска по 1 млн вызовов
  для `first=0`: прежний Zig FFI 11,3–13,8 нс/вызов, shortcut 0,50–1,04
  нс/вызов. Это лишь микробенчмарк одного случая; остальное не измерено.
- XMA IMDCT, Linux x86-64, ReleaseFast, один запуск встроенного бенчмарка:
  Zig 516/1077/2244 нс для 128/256/512 сэмплов против Rust
  611/1334/2874 нс. Это не замер FPS и не гарантия на Windows.
- Экспериментальный перенос XMA frame reader оказался медленнее Rust на
  синтетическом тесте; отклонён, не включён в runtime.
- BCPack по стадиям, Linux x86-64, AVX2-планировщик, zig-реконструкция,
  release, один поток, синтетические потоки (не игровые; ns/блок, не FPS):

  | корпус | lanes | реконструкция | decode |
  |---|---|---|---|
  | BC1 uniform/16K | 60,4 (5,04 нс/символ) | 31,4 (2,62) | 92,2 |
  | BC1 shipped/16K | 119,6 (9,97) | 32,2 (2,68) | 152,9 |
  | BC1 hot/16K | 114,1 (9,51) | 31,4 (2,61) | 146,5 |
  | BC1 3840x2160 (518 400 блоков) | 119-124 | 34-35 | 154-161 |
  | BC7 uniform/16K | 161,8 (5,06) | 152,1 (4,75) | 319,4 |
  | BC7 shipped/16K | 313,5 (9,80) | 190,3 (5,95) | 506,8 |
  | BC7 hot/16K | 298,8 (9,34) | 191,5 (5,99) | 497,2 |
  | BC7 4096x4096 (1 048 576 блоков) | 299-320 | 191-195 | 511-535 |

  Скретч записей у `decode` — `blocks * stride`: 5,9 МиБ на BC1 3840x2160 и
  32,0 МиБ на BC7 4096x4096; выход 4,0 и 16,0 МиБ, сжатый поток 2,5-23 МиБ.
  Разрыв uniform→shipped (5→10 нс/символ) целиком в планировщике символов,
  реконструкция меняется слабо (2,6→2,9 и 4,75→5,95).
- Окно `bucket_of`, тот же корпус: шаги случаются на 1,34% слотов при
  текущем окне в 256 слотов (0,29% при 1024 и 0,05% при 4096), средняя длина
  шага 0,51. Изолированный поиск ведёт себя так (медиана двух прогонов,
  нс/символ): 256+проход по флагу 2,76-3,10; 1024+проход 2,49-2,55;
  4096+проход 2,63-2,66; без окна (подсчёт starts) 3,26-3,62. Расширение окна
  даёт ≤20% самого поиска, то есть ≤2-3% всего декода, а вариант 4096 уже
  хуже 1024 (512 КБ не держится в кэше). Порог в 30% не выполнен —
  изменение не внесено.
- XMA2 путь кадра, Linux x86-64, release, один поток, синтетический
  552-битный стереокадр в 4 пакетах, 9 прогонов по 8000 кадров, четыре запуска:
  сохранённые буферы 0,00 аллокаций и 0 байт на кадр, owned-буферы 2,00
  аллокаций и 2117 байт — совпадает во всех запусках. Медиана 12 680–13 248
  против 12 831–13 479 нс/кадр (на 1–2% ниже в каждом запуске), p95
  13 554–15 845 против 13 347–16 324 — порядок p95 между запусками меняется.
  Повторяемо удалённые аллокации; ускорение по этим числам не утверждается,
  FPS не измерен. Профиль того же теста:
  `read_frame` 147 нс/кадр против 11 364 нс/кадр на `decode`.

- Планирование строк текстуры шириной 16384, Linux x86-64, ReleaseFast,
  3 прогона по 10 000 вызовов: прежнее обнуление массива 38,7–52,9 мкс;
  выделение без обнуления 33,2–42,8 мкс. Результаты чувствительны к нагрузке;
  FPS не измерен. Одна аллокация на план всё ещё остаётся.
- Проверены альтернативы таблицы клавиш и парсера DXIL: эти варианты в
  локальных синтетических замерах были медленнее существующих, поэтому не
  включены в проект и не считаются завершённым переносом.

- Текстура 128×128, три чередующихся запуска по 20 000 detile: до
  25,9–26,4 мкс/вызов, новый stack-путь 20,3–26,5 мкс. Шум велик, выигрыш
  по времени не доказан; одна аллокация для планирования исключена только
  при ширине до 256 элементов. Это не измерение FPS.

- На рабочей ветке готовится feature-gated FFI-тест экспериментального PSO
  pool с настоящим `Arc<Pending>` и **COM test doubles**; это не проверка
  драйверного PSO и не переключение runtime. Старый планировщик остаётся
  активным до корректной интеграции и повторной проверки Windows.

- [~] Добавлен изолированный примитив интрузивного overflow с передачей
  токена только после hazard scan и тест переполнения ring. Пока он не
  подключён к pool и `Pending`: один узел не допускает одновременных
  записей warmup/requested/bump, а отложенная выдача требует повторного scan
  и корректного пробуждения воркеров. Это не zero-loss production-контур.
- [~] Прототипный `node_state` сериализует установку BUMPED с CLAIMED
  через CAS; проверены гонка и повторное использование после retirement.
  Флаг не меняет позицию в стеке, не реализует front-bump и не защищает
  запрос от повторного использования узла в другой generation. В production
  не подключён; wakeup/retirement lifecycle и реальная интеграция не готовы.
- [~] Прототип `node_state` теперь содержит 32-битный тег поколения и
  отклоняет bump со старым тегом; для эпохи за пределами u32 маркировка
  запрещена. Уникальность тега при повторном использовании пока обязанность
  вызывающего кода, не гарантия примитива. Второй интрузивный контур,
  активные ссылки и production-переключение ещё не реализованы.

### PSO: проверка 128-битного состояния на существующем toolchain

- [~] Проверен Zig 0.14.0-dev.2456 для `x86_64-windows-msvc` и
  `x86_64-linux-gnu`: `@cmpxchgStrong(u128)` и `@atomicLoad(u128)` с
  `-mcpu=baseline` и `-mcpu=baseline+avx2` отвергаются компилятором
  (`expected 64-bit integer type or smaller`). С `-mcpu=baseline+cx16`
  обе операции компилируются в `lock cmpxchg16b`; поле должно быть
  выровнено на 16 байт. Это проверка генерации кода, не интеграция.
- [ ] Для production нужен выбор стратегии совместимости: ограничить CPU
  требованием CX16 с явной проверкой до входа в Zig-код либо предоставить
  корректный baseline-путь. BCPack выполняет runtime-проверку AVX2 и не
  устанавливает требование CX16 для всего процесса. Кроме того, сами атомики
  не решают учёт двух link, безопасную публикацию/retirement и синхронизацию
  warmup с Ready/Failed. До реализации и проверки старый PSO остаётся активен.

- [~] На baseline выбран u64 с 48-битным generation tag в существующем
  экспериментальном hazard-узле; проверены граница u48 и отклонение старой
  эпохи. Этот узел **не** реализует active_links, bump_next или zero-loss;
  назначение и невозобновление поколения остаются обязанностью вызывающего.
  Для двух ссылок нельзя освобождать общий Arc по последнему извлечению, пока
  остаются hazard на любой из двух ссылок или выполняется callback: нужен
  общий retirement и владение на время выполнения. Production не переключён.

- [~] В рабочем дереве добавлен не подключённый к pool `DualOverflow`:
  две hazard-защищённые связи удерживают токен до завершения каждой
  обработки и hazard scan; генератор u48 отказывает при исчерпании без wrap.
  Есть локальные тесты порядка, обоих scans и исчерпания. Это не production:
  ещё нужны интеграция в очереди/worker wakeup, реальный `Arc<Pending>`,
  политика исчерпания без потери запроса, конкурентные FFI/COM тесты и CI.
- [~] Экспериментальный worker pool теперь может принимать requested с
  caller-owned узлом: при полном ring использует `DualOverflow`, опрашивает
  bump перед FIFO и normal overflow после FIFO, повторяет retirement scan и
  после join выполняет финальный scan. На saturation возвращается отдельный
  статус исчерпания поколения. Проверен локальный порядок и единичный release.
  C ABI и production `make.rs` этого пути ещё не используют. Задачи в ring,
  warmup promotion, повторный bump и владение реальным Pending требуют общей
  state machine и проверок; текущий bounded bump по-прежнему может отказать.
- [~] Экспериментальный C ABI v2 предоставляет caller-embedded node,
  distinct borrowed/owned callbacks и отдельное освобождение после scans.
  Тест saturation и bump выполнен в Zig через C ABI, но не через Rust
  `Pending`; layout и время жизни узла в Rust ещё не подключены. Это не
  единая state machine, не устраняет отказы bump для ring и не production.
- [~] В рабочем дереве экспериментальный managed ring теперь учитывает свою
  связь в том же u64, что intrusive bump; CAS claim исключает повторный
  callback, а release ожидает извлечение ring и hazard scan bump. Локальный
  тест bump из середины FIFO прошёл. Повторный bump уже связанного узла пока
  coalesced и не перемещает его перед более поздними bump; общая state machine
  warmup/Ready и integration с `Pending` остаются незавершёнными.
- [~] По обновлённому требованию fast-slot удалён: повторный bump на уже
  связанном узле является no-op. LIFO сохраняется по времени первоначальной
  вставки, повторный bump не меняет место узла. Экспериментальный TaskState
  имеет futex-ожидание и сигнализацию завершения; он ещё не объединён с
  DualOverflow и не управляет публикацией production PSO. `make.rs` не
  переключён, CI для незакоммиченного набора не выполнялся.
- [~] Фича `zig-pso-prototype` использует в существующем Windows FFI-тесте
  поле узла внутри реального `Pending`, ABI v2 с borrowed/reclaim, saturate,
  bump и COM test doubles. Эта проверка не подключает scheduler к runtime:
  `TaskState` и `DualOverflow` ещё раздельны, рабочий make.rs остаётся Rust.
- [~] Windows run 48230603144: ABI v2 тест с двумя реальными `Pending`
  проверил bump для ring и overflow, LIFO приоритет, два reclaim и COM test
  doubles; CI также проверяет, что тест действительно запущен. Это по-прежнему
  feature-gated тест, не production: общая state machine и runtime-подключение
  к `make.rs` остаются открытыми.
- [~] Экспериментальный managed-узел теперь содержит `TaskState`: после
  callback с явным кодом успеха/ошибки воркер публикует Ready/Failed и будит
  futex; ABI ожидает результат по generation. В Windows FFI-тесте реальные
  `Pending` с `Some`/`None` проверяют оба результата. Warmup в этот контур
  ещё не переключён, production `make.rs` и fallback не изменены.
- [~] В рабочем дереве managed warmup ставится в bounded warm ring; запрос
  той же generation переводит queued/compiling warmup в requested. Реальный
  `Pending` включён в расширенный FFI-тест, Windows CI этого набора ещё не
  выполнялся. Экспериментальный путь пока сохраняет все успешные warmup PSO:
  двухфазная публикация/отложенный discard не готова, поэтому это не замена
  production и может удерживать значительно больше памяти.
- [~] В рабочем дереве добавлено двухфазное решение warmup: CAS выбирает
  discard или publishing, callback finalize должен опубликовать/освободить
  отложенный результат до Ready/Failed. Локальный C ABI тест проверяет
  in-flight promotion и discard; текущий Rust FFI тест использует заранее
  опубликованные mock результаты и не проверяет Release staged PSO. Сам
  production `Pending::make` не подключён, а повторная постановка после
  discard при ещё не завершённом retirement не гарантирована. CI не запускался.
- [~] Вариант со стабильным `Arc<Pending>` и отдельными DispatchNode устраняет
  проблему устаревших ссылок, но не реализован в managed ABI. Добавлен тест
  только `TaskState`: новая requested generation достигает Ready, пока
  finalize отброшенной generation ещё выполняется. Это не тест очереди,
  retirement или COM. Для интеграции результат и finalize должны быть
  привязаны к конкретному DispatchNode/generation: старый и новый compile
  могут перекрываться для одного Pending. Текущий finalize ABI принимает только
  token и не отличает их. Конечный пул узлов может исчерпаться: необходим
  безопасный отказ/выделение нового узла без потери requested, а не ожидание
  retirement или незаметное отбрасывание. Существующий `DualOverflow` также
  требует защиты от переиспользования между последним decrement и reclaim.
- [~] Экспериментальный ABI v3 передаёт уникальную в пределах pool generation
  в оба managed callback; локальный тест запускает два узла с одним token и
  задерживает discard-finalize старого, пока новый завершается. Это ещё не
  общий TaskState, не production HostPipeline и не тест Arc/COM по поколению.
  Проверка совпадения поколения сама по себе не атомарна с публикацией:
  удержание права на публикацию обеспечивается переходом в publishing до
  записи результата. Пул + embedded slot + расширяемый резерв не гарантируют
  zero-loss при ошибке выделения памяти; failure и владение требуют отдельной
  явной политики. Пул DispatchNode и retry пока не реализованы.
- [~] Локальный эксперимент `DualOverflow.admitShared` связывает отдельные
  intrusive descriptors с одним TaskState; тест повторно запрашивает тот же
  lifecycle при заблокированном старом finalize и удержанном hazard, затем
  проверяет раздельный retirement. Это только внутренний Zig API для normal
  overflow, не полноценная очередь и не production: нет пула 8192, ring,
  C ABI/Arc интеграции, COM-публикации или обработанного PoolFull. Generation
  lifecycle в этом эксперименте отличается от generation связи; их нельзя
  смешивать при bump, callback и ожидании. Требуется отдельная проверка
  lifetime, отказа spawn и всех конкурентных путей до включения в runtime.
- [~] `Pending::compile_staged` выделяет создание HostPipeline и результат
  warm-blob shortcut из старого `make`; старый Rust scheduler продолжает
  управлять публикацией и синхронизацией. Это только рефакторинг production,
  не подключение Zig и не проверка Rust/Windows. Два дескриптора не дают
  ограниченного времени освобождения: поток с hazard может быть остановлен
  на неопределённое время. Для intrusive wait-list ещё нужны отдельная
  membership, собственное владение токеном, безопасный retirement, wakeup и
  обработка гонки между release слота и регистрацией ожидающего Pending.
- [~] Экспериментальный `admitSharedPair` пытается оба отдельных слота и
  возвращает `slots_unavailable` без передачи token, если оба заняты. Это
  может означать выполняющийся callback, а не только retirement; вызывающий
  обязан сериализовать постановку одной generation. Существующий Zig-тест
  проверяет оба слота и отказ при их занятости, но путь идёт только через
  normal overflow. Rust retry queue, C ABI и production пока не подключены.
  Reclaim и регистрация retry должны использовать общий протокол, чтобы
  освобождение до регистрации не потеряло пробуждение; сам буфер также
  должен иметь определённую политику при ошибке выделения памяти.
- [~] В локальном эксперименте shared TaskState + два слота можно поставить
  requested в FIFO ring или в normal overflow при его заполнении; проверены
  обе ветви. Production ABI, retry и `make.rs` не переключены. Важно: текущий
  normal overflow является Treiber stack, поэтому множество обычных overflow
  записей выдаётся LIFO, а не FIFO. Это нарушает требование FIFO requested и
  должно быть исправлено до интеграции; прохождение теста одной spill-записи
  не доказывает порядок при saturation. Windows CI не запускался.
  Дополнительно, последующая запись снова в ring может обогнать ранее
  попавшую в overflow; одной замены stack на FIFO недостаточно для общего
  порядка между контурами.
- [~] Busy-проверка intrusive slot теперь выполняется до расходования u48
  generation; при реальном исчерпании резервация возвращается в исходное
  состояние. Локально пройдены 37 Zig tests, включая 100 busy-повторов у
  границы u48; Windows cross-compile прошёл. Production/Windows CI не проверены.
- [ ] Предложенные `overflow_head != null` и reverse без общего протокола
  не обеспечивают глобальный FIFO: после detach head пуст, хотя старые
  элементы остаются в локальной пачке; другой worker может выбрать новый ring
  прежде этих элементов. Вариант с count должен учитывать detached/unclaimed
  элементы и сериализовать переходы admission/drain; инверсия обязана
  сохранять hazard-safe lifetime при параллельных чтениях. Требуются также
  проверка относительного порядка нескольких producers/consumers и bump.
  Ни FIFO, ни RETRY_PENDING, ни Rust retry не реализованы для production.
- [~] По новой политике добавлен локальный `SerializedDispatchQueue`: mutex
  защищает intrusive FIFO normal, очереди bump/warm/retry и физический
  повторный bump; `take` возвращает узел до callback. Тесты проверяют FIFO
  по порядку линейризации при 4 producer / 4 consumer и порядок re-bump.
  Прошли 39 Zig tests Debug/ReleaseFast и Windows cross-compilation. Это ещё
  отдельный эксперимент: текущий WorkerPool и C ABI используют старые ring/
  hazard-контуры, а Rust retry, futex wake, Arc/COM и production не связаны
  с этой очередью. Наличие mutex не гарантирует 20 нс, отсутствия системных
  вызовов или прогресса при остановленном владельце; производительность не
  измерялась. Старый Rust scheduler и CI не изменены.
- [~] Экспериментальный SerializedPool с C ABI теперь использует отдельную
  serialized queue и `Condition`: вставка и проверка shutdown происходят под
  одним mutex, при shutdown принятые задачи дренируются, callbacks вне lock.
  Zig тест проверяет пробуждение, enqueue во время заблокированного compile,
  bump, drain и единичный release. 40 Zig tests и Windows cross-compile прошли.
  Это ещё не production: C ABI не связывает TaskState/двухфазный HostPipeline,
  Retry/Arc и запуск Windows worker с параметрами старого scheduler; тест не
  является Rust/COM integration. Windows CI этого набора не запускался.
- [~] Добавлен экспериментальный managed serialized pool/C ABI: состояние и
  opaque staged result защищены тем же mutex, Condition будит ожидающих;
  compile и dispose выполняются вне lock. Тесты проверяют повторный request
  того же task при задержанном dispose и повторный compile после warm blob
  shortcut при позднем запросе. Локально 42 Zig tests и Windows cross-compile.
  Production `make.rs` ещё не подключён: lifetime/cleanup result handle,
  перенос `Arc<Pending>`, COM test doubles, совместимость приоритетов и
  диагностики, shutdown/ошибки и Windows Rust CI требуют проверки. Старый
  scheduler остаётся активным; ABI пока экспериментальный.
- [~] В существующий feature-gated Rust FFI test добавлен проход нового
  managed ABI с одним реальным Arc<Pending>: warm discard блокируется в
  dispose, тот же Pending запрашивается повторно, затем результаты двух COM
  test doubles освобождаются через Box/Release и оба Arc-токена возвращаются.
  Это ещё не production-путь. Локальный `cargo test --offline` не запущен до
  компиляции: в sandbox нет кэша `thiserror`; установленный Rust 1.92 nightly
  не соответствует зафиксированному 1.98.1. Новый Windows CI не запускался.
  Удаление старого scheduler, привязка `compile_staged` и интеграция ownership
  в `ready`/`wait`/`precompile` остаются открытыми.
- [~] Windows workflow изменён на полный `cargo test --locked -p larp-gpu`
  вместо фильтра `pipeline::make::tests`; отдельный feature-gated FFI тест
  остаётся с проверкой фактического запуска. Изменение пока не прогонялось
  в Actions. Production остаётся на Rust: простая передача `Option::take`
  не сохраняет lifetime ссылок из `ready`, а offline precompile отдельно
  запускает `jobs` scoped workers и прямой `Pending::make`. Managed ABI пока
  также смешивает отказ при остановке и исчерпании в одном статусе; все эти
  пути требуют замены и проверки до удаления исходной реализации.
- [~] Экспериментальный managed ABI получил вариант write-once publish:
  callback под mutex переносит готовый Box в `Pending.made` до Ready; при
  отказе публикации Zig сохраняет владение и освобождает результат вне lock.
  `Pending.made` теперь содержит `Option<Box<HostPipeline>>`, чтобы вернуть
  непринятый Box без повторной аллокации и сохранить стабильную ссылку.
  В Rust FFI тест добавлена проверка публикации настоящего `Pending` и COM
  doubles. Callback `zig_compile` использует `compile_staged`, но ни он,
  ни managed ABI пока не включены в production, precompile не переключён.
  Rust/Windows CI для этих правок не выполнялся; статус и cleanup при ошибках,
  worker stack/priority и полная интеграция остаются открытыми.
- [~] В `precompile` добавлен feature-gated путь `zig-pso-prototype`: для
  новых Pending batch создаёт managed pool до min(jobs, 32) workers, передаёт
  Arc-токены и ожидает reclaim каждого принятого задания до flush/stamp.
  Если создание пула не удалось, выполняется синхронный fallback; отказ постановки
  возвращает ошибку и stamp не записывается. Это ещё не production по
  умолчанию: `ready`/`wait` и старые Rust очереди не заменены. Rust-компиляция,
  Windows CI и поведение на настоящем COM-драйвере для этой правки не проверены.
- [~] Расширен существующий Rust FFI тест: вызывает настоящий
  `precompile_managed` на batch реальных `Arc<Pending>` без GPU, проверяет
  отказ пустых shader lists, завершение batch и возврат Arc-токенов. Тест
  не запускался: Windows CI запускается только после полного переключения.
  Production `ready`/`wait`/`bump` и Rust worker queue ещё не заменены.

- [~] Единый production switch на serialized managed ABI: `ready` и ожидание
  используют общий пул, старые Rust очередь и workers удалены; precompile
  использует отдельный batch-пул с ограничением `jobs` и ждёт callbacks до
  flush/stamp. `WAITING` резервируется до передачи Arc-токена и снимается
  после reclaim либо при отказе передачи. Это изменение ещё требует полного
  Windows CI и проверки PR; работоспособность игры на GPU не подтверждена.

- [~] Диагностика Windows CI: `cpusample` ожидал >100 выборок и >500 мс CPU
  за 3 секунды wall time; на runner получены 98 выборок и 496 мс, все 98 с
  верным стеком. Фикс сохраняет проверку 90% атрибуции, но не предполагает
  выделенное ядро. Тест shader catalog регистрирует 128 синтетических
  контейнеров без открытия `shader_replace`; его отдельный test-only scope
  исключает постановку этих невалидных контейнеров в production pool. Это
  не подтверждает ошибку инициализации `OnceLock` в штатном запуске: `open`
  там должен выполниться до трансляции. Требуется новый Windows CI.
  Дополнительно два запуска выявили нестабильные предпосылки sampler-теста:
  поток `larp-loads` часто ждёт `join` (7 выборок), а периодический sleep 1 мс
  может совпасть по фазе с 1000 Гц sampling (282/1596). Тест теперь проверяет
  фактический счётчик операций loader и использует park/unpark для ожидающего
  потока, сохраняя конкурентную нагрузку и проверку idle sampling.

## Блок 2 — первичный аудит adaptive VRAM (после PR #15)

- [~] Инвентаризация: `host::video_memory` уже читает local/non-local DXGI
  Budget и CurrentUsage; `cardmem::Figures::target` резервирует max(1/16
  бюджета, 256 MiB), `may_place` ограничивает размещение, `mips::Store::trim`
  очищает кэш, `ask_texture_drop` задаёт уровень вручную. В `host.rs` уже
  существуют GPU_UPLOAD и CreatePlacedResource для отдельных путей. Новый
  менеджер должен расширять эти контуры, а не добавлять конкурирующий учёт.
- [ ] Уточнить владение страницами и fence/aliasing порядок для автоматического
  промоута, эвикции и copy queue; определить безопасную деградацию при отказе
  API, снижении бюджета и обязательных ресурсах. DXGI budget может изменяться
  извне; поэтому абсолютное соблюдение лимита при любой нагрузке не может быть
  гарантировано только политикой приложения.
- [ ] Реализовать и проверить adaptive 8/16+ GiB политику и автоматическое
  изменение качества без неверных обещаний сохранения графики или FPS.
- [ ] Завершить настоящую SIMD-векторизацию rANS: текущее `bcpack_avx2.zig`
  использует vector reduction для расписания, но декодирование `symbol`
  остаётся скалярным; нужны побайтовая parity и измерения на Windows.
- [ ] Проверить возможности VirtualAlloc2/MapViewOfFile3, DX12 ABI и XMA2
  против текущих путей и только затем заменять рабочие реализации.

- [~] `src/vram_manager.zig`: начато ядро политики — расчёт порогов по
  фактическому бюджету и отдельной ёмкости адаптера, запас 600 MiB, hysteresis,
  overflow-safe проверка роста и выбор LRU только из отдельно pageable
  кандидатов без pin/recording/alias/copy-pending и с завершёнными fence трёх
  очередей. Отдельный C ABI; zero allocation в этих вычислениях. Из production
  пока подключены эквиваленты прежних `cardmem::target`, `reserve` и
  `may_grow` (последний с защитой от переполнения); адаптивные пороги ещё не
  включены. Zig Debug/ReleaseFast: 4/4, Windows MSVC baseline cross-build,
  `zig build test` Debug и ReleaseFast — успешны. Rust FFI тест добавлен, но
  ещё не запускался в Windows CI.
- [ ] Пороги и LRU выше пока НЕ подключены к живым ресурсам: снимок SoA должен
  строиться из реального владения и быть повторно проверен под той же защитой,
  что и записи command-list/очередей; эвикция heap не является эвикцией одного
  mip. Не выполнены fence-safe Evict/MakeResident, DMA promotion, UPLOAD ring,
  автоматический mip bias, интеграционные тесты и Windows CI. Не удалять
  существующие Rust пути и не мержить до полного подключения и проверки.

- [~] Проверка реальных D3D12-путей: `hostcaps` уже запрашивает OPTIONS16,
  а `card_mapped_buffer_as` использует GPU_UPLOAD только при
  `GPUUploadHeapSupported` (отдельно существует opt-in NVAPI CVV). Действующий
  D3D12MA размещает множество текстур в одной куче; лишить такую кучу
  резидентности по снимку одной texture небезопасно. Для реального Evict
  нужен владелец heap, учёт всех его allocations и всех очередей, блокировка
  нового использования, обработка ошибок и восстановления. Пока не подключено.

- [~] `cardmem::target` подключён к Zig-порогам по фактическому бюджету DXGI и
  DedicatedVideoMemory адаптера. Существующий `mips::Store::trim` использует
  этот target для освобождения неиспользуемого cache LRU; это НЕ D3D12 Evict
  и не управление mip bias. Старый безопасный учёт и жизненный цикл сохранены.
  Необходимо проверить Windows CI и взаимодействие с reserve/mandatory ресурсами;
  лимит драйвера остаётся изменяемым и абсолютной гарантии нет.
  Расчёт объёма освобождения texture cache перенесён в Zig с расширенной
  арифметикой и используется `Store::trim`; это удаление cache entries,
  не D3D12 Evict. Локальные Zig-тесты и Windows cross-build пройдены,
  Windows CI и проверка интеграции на GPU для этого изменения ещё нужны.

- [~] `src/vram_heap.zig`: реализован прототип сериализованного gate одной
  выделенной кучи с учётом allocations и recording leases, трёх независимых
  fence, блокировкой новых leases до проверки fence и generation-token для
  Evict/MakeResident. Ошибка Evict переводит кучу в faulted (состояние
  residency неизвестно); ошибка восстановления оставляет evicted; асинхронное восстановление нельзя считать завершённым до
  его fence. Mock device и конкурентный тест пройдены локально (8/8 вместе с
  тестами policy, Debug и ReleaseFast; Windows cross-compile тестов).
  В локальном рабочем наборе добавлен необратимый title-slot pin всей кучи
  под mutex gate: попытка pin при начатой эвикции отклоняется, а снятие
  allocation не снимает pin. Тест проверяет последовательность; подключение
  к реальным объектам и гонкам приложений отсутствует.
  `src/vram_heap_abi.zig` предоставляет C ABI gate и собирается через
  `larp-gpu/build.rs` вместе с VRAM policy. Добавлен ограниченный реестр ID
  (индекс и generation, проверка под mutex, при переполнении generation слот
  больше не используется). В рабочем наборе ID-интерфейс дополнен отдельными
  generation-tagged leases и методами переходов gate; локальный Rust FFI
  проверяет lease, повторный submit и три fence. Windows cross-build Zig
  библиотеки прошёл, Windows CI для новых изменений не запускался. Реестр
  теперь локально подключён к выделенным D3D12MA heap для больших текстур:
  отдельный tag владеет COM-ссылкой и необратимо pin-ит heap до публикации;
  общие D3D12MA heap не регистрируются. Если регистрация недоступна, реальная
  эвикция остаётся запрещена. Код ещё не проверен Windows CI или драйвером,
  gate не подключён к спискам и не разрешает вызов Evict.
  Реальный fence-safe
  вызов Evict/MakeResident, upload ring, promotion и mip bias не реализованы.

- [~] Обнаружена гонка прежнего `may_place`: два потока могли прочитать один
  `PLACED_SINCE` и оба пройти лимит, а reset мог произойти между проверкой и
  инкрементом. Решение перенесено в Zig с безопасной арифметикой; snapshot и
  резервация сериализованы под уже существующим mutex `LOOK`. Добавлен Rust
  тест 32 одновременных претендентов на 4 места. Это ограничение на один
  snapshot, а не строгая гарантия VRAM при отложенном создании ресурсов или
  внешнем изменении бюджета; полноценный lifecycle токенов ещё нужен.
- [~] Аудит bindless: `host::Touch` явно не учитывает ресурсы, выбираемые
  shader по вычисляемому индексу descriptor heap. Поэтому локальный перехват
  явного bind не покрывает все GPU use; для Evict нужно отслеживать доступность
  всех достижимых descriptors и запись/отмену/повторный submit command lists,
  иначе ресурс может оказаться evicted во время работы шейдера. Поле
  `HostList::named` охватывает явные uses/barriers, а не все индексы,
  вычисляемые GPU; lease лишь этих явно названных объектов не покрывает
  весь bindless heap. Требуется консервативно удерживать достижимую версию
  heap/слотов либо доказать полный набор доступных индексов. Fence кадра
  сам по себе не покрывает закрытый, ещё не отправленный или повторно
  отправляемый list: retirement поколения слота требует и прекращения его
  записи/повторной отправки, и завершения всех относящихся к нему fences.
  Title slots зеркалируются по фиксированному индексу, поэтому замена на новый
  свободный слот требует совместимого перенаправления shader indices либо
  безопасной версии descriptor heap; простой deferred free не меняет это.
  `slotfree.rs` больше не возвращает слоты досрочно при превышении LIMIT:
  VecDeque продолжает расти, освобождение требует старой проверки возраста
  и номера завершённой submission. Локальный тест переполнения пройден;
  Windows CI ещё не выполнялся. Исчерпание title pool остаётся возможным,
  а учёт записанных/повторно отправляемых lists отсутствует; без этого нельзя
  утверждать полную безопасность дескрипторов при будущих submit.
  Гонка динамических слотов: `HostHeap::release` теперь извлекает `kept`
  до публикации свободных слотов под тем же mutex, который использует
  `dynamic`; retirement COM-ссылок выполняется после разблокировки. Два
  локальных теста helper прошли; интеграционные Windows/GPU проверки для
  этого изменения ещё не выполнены. Это не deferred descriptor retirement.

- [~] Адаптивное управление **выбором загружаемых mip**, не sampler bias:
  Zig по DXGI pressure вычисляет ограниченный по времени, с hysteresis,
  множитель квадратов расстояний для существующего `stream_band`; ближайший
  band не меняется, пользовательское понижение detail сохраняется. При
  16+ GiB множитель 1. На остальных профилях допускается непрерывный сдвиг
  эквивалентный 0–1.5 mip, но выбор band остаётся дискретным и работает лишь
  там, где hook поддерживается. Данные о выселении не используются; текущие
  sampler descriptors и уже загруженные ресурсы не переписываются. Тесты Zig
  и Rust/CLI добавлены; это не полноценный sampler `MipLODBias` и не гарантия
  бюджета. Требуется Windows CI и интеграция безопасного residency lifecycle.

### Подшаг 2.1a: консервативная поставка; 2.1b остаётся отдельно

- Dedicated D3D12MA texture heaps регистрируются с COM ownership и сразу
  необратимо pin; shared heaps в eviction pool не попадают. Реальных Evict и
  MakeResident нет; recording leases для ресурсов и GPU bindless поколения
  ещё не подключены. DMA promotion и удаление оставшейся дублирующей Rust
  budget/residency логики остаются задачами 2.1b.
- Если OPTIONS16 не поддерживает GPU_UPLOAD, выделяется UPLOAD buffer и Zig
  распределяет выровненные диапазоны. Списки удерживают поколения через lease;
  при насыщении выделяется overflow, а на границе кадра запрашивается рост.
  Рост не блокирует кадр в ожидании очередей: проверяет последние значения
  graphics/compute/copy fences, несигнализированные copy операции и device
  removal; прежний буфер остаётся живым через leases. При непрерывной нагрузке
  проверка может долго не находить точку для роста. Windows CI не заменяет
  проверку реальных драйверов и всех сценариев повторной отправки списков.
- `slotfree` не освобождает unready slots при переполнении очереди; тест
  выполнен в Windows CI. Это не доказывает безопасность перезаписи descriptor
  для ещё не отправленных или повторно используемых списков. Нужна отдельная
  защита lifetime shader-visible heap generation.
