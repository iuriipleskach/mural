# On-Device & Hybrid Conversation Improvements Roadmap

- **Status**: Proposed / Backlog
- **Baseline**: `main` at [`d855039`](https://github.com/iuriipleskach/mural/commit/d855039) (PR #14 — stabilized multi-turn `FoundationModels` sessions, `AFMExecutionGate`, decoupled spoken reply vs. `AFMCorrectionCheck`, and post-session `FinalAssessmentQueue`)
- **Related ADR**: [`0001-on-device-parlo-engine-with-gemini-ukrainian-helpers.md`](adr/0001-on-device-parlo-engine-with-gemini-ukrainian-helpers.md)

This document captures potential next-step improvements for Mural's iOS conversation engine, organized into three independent tracks. Track 1 and Track 2 build directly on the existing `RoleplayModelProviding` and `OnDeviceParloTransport` seams with zero binary bloat; Track 3 is an exploratory path if deeper offline conversational capability is needed beyond Apple `FoundationModels`.

---

## Track 1: Optional Online Gemini Roleplay Routing

### Motivation
Mural already uses `gemini-2.5-flash` via Google Gemini REST (`APIClient.swift`) for Ukrainian meaning subtitles and word lookups whenever a user-supplied Gemini API key exists in Keychain (`CredentialStore.hasKey`). When the device is online and a key is configured, routing conversation turns to `gemini-2.5-flash` (while keeping Apple `FoundationModels` as the automatic offline / no-key fallback) provides:
- Larger effective context window and stronger long-horizon persona/topic memory than the 4,096-token on-device `SystemLanguageModel`.
- Higher-nuance, less repetitive tutoring across 15+ turn sessions.
- Zero new dependencies or app-size overhead.

### Architecture & Seams
- **Provider Seam**: Implement a `GeminiRoleplayModelProvider` conforming to `RoleplayModelProviding` (`apps/ios/Core/RoleplayModelProviding.swift`), returning `RoleplayReplyOutcome` (reply + `effectiveHistory`).
- **Routing Policy**:
  - Select Gemini when `CredentialStore.hasKey` is true, user preference allows online roleplay (opt-in or default-on when key is present), and network is available.
  - Fall back transparently to `FoundationModelProvider` on offline state, missing key, timeout, or transient HTTP/rate-limit errors (`ProviderFailure`)—never stalling or failing an active voice call when connectivity drops mid-session.
- **Budgeting**: Pair `GeminiRoleplayModelProvider` with a higher `TokenBudget` preset (e.g., 16K–32K call budget) in `TranscriptCondenser` while keeping `TokenBudget.afmDefault` (`4096`) when running on `FoundationModels`.
- **Corrections & Assessment**: Keep `CorrectionGate` deterministic validation unchanged; optionally run `extractCorrection` on Gemini or keep it on-device depending on latency/cost preference.

### Trade-offs & Guardrails
- **Latency vs. Quality**: Adds network RTT (~300–800 ms) compared to on-device ANE, so keep `thinkingConfig: ["thinkingBudget": 0]` and tight request timeouts (e.g., 6–8 s) with immediate fallback to `FoundationModelProvider`.
- **Cost & Privacy**: Uses the user's own Gemini API key; Settings copy (`LibraryViews.swift`) must clearly state when spoken conversation turns are sent to Google Gemini vs. kept 100% on-device.

### Next-Step Checklist
- [ ] Add an explicit Settings toggle (e.g., "Use Gemini for conversation when online") gated on `CredentialStore.hasKey`.
- [ ] Implement `GeminiRoleplayModelProvider: RoleplayModelProviding` using `APIClient` with `thinkingBudget: 0` and strict timeout.
- [ ] Add `HybridRoleplayModelProvider` (or factory selection in `ModelProviderFactory`) that falls back to `FoundationModelProvider` on network/API failure without dropping the turn.
- [ ] Update `TranscriptCondenser` budget selection per active provider and add unit tests for fallback & budget switching.

---

## Track 2: `FoundationModels` & Voice Pipeline Polish

### Motivation
Even with PR #14's session reuse and ANE serialization, three areas in the purely on-device pipeline can meaningfully reduce perceived turn latency and improve long-session quality without leaving `FoundationModels`:
1. **End-to-end TTFT latency**: `OnDeviceParloTransport` currently waits for the entire reply before calling `AVSpeechSynthesizer.speak`.
2. **ASR accuracy & platform modernization**: `OnDeviceParloTransport` uses `SFSpeechRecognizer` with a 1.3 s silence timer.
3. **35+ turn condensation quality**: `DeterministicSummarizer` clips older exchanges to 80 characters / 600 characters total once `TranscriptCondenser` evicts turns past `maxRecentExchanges` (12).

### Architecture & Seams
1. **Sentence-by-Sentence Streaming TTS (`LanguageModelSession.streamResponse`)**:
   - Stream partial text from `LanguageModelSession.streamResponse(to:options:)` in `FoundationModelProvider`, emitting complete sentences (`.`, `!`, `?`) as soon as they stabilize to `AVSpeechSynthesizer` (queuing `AVSpeechUtterance`s sequentially) and emitting `session.output_transcript.delta` incrementally.
   - Run `ReplySanitizer` on the first sentence (stripping `"Mural:"` prefixes) before queuing TTS; keep `RepetitionDetector` check on the completed turn or first-sentence prefix.
2. **iOS 26/27 `SpeechTranscriber` Migration**:
   - Evaluate migrating from `SFSpeechRecognizer` to Apple's newer `SpeechTranscriber` / `SpeechAnalyzer` APIs (already referenced in `GLOSSARY.md`) for lower-latency streaming partials, cleaner locale asset management, and better endpointing stability.
3. **Smarter Off-Hot-Path Condensation**:
   - Instead of running a synchronous LLM summarizer inside `generateAssistantTurn` (which would double TTFT), trigger an optional background summary refresh *only* when a batch fold occurs (every ~5 turns past turn 12) **while TTS is speaking** (and after `pendingCorrectionChecks` drain), guarded by `AFMExecutionGate` and cancellable on user barge-in. Keep `DeterministicSummarizer` as the zero-latency fallback if cancelled.

### Trade-offs & Guardrails
- **Streaming + Barge-In**: Queuing multiple `AVSpeechUtterance`s requires `stopSpeaking(at: .immediate)` + `activeUtterance` tracking to clear all queued utterances cleanly on `interrupt()`.
- **ANE Budget**: Any background summary call must yield to live user turns via `AFMExecutionGate` cancellation so it never delays the next spoken response.

### Next-Step Checklist
- [ ] Prototype `streamResponse` → sentence chunker → `AVSpeechSynthesizer` queue and measure Time-to-First-Audio on an iPhone.
- [ ] Benchmark `SpeechTranscriber` vs. `SFSpeechRecognizer` for silence endpointing and partial-revision stability.
- [ ] Add an off-hot-path post-TTS summary refresh hook in `OnDeviceParloTransport` for sessions exceeding 12+ turns, with `DeterministicSummarizer` fallback.

---

## Track 3: On-Device Open-Weights Exploration (`Qwen3-1.7B` / `Gemma-3n-E2B`)

### Motivation
Apple's `SystemLanguageModel` is constrained to a **4,096-token** context window and ~3B-class instruction following. If future requirements demand richer offline roleplay, longer uncondensed memory (8K–16K), or non-English target languages that `FoundationModels` does not support, an open-weights local model behind `RoleplayModelProviding` is the next lever.

### Model & Runtime Selection
- **Target Model Tier (1.5B–2B Q4, ~1.0–1.3 GB weights)**:
  - **`Qwen3-1.7B` (non-thinking mode)**: Strongest dialogue flow, multilingual depth, and JSON/instruction adherence per byte; requires explicitly disabling `<think>` reasoning mode for voice latency.
  - **`Gemma-3n-E2B`**: Mobile-native architecture (Per-Layer Embedding caching and KV-cache sharing) with broad 140+ language coverage.
  - **Avoid 4B+ models on iOS voice calls**: A 4-bit 4B model (~2.5–3.3 GB + KV cache) running alongside `AVAudioEngine`, `SFSpeechRecognizer` (~300–500 MB), and `AVSpeechSynthesizer` risks iOS Jetsam (`EXC_RESOURCE`) foreground termination on 6–8 GB iPhones.
- **Runtime**:
  - **`mlx-swift-lm` (Apple MLX)**: Best token-generation throughput on Apple Silicon Metal and idiomatic Swift integration.
  - **`llama.cpp` (GGUF + Metal)**: Broadest architecture compatibility and GBNF grammar-constrained decoding for structured correction checks.

### Mandatory iOS Guardrails
- **Hard-Cap KV Cache**: Cap context at **2,048–4,096 tokens** (do not allocate 32K KV caches on mobile RAM).
- **On-Demand Download**: Never bundle weights in the `.ipa`; download lazily via background `URLSession` only when the user opts into an "Enhanced Offline Model" in Settings, with disk-space and checksum verification.
- **Memory Lifecycle**: Request `com.apple.developer.kernel.increased-memory-limit` entitlement if needed, and unload model weights immediately on `UIApplication.didReceiveMemoryWarningNotification` or app backgrounding (`ConversationCoordinator.background()`).
- **Fallback Invariant**: Always fall back to `FoundationModelProvider` if weights are not downloaded or were evicted under memory pressure.

### Next-Step Checklist
- [ ] Build a minimal standalone spike (outside `main`) measuring peak RSS, TTFT, tokens/sec, and thermal state of `Qwen3-1.7B` Q4 (`mlx-swift-lm`) running *concurrently* with active `SFSpeechRecognizer` + `AVAudioEngine` on a physical 6 GB / 8 GB iPhone.
- [ ] Define a `LocalModelDownloader` + storage/eviction manager before wiring into `MuralCore`.
- [ ] Implement `LocalOpenWeightsProvider: RoleplayModelProviding` behind an opt-in Settings flag.
