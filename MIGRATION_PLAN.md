# План переноса на Zig

Статус: `[ ]` не начат; `[~]` частичный перенос или Rust-адаптер в runtime;
`[x]` отдельный подмодуль завершён и проверен указанными тестами. Статус `[x]`
не означает, что весь исходный Rust-файл перенесён. Карта охватывает все Rust
исходники в `apps`, `crates`, `xtask`; существующие Zig-модули перечислены отдельно.

## Целевые границы языков

- Цель — перенести Rust-подсистемы на Zig поэтапно, стремясь к 85–90% Zig;
  сохранить минимальный Rust entry point и FFI, пока он необходим для сборки.
  Удалять Rust-реализацию только после переноса её поведения и проверок.
- HLSL/FX, C/C++, заголовки и C# не переписывать и не удалять; интеграция
  через существующие интерфейсы и C ABI. Vulkan-связанные части оставлены в
  покое по прежнему отдельному указанию пользователя.
- Горячие пути проектировать без аллокаций и с измерениями. Lock-free,
  асинхронный PSO и замещающий pipeline требуют корректности для каждого
  случая: нельзя обещать zero-stutter или применять неподходящий pipeline.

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

- [ ] `apps/larp/build.rs`
- [~] `apps/larp/src/agility.rs`
- [ ] `apps/larp/src/census.rs`
- [ ] `apps/larp/src/copyback.rs`
- [ ] `apps/larp/src/heap_events.rs`
- [~] `apps/larp/src/hooks.rs`
- [~] `apps/larp/src/host_name.rs`
- [ ] `apps/larp/src/inspect.rs`
- [~] `apps/larp/src/main.rs`
- [ ] `apps/larp/src/mips.rs`
- [ ] `apps/larp/src/mods.rs`
- [ ] `apps/larp/src/pieces.rs`
- [ ] `apps/larp/src/precompile.rs`
- [ ] `apps/larp/src/run.rs`
- [ ] `apps/larp/src/shader.rs`
- [ ] `apps/larp/src/subrender.rs`
- [ ] `apps/larp/src/translate.rs`
- [ ] `crates/larp-core/build.rs`
- [ ] `crates/larp-core/src/config.rs`
- [ ] `crates/larp-core/src/lib.rs`
- [ ] `crates/larp-core/src/logging.rs`
- [~] `crates/larp-core/src/pad.rs`
- [ ] `crates/larp-core/src/policy.rs`
- [ ] `crates/larp-formats/build.rs`
- [ ] `crates/larp-formats/src/bcpack/avx2.rs`
- [~] `crates/larp-formats/src/bcpack.rs`
- [ ] `crates/larp-formats/src/gfx.rs`
- [ ] `crates/larp-formats/src/lib.rs`
- [~] `crates/larp-formats/src/texture.rs`
- [ ] `crates/larp-formats/src/xma/tables.rs`
- [~] `crates/larp-formats/src/xma.rs`
- [ ] `crates/larp-formats/tests/texture_copy_parity.rs`
- [ ] `crates/larp-game/src/hooks.rs`
- [ ] `crates/larp-game/src/lib.rs`
- [ ] `crates/larp-game/src/mips.rs`
- [ ] `crates/larp-game/src/prompts/font.rs`
- [ ] `crates/larp-game/src/prompts/hook.rs`
- [ ] `crates/larp-game/src/prompts/playstation.rs`
- [ ] `crates/larp-game/src/prompts.rs`
- [ ] `crates/larp-game/src/settings.rs`
- [ ] `crates/larp-game/src/sgd5.rs`
- [ ] `crates/larp-game/src/subrender.rs`
- [ ] `crates/larp-game/src/subrender_table.rs`
- [ ] `crates/larp-gpu/build.rs`
- [ ] `crates/larp-gpu/src/aftermath.rs`
- [ ] `crates/larp-gpu/src/allocators.rs`
- [ ] `crates/larp-gpu/src/askwhy.rs`
- [ ] `crates/larp-gpu/src/barriers.rs`
- [ ] `crates/larp-gpu/src/bufobj/rings.rs`
- [ ] `crates/larp-gpu/src/bufobj/seen.rs`
- [ ] `crates/larp-gpu/src/bufobj.rs`
- [ ] `crates/larp-gpu/src/bvh.rs`
- [ ] `crates/larp-gpu/src/byteviews.rs`
- [ ] `crates/larp-gpu/src/capture.rs`
- [ ] `crates/larp-gpu/src/cardmem.rs`
- [ ] `crates/larp-gpu/src/cardzones.rs`
- [ ] `crates/larp-gpu/src/console.rs`
- [ ] `crates/larp-gpu/src/constcheck.rs`
- [ ] `crates/larp-gpu/src/copyback/buffers.rs`
- [ ] `crates/larp-gpu/src/copyback/readbacks/tests.rs`
- [ ] `crates/larp-gpu/src/copyback/readbacks.rs`
- [ ] `crates/larp-gpu/src/copyback.rs`
- [ ] `crates/larp-gpu/src/copystat.rs`
- [ ] `crates/larp-gpu/src/cpus.rs`
- [ ] `crates/larp-gpu/src/cpusample/modules.rs`
- [ ] `crates/larp-gpu/src/cpusample/tally.rs`
- [ ] `crates/larp-gpu/src/cpusample/tests.rs`
- [ ] `crates/larp-gpu/src/cpusample/unwind.rs`
- [ ] `crates/larp-gpu/src/cpusample.rs`
- [ ] `crates/larp-gpu/src/cullfirst.rs`
- [ ] `crates/larp-gpu/src/descriptor/host.rs`
- [ ] `crates/larp-gpu/src/descriptor/stage.rs`
- [ ] `crates/larp-gpu/src/descriptor.rs`
- [ ] `crates/larp-gpu/src/device.rs`
- [ ] `crates/larp-gpu/src/dlss.rs`
- [ ] `crates/larp-gpu/src/dlssfg.rs`
- [ ] `crates/larp-gpu/src/draw.rs`
- [ ] `crates/larp-gpu/src/drivercache.rs`
- [ ] `crates/larp-gpu/src/dxgi.rs`
- [ ] `crates/larp-gpu/src/fence.rs`
- [ ] `crates/larp-gpu/src/ffx.rs`
- [ ] `crates/larp-gpu/src/fillclose.rs`
- [ ] `crates/larp-gpu/src/finals.rs`
- [ ] `crates/larp-gpu/src/formatviews.rs`
- [ ] `crates/larp-gpu/src/frame.rs`
- [ ] `crates/larp-gpu/src/framewaits.rs`
- [ ] `crates/larp-gpu/src/fsr.rs`
- [ ] `crates/larp-gpu/src/fsrfg.rs`
- [ ] `crates/larp-gpu/src/gbuffer.rs`
- [ ] `crates/larp-gpu/src/halves.rs`
- [ ] `crates/larp-gpu/src/hdr.rs`
- [ ] `crates/larp-gpu/src/heapcount.rs`
- [ ] `crates/larp-gpu/src/heapfeed.rs`
- [ ] `crates/larp-gpu/src/heaps.rs`
- [ ] `crates/larp-gpu/src/host/meter.rs`
- [ ] `crates/larp-gpu/src/host/scatter.rs`
- [ ] `crates/larp-gpu/src/host/wait_test_support.rs`
- [ ] `crates/larp-gpu/src/host.rs`
- [ ] `crates/larp-gpu/src/hostcaps.rs`
- [ ] `crates/larp-gpu/src/hostmem.rs`
- [ ] `crates/larp-gpu/src/hud_layout.rs`
- [ ] `crates/larp-gpu/src/hudless.rs`
- [ ] `crates/larp-gpu/src/indirect.rs`
- [ ] `crates/larp-gpu/src/lib.rs`
- [ ] `crates/larp-gpu/src/list/wait_tests.rs`
- [ ] `crates/larp-gpu/src/list.rs`
- [ ] `crates/larp-gpu/src/loopreport.rs`
- [ ] `crates/larp-gpu/src/made.rs`
- [ ] `crates/larp-gpu/src/memline.rs`
- [ ] `crates/larp-gpu/src/memory.rs`
- [ ] `crates/larp-gpu/src/mips.rs`
- [ ] `crates/larp-gpu/src/mvfg.rs`
- [ ] `crates/larp-gpu/src/nullviews.rs`
- [ ] `crates/larp-gpu/src/nvapi.rs`
- [ ] `crates/larp-gpu/src/nvprofile.rs`
- [ ] `crates/larp-gpu/src/object.rs`
- [ ] `crates/larp-gpu/src/output_mode.rs`
- [ ] `crates/larp-gpu/src/overlay/font.rs`
- [ ] `crates/larp-gpu/src/overlay/perf.rs`
- [ ] `crates/larp-gpu/src/overlay.rs`
- [ ] `crates/larp-gpu/src/pager.rs`
- [ ] `crates/larp-gpu/src/passes.rs`
- [ ] `crates/larp-gpu/src/passrec.rs`
- [ ] `crates/larp-gpu/src/perf_flags.rs`
- [ ] `crates/larp-gpu/src/pickwatch.rs`
- [ ] `crates/larp-gpu/src/pieces.rs`
- [ ] `crates/larp-gpu/src/pipeline/blobs/hardware_test.rs`
- [ ] `crates/larp-gpu/src/pipeline/blobs/tests.rs`
- [ ] `crates/larp-gpu/src/pipeline/blobs.rs`
- [ ] `crates/larp-gpu/src/pipeline/created/retry_tests.rs`
- [ ] `crates/larp-gpu/src/pipeline/created/tests.rs`
- [ ] `crates/larp-gpu/src/pipeline/created.rs`
- [ ] `crates/larp-gpu/src/pipeline/host.rs`
- [ ] `crates/larp-gpu/src/pipeline/make.rs`
- [ ] `crates/larp-gpu/src/pipeline/precompile.rs`
- [ ] `crates/larp-gpu/src/pipeline.rs`
- [ ] `crates/larp-gpu/src/pix.rs`
- [ ] `crates/larp-gpu/src/planes.rs`
- [ ] `crates/larp-gpu/src/poolheap.rs`
- [ ] `crates/larp-gpu/src/posfetch.rs`
- [ ] `crates/larp-gpu/src/postfx.rs`
- [ ] `crates/larp-gpu/src/primitive.rs`
- [ ] `crates/larp-gpu/src/query.rs`
- [ ] `crates/larp-gpu/src/queue.rs`
- [ ] `crates/larp-gpu/src/queues.rs`
- [ ] `crates/larp-gpu/src/reflex.rs`
- [ ] `crates/larp-gpu/src/regions.rs`
- [ ] `crates/larp-gpu/src/resource.rs`
- [ ] `crates/larp-gpu/src/root.rs`
- [ ] `crates/larp-gpu/src/rootsize.rs`
- [ ] `crates/larp-gpu/src/rrdecode.rs`
- [ ] `crates/larp-gpu/src/rt.rs`
- [ ] `crates/larp-gpu/src/safecopy.rs`
- [ ] `crates/larp-gpu/src/sampler.rs`
- [ ] `crates/larp-gpu/src/shader_cache.rs`
- [ ] `crates/larp-gpu/src/shader_replace.rs`
- [ ] `crates/larp-gpu/src/shadow.rs`
- [ ] `crates/larp-gpu/src/sharpen.rs`
- [ ] `crates/larp-gpu/src/shows.rs`
- [ ] `crates/larp-gpu/src/signature.rs`
- [ ] `crates/larp-gpu/src/skinstat.rs`
- [ ] `crates/larp-gpu/src/slotfree.rs`
- [ ] `crates/larp-gpu/src/sparse.rs`
- [ ] `crates/larp-gpu/src/staging.rs`
- [ ] `crates/larp-gpu/src/stall.rs`
- [ ] `crates/larp-gpu/src/streamed.rs`
- [ ] `crates/larp-gpu/src/streamline.rs`
- [ ] `crates/larp-gpu/src/submitzones.rs`
- [ ] `crates/larp-gpu/src/tablefill.rs`
- [ ] `crates/larp-gpu/src/tableslots.rs`
- [ ] `crates/larp-gpu/src/tdr.rs`
- [ ] `crates/larp-gpu/src/texevents.rs`
- [ ] `crates/larp-gpu/src/texheap.rs`
- [ ] `crates/larp-gpu/src/texlevels.rs`
- [ ] `crates/larp-gpu/src/texture.rs`
- [ ] `crates/larp-gpu/src/titleviews.rs`
- [ ] `crates/larp-gpu/src/vendor.rs`
- [ ] `crates/larp-gpu/src/vmcalls.rs`
- [ ] `crates/larp-gpu/src/watch.rs`
- [ ] `crates/larp-gpu/src/wcdemand.rs`
- [ ] `crates/larp-gpu/src/wcheap.rs`
- [ ] `crates/larp-gpu/src/writers.rs`
- [ ] `crates/larp-hle/src/firstperson.rs`
- [ ] `crates/larp-hle/src/host.rs`
- [ ] `crates/larp-hle/src/lib.rs`
- [ ] `crates/larp-hle/src/modules/apu.rs`
- [ ] `crates/larp-hle/src/modules/audio.rs`
- [ ] `crates/larp-hle/src/modules/bink.rs`
- [ ] `crates/larp-hle/src/modules/d3d12x.rs`
- [ ] `crates/larp-hle/src/modules/display.rs`
- [ ] `crates/larp-hle/src/modules/dsp.rs`
- [ ] `crates/larp-hle/src/modules/dstorage/destinations.rs`
- [ ] `crates/larp-hle/src/modules/dstorage/same.rs`
- [ ] `crates/larp-hle/src/modules/dstorage/stats.rs`
- [ ] `crates/larp-hle/src/modules/dstorage/store.rs`
- [ ] `crates/larp-hle/src/modules/dstorage.rs`
- [ ] `crates/larp-hle/src/modules/files.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/binds.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/menumouse.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/mnk.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/mouse.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/playstation.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/script.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/sdl.rs`
- [ ] `crates/larp-hle/src/modules/gameinput/stats.rs`
- [ ] `crates/larp-hle/src/modules/gameinput.rs`
- [ ] `crates/larp-hle/src/modules/kernel.rs`
- [ ] `crates/larp-hle/src/modules/lifecycle.rs`
- [ ] `crates/larp-hle/src/modules/media.rs`
- [ ] `crates/larp-hle/src/modules/mod.rs`
- [ ] `crates/larp-hle/src/modules/net.rs`
- [ ] `crates/larp-hle/src/modules/placement.rs`
- [ ] `crates/larp-hle/src/modules/speech.rs`
- [ ] `crates/larp-hle/src/modules/storage.rs`
- [ ] `crates/larp-hle/src/modules/waits.rs`
- [ ] `crates/larp-hle/src/modules/xasync.rs`
- [ ] `crates/larp-hle/src/modules/xg.rs`
- [ ] `crates/larp-hle/src/modules/xgame.rs`
- [ ] `crates/larp-hle/src/modules/xgameruntime.rs`
- [ ] `crates/larp-hle/src/modules/xgamesave.rs`
- [ ] `crates/larp-hle/src/modules/xgameui.rs`
- [ ] `crates/larp-hle/src/modules/xmem.rs`
- [ ] `crates/larp-hle/src/modules/xnetworking.rs`
- [ ] `crates/larp-hle/src/modules/xpackage.rs`
- [ ] `crates/larp-hle/src/modules/xstore.rs`
- [ ] `crates/larp-hle/src/modules/xsystem.rs`
- [ ] `crates/larp-hle/src/modules/xuser.rs`
- [ ] `crates/larp-hle/src/mouselook.rs`
- [ ] `crates/larp-hle/src/rainrange.rs`
- [ ] `crates/larp-hle/src/registry.rs`
- [ ] `crates/larp-hle/src/runtime.rs`
- [ ] `crates/larp-hle/src/settings/file.rs`
- [ ] `crates/larp-hle/src/settings/menu.rs`
- [ ] `crates/larp-hle/src/settings.rs`
- [ ] `crates/larp-hle/src/vehicle.rs`
- [ ] `crates/larp-loader/src/after.rs`
- [ ] `crates/larp-loader/src/callhook.rs`
- [ ] `crates/larp-loader/src/console_insn.rs`
- [ ] `crates/larp-loader/src/crash.rs`
- [ ] `crates/larp-loader/src/detour.rs`
- [ ] `crates/larp-loader/src/hooks.rs`
- [ ] `crates/larp-loader/src/lib.rs`
- [ ] `crates/larp-loader/src/prepare.rs`
- [ ] `crates/larp-loader/src/relocate.rs`
- [ ] `crates/larp-loader/src/replay.rs`
- [ ] `crates/larp-loader/src/resolve.rs`
- [ ] `crates/larp-loader/src/stacks.rs`
- [ ] `crates/larp-loader/src/threads.rs`
- [ ] `crates/larp-loader/src/thunks.rs`
- [ ] `crates/larp-loader/src/tls.rs`
- [ ] `crates/larp-loader/src/tls_watch.rs`
- [ ] `crates/larp-loader/src/windows.rs`
- [ ] `crates/larp-pe/src/image.rs`
- [ ] `crates/larp-pe/src/implib.rs`
- [ ] `crates/larp-pe/src/layout.rs`
- [ ] `crates/larp-pe/src/lib.rs`
- [ ] `crates/larp-pipeline/src/cache.rs`
- [ ] `crates/larp-pipeline/src/lib.rs`
- [ ] `crates/larp-shader/src/bvh.rs`
- [ ] `crates/larp-shader/src/dxbc.rs`
- [ ] `crates/larp-shader/src/dxil.rs`
- [ ] `crates/larp-shader/src/emit/alike.rs`
- [ ] `crates/larp-shader/src/emit/bitcode/opt.rs`
- [ ] `crates/larp-shader/src/emit/bitcode/pairs.rs`
- [ ] `crates/larp-shader/src/emit/bitcode.rs`
- [ ] `crates/larp-shader/src/emit/buffer_tests.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/alike.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/batched_lane_reads.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/chosen_samplers.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/code.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/counted_views.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/defrag_scan.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/exchanged_adds.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/half_wave_lds.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/idle_lds_reads.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/no_lens_flare.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/no_screen_gradient_dm.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/no_vignette.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/ordered_views.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/own_barriers.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/rules.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/stripped_gone.rs`
- [ ] `crates/larp-shader/src/emit/by_hash/whole.rs`
- [ ] `crates/larp-shader/src/emit/by_hash.rs`
- [ ] `crates/larp-shader/src/emit/container.rs`
- [ ] `crates/larp-shader/src/emit/counted.rs`
- [ ] `crates/larp-shader/src/emit/halves.rs`
- [ ] `crates/larp-shader/src/emit/host.rs`
- [ ] `crates/larp-shader/src/emit/intersect.rs`
- [ ] `crates/larp-shader/src/emit/lanes.rs`
- [ ] `crates/larp-shader/src/emit/levers.rs`
- [ ] `crates/larp-shader/src/emit/lower.rs`
- [ ] `crates/larp-shader/src/emit/made.rs`
- [ ] `crates/larp-shader/src/emit/mod.rs`
- [ ] `crates/larp-shader/src/emit/own_bits.rs`
- [ ] `crates/larp-shader/src/emit/postfx.rs`
- [ ] `crates/larp-shader/src/emit/rayquery.rs`
- [ ] `crates/larp-shader/src/emit/rect.rs`
- [ ] `crates/larp-shader/src/emit/sampler.rs`
- [ ] `crates/larp-shader/src/emit/shader.rs`
- [ ] `crates/larp-shader/src/emit/sites/table.rs`
- [ ] `crates/larp-shader/src/emit/sites.rs`
- [ ] `crates/larp-shader/src/emit/threading.rs`
- [ ] `crates/larp-shader/src/emit/validator.rs`
- [ ] `crates/larp-shader/src/emit/wave.rs`
- [ ] `crates/larp-shader/src/gfx10/fields.rs`
- [ ] `crates/larp-shader/src/gfx10/mod.rs`
- [ ] `crates/larp-shader/src/gfx10/opcodes.rs`
- [ ] `crates/larp-shader/src/gfx10/sp3.rs`
- [ ] `crates/larp-shader/src/io.rs`
- [ ] `crates/larp-shader/src/ir/tests.rs`
- [ ] `crates/larp-shader/src/ir.rs`
- [ ] `crates/larp-shader/src/lib.rs`
- [ ] `crates/larp-shader/src/native.rs`
- [ ] `crates/larp-shader/src/resource.rs`
- [ ] `crates/larp-shader/src/spill.rs`
- [ ] `crates/larp-shader/src/structure.rs`
- [ ] `crates/larp-shader/tests/page_boundaries/dispatch.rs`
- [ ] `crates/larp-shader/tests/page_boundaries/dxil.rs`
- [ ] `crates/larp-shader/tests/page_boundaries/page_boundary_input.rs`
- [ ] `crates/larp-shader/tests/page_boundaries.rs`
- [ ] `crates/larp-tracy/src/lib.rs`
- [ ] `xtask/src/cpu/symbols.rs`
- [ ] `xtask/src/cpu.rs`
- [ ] `xtask/src/main.rs`
- [ ] `xtask/src/perf/json.rs`
- [ ] `xtask/src/perf/mod.rs`
- [ ] `xtask/src/perf/parse.rs`
- [ ] `xtask/src/perf/render.rs`
- [ ] `xtask/src/perf/run.rs`
- [ ] `xtask/src/policy.rs`
- [ ] `xtask/src/posfetch.rs`

## Zig-модули (часть интегрирована через C ABI)

- [~] `src/bcpack.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/bcpack_bc6.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/bcpack_bc7.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/bcpack_lanes.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/frontend.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/main.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/pad.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
- [~] `src/texture.zig` — часть соответствующей подсистемы; полный исходный Rust-модуль не заменён.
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

- Планирование строк текстуры шириной 16384, Linux x86-64, ReleaseFast,
  3 прогона по 10 000 вызовов: прежнее обнуление массива 38,7–52,9 мкс;
  выделение без обнуления 33,2–42,8 мкс. Результаты чувствительны к нагрузке;
  FPS не измерен. Одна аллокация на план всё ещё остаётся.
- Проверены альтернативы таблицы клавиш и парсера DXIL: эти варианты в
  локальных синтетических замерах были медленнее существующих, поэтому не
  включены в проект и не считаются завершённым переносом.
