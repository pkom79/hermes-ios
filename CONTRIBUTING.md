# Contributing to Hermès iOS

Use a focused pull request that explains the user-visible behavior and its validation. New runtime dependencies need a clear benefit relative to binary size, maintenance and the available Apple frameworks.

The checked-in Xcode project is generated from `project.yml`. Run `xcodegen generate` after adding files or changing build configuration, and commit the generated project. Never commit signing identities, `.env` files, transcripts from a real agent, session tokens or build outputs.

Run `swift test` for protocol/state changes. Run the Hermès iOS UI tests for interaction changes. Use the opt-in HermesIOSIntegration scheme with the isolated official Hermes backend for authentication, session ownership, replay, profile, bot or routine changes. See [testing](docs/TESTING.md).

Important invariants:

- Server/profile/stored-session/runtime-session identities are separate. Capture the owner before awaiting a network operation.
- A failed Bot Chat lookup is not permission to create a replacement. Never key canonical bot identity from an Hermès iOS-only pointer.
- Do not clear a visible transcript to reconnect. Do not reorder or duplicate sequenced events during replay.
- Every message gets a `submission_id` that is saved with it before the first attempt. A person's Retry reuses that ID and text, so Hermes answers with the first admission instead of running the work twice. Still never resend a message on your own: only a message marked "waiting to send" goes out by itself, once, after reconnecting.
- Only a refusal Hermes documents as "before admission" proves that a message was not received. Anything else is "not confirmed", never "failed".
- Stop, Steer and approvals name the run they were meant for (`execution_generation`, `prompt_id`). Never point one at a newer run.
- Extensions, Siri and alert buttons work on their own short connection (`AgentHandoff`, `ApprovalResponder`) and always say what happened.
- Preserve the user's draft, read position and message view identities.
- Secrets belong in the Keychain or a transient input, never in a transcript or a log.
- The `scripts/integration_server.py` model is a deterministic **test fixture**, not part of the app or a deployable bridge.

For security reports, use GitHub private vulnerability reporting if enabled; never publish credentials or private transcripts in an issue. For non-sensitive bugs, include the Hermès iOS version, Hermes commit, transport (HTTPS/Tailscale HTTP) and a minimal reproduction.
