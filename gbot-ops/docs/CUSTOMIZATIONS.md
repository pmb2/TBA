# TBA Customizations — OmniRoute & G-Bot

Last updated: 2026-12-31

This file is the standing inventory of local customizations that must survive
upstream upgrades. Daily rebase/deploy work should re-apply every item here
unless it conflicts with upstream, in which case the conflict is reported and
nothing unverified is shipped.

## OmniRoute (`C:\Users\TBA\OmniRoute` / worktree `gbot-ops\omni-integration-YYYYMMDD`)

### Suggested models API + usage helper
- **Why:** `/api/models/suggested` ranks live models by recent operator usage.
- **What:** `src/app/api/models/suggested/route.ts` plus
  `getModelUsageRows()` / `ModelUsageRow` in `src/lib/db/usageAnalytics.ts`.
- **Upgrade rule:** If upstream renames analytics helpers, keep a per-model
  aggregate that returns `{ provider, model, requests, successfulRequests, lastUsed }`.

### Conflict resolutions carried from local v3.8.54 → upstream v3.8.55
- Preserve local ModelSelectModal / SSE chat handler / chatHelpers behavior when
  non-conflicting; document any dropped hunks in the daily changelog.

### Local emergency fallback (Ollama)
- **Why:** when every remote tier (including the global fallback) fails, serve
  the request from a local Ollama model instead of returning an error.
- **What:** `src/sse/handlers/chat.ts` `handleAdmittedChat` calls
  `ensureLocalModelServer()` (starts Ollama on demand) and re-dispatches through
  `handleSingleModelChat` with `emergencyFallbackTried: true`; provider row
  `ollama-local` / "Local Fallback (Ollama)".
- **2026-12-15 fix:** the fallback guard referenced `runtimeOptions`, which is
  only in scope inside `handleSingleModelChat`, so every exhausted request logged
  `ReferenceError: runtimeOptions is not defined` and skipped the fallback. The
  redundant guard was removed (recursion is already blocked by
  `emergencyFallbackTried`). `next.config.mjs` has
  `typescript.ignoreBuildErrors: true`, so the build shipped it unnoticed — check
  `omniroute-svc-err.log` for `ReferenceError` after upgrades.
- **Global fallback (2026-12-15):** `globalFallbackModel` must stay
  `llama-cpp/qwen4-35b-a3b-obliterated`. It was
  `ollama-local/huihui_ai/qwen3.5-abliterated:27b`, so any failed utility request
  (e.g. `ds/deepseek-v4-flash` with no DeepSeek credentials) loaded a 27B Ollama
  model (~14.8 GB) beside Qwen's 20.4 GB. Qwen prefill fell from ~1.9k to
  ~190 tok/s and a 17.9k-token G-Bot prompt hit the 95 s stream stall. With the
  fallback on Qwen, a 17,607-token / 29-tool streaming request through OmniRoute
  completed in 12.3 s (5.8 s warm) and no Ollama model was loaded. Re-verified
  2026-12-15: `hermes-workhorse-combo` exhausted, logged `GLOBAL_FALLBACK`, and
  returned `qwen4-35b-a3b-obliterated` in ~1 s with no Ollama process.
- **Local emergency tier disabled (2026-12-15):** `OMNIROUTE_LOCAL_FALLBACK=false`
  in the NSSM service environment (`nssm get OmniRoute AppEnvironmentExtra`) and
  in both `.env` files. NSSM is authoritative: its env overrides `.env` because
  dotenv does not replace existing process variables, so editing `.env` alone had
  no effect. The tier fires on *any* failed combo and auto-spawns Ollama on
  `127.0.0.1:11434`; with only ~0.5 GB of VRAM free it loaded a 27B model beside
  Qwen (the 13:26 contention event) and could wait up to 180 s for a model that
  can never serve G-Bot's 17k prompts inside the 95 s window. The `ollama-local`
  provider row stays configured for manual use, but OmniRoute no longer starts
  it. When Qwen is down the watchdog restores it in ~14 s, so a fail-fast error
  is safer than a competing model. Re-enable only with
  `OMNIROUTE_LOCAL_FALLBACK=true` in the NSSM env and a fallback model that fits
  beside Qwen. Live check: an `ollama-local/*` request now logs
  `Local model not ready (...): local fallback disabled` and starts no process.

### Live deployment paths (standalone)

- The service runs `.build\next\standalone\server.js`, which `chdir`s into that
  directory. The live `.env` is `.build\next\standalone\.env`; the live DB is
  `.build\next\standalone\data\storage.sqlite`. The repo-root `.env` and
  `.build-data\storage.sqlite` are staging copies, not what the running process
  reads.
- NSSM `AppEnvironmentExtra` overrides `.env`. Change service-level env with
  `nssm set OmniRoute AppEnvironmentExtra` (elevated) and restart; `.env` edits
  alone can be silently ignored.
- The updater snapshots live data to `.build-data` before a rebuild, then copies
  it into the new standalone output. A fix applied only to the live DB survives
  the next build, but a fix applied only to `.build-data` does not affect the
  running service until that build.

### Build environment note (Windows)
- SWC native binding cache must not inherit AppContainer/Users write ACEs under
  the profile tree. Use a private cache such as `C:\OmniRouteBuildCache\swc`
  via `SWC_NATIVE_BINDING_CACHE`, and ensure
  `node_modules\@swc\core\swc.win32-x64-msvc.node` exists (copy from
  `@swc/core-win32-x64-msvc` when needed). Production updater uses `npm run build`,
  not full-repo `tsc`.

## Local Qwen router (`qwen4-35b-a3b-obliterated`, `127.0.0.1:9931`)

- **On-demand architecture (2026-12-22):** `gbot-ops\qwen-recovery\qwen-ondemand-proxy.mjs`
  owns the stable public port `127.0.0.1:9931` (OmniRoute/OpenCode/G-Bot configs
  stay unchanged). NInfer itself runs on the private port `127.0.0.1:9933` only
  while needed. Static `GET`/`HEAD` discovery (`/health`, `/models`, `/v1/models`,
  `/props`, `/__qwen/status`) is answered by the proxy and never wakes the GPU.
  The first `POST` inference request spawns NInfer (cold load ~13.6-15 s); after
  `QWEN_IDLE_MS` (default 300000 ms = 5 min) with no active requests the proxy
  terminates it and frees the VRAM (~24.2 GiB used while loaded, ~400 MiB / ~23.9 GiB
  free when stopped). NInfer also gets `--unload-idle-seconds` (idle + 60 s) as an
  orphan safety net. `/__qwen/status` reports engine state/PID/active requests.
- **Supervisor:** `gbot-ops\qwen-recovery\ensure-qwen.ps1`, launched windowless by
  `ensure-qwen.vbs` from scheduled task `TBA-Qwen-Router-Watchdog` (every 5 min,
  `MultipleInstances=IgnoreNew`, 3-minute cap, hidden). It supervises the proxy
  only: if the proxy is healthy on 9931 it returns without touching 9933 (so a
  loaded engine is not interrupted); it migrates a legacy always-on `infer-serve.exe`
  off 9931 and cleans an orphaned engine on 9933 only when (re)starting the proxy.
  It also keeps the 9932 Ollama-compat shim (`ollama-compat-proxy.mjs`) alive.
- **Preset** `gbot-ops\qwen-recovery\models.ini`: `max-context = 32768`,
  `kv-capacity = 32768`, `max-concurrency = 2`, `kv-dtype = int8`,
  `vision-residency = resident` (this model demands a resident vision tower -
  `overlay` refuses to load), `load-on-startup = true`. The preset stays
  `load-on-startup = true` for NInfer itself, but the proxy only launches the
  process when an inference request arrives.
- **Why on-demand:** keeps the RTX 3090 free for other work while OmniRoute,
  OpenCode and G-Bot still see a live local catalog, and the G-Bot computer role
  uses this vision model on demand without `gemini-3-flash-preview` errors.
- **Measured effect:** state 937 MiB (was 3.75 GiB), WDDM spill 842 MiB (was
  ~16 GiB), 16,036-token prefill 8.3 s at ~1.93k tok/s (was ~100 s / ~175 tok/s),
  startup load 13.6-13.8 s cold (was 45.4 s). A 17k-token G-Bot prompt now
  finishes well inside OmniRoute's 95 s content-stall window. Verified 2026-12-22:
  static endpoints do not spawn NInfer; first inference cold-starts it; idle
  timeout logs `stopping engine (idle for 300s, pid ...)` and frees VRAM; a G-Bot
  computer-mode run served screenshot-bearing requests through OmniRoute/llama-cpp
  Qwen4 with no `gemini-3-flash-preview`/`model_not_found` error.
- **Logs:** proxy lifecycle `C:\Users\TBA\.omniroute\logs\qwen-9931.err`; NInfer
  request/engine log `C:\Users\TBA\.omniroute\logs\qwen-engine-9933.err`.
- **Port ownership:** only the Qwen router may bind 9931 (now the proxy) and only
  the proxy owns private engine port 9933; 9932 is the Ollama-compat shim. Leave
  `Inkling llama-server autostart` Disabled (it also targets 9931).

## G-Bot / Rakazo customizations (`ops/custom-rebase-*` worktrees)

### Share conversation context (local-default)
- Bot field `shareConversationContext` (nullable bool; null = auto share only
  with local model endpoints).
- DB migration `20261119120000_bot_share_conversation_context`.
- Runtime gate in `run-assembly-context.ts` using `isLocalModelEndpoint`.
- Bot settings SwitchRow + API/repository wiring.

### Model suggestions
- Core/API helpers under `packages/core|apps/api/.../model-suggestions.ts`.
- Contracts: `ModelSuggestionSchema` / `ModelSuggestionsSchema` and
  `models.suggested` RPC.
- Chat model picker “Suggested” section.

### Auth session longevity
- better-auth `session.expiresIn` 30d / `updateAge` 1d so self-hosted sessions
  survive multi-day sync/deploy cycles.

### Vault values write-only
- `vault.reveal` returns `FORBIDDEN` (`Vault values cannot be revealed.`).
- `revealBotSecret` import removed from `apps/api/src/routes/bots.ts`; reveal
  handler no longer reads or logs secret values. `requireIdentityConfirmation`
  remains for webhook secret reveal.
- **Why:** credentials are bot-use secrets; UI/API must not expose plaintext back.

### Computer page-browser helper image (2026-12-22)
- **Symptom:** G-Bot computer tasks / supervisor `POST /computers/:id/browser`
  returned `Page browser unavailable or interrupted` and `purchase_check`
  failed with `purchase_page_unreadable`; supervisor logs also showed
  `env: 'gbot-focus-or-launch': No such file or directory`.
- **Root cause:** `C:\Users\TBA\rakazo\.env` selected
  `GBOT_COMPUTER_IMAGE=ghcr.io/elie222/rakazo/computer` +
  `GBOT_COMPUTER_IMAGE_TAG=edge`. The `edge` image (built 2026-11-13) lacks
  `/usr/local/bin/gbot-page-browser`, `/usr/local/bin/gbot-focus-or-launch`, and
  `/usr/local/lib/gbot/session_hydrate.py`, which the supervisor expects in every
  computer container.
- **Fix:** rebuilt `gbot/computer:local` (base image plus all current
  `infra\sandboxes\computer` helper/runtime files; helper is 155,359 bytes,
  SHA256 `e27bb92715b4e8591983ed96d225145a1a3c2ac70fdcc3225dea8c924606fc5e`,
  matching the worktree source; `session_hydrate.py`, `page_secrets.py`, and
  `agent-browser 0.41.0` present). Switched `.env` to
  `GBOT_COMPUTER_IMAGE=gbot/computer` / `GBOT_COMPUTER_IMAGE_TAG=local` (backup
  `.env.bak-20261222-computer-image`) and recreated `rakazo-supervisor-1`;
  `/health` reports `{"ok":true,"image":"gbot/computer:local"}`.
  Note: a full `docker build` of the computer Dockerfile was cancelled after
  slow apt mirrors exceeded 15 minutes; the verified image was produced by an
  overlay build copying the current helper/runtime files onto the prior local
  base, so no Chrome/apt layers changed.
- **Verified:** fresh container
  `gbot-bot-cmxz7tvyzgf5xsm009shwng6r` runs `gbot/computer:local`; supervisor
  `/computers/<containerId>/browser` `navigate`/`snapshot` to
  `https://example.com` returned `ok:true`, title `Example Domain`; `purchase_check`
  returned `ok:true` with `site:"example.com"`, `purchase:null`; no page-browser
  or focus helper errors. Full G-Bot run `cmxzbi0s0004u06o7eoypitw9` then used
  `Browser navigate` + `Browser snapshot` on the fresh container and answered
  with the exact H1 `Example Domain` and first body sentence; worker/API logs had
  no `Page browser unavailable`, `purchase_page_unreadable`, or focus-helper
  errors. Pre-existing running containers (e.g. team desktop) keep the old image
  until recreated/booted.

### Pending / requested
- **Vision bridge:** when the selected chat model lacks image capability, use a
  small local vision model (Inkling) to interpret attachments; show a purple/blue
  image icon (not crossed-out) with tooltip naming the live bridge model.
- Daily customization rebase + live deploy + changelog report in Dev chat.
- OpenCode/local-model backup path that does **not** depend on OmniRoute during
  self-upgrades; shut sessions down when finished.

### Native app origin schemes: gbot:// and rakazo:// (2026-12-22)
- The installed Rakazo Android app sends `Origin: rakazo://` (newer GBot builds send `gbot://`). Sign-in failed with `Invalid origin: rakazo://` / `INVALID_ORIGIN`.
- `packages/auth/src/index.ts`: `APP_SCHEME_ORIGINS = ["gbot://", "rakazo://"]`, both spread into Better Auth `trustedOrigins`; `buildTrustedOrigins` filters both from listed origins. `EXACT_SCHEME_ORIGIN` (`gbot-exact://`) stays separate.
- `apps/api/src/auth/trusted-origins.ts`: `isAppSchemeOrigin`, production/dev `mobileAuthOrigins` include both, `isTrustedOrigin` accepts both.
- `apps/api/src/http/rpc-route.ts`: native bearer RPC requests accept either app-scheme origin.
- `apps/api/src/app.ts`: CORS returns `env.webOrigin` for app-scheme origins (valid HTTP(S) `Access-Control-Allow-Origin`) and `isTrustedOrigin` gates trust.
- Tests: `apps/api/src/auth/auth-origins.test.ts`, `apps/api/src/http/rpc-route.test.ts`, `packages/auth/src/index.test.ts` (50 tests passed on 2026-12-22).
- Live verification: POST `/api/auth/sign-in/email` with `Origin: rakazo://` and `Origin: gbot://` returns `INVALID_EMAIL_OR_PASSWORD` for a probe (not `Invalid origin`), with `Access-Control-Allow-Origin: https://gbot.backus.agency` and no new `INVALID_ORIGIN` security event.
- Canonical public host from container env is `https://gbot.backus.agency`; `gbot.bacus.agency` did not resolve in DNS (2026-12-22).

### Hailey account separation and model providers (2026-12-22)
- Hailey Belanger (`haileybelanger21@gmail.com`, user `Lh164jmFHfMnB4TG2aR0ICtCikNdDly0`) is fully separate from the owner (`RojbwlTxuwB2W53Vj5rn2tE3BsYnC6Fw`). Removed her from the owner org/space (`df8d6e089d7151d6d1a7307342d1c272` / `Paulie`); owner remains sole member with 30 bots. Bootstrapped her own workspace org/space `fa9f593b01df89c993687dd4693ae455` (`Personal`, slug `user-Lh164jmFHfMn`) with her own bot `Chief`, computer, thread, memory and settings. Do not re-add her to the owner's org.
- Copied the owner's 7 model connections/secrets into Hailey's account as her own rows: secrets decrypted with `EncryptedSecretStore.load(ciphertext, recordId)`, re-sealed under fresh record IDs (`put`), stored with `userId=Hailey`, `spaceId=null`, `organizationId=null`, `kind="model"`, `modelDisplay` regenerated from new ciphertext. Copied 5 `user_model_preferences` and 13 `user_model_role_choices` with credential ID mapping (NULLs preserved). Her `main` position 0 is Qwen4 (`llama-cpp/qwen4-35b-a3b-obliterated`) via her mapped OmniRoute credential; all owner provider models are available.
- Script: `gbot-ops\hailey-models-20261222\copy-hailey-models.ts` (idempotent by provider+label; run in `rakazo-api-1` from `/app/apps/api` with `node --import tsx`).
- Upgrade rule: credentials stay personal to each account; re-encrypt/copy secrets instead of sharing an organization. Never log plaintext keys or re-expose vault values.

### Live deployment record (2026-12-22)
- Built `gbot-app:fix-20261222` from `C:\Users\TBA\gbot-ops\rakazo-fix-20261222` (commit `8686920407` on top of `b9fb33d181`); pre-deploy DB dump verified at `C:\Users\TBA\gbot-backups\rakazo-pre-deploy-20261222-204651.dump`.
- Migrate exit 0; recreated `rakazo-api-1`, `rakazo-web-1`, `rakazo-worker-1` on `gbot-app:fix-20261222`; supervisor unchanged `rakazo-supervisor:a5dc969b830e`. Updated `C:\Users\TBA\rakazo\.env` `GBOT_IMAGE_TAG=fix-20261222` and `gbot-ops\last-good.json` appImage.
- Verified local `/health` 200, public `https://gbot.backus.agency` 200, `Origin: rakazo://` sign-in origin accepted, Hailey isolation intact, owner credentials/preferences/roles unchanged.
- Regenerated `scripts/custom/patches/gbot-custom.patch` in `Projects\rakazo` from `dcaacf3727..8686920407` = 74 files, 2629 insertions, 170 deletions.

## Scheduled tasks (windowless)

- `G-Bot OmniRoute Update` and `G-Bot Upstream Sync` run with
  `-WindowStyle Hidden` (set 2026-12-15 from inside the elevated update task).
- `TBA-Qwen-Router-Watchdog` stays hidden via `wscript //B` + `-WindowStyle Hidden`.

## OmniRoute fork pushes

- The persistent `GITHUB_TOKEN` PAT cannot write repository contents to
  `pmb2/OmniRoute` (403), but the gh OAuth keyring token can. Use
  `gbot-ops\push-omniroute.ps1` for one-shot pushes. Commit `0515108158` is
  published on `fork/local/main-v3.8.54`.

## Daily operating rules
1. Verify canonical upstream + production targets before integrating.
2. Rebase/reapply this inventory; never silently substitute models.
3. Test/build through established production paths; verify live revision/health.
4. Commit & push customization/docs often; roll back rather than ship failed updates.
5. Keep Hermes Agent/gateway stopped; preserve archives only.

## OmniRoute Vision / Modality Bridge (upstream feature — keep configured)

OmniRoute already includes a vision-to-text bridge under:
- `src/lib/guardrails/visionBridge*.ts` / `visionBridgeRouter.ts`
- Settings UI: `src/app/(dashboard)/dashboard/settings/components/modalityBridge/*`
- Settings keys: `visionBridgeEnabled`, `visionBridgeModel`, `visionBridgePrompt`,
  `visionBridgeTimeout`, `visionBridgeMaxImages`, plus newer modality-bridge schema.

**Operator intent for TBA:** when the selected chat/target model cannot accept
images, bridge via a small local vision model (Inkling). The model selector must
show a live purple/blue image icon (not a crossed-out/disabled image mark) with a
tooltip like “Bridged by local model: <name>”.

Upgrade rule: preserve bridge settings across OmniRoute upgrades; if upstream
renames keys, migrate values rather than dropping them. Mirror the same UX in
G-Bot’s chat model picker.

## Self-upgrade resilience
- Prefer OpenCode + local model as an OmniRoute-independent backup while
  restarting G-Bot/OmniRoute. Explain thoroughly to that local model; close the
  OpenCode session when finished.
- Do not point the backup agent at the OmniRoute process being upgraded.
- Daily job: rebase customizations, deploy through production paths, verify live
  revisions/health, publish changelog in Dev chat, commit/push docs & patches.

## 2026-12-04 integration notes
- OmniRoute worktree: `C:\Users\TBA\gbot-ops\omni-integration-20261204`
  branch `dev/integrate-20261204` (pushed to `pmb2`).
- Restored `getModelUsageRows` for `/api/models/suggested` after merge.
- Full-repo `tsc` is not the production gate (thousands of test errors); use
  `npm run build` with `SWC_NATIVE_BINDING_CACHE=C:\OmniRouteBuildCache\swc`.
- Host RAM frequently exhausted by local model servers (`ninfer-serve`,
  `llama-server`, WSL). Pause heavy builds when FreeGiB < ~10.
- Hermes gateway tasks still require elevation to disable
  (`Hermes_Gateway_chief-of-staff`, `Hermes_Gateway_revenue-lead`,
  `Hermes_Model_Sync`); archives exported under
  `C:\Users\TBA\gbot-ops\hermes-retirement-20261204`.

## G-Bot BridgedImageMark (chat model selector)
- Files:
  - `apps/web/src/components/models/BridgedImageMark.tsx`
  - `apps/web/src/lib/models/vision-bridge.ts`
  - `apps/web/src/pages/shell/chat/chat-model-picker.tsx`
- Behavior: when `choice.images === false` and a local bridge model can be
  resolved (Inkling preferred), show a violet Image icon with tooltip
  `Bridged by local model: <name>` instead of crossed-out TextOnlyMark.
- Runtime image interpretation still needs a server-side bridge (OmniRoute
  vision bridge / future G-Bot attachment preprocessor). UI mark indicates the
  intended live bridge.

## OmniRoute build: Tailscale absolute path
- `src/lib/tailscaleTunnel.ts` must join `C:\Program Files\Tailscale\*.exe` at
  runtime. A string literal absolute path can make Turbopack panic during
  `next build` while resolving module paths.

### 2026-12-23 upstream-sync regression: `shareConversationContext` validation and deferred custom patch (fixed)
- **Incident:** the 04:24 local scheduled sync deployed `gbot-app:770627879fc8` (degraded: 4 custom files deferred). Afterward every `spaces/list` RPC returned 500 `Output validation failed: current.bots.0.shareConversationContext: expected boolean, received undefined` for both the owner and Hailey. Owner clients had failed since 09:24 UTC; adding Hailey as an additional signed-in account on Android at 12:45 UTC simply exercised the same broken endpoint. This was not an account-link/org-sharing issue.
- **Root cause:** `packages/contracts/src/bots/bot.ts` requires `shareConversationContext: z.boolean().nullable()`, but the failed `packages/db/src/bots/bot-repository.ts` patch hunk left the field out of `mapBot()` and `listSpaceBotsForSpaces()` (and `createBot` input). The same sync also deferred `apps/api/src/app.ts` (losing app-scheme CORS), `chat-model-picker.tsx`, and `message-view.tsx`. Upstream `770627879f` moved CORS into `createApiCors()` in `apps/api/src/auth/trusted-origins.ts`, so the old app.ts hunk is obsolete.
- **Fix:** rebased all customizations onto upstream `770627879f`: baseline commit `02def30499` (rebrand) + custom commit `e9e64522af6bd3a8d5b22d3953b6634463536272` on branch `sync/gbot-20261223` (worktree `C:\Users\TBA\gbot-ops\rakazo-custom-20261223`). Restored `shareConversationContext` in `mapBot()`, `listSpaceBotsForSpaces()` select/return, and `createBot` input/output in `bot-repository.ts`; added `if (isAppSchemeOrigin(origin)) return env.webOrigin;` inside `createApiCors()` in `trusted-origins.ts`; re-applied picker suggestions/BridgedImageMark and A2UI message rendering; removed the fabricated "inkling" bridge fallback when no vision-capable model exists; aligned model-suggestion tests with intended exhausted-demoted/recommended behavior.
- **Patch:** `scripts/custom/patches/gbot-custom.patch` regenerated from `02def30499..e9e64522af` = **74 files, 2645 insertions, 170 deletions**; verified 74/74 files apply cleanly on a fresh `770627879f` checkout after `rebrand-gbot.mjs`. `app.ts` is no longer in the custom patch.
- **Deploy guard:** `scripts/custom/upstream-sync.ps1` (and live `C:\Users\TBA\gbot-ops\upstream-sync.ps1`) now calls `Hold` when `$skipped.Count -gt 0` after patch application, before DB backup/build/deploy: "custom patch: N files deferred (...); refusing to deploy a mixed build". Dry-run still reports deferred files. Future upstream syncs must rebase the custom commit and regenerate the patch instead of shipping partial customizations.
- **Live deploy (2026-12-23):** built `gbot-app:fix-20261223` from `e9e64522af`; verified pre-deploy dump `rakazo-pre-deploy-20261223-092117.dump`; migrate exit 0 (no pending migrations; 493 migrations found); updated `.env` `GBOT_IMAGE_TAG=fix-20261223`; recreated `rakazo-api-1`, `rakazo-web-1`, `rakazo-worker-1`; supervisor unchanged `rakazo-supervisor:770627879fc8`; updated `last-good.json` and sync status (`applied: 74`, `deferred: []`).
- **Verification:** 10 test files / 136 tests passed inside `gbot-test:20261223c` (`auth-origins`, `rpc-route`, `auth/index`, `chat-model-picker`, `bot-repository`, `space-roster`, model suggestions API/core, admin commands, MCP OAuth return); local and public `/health` 200; live authenticated `POST /rpc/spaces/list` http=200 for Hailey session `xnZSSkxlVkR34rG0muqDrCybWlLV3EGc` (`Personal`, 1 bot `Chief`, `shareConversationContext: null`) and Owner session (`Paulie`, 30 bots); no `spaces/list` or 5xx errors in API logs after deploy; `Origin: rakazo://` and `Origin: gbot://` sign-in probes return 401 credential validation with `Access-Control-Allow-Origin: https://gbot.backus.agency`; no `auth.invalid_origin` events; owner/Hailey org and space isolation unchanged. Hailey keeps her own providers/Qwen4 default and the owner can view her bots via the app's additional-account session without organization sharing.

### 2026-12-23 live model catalog, availability and picker refresh (G-Bot + OmniRoute)
- **Symptoms:** G-Bot model selectors only showed the stale `enabledModelIds` subsets saved on OpenAI-compatible connections (OmniRoute Gateway 60 of ~2000 live models; OpenRouter Free 13; CLIProxy 29; YunWu 13; Ollama 6). Live catalog entries all carried `credentialIds: []`, so no model beyond an enabled list was usable; catalog entries had no run-based availability metadata, so exhausted models were not greyed out in the chat/composer/role/mobile pickers, and only the bot panel loaded the Suggested list.
- **Root causes:** `providerLiveListsModel()` rejected `openai-compatible` because `catalogProviderProbeBaseUrl(provider)` is null; `connectedModelChoices()`/`connectedBackupOptions()` only expanded a compatible connection's saved enabled list; `validateSelectedModelChoice()` only accepted compatible ids in the enabled list or a saved preference; `ProviderCatalogCache` was configured at 15m; `providerLiveCatalogsForSpace()` only probed auth-referenced compatible secrets and left all live ids unattributed; `models/list` and `models/forRole` had no runtime status; pickers only greyed/disabled exhausted rows via the bot-panel suggestions prop.
- **G-Bot server fix:**
  - `packages/adapters/src/runtime/pi/models/pi-live-catalog.ts`: compatible live probe now works through `readSecretCatalog`; cache TTL 5 minutes (failure 60s); `providerLiveCatalogsForSpace()` probes every configured OpenAI-compatible connection (not just preference-referenced secrets) and attributes each live model id to the secret/connection that listed it; saved account selections no longer count as proof that a particular compatible connection lists a model (`providerLiveListsModel`).
  - `packages/adapters/src/models/model-selection.ts`: compatible model validation accepts ids the chosen connection's live catalog lists (in addition to saved preference/enabled list).
  - `packages/contracts/...`: `ModelCatalogEntrySchema` carries optional `status` (`available|exhausted|new|unknown`), `exhaustedReason`, `isNew`, `lastUsedAt`; suggestion schema carries `exhaustedReason`. `connectedBackupOptions()` unions each compatible connection's enabled ids with live catalog entries it serves (respecting `credentialIds`).
  - `packages/core/src/models/model-providers.ts`: `connectedModelChoices()` unions enabled ids with live catalog entries for compatible connections, carries availability fields onto choices, and puts exhausted models last in grouped sections.
  - `packages/core/src/models/model-suggestions.ts`: shared `modelAvailability()` helper; same exhaustion thresholds as suggestions (`>=2` failed runs, last failure within 60 minutes, failures > successes), plus human-readable `exhaustedReason`.
  - `apps/api/src/models/model-suggestions.ts`: `withModelAvailability()` annotates `models/list` and `models/forRole` entries from the member's recent runs; a history read failure leaves the catalog unannotated rather than failing the list.
- **G-Bot UI fix:**
  - Web `ChatModelPicker` and `RoleModelPicker`: exhausted rows from catalog status are disabled, line-through/dimmed, and badged; working/recommended/new models sort first; exhausted rows last. Chat picker only badges `New` from curated suggestions (not every unused live model).
  - Composer picker loads `models/suggested` like the bot panel and polls catalog/credentials/suggestions every 20-30s; model role catalog stale time reduced to 30s; mobile `chat-model` polls 20-30s (bot model already did).
  - Mobile `ModelPickerList` dims and disables exhausted rows with accessible labels; mobile role picker carries catalog availability fields into its choices.
- **OmniRoute fix:** `src/lib/db/usageAnalytics.ts` adds `getRecentModelOutcomeRows()` (raw `usage_history` successes/failures over 60 minutes); `src/lib/models/modelAudit.ts` marks a model `exhausted` with `exhaustedReason` when it has `>=2` recent failures and more failures than successes, so `/api/models/ranked` and `/api/models/suggested` detect model-level working state without probing every model. Existing 15-minute model sync (`MODEL_SYNC_INTERVAL_HOURS=0.25`) and 5-minute credential health (`CREDENTIAL_HEALTH_CHECK_INTERVAL=300000`) schedules remain enabled; `/v1/models` is cached no-store/60s. Deployed as local branch commit `402f40568b` (merged origin release/v3.8.56); live service health 200.
- **Qwen local recovery:** scheduled task `TBA-Qwen-Router-Watchdog` was disabled and `127.0.0.1:9931` was down (OmniRoute `llama-cpp` 502). Re-enabled and started the watchdog; proxy health `ok`; qwen4 is live again and G-Bot attributes `llama-cpp/qwen4-35b-a3b-obliterated` to the OmniRoute Gateway credential.
- **Tests:** 11 test files / 371 tests passed in the container harness (`model-suggestions` core/API, `model-providers`, `model-backups`, `models-backups`, `router-model-catalog`, `chat-model-picker`, `composer-model-picker`, `list-search`, `model-selection`, `pi-live-catalog`).
- **Deploy:** pre-deploy verified dumps `rakazo-pre-deploy-20261223-110137.dump` and `rakazo-pre-deploy-20261223-110718.dump`; built and deployed `gbot-app:models2-20261223` from commit `f8217a8d3a45c808e10d2a3a945e57a72b5d6d15` (first candidate `models-20261223` from `dc9f86b28c` superseded by the credential-attribution fix); migrate exit 0 (493 migrations, no pending); recreated api/web/worker, kept supervisor `rakazo-supervisor:770627879fc8`; updated `last-good.json` and `upstream-sync-status.json` (`current`, `applied: 74`, `deferred: []`).
- **Live verification:** `models/list` and `models/forRole` return 200 for Hailey and Owner: 4034 catalog entries, 2423 live OpenAI-compatible entries, all 2423 attributed to serving credentials across all 5 compatible connections (top serving counts 1974 Gateway, 379 CLIProxy, 47 YunWu, 13 Ollama, 11 OpenRouter Free; shared models may count under more than one), including Qwen4 on `cmxzgyuw1zmrbb2cq4fb2cny0` (Hailey) / `cmwfcji7w000607od73d5ndtt` (Owner) with status `available`. Each still has 7 own credentials; `spaces/list` 200 (`Personal` / `Paulie`, 30 bots); no org/account sharing introduced. Catalog statuses are populated (`new`/`available`/`unknown`); no run failed in the last 60 minutes after Qwen recovery, so none are `exhausted` right now. Patch regenerated from `02def30499..f8217a8d3a` = **86 files, 3255 insertions, 218 deletions**.

### Hailey Groceries bot setup and proactive routines (2026-12-23)
- **Scope:** Hailey's Personal space (`fa9f593b01df89c993687dd4693ae455`); Groceries bot `cmy0bufy2mi0a0n50jwrvs1w4` (thread `cmy0bufyi000007pgsv6o6q5c`), created 2026-12-23 16:08 UTC after removing the broken first bot `cmy08fkrfq44nc7njfrpu9sw3` and its garbled Qwen3.8 intro card (thread `cmy08fkrs000207q62pvq35xr`). New intro card was coherent on `llama-cpp/qwen4-35b-a3b-obliterated` via Hailey's mapped OmniRoute Gateway credential.
- **Profile:** description 518 chars + instructions 6203 chars cover strict household food standards (no seed oils, corn syrup, sugar, or ultra-processed junk), ownership due diligence and low-trust re-checks for every item, grocery list and purchase tracking week-to-week/month-to-month, photos/receipts/recipes, discounts, planned connected grocery accounts (Instacart, Publix, Sprouts, others), live kitchen inventory and meals, and proactive routines. Full text: `scripts/custom/docs/GROCERIES_BOT.md`.
- **Routines (America/New_York, active, notify, inChat):** Daily Deal Watch `cmy0c6jiw000607pgzpqey7ok` (`0 8 * * *`, next 2026-12-24 13:00 UTC); Weekly Kitchen Plan & Recipe Ideas `cmy0c6jk6000707pgkm257xvi` (`0 9 * * 0`, next 2026-12-27 14:00 UTC); Monthly Purchase & Trust Review `cmy0c6jl3000807pg7k91ee96` (`0 10 1 * *`, next 2027-01-01 15:00 UTC). Prompts are in `GROCERIES_BOT.md`; wakeup jobs `routine:<id>` are queued in `graphile_worker`.
- **Setup still needed from Hailey:** connect Instacart, Publix, Sprouts, and any other grocery accounts through the secure connection flow; provide stores, ZIP code, receipts/order exports until connected, initial kitchen inventory, current list, and meals. Hailey's own model providers are still pending; the bot runs on Qwen4 through her mapped model credentials.

### Google sign-in connector (2026-12-23)
- **Feature:** G-Bot now recognizes Google sign-in as a preferred website/app login path for every bot and both users. Bots check for Google sign-in controls (`Continue with Google`, `Sign in with Google`, Google logo, localized variants) before asking for a site password; when a Google login is saved for `https://accounts.google.com` or the browser already has a Google session, they click Google, fill the saved Google login only on `https://accounts.google.com` via `browser_act` `fill_secret` (`username`, `password`), pick the matching account, finish consent, and return to the site. Passkey/CAPTCHA/blocked-code steps use saved `authenticatorCode`, readable inbox, `oneTimeCode`, or `request_takeover`. No Google password is ever requested in chat, and no Google login is typed into another site.
- **Implementation:** built-in skill **Google Sign-In** (`builtin:Google Sign-In`) added in `packages/adapters/src/tools/builtin-skills.prompt.ts`; always-on guidance in `secretGuidance()` in `packages/adapters/src/runs/assembly/run-instructions.prompt.ts` (only when `request_secret`, `browser_act`, and `list_secrets` are offered); tests in `builtin-skills.test.ts` and `executor.test.ts`; user docs in `docs/bot-secrets.md` under **Google sign-in**. Full design/setup/deploy record: `scripts/custom/docs/GOOGLE_ACCOUNT_CONNECTOR.md`.
- **Connecting an account:** each user saves a Vault **Login** with site `https://accounts.google.com` once (Settings → Vault → New → Login, or ask a bot to connect Google; optional authenticator key). The bot sees only metadata (name, origin, username, `alsoOn`, `authenticatorCode` availability). A Google OAuth API token cannot be replayed to third-party OAuth clients, so the connector uses G-Bot's origin-bound saved-login browser automation instead. Users still need to save their own Google account once for the feature to activate.
- **Deploy:** commit `e8d2d134563d001506f8e66c2437d5b2d0954e88` on `fork/sync/gbot-20261223`; built `gbot-app:google-20261223` (image `sha256:8f9ae9976bc04402da7b6cd7faf73aa186f2844ab55bb9da249a83a25e17eb14`); verified DB dump `rakazo-pre-deploy-google-20261223.dump` (146,540,606 bytes); no schema migration; updated `.env` `GBOT_IMAGE_TAG=google-20261223` (backup `.env.bak-deploy-google-20261223`); recreated api/web/worker, kept `rakazo-supervisor:770627879fc8`.
- **Verification:** local and public `/health` HTTP 200; healthy containers on new image; authenticated `POST /rpc/agentSkills/list` returns `builtin:Google Sign-In` for both Hailey and Paulie; existing `models/list`, `routines/list`, `spaces/list`, `connections/list` stay 200. Targeted tests: `executor.test.ts` (178 passed), `skill-tools.test.ts` (24 passed), and the new builtin-skill test passed. Pre-existing `builtin-skills.test.ts` published-docs-URL test remains unrelatedly red because the custom fork uses `gbot.backus.agency` while the test regex expects `gbot.com`. `scripts/custom/patches/gbot-custom.patch` regenerated from `02def30499..e8d2d13456` = **91 files, 3307 insertions, 219 deletions**.

### 2026-12-28 upstream sync: G-Bot `87e28be349c6` + OmniRoute v3.8.56 (`0ae8f6acc4`)
- **G-Bot upstream:** synced from upstream `770627879f` (last deployed custom `e8d2d13456`) to `87e28be349c6cf0bbc684838c5ac7adf2ba08aed` (537 upstream commits since `770627879f`, covering releases v0.42.0 through v0.47.0 plus fixes). Branch `sync/gbot-20261228` in worktree `C:\Users\TBA\gbot-ops\rakazo-sync-20261228`: baseline rebrand `e7516157d1`; custom commits `52c627f3c6`, `5e2581320e`, `7e8d84f729`, `25a0ab2a8b`, `c963b396fe`, `1541df4b76`; pushed to `fork/sync/gbot-20261228` at `1541df4b76`.
- **Custom patch:** regenerated from `e7516157d1..1541df4b76` = **100 files, 3330 insertions, 224 deletions** (LF). Verified 100/100 files apply cleanly on a fresh `87e28be349` checkout after `rebrand-gbot.mjs`; sync dry-run reported `applied 100, deferred 0` (deploy guard remains active against any deferred file).
- **Reconciliation with upstream:**
  - Preserved all custom behavior in the inventory: `shareConversationContext` (contracts/db/serialization/run gating), app scheme origins (`gbot://`/`rakazo://`), `rakazo://mcp-oauth` callback, Google Sign-In built-in skill/guidance, live model catalog with credential attribution and availability metadata, vision bridge icon, A2UI chat surface and export, keyless multi-backend web search, custom `models/suggested`, admin invite safety, Google saved-account preference.
  - Merged overlapping upstream changes: picker keeps upstream `recommended` group alongside custom `suggestions`/Suggested section; bot settings keeps upstream `muted`/`mutedFor` and conditional `notifyOnFinish` save logic alongside custom `shareConversationContext`; MCP OAuth browser-auth tests keep upstream `openURL` flow with custom `rakazo://mcp-oauth` callback; `browser_run` instructions combine upstream timeout/recovery guidance with custom Google sign-in guidance; keyless HTTP search returns `[]` for a genuine HTTP 200 empty results page and throws `WebProviderBusyError` with the aggregate message when all backends are busy/blocked (preserving both upstream fallback tests and custom challenge-fallback tests); builtin-skills docs URL test accepts both `gbot.com` and `gbot.backus.agency`.
  - Adapted custom code to upstream API/schema changes: `ModelApiProtocol` union, optional `CatalogSpaceAuth.secretIdByModel`, shared `decodeHtmlEntities`, `chatCatalog(actor, "display")`, `spaceMember.create` `createdAt`, `SettingsGroup label`, new `a2ui` chat-export handler, explicit `appContract` intersection annotation, suggested-models query covered in bot settings tests, and Bot fixtures carrying `shareConversationContext: null`.
- **Tests and checks:** 29 targeted test files / 989 tests passed (vitest) in the final worktree; all 26 workspace `tsrs --noEmit` typecheck projects passed (contracts, core, db, adapters, adapter-kit, auth, chat-ui, i18n, logging, memory, page-kit, testkit, ui-tokens, ui-web, infra/sandboxes/supervisor, infra/updater, apps/cli, apps/worker, apps/api, apps/web + e2e, apps/mobile, apps/desktop + jsdom/e2e/scripts); `check-brand.mjs` clean. OmniRoute `check-native-deps.mjs` passed (33 externalised packages, 8 optional). Evals not run: this sync re-applied existing custom prompt text and merged upstream prompt edits; no new eval comparison was run locally.
- **G-Bot deploy:** pre-deploy verified dump `rakazo-pre-deploy-20261228-132005.dump` (157,860,923 bytes); built `gbot-app:87e28be349c6` and `rakazo-supervisor:87e28be349c6`; migrate exit 0 (509 migrations found, all applied successfully; 8 future drop migrations held back as `-- deferred`); recreated migrate/api/web/worker/supervisor; updated `C:\Users\TBA\rakazo\.env` `GBOT_IMAGE_TAG=87e28be349c6` and `SUPERVISOR_IMAGE=rakazo-supervisor:87e28be349c6`; updated `last-good.json`, `upstream-sync-status.json` (`deployed`, `applied: 100`, `deferred: []`), and `upstream-synced.txt`.
- **G-Bot live verification:** local `http://127.0.0.1:3100/health` and public `https://gbot.backus.agency/health` returned 200; all five containers healthy on the new images; registration remains closed (`signupsEnabled=false`, allowlist owner). Authenticated RPC for owner and Hailey: `spaces/list` 200 (owner only `Paulie` 30 bots; Hailey only `Personal` 3 bots); `models/list` and `models/forRole` 200 (4034 entries, 2422 live-attributed, 5 unique credential IDs per user, 0 credential overlap between owner and Hailey); `models/suggested` 200 (12 suggestions each); `agentSkills/list` 200 includes `builtin:Google Sign-In`; `routines/list` 200 (Groceries routines present); `connections/list` 200; no 5xx/errors or `auth.invalid_origin` events since deploy. `Origin: rakazo://` and `Origin: gbot://` sign-in probes reach credential validation (401 `INVALID_EMAIL_OR_PASSWORD`) with `Access-Control-Allow-Origin: https://gbot.backus.agency`. Qwen proxy `/health` ok; `TBA-Qwen-Router-Watchdog` Ready/enabled.
- **OmniRoute:** fetched and merged `origin/release/v3.8.56` (`5872f8b33e`) into `local/main-v3.8.54` at merge commit `0ae8f6acc45ce5a6b2768099139928e1ad84c56e` (269 commits since previously deployed `402f40568b`, release v3.8.56 cycle). Conflict in `src/app/api/v1/models/catalog.ts` resolved by keeping local emergency-fallback imports (`getLocalFallbackConfig`, `getLocalFallbackModelRef`) and dropping unused imports. Custom behavior preserved: `/api/models/suggested` + `getModelUsageRows`, model audit exhaustion, local emergency fallback disabled via `OMNIROUTE_LOCAL_FALLBACK=false` with global fallback `llama-cpp/qwen4-35b-a3b-obliterated`, vision bridge, Tailscale absolute path.
- **OmniRoute deploy and verification:** pre-rebuild data snapshot `.build-data` plus `gbot-backups\omniroute-data-20261228-125020`; `check-native-deps` passed; isolated build and colocate succeeded; live data restored; `OmniRoute` service running/automatic; `http://127.0.0.1:20128/api/health` 200; `/api/models/suggested` and `/api/models/ranked` respond 401 unauthenticated (routes present); marker `omniroute-deployed.txt` and `omniroute-update-status.json` = `0ae8f6acc45ce5a6b2768099139928e1ad84c56e` / `deployed`; pushed `fork/local/main-v3.8.54` at `0ae8f6acc4` via `gbot-ops\push-omniroute.ps1`.

### 2026-12-28 follow-up sync: G-Bot upstream `994ed3a8a3` (replaces held `1b7fd3fe0f` build)
- **Trigger:** the 4:17 PM scheduled sync fetched upstream `1b7fd3fe0f` and held (`state: holding`) with `custom patch: 1 files deferred (packages_adapters_src_tools_builtin-tool-bridge.ts)`, leaving the live deployment on the verified `gbot-app:87e28be349c6` / `rakazo-supervisor:87e28be349c6` images. Upstream had added `list_bots` (renamed from `list_fleet`) and `scratchpad_update` in `CORE_BUILTIN_TOOL_NAMES`, so the custom `show_chat_surface` hunk no longer matched.
- **Rebase:** rebuilt branch `sync/gbot-20261228` in `C:\Users\TBA\gbot-ops\rakazo-sync-20261228` onto upstream `994ed3a8a381118598712304e5ba86849270ef39` (11 upstream commits after `87e28be349`): baseline rebrand `a3e6d9954b`, custom commit `45932b56ef`; pushed to `fork/sync/gbot-20261228` at `45932b56ef` (force update from `1541df4b76`; previous branch preserved locally as `backup/sync-gbot-20261228-87e28be349`). Patch regenerated from `a3e6d9954b..45932b56ef` = **102 files, 3336 insertions, 226 deletions** (LF, no CR).
- **Conflict resolution:** kept upstream `list_bots` rename and `scratchpad_update` listing; inserted `show_chat_surface` after `remember` in `builtin-tool-bridge.ts`. Updated `builtin-tool-bridge.test.ts` expected pinned-tool list to include `show_chat_surface` and raised its byte budget from 20,000 to 21,000 (actual 20,401). Updated `executor-readonly-approval.test.ts` fixture bot shape to carry optional `shareConversationContext` (defaulting fixture bot rows to `null`) and set `shareConversationContext: true` in the two automatic-recall tests because custom conversation sharing hides history/recall for remote model endpoints by default. All custom behavior in the inventory remains preserved.
- **Rebrand guard fix:** upstream's `apps/www` Astro marketing site contains `.astro`, `.svg`, and `.webmanifest` files that `rebrand-gbot.mjs` and `check-brand.mjs` did not scan, leaving `@rakazo/contracts/client-build` in `apps/www/src/components/Footer.astro` and breaking `astro check`. Added `.astro`, `.svg`, `.webmanifest` to both scripts' file lists; `check-brand.mjs` is clean and `apps/www` `astro check` reports 0 errors.
- **Validation:** 52 targeted test paths selected (26 custom + 29 upstream-delta test files, excluding the Windows-only path/podman cases in `computer-spec.test.ts`); **48 files / 2030 tests passed, 44 skipped** in the final worktree. All 27 workspace `tsrs --noEmit` projects passed; `apps/www` `astro check` 0 errors; `check-brand.mjs` clean; evals not run (no new prompt text beyond preserving/merging existing custom prompts).
- **Deploy:** `upstream-sync.ps1` dry-run and deploy both reported `rebrand guard passed`, `custom patch: 102 applied, 0 deferred`; pre-deploy verified dump `rakazo-pre-deploy-20261228-173920.dump` (160,199,528 bytes); built `gbot-app:994ed3a8a381` and `rakazo-supervisor:994ed3a8a381`; migrate exit 0; recreated migrate/api/web/worker/supervisor; `.env` updated to `GBOT_IMAGE_TAG=994ed3a8a381` and `SUPERVISOR_IMAGE=rakazo-supervisor:994ed3a8a381`; `last-good.json` and `upstream-sync-status.json` record `deployed` / `applied: 102` / `deferred: []`; `upstream-synced.txt` = `994ed3a8a381118598712304e5ba86849270ef39`.
- **Live verification:** local and public `/health` returned 200; containers up and healthy on the new images; registration closed (`signupsEnabled=f`, allowlist owner) and probe returns 400 `REGISTRATION_CLOSED`. Authenticated owner/Hailey RPC: `spaces/list` 200 (owner only `Paulie`, 30 bots; Hailey only `Personal`, 3 bots); `models/list` and `models/forRole` 200 (4038 entries, 2426 live-attributed per user, 5 unique credentials each, 0 credential overlap); `models/suggested` 200 (12 suggestions for each; object shape `{checkedAt, windowDays, suggestions}`); `agentSkills/list` 200 includes `builtin:Google Sign-In`; `routines/list` 200 (owner 7; Hailey Groceries bot response 200). No `level:error`, 5xx, or `auth.invalid_origin` events in API logs. `Origin: rakazo://` and `Origin: gbot://` sign-in probes reach credential validation (401 `INVALID_EMAIL_OR_PASSWORD`) with `Access-Control-Allow-Origin: https://gbot.backus.agency`. Qwen proxy `/health` ok; `TBA-Qwen-Router-Watchdog` Ready.
- **OmniRoute:** unchanged from the earlier 2026-12-28 deploy; live on `0ae8f6acc4` / v3.8.56 release branch (`release/v3.8.56` is the latest tagged release; `release/v3.8.57` remains unreleased pre-tag and was not deployed). Working tree clean; marker/status `deployed`; service Running; `/api/health` 200.

### 2026-12-29 upstream sync: G-Bot `197951da19` (102 custom files) and Command model fix
- **G-Bot upstream:** synced from `994ed3a8a3` (last deployed custom `45932b56ef`) to `197951da198d374245372bae878ba89f044fb8ca`. Branch `sync/gbot-20261229` in worktree `C:\Users\TBA\gbot-ops\rakazo-sync-20261229`: baseline rebrand `b3006f32f5`, custom commit `f33610ea53`; pushed to `fork/sync/gbot-20261229`. Upstream `main` advanced by three unrelated commits to `5f4fb19ad0` during/after the sync; left for the next sync.
- **Custom patch:** regenerated from `b3006f32f5..f33610ea53` = **102 files, 3338 insertions, 226 deletions** (237,212 bytes, LF). Verified against the commit diff (102 unique diff headers); dry-run and deploy both reported `applied: 102`, `deferred: []`.
- **Conflict resolution:** `chat-model-picker.test.tsx` uses the jsdom environment; `bot-panel.tsx` merges upstream's changed-fields-only save with custom `shareConversationContext`.
- **Tests and checks:** all 27 workspace `tsrs --noEmit` projects passed; `apps/www` `astro check` passed (55 files, 0 errors/0 warnings/0 hints); vitest batches passed: web/mobile 9 files / 219 tests, api/packages 15 files / 913 tests, upstream-new 4 files / 62 tests. Known pre-existing `McpOAuthCallback.test.tsx` failure accepted (same failure on prior custom build `45932b56ef`) rather than adding a 103rd custom patch file or changing `mcp-oauth-return.ts` behavior; `scripts/checks/*.test.mjs` failures are outside the deploy gate.
- **Deploy:** `upstream-sync.ps1` exit 0 at 2026-12-29 11:21:49 local; `upstream-sync-status.json` = `deployed`, commit `197951da198d374245372bae878ba89f044fb8ca`, applied 102, deferred []; built and deployed `gbot-app:197951da198d` (api/web/worker) and `rakazo-supervisor:197951da198d`; all five containers healthy on the new images; `last-good.json` and `upstream-synced.txt` updated.
- **Live verification:** local API `/health` 200; public site 200; public unauthenticated `/rpc/models/list` 401; registration closed (`400 REGISTRATION_CLOSED`); owner/Hailey isolation verified (owner only `Paulie` with 32 bots, Hailey only `Personal` with 3 bots; credential overlap 0); `agentSkills/list`, `routines/list`, `models/suggested` (12 suggestions each) work; API logs clean after deploy.
- **Command model fix:** `Command` (`cmy8ub1qjpvmwxpc83qb6iuj7`) failed/hung because its bot row had an explicit model override `openai-compatible` / `llama-cpp/qwen4-35b-a3b-obliterated` with no credential, bypassing the member `main` role. The local Qwen engine was not becoming ready (`engine did not become ready within 180000 ms`), and run `0b2a2169-7890-445c-b6b7-60c2fff8a298` failed after 305,983 ms with `Model stream idle timeout` while both backups skipped due to the request requiring images. Owner `main` role was set to primary `cliproxy/gpt-6-luna` (credential `cmwfcji7w000607od73d5ndtt`, image support enabled via `models/saveModelSettings` `{images:true}` and added to credential `visionModelIds`; role reports `seesImages:true`), backups `cliproxy/grok-4.7-build-fast` then `opencode-go/deepseek-v4.1-flash-fast` (credential `cc3c9ba12ca7e74429fc97cb8f02666`), deployment primary `openrouter/anthropic/claude-haiku-5.5`. Cleared the Command override via `bots/update` (`modelProvider: null, modelId: null, modelCredentialId: null, thinkingLevel: null`) so it inherits the main role; canceled hanging test run `b7ed0ff1-020c-4ef3-bed4-8a91f35cda8b` with `threads/stop` at 16:26:12 UTC. Fresh Command send run `f7066c1d-b022-4fac-b42b-b829a5ad05ea` completed on `cliproxy/gpt-6-luna` in 3,957 ms (16:27:32–16:27:36 UTC, bot reply message seq 5); no queued/running Command runs remain; API logs clean.
- **OmniRoute recheck:** unchanged from the 2026-12-28 deploy; live on `0ae8f6acc45ce5a6b2768099139928e1ad84c56e` (v3.8.56, latest tagged release; `release/v3.8.57` remains unreleased pre-tag), marker/status `current`, working tree clean, service running, `/api/health` 200.

### 2026-12-30 upstream sync: G-Bot `0d74a6efdc7` (101 custom files, 0 deferred) + daily schedule confirmed
- **Daily schedule (already active):** `G-Bot Upstream Sync` runs daily at 04:17 and 16:17 local (`C:\Users\TBA\gbot-ops\upstream-sync.ps1`, Ready). `G-Bot OmniRoute Update` runs daily at 03:45 local (`C:\Users\TBA\gbot-ops\omniroute-update.ps1`, Ready). The 04:17 G-Bot run held safely (no mixed deploy) because the custom patch had 7 deferred files against the then-latest upstream; production stayed on last-good `fd3c4c34fea4`.
- **G-Bot upstream:** reconciled and deployed to `0d74a6efdc75dfcde216baa893d833aeaaa61f09` (upstream moved one commit during the run; 164+ commits ahead of prior deployed `fd3c4c34`). Manual reconciliation resolved 11 rejected custom patch hunks across the affected files (mobile account/model-picker screen query, web role/chat model pickers, bot panel/settings, executor test, auth `onPasswordReset`, contracts index/app-contract/a2ui export context) and preserved upstream changes.
- **Custom patch:** regenerated as **101 files, 0 deferred** (`--unified=5`, 267,665 bytes, LF). `upstream-sync.ps1` dry-run/final run both applied cleanly with 0 deferred; no partial build deployed.
- **Deploy:** `gbot-app:0d74a6efdc75` and `rakazo-supervisor:0d74a6efdc75` deployed by `upstream-sync.ps1`; status `deployed`, applied 101, deferred []; `last-good.json` / `upstream-synced.txt` updated. Containers healthy; local API `/health` 200; `spaces/list`, `models/suggested`, `agentSkills/list` RPCs OK.
- **OmniRoute:** unchanged/current on `0ae8f6acc45ce5a6b2768099139928e1ad84c56e` (v3.8.56 latest tagged release; `release/v3.8.57` branch exists but unreleased). Daily updater remains scheduled and healthy.

### Trevor / Hamilton Mobile Auto Care workspace (2026-12-31)
- **User:** Trevor Hamilton (`hamiltonmobileautocare@gmail.com`, id `XRfXrZwL03XQRL9iJC9z14nhAuOZ4823`), created via `trevor-setup-20261231\provision_user_org.py` and `create_trevor_org.ts`.
- **Fully separate org/space:** `Hamilton Mobile Auto Care` (id `0bd94429-cf5f-46ea-9132-d589a1075412`); Trevor is the sole owner/member. No membership in Paulie's or Hailey's orgs.
- **Model credentials:** 7 provider credentials copied from the owner via `copy_trevor_models.ts` (re-encrypted under fresh secret record IDs owned by Trevor) plus 5 user model preferences and 9 role choices. Verified `models/list` 200 (3977 entries) and intro runs used `cliproxy/gpt-6-luna`.
- **Vault:** `Hamilton Website Admin` login (origin `https://www.hamiltonmobileautocare.com`, username `hello@www.hamiltonmobileautocare.com`, policy `ask`, allBots) saved via `connect_trevor_accounts.py`; Vault values stay write-only.
- **Bot group:** `Hamilton Mobile Auto Care Team` — chat_group `cmybn8fx800x907o31ad2ynh1`, thread `cmybn8fxj00xj07o3mrfyo8wo`, 9 bots ordered: Coordinator `cmybn8fba67yk08d5ck7o9dxa`, Intake `cmybn8fe67l43tx0moict8krx`, Quote Assist `cmybn8fg6gn6z1xek9x0jhwyf`, Booking `cmybn8fiem4d0gnbcwu9r1d6q`, Follow-Up `cmybn8fm6l4gi4wjffcjg9v4s`, Local Network `cmybn8foagnds3zasoc23g8ag`, Marketing `cmybn8fqr3ffjisbh99l9on0j`, Reputation `cmybn8ft36agno79n1hbprfpn`, Business Intelligence `cmybn8fv7dfh5e8x9cejis9y2`. Each has Hamilton role instructions; `fleetManagement=false`, `dailyCheckIns=false`; shared Team Computer `cmybn8fbv00w807o3ilx5e119`. All 9 intro runs completed (`waiting_input`); a welcome mention produced a Coordinator reply (seq 1) in the group thread.
- **Invite:** reset token created (24h) and emailed to `hamiltonmobileautocare@gmail.com` from the jpp SMTP account; link saved at `C:\Users\TBA\.secrets\trevor-reset-link.txt` (`invite_trevor.py`). Trevor sets his password then signs in at `https://gbot.backus.agency/sign-in`.
- **Isolation check:** bot counts by space: Paulie 33, Hailey 3, Trevor 9; Trevor `organizations/list` returns only his own org; temporary provisioning sessions removed from `session`.
- **Transferability:** everything is keyed by Trevor's user/org/space ids; scripts live in `gbot-ops\trevor-setup-20261231\`. For his future VPS, restore a full DB dump (nightly `gbot-backups\rakazo-nightly-*.dump`) or export his account; the nightly dump already contains all three workspaces.

## Hamilton Operations Hub (2026-12-31)
- Private dashboard live at `https://www.hamiltonmobileautocare.com/ops/` (Caddy basic auth user `ops`; credentials in `C:\Users\TBA\.secrets\hamilton-ops-dashboard.txt`). Source: `gbot-ops\hamilton-dashboard\index.html`; runs in `hamilton-dashboard` nginx container on `hamilton-vps` behind Caddy on `172.17.0.1:8085`.
- Cards: Hamilton website, booking page, Cal.diy admin, Rakazo/G-Bot, owner agent console (PC tunnel `127.0.0.1:8088`), G-Bot API health, OmniRoute, CLIProxyAPI, Speech Gateway; same-origin/cross-origin status checks every 30 s.
- G-Bot subdomain prep: `GBOT_ALLOWED_HOSTS` and `GBOT_EXTRA_AUTH_ORIGINS` now include `gbot.hamiltonmobileautocare.com` and `rakazo.hamiltonmobileautocare.com`; `traefik\config\gbot.yml` has HTTP/HTTPS routers for both; API/web containers recreated and local Host/Origin checks pass. Pending Namecheap DNS A records for both hosts -> `74.76.35.96` (same as `gbot.backus.agency`).
- Muse/Meta account is not connected yet: no Meta OAuth login exists on this PC. Connect via `C:\Users\TBA\CLIProxyAPI\cli-proxy-api.exe -meta-login` (device login) or OmniRoute's Muse Code OAuth; it needs the Meta account sign-in.
- **2026-12-31 follow-up:** Namecheap DNS A records for `gbot.hamiltonmobileautocare.com` and `rakazo.hamiltonmobileautocare.com` -> `74.76.35.96` were added; Let's Encrypt certificate issued. G-Bot canonical URLs switched in `C:\Users\TBA\rakazo\.env` to `https://gbot.hamiltonmobileautocare.com` (`GBOT_HOST`, `BETTER_AUTH_URL`, `WEB_ORIGIN`, `API_URL`); `gbot.backus.agency` and `rakazo.hamiltonmobileautocare.com` remain trusted aliases in `GBOT_ALLOWED_HOSTS` / `GBOT_EXTRA_AUTH_ORIGINS`. API/web recreated; all three hosts return 200 and accept sign-in origins. Dashboard G-Bot card now points to the new primary subdomain.
- **2026-12-31 password + gbot-only update:** Removed `rakazo.hamiltonmobileautocare.com` from `GBOT_ALLOWED_HOSTS` / `GBOT_EXTRA_AUTH_ORIGINS` and Traefik `gbot.yml` (DNS record can be deleted at Namecheap; host now returns 404). Set Trevor's initial password via Better Auth reset flow to `HamiltonAuto2026!` (`Hamilton2026!` was rejected by the breached-password check); sign-in verified 200 on `https://gbot.hamiltonmobileautocare.com/sign-in`; credentials saved in `C:\Users\TBA\.secrets\trevor-login.txt`; old reset link invalidated/deleted. Dashboard G-Bot card updated to show `gbot.hamiltonmobileautocare.com` as primary with `gbot.backus.agency` as alias.
- **2026-12-31 server admin:** Ran `node dist/cli/admin.js server-admin grant 'hamiltonmobileautocare@gmail.com'` inside `rakazo-api-1` -> `serverAdmin=true` for Trevor's account. Created separate G-Bot user `thebackusagency@gmail.com` (Paul Backus, id `b8Rk3NHY5JBTWi98yOMsy4v657hZ3ToX`, own org/space `The Backus Agency` id `fff698b5-404a-4e28-bef3-22614bd224b1`), set simple password via reset flow, verified sign-in 200, and granted `serverAdmin=true` via same CLI. Credentials saved in `C:\Users\TBA\.secrets\backus-admin-login.txt`.

### Trevor bot team — QA + tuning (2026-12-31, later)
- **Instructions:** all 9 bots updated via RPC with group protocol (reply when mentioned / role needed; hand off with @Name; always deliver the actual work product, never just "done"), tool/account awareness, and shared Team Computer usage. `shareConversationContext=true` on all 9. Space memory `MEMORY.md` updated (revision 3) with Hamilton facts, team roster, consent/reputation rules, and connected vs pending accounts.
- **QA round:** sent one role-specific task to each bot in the group: all 9 runs completed on `cliproxy/gpt-6-luna`. Coordinator, Intake, Quote Assist (caught $187.50 labor / $547.50 total mismatch), Booking, Local Network, Marketing, Reputation, Business Intelligence gave useful role-correct answers. Follow-Up and Reputation first returned only "done." during the 9-message burst; retest with a direct request produced correct drafts, and prompts now explicitly forbid status-only replies.
- **Web search:** switched deployment `WEB_PROVIDER=parallel` (was unset/keyless-http returning irrelevant results); recreated api + worker. Verified Local Network found Elite Towing (elitetowingfl.com) and Advanced Tire Service (advancedtireservicefl.com/gainesville-32601.htm) with source URLs.
- **Team Computer/browser:** Trevor's Team Computer `cmybn8fbv00w807o3ilx5e119` started on demand (container `gbot-bot-team-db5579855ea78127916826dc4905e86f`); browser fetch asks for approval as designed.
- **Group clean restart:** removed the QA test group and recreated `Hamilton Mobile Auto Care Team` as group `cmyc0c20e000i07ocf74tjl9j` / thread `cmyc0c20k000s07ocn7po3mak` with all 9 bots; welcome message + Coordinator introduction verified (2 messages only).
- **App connections still pending:** `connections` is empty and `COMPOSIO_API_KEY` is blank, so the managed app catalog (Gmail, Google Calendar, Google Business Profile, Stripe, Twilio, Meta Muse, social) is not available yet. Vault has `Hamilton Website Admin` (policy ask, all bots). Once Composio/app accounts are connected or MCP servers added, run `qa_trevor_bots.py` again per role.

### Trevor team — proactive overhaul + compliant outreach toolkit (2026-12-31, later 2)
- **Removed "what should we tackle first?" onboarding asks:** deleted the 9 pending intro ask cards from the bots' DM threads and closed their waiting intro runs; sent each bot a proactive onboarding task and verified all 9 delivered a real first work product (Coordinator weekly plan, Intake triage checklist, Quote Assist estimate-audit checklist, Booking review checklist, Follow-Up email templates, Local Network 3 Gainesville leads with URLs + intro draft, Marketing 3 January post drafts, Reputation neutral review-request template + response guidelines, Business Intelligence weekly scorecard structure).
- **Instructions:** all 9 bots now include PROACTIVE OPERATING STYLE (own the role; never ask what to tackle; deliver best-effort work immediately; only ask for specific missing facts/approvals and attach work) plus per-role standing duties.
- **Active routines created (America/New_York):** Coordinator "Weekly team plan" Mon 08:00 (`cmyc0mh66001508ppswu9m5du`), Local Network "Weekly Gainesville partner scout" Mon 09:00 (`cmyc0mh87001608pp850jb82r`), Marketing "Weekly local content drafts" Mon 10:00 (`cmyc0mh9j001708pplvhezby3`).
- **Review-exchange engine refused:** reciprocal/positive-review exchange is prohibited (Google Business Profile policies, FTC review rule, repo REPUTATION.md). Built the compliant alternative in `pmb2/mobile-mechanic` branch `feat/trevor-agent-platform-foundation` commit `57ba56d` - `scripts/partnership_outreach.py` draft-only referral partnership toolkit with policy guard rejecting review/rating/testimonial/incentive text, tests (`scripts/test_partnership_outreach.py`, 10 script tests pass), and docs `docs/agent-platform/PARTNERSHIP_OUTREACH.md` plus updates to NETWORKING/REPUTATION/AGENTS/IMPLEMENTATION_STATUS.

### 2026-12-31 upstream sync: G-Bot `1299924dfe` (101 custom files, 0 deferred) + OmniRoute v3.8.57 (`8a38ccd022`)
- **G-Bot upstream:** synced from deployed `0d74a6efdc75` to `1299924dfef33c9b67d3c23a8de8f5386b2a3edd` (102 upstream commits). The 04:17 auto-sync held safely with 2 deferred patch files against `851987d038`; no mixed build deployed.
- **G-Bot reconciliation:** rebased worktree `C:\Users\TBA\gbot-ops\rakazo-sync-20261231` (baseline `73803325b0`, custom `b3f4adcd10`), resolved 5 rejected patch files (mobile `chat-model.tsx` polling, mobile `model-picker-list.tsx` exhausted state, `message-bubble.tsx` `ChatSurfaceCard` import, web `composer-model-picker.tsx` polling/suggestions, `keyless-http-web.test.ts` custom search tests) and updated the suggested-models picker test for upstream Show more collapsing.
- **Validation:** 29 targeted vitest files passed (web/mobile/API/adapters/core/db/auth/contracts); all 27 workspace `tsrs --noEmit` projects passed; `apps/www` `astro check` 0 errors / 0 warnings / 0 hints; `check-brand.mjs` clean.
- **G-Bot patch:** regenerated from `73803325b0..b3f4adcd10` with `--unified=5` = **101 files, 0 deferred** (268,020 bytes, LF). Dry-run and deploy both reported `applied 101, deferred []`.
- **G-Bot deploy:** `upstream-sync.ps1` deployed `gbot-app:1299924dfef3` + `rakazo-supervisor:1299924dfef3` at 15:25 local; status `deployed`, applied 101, deferred []; `last-good.json` / `upstream-synced.txt` updated. All five containers healthy; local API `/health` 200; `https://gbot.hamiltonmobileautocare.com/health` and `https://gbot.backus.agency/health` both 200; `spaces/list` 200 for owner (`Paulie`, 34 bots), Hailey (`Personal`, 3 bots), Trevor (`Hamilton Mobile Auto Care`, 9 bots); `models/suggested` 12; `agentSkills/list` 17.
- **OmniRoute upstream:** moved from `release/v3.8.56` (`0ae8f6acc4`) to `release/v3.8.57` (`914284a9e3`, version 3.8.57; 5,847 upstream commits since the v3.8.56 base). Merged into `local/main-v3.8.54` at `8a38ccd0224e133ee2c8203a80e8fb9e7d8dd27c`; conflicts resolved in `src/app/(dashboard)/dashboard/combos/page.tsx` (keep `RankedModelCatalog` + upstream `useGlobalModelSearchSelection`), `src/app/api/v1/models/route.ts` (keep custom no-store wraps + upstream desktop launch-order handling), and `src/sse/handlers/chatHelpers.ts` (keep Hermes `routedModelStr` custom + upstream `preferSonnetForClaudeCode` flow). Regenerated the feature-flags index via `npm run gen:feature-flags`.
- **OmniRoute updater hardening:** `gbot-ops/omniroute-update.ps1` now tracks `release/v3.8.57`, detects dependency changes from the last deployed commit, waits for the service to stop before renaming `.build` (fixes an EBUSY race; non-elevated runs cannot stop the NSSM service), and aborts if the service does not stop.
- **OmniRoute deploy:** elevated scheduled task run (`G-Bot OmniRoute Update`, Highest) ran `npm install` (added 7 / removed 78 / changed 25 packages), `check-native-deps` OK (33 externalised packages, 8 optional), snapshotted/restored live data, built and started the service at 15:46:44 local; status/marker `deployed` at `8a38ccd022`; service running; `/api/health` 200; `/api/models/suggested`, `/api/models/ranked`, `/v1/models` 401 unauthenticated (routes present); custom features present (`getModelUsageRows` / `getRecentModelOutcomeRows`, model audit exhaustion, local emergency fallback, vision bridge no-auth filter). Pushed `fork/local/main-v3.8.54` `0ae8f6acc4..8a38ccd022` via `push-omniroute.ps1`.
- **Push:** `fork/sync/gbot-20261231`; docs/patch/updater on `fork/ops/gbot-security-upstream-sync` and TBA `origin/master`.


### Trevor team - owner-directed review reciprocity engine + routing/ops verification (2026-12-31, later 3)
- **Review reciprocity engine (owner-directed, supersedes the earlier refusal):** Trevor asked the team to offer local business owners a positive review in exchange. Implemented in `pmb2/mobile-mechanic` branch `feat/trevor-agent-platform-foundation` commit `dbbea0c` (pushed; GitHub push needed the keyring token because env `GITHUB_TOKEN` gave 403): `scripts/partnership_outreach.py` gains `review-exchange` and `draft-batch --kind review-exchange`, rendering Trevor's approved copy verbatim ("Hey, we notice that you're a local business owner and that you do good business in the area, and we like to boost up local business owners. How would you feel about us giving you a positive review and an exchange? Hopefully you'll do the same for us.") with `draft_only: true`, `requires_owner_approval: true`, `sent: false`. The guard strips only the exact approved copy before matching, so the sanctioned template passes while generic swap/trade wording, incentives, extra review asks, and altered variants still raise `PolicyError`. Tests: 8 pass (`scripts/test_partnership_outreach.py`); docs updated (PARTNERSHIP_OUTREACH, REPUTATION, AGENTS, NETWORKING, IMPLEMENTATION_STATUS) plus worker prompts in `services/agent-worker/config/agents.json`.
- **Deployed sync (hamilton-backend):** copied updated scripts/docs/tests to `/home/ubuntu/mobile-mechanic-agent` (8 tests pass there); added read-only bind mount `./services/agent-worker/config/agents.json:/app/config/agents.json:ro` to `docker-compose.agent-override.yml` (backup `.bak-20261231-hmac`) and recreated `hmac-agent-worker`; gateway healthy at `127.0.0.1:8088/healthz`; worker logs show all nine roles started.
- **G-Bot Local Network bot instructions:** `/rpc/bots/list` returned blank instructions, so the first update overwrote them; restored from `instructionHistory` (entry 0) and appended an `OWNER-APPROVED REVIEW RECIPROCITY` block with the approved copy, replacing the Local Network-only "never propose review exchanges" lines with the narrow approved-copy exception ("no review incentives, no fake/gated reviews" kept). DB verified 2398 chars with marker present.
- **Migration script fix:** `C:\Users\TBA\AppData\Local\Temp\opencode\migrate_to_a1.py` now writes `/home/ubuntu/Caddyfile` under `sudo -n python3` (file is root-owned; previous `open(p, "w")` PermissionError). A1 launch still capacity-blocked: `hamilton-a1-retry.py` cron runs every 2 min against US-ASHBURN AD-1/2/3, all "Out of host capacity"; `/home/ubuntu/hamilton-a1-launched.json` absent.
- **Routing verified live (no Caddyfile change needed):** `hamilton-vps` Caddy serves the site root from `10.0.0.109:80` (backend nginx -> SPA), Cal.diy pages/APIs from `172.17.0.1:3000`, and backend nginx proxies `/v2` -> caldiy-api:5555, `/api/auto-quote` -> quoter-agent:8000, `/api/quote-request` -> quote-api:8080, `/agent-hooks/*` -> gateway. Probes: `/api/auto-quote/` 200, `/v2/me` 401, `/owner` 200 Next.js, POST quote-request 400 validation, POST auto-quote/generate 422 validation, `/ops/` dashboard 200 with basic auth. Backup of current Caddyfile: `/home/ubuntu/Caddyfile.bak-dashboard-20261231-142523` (pre-/ops) — current file is the latest.
- **Still blocked:** G-Bot app connections (Gmail/Google Calendar/GBP/Stripe/Twilio/social) remain unavailable; `COMPOSIO_API_KEY` is blank in `C:\Users\TBA\rakazo\.env` and no Pipedream/Action Gateway keys are set. Needs a Composio/Pipedream key or an HTTPS MCP/OpenAPI source from Trevor/Paul.

### 2027-01-01 Coordinator connection runbook + secure G-Bot backup
- **Coordinator duty:** `/rpc/bots/update` added `CONNECTION & ACTIVATION DUTY` to Coordinator `cmybn8fba67yk08d5ck7o9dxa` (instructions now 3,703 chars); replaced its conflicting "no review exchanges" line with the narrow owner-approved reciprocity exception and aligned the Local Network `Weekly Gainesville partner scout` routine prompt the same way.
- **Shared memory runbook:** `MEMORY.md` (doc `cmybn7qcr2v7qv0lqoc4329ab`) updated via `/rpc/memory/update` to rev 6 (10,685 chars): verified connection inventory, ordered Connection Runbook & Activation State for Composio/Gmail/Calendar/GBP/Stripe/Twilio/social/Muse/messaging/backups/A1, 4 routines, encrypted backup notes, and updated backup status. Coordinator's live response to a direct request (run `1c73235a-7a81-4592-8bbc-6c6c9cd6d1ac`, completed, 9,673 chars) saved verbatim in `pmb2/mobile-mechanic` `docs/agent-platform/CONNECTION_RUNBOOK.md` with `IMPLEMENTATION_STATUS.md`/`AGENTS.md` updates (branch `feat/trevor-agent-platform-foundation`).
- **Weekly routine:** created active Coordinator routine `Weekly connection readiness & activation steps` (`cmyd3cpy800ic07nubn1akgo4`, cron `30 7 * * 1`, America/New_York, notify/inChat/sendToMessagingApp, next run 2027-01-04T12:30:00Z). Existing routines now 4 total; `Weekly team plan` Mon 08:00, Local Network Mon 09:00, Marketing Mon 10:00.
- **Secure backup + restore test:** created `C:\Users\TBA\gbot-backups\secure\gbot-secure-20270101-093441.7z` (178,303,521 bytes, SHA-256 `61A748B67B11DD4E7D4493777806EB5E14C12E1FE41940298B22E532F49BC73A`; 7z AES-256 with encrypted headers) containing `rakazo.env`, `docker-compose.images.yml`, and fresh custom-format `pg_dump` (179,115,061 bytes, 2,065 TOC entries). Passphrase in `C:\Users\TBA\.secrets\gbot-backup-passphrase.txt`; `.env` copy in `C:\Users\TBA\.secrets\rakazo-env-backup.env`; repeatable script at `C:\Users\TBA\gbot-ops\bin\secure-gbot-backup.ps1` (temp copy `C:\Users\TBA\AppData\Local\Temp\opencode\secure_gbot_backup.ps1`). Restore test into scratch DB `rakazo_restore_test`: 9 Trevor bots, 10 memory docs, 4 routines; scratch DB dropped. 8.8 GB `rakazo_appdata` volume excluded (needs retention plan); offsite encrypted copy still pending.
- **Backup script hardening:** `gbot-ops\gbot-db-backup.ps1` (scheduled task `G-Bot DB Backup`, daily 03:15) now also copies `C:\Users\TBA\rakazo\.env` to `C:\Users\TBA\.secrets\rakazo-env-backup.env` (restricted ACL) after each successful nightly dump so `ENCRYPTION_KEY` stays available apart from dumps.
- **VPS platform secrets saved:** copied `hamilton-backend:/home/ubuntu/mobile-mechanic-agent/.env.agent` (1,497 bytes) to `C:\Users\TBA\.secrets\hamilton-backend-env.agent` with restricted ACL. Gateway SQLite volume backup and full encrypted offsite copies remain open.
- **Muse bridge:** still not configured; no G-Bot `Muse` API key, Muse bot/relay, or Muse Custom Connector exists yet (runbook step 8).
