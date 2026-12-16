# Ownership, Lifetime (`-gc none`) & Error Atomicity — `radoxv/app`

`radoxv/app` compiles and runs under both default Boehm GC and `-gc none`, and
is designed and gated for **0 leaks** under Linux GCC ASan/LSan/UBSan
(`make lsan` and `make ext-probe`) and **0 diagnostics** under `vlint`
(`make lint`).

## 1. Ownership & Teardown Rules

- **Borrowed inputs:** constructors and parsers borrow caller-supplied slices,
  strings, and specs for the duration of the call and deep-copy any retained
  data with `mut ok := false; defer { if !ok { ... } }` rollback so rejected
  calls leak 0 bytes.
- **Single owner & idempotent `destroy()`:** every heap-owning type releases
  owned slices, strings, mutexes, and lower-layer handles in deterministic
  order, zeroes lengths/pointers, and clears `initialized = false`. Repeated
  `destroy()` calls and `destroy()` on a zero value are safe no-ops.
- **Borrowed vtables & views:**
  - `*Ref` vtables (`ServiceRef`, `WindowAdapterRef`, `DecoderAdapterRef`,
    `EncoderAdapterRef`, `FormatAdapterRef`, `NativePluginRef`,
    `observe.ClockRef`, `sandbox.IsolationProviderRef`) borrow their backing
    `self voidptr`; callers must keep backing objects alive until all consumers
    are destroyed.
  - `ui.DrawCmdView`, `documents.PageView`, and `documents.TextSpanView` borrow
    from their owning `ui.RenderList` or `documents.Document` and become
    invalid once the owner's `destroy()` runs. Never free borrowed views.
  - `ecs.QueryCursor` borrows `&ecs.World` and fails closed with
    `err_query_invalidated` if the world mutates structurally before `next()`.
  - `Frame.data_view()` and `World.get_component_bytes()` return borrowed views
    that must never be freed by callers.

### Owning Types Requiring `destroy()` Under `-gc none`

| Module | Owning types |
| --- | --- |
| `app` | `App`, `ServiceHealth`, `HealthReport` |
| `app.ui` | `View`, `LayoutResult`, `RenderList`, `FocusManager`, `Window` |
| `app.terminal` | `Cli`, `ParsedArgs`, `CliStreams`, `RunOutcome`, `Table`, `Screen`, `Progress` |
| `app.media` | `Frame`, `AudioBuffer`, `Resampler`, `Decoder`, `Encoder`, `RawFrameCodec`, `FramePipe` |
| `app.ecs` | `World`, `QueryCursor`, `CachedQuery`, `Schedule`, `SchedulePlan` |
| `app.documents` | `Document`, `DocumentBuilder`, `ChunkList`, `Chunker`, `DiffScript`, `DiffSequence` |
| `app.plugins` | `Manifest`, `Host`, `CallResult`, `UnloadReport` |
| `app.raster` | `Surface`, `SoftwareRasterizer`, `SoftwareWindowAdapter`, `DamageTracker`, `TileDamageTracker` |

### Pure Value Types (0 Heap Allocations)

`app.RunReport`, `ui.Rect`, `ui.SizeConstraint`, `ui.UiEvent`, `terminal.Cell`,
`terminal.DiffReport`, `terminal.ProgressOutcome`, `media.TimeBase`,
`media.FrameSpec`, `media.AudioSpec`, `ecs.Entity`, `ecs.ComponentId`,
`ecs.RunStats`, `documents.CoordSpace`, `documents.SpanBox`, `documents.Chunk`,
`documents.DiffOp`, `plugins.PluginHandle`, and all enum discriminants allocate 0 bytes.

## 2. V 0.5.3 `-gc none` Safeguards

- All domain errors use `base.errors.new_literal(code, category, '...')` with
  disjoint codes in `160000..160699`. Release caught errors with
  `base.errors.destroy_error(err)` under `-gc none`.
- Fixed-size arrays (`[N]T`) are never placed inside structs returned in `!R` or
  passed to `&T` methods (preventing V 0.5.3 `vlang/v#33658` heap promotion).
- Methods with receiver `&T` returning pointer-bearing `!R` (`ecs.World.query`,
  `documents.Document.page`) are explicitly exercised under `make lsan` (ASan/LSan/UBSan)
  to verify zero `memdup` heap promotion leaks on pinned V 0.5.3.
- Every mutex-owning destructor (`App`, `Window`, `Cli`, `RawFrameCodec`, `Host`)
  calls `mtx.destroy()` before `free(mtx)` after quiescence.
- `FramePipe.send(mut ctx, mut frame)` zeroes `frame` on every consuming outcome
  (`.accepted`, `.dropped_newest`, `.dropped_oldest`) and leaves `frame` intact
  on rejection so callers can safely `defer { frame.destroy() }`. `FramePipe`
  destroys evicted frames under `.drop_oldest` and drains buffered frames in
  `destroy()`.
- Zero usage of `vlib/log` (`vlang/v#33871`), `os.stat` (`vlang/v#33522`), or
  `os.mmap_open` (`vlang/v#33659`). Bounded file reads (`documents.open`,
  `plugins.read_manifest`) stream directly via `os.open` + `read()` capped at
  `max_bytes + 1`.

## 3. Error Atomicity Guarantees

- `App.start()` rolls back every service whose `init_fn` or `start_fn` succeeded
  (including already-initialized services `N-1..0` on a partial `start_fn`
  failure) in exact reverse order.
- Every `*_into(..., mut dst []u8, ...)` function checks `dst.len` before writing
  a single byte to `dst`.
- Rejected calls to `App.register`, `View.add_node`, `Cli.add_command`,
  `Table.add_row`, `Screen.set_cell`, `Encoder.write`, `World.spawn`/
  `set_component`/`remove_component`, `Schedule.add_system`, and
  `Host.load_sandboxed`/`load_trusted_native`/`call` leave live state completely
  unchanged.
- `Host.unload()` separates pre-revocation rejections (`err_uninitialized`,
  `err_plugin_not_found`, `err_plugin_unloaded`, `err_active_calls_pending` —
  100% unchanged state) from terminal teardown: past pre-checks, capability
  revocation and `.unloaded` transition are permanent even if a native
  `unload_fn` returns an error (`err_unload_failed`).

## 4. Concurrency Contract

- `App` and `plugins.Host` synchronize concurrent operations (including getters
  `state`, `service_count`, `last_run_report`, `loaded_count`, `plugin_state`)
  with an internal `sync.Mutex` while alive, releasing the mutex before invoking
  user callbacks; callers must still ensure `destroy()` does not overlap
  concurrent method calls.
- `ui.Window` enforces single-thread UI affinity via `thread_id_fn` and fails
  closed with `err_thread_affinity` on cross-thread access.
- `media.FramePipe` is thread-safe for concurrent producer/consumer `send` and
  `recv` via `flow.Channel[Frame]` while alive. **Mandatory shutdown sequence:**
  call `close()`, join ALL concurrent senders AND receivers, then call
  `destroy()`.
- `ui.View`, `terminal.*`, `media.{Frame,AudioBuffer,Decoder,Encoder}`,
  `ecs.{World,QueryCursor,CachedQuery,Schedule}`, `documents.{Document,Chunker}`,
  and `raster.{Surface,SoftwareRasterizer,DamageTracker,TileDamageTracker}` are
  single-owner / externally synchronized. Concurrent read-only queries over an
  immutable `&ecs.World` via independent `CachedQuery` handles and concurrent
  stateless resampling over a shared immutable `&media.Resampler` are
  data-race-free (verified under `make tsan`).
- Zero hidden background threads and zero global mutable state exist anywhere
  in `radoxv/app`.
