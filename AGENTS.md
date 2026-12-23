# AGENTS.md — guidance for agents working on PhotonHTTP

The design and milestone plan is `docs/ROADMAP.md`. Read it before any implementation work. Issue workflow is `issues/Issues.md`. Performance principles are in `docs/PERFORMANCE.md`.

## Top priority: no thread locking

**Read `docs/PRIORITY.md` first. It is this project's top architectural requirement and outranks every feature and milestone:** no request, stream or connection waits on state that another connection can hold. Shard state per connection or per event loop; never share a lock, atomic, actor, queue or thread across connections on the request path; remove sharing rather than making it cheaper. A change that breaks it is a regression, whatever it adds.

Agents in this repo run unattended for hours. **A macOS system prompt (keychain, firewall, privacy/TCC, authorization) blocks the agent until a human clicks it, which can stall hours of work.** Avoiding prompts is a hard requirement, not a nicety.

## Never trigger a system prompt

| Prompt source | What triggers it | Do this instead |
|---|---|---|
| Keychain access / "wants to use your confidential information" | `SecPKCS12Import` without memory-only, `SecItemAdd`/`SecItemCopyMatching`, `security` CLI, `SecIdentity` lookups by label, `URLSession` client certs from keychain | `SecPKCS12Import` with `kSecImportToMemoryOnly: true`. Never run `security`. Never read, add, delete, or modify keychain items or trust settings |
| Certificate trust ("You are making changes to your Certificate Trust Settings") | `security add-trusted-cert`, `SecTrustSettingsSetTrustSettings` | Accept test certs in-process: `sec_protocol_options_set_verify_block` / `URLSessionDelegate` challenge handling scoped to the test |
| Application firewall ("accept incoming network connections?") | Listening on a non-loopback interface with an unsigned, freshly built binary while the firewall is on | Bind listeners and tests to `127.0.0.1` / `::1` only (`NWParameters.requiredLocalEndpoint` or `NWEndpoint.hostPort(host: .ipv4(.loopback), …)`). Port 0 for tests |
| Local Network privacy ("find and connect to devices on your local network") | Connecting to LAN addresses, Bonjour/mDNS browsing or advertising | Only connect to loopback. No `NWBrowser`, no Bonjour service advertising |
| Privacy/TCC (Files & Folders, Desktop/Documents/Downloads, Full Disk Access, Accessibility, Screen Recording, Camera, Mic) | Reading `~/Desktop`, `~/Documents`, `~/Downloads`, other apps' containers, `osascript`/System Events, screen capture | Stay inside the repo, `.build/`, and the session scratchpad/`$TMPDIR` |
| Authorization (`sudo`, admin password) | `sudo`, `launchctl` system domains, `/Library` writes, `pfctl`, `dtrace` | Never use `sudo`. Use user-level tools only |
| Code signing / developer tools prompts | `codesign` with keychain identities, `xcodebuild` signing, Instruments attach (`DevToolsSecurity`) | `swift build`/`swift test` only; no signing. Profile with `sws-bench`, not Instruments attach |
| Docker / VM permissions | Docker Desktop first launch | Skip Docker-based checks (Autobahn) unless the owner has started Docker |

Before adding any API from Security.framework, Network.framework discovery, or file access outside the repo, check this table. If unsure whether something prompts, don't do it — ask the orchestrator.

## Detect and cancel prompts

Run every command that launches a server, a network client, a test suite, or a benchmark through the guard:

```bash
scripts/guarded.sh -t 600 -- swift test
scripts/guarded.sh -t 120 -- .build/debug/photon
```

`scripts/guarded.sh` enforces a wall-clock timeout (exit 124) and watches for new SecurityAgent / CoreServicesUIAgent / UserNotificationCenter processes that appear while the command runs. On detection it kills the command's process group, which dismisses the dialog, and exits 125.

Also treat these as prompt symptoms and stop immediately: a TLS handshake, `receive`, or test that hangs with no output; `errSecInteractionNotAllowed` / `-25308` / `errSecAuthFailed`; `SecurityAgent` in `pgrep -lx SecurityAgent`. Kill your own process (never kill SecurityAgent or system daemons), then fix the cause using the table above. **Never retry the same action** — retrying re-prompts.

If a prompt was triggered, report it to the orchestrator: what ran, what the prompt was, and anything persisted (it may not be removed by you — the owner decides; never run cleanup against the keychain or system settings yourself).

## Other unattended-run rules

- Every server, client, and test must have a timeout. Swift Testing: `@Test(.timeLimit(.minutes(1)))` on anything that does I/O.
- Never leave background processes running. Kill every server or client you start, and before reporting back run `pgrep -fl "$PWD/.build"`: it must print nothing. Orphaned legacy servers once spun a dozen CPUs for 40 minutes after their agent finished. Prefer port 0 to avoid colliding with other agents.
- Other agents work in parallel worktrees: never bind fixed ports (8080, 8443) in tests, never write outside your worktree except `$TMPDIR`.
- **This Mac is the owner's workstation, so keep the load light.** At most 3 agents run at once. Build with `swift build -j 2`. While iterating, test only your target: `swift test -j 2 --filter <Target>Tests`. Run the full `swift test -j 2` once, before reporting. Avoid release builds unless the issue needs benchmark numbers. Never run load benchmarks while other agents are building; the orchestrator runs gating benchmarks at milestone end. Record the load average with every benchmark result.
- No interactive commands (`git rebase -i`, editors, pagers): use `--no-pager`, `-y`, `GIT_EDITOR=true`.

## Build and verify

```bash
swift build
scripts/guarded.sh -t 900 -- swift test   # must show tests executing and a passing summary
```

Every change merged to `main` must pass both. Milestone-end comprehensive runs also include the integration tests and `swift run -c release sws-bench` (results recorded in `docs/benchmarks/`).

## Releases

**Follow `docs/RELEASING.md`, step by step and in order, for every release.** It covers the version, tests, GitHub release, Linux packages, Homebrew tap, website, and what to do when something goes wrong.

- Publishing needs the owner's approval for that version. Everything from step 5 on (push, tag, release, tap, website) is public.
- Bump only the patch number unless the owner says otherwise. Never move, reuse or delete a published tag.
- When a step is wrong or missing, fix the runbook in the same release.

## Code rules

The performance principles behind these rules are in `docs/PERFORMANCE.md`; review request-path changes against its checklist.

- Swift 6 language mode, strict concurrency, macOS 15+, **zero package dependencies**.
- No Combine. No `DispatchQueue` except inside `NetworkTransport` (Network.framework requires a queue) and signal sources in the executable.
- No actors on the request or connection path, and no `Mutex`, `Atomic`, `SharedMutex`, pthread lock, queue or thread shared between connections on it (`docs/PRIORITY.md`). Shard instead: per connection, per event loop or engine thread, or per shard, merged when read; configuration immutable. A cheaper lock, an atomic, striping or a faster queue is not a fix.
- Allowed without asking: a per-connection (or per-stream) lock that is uncontended (one owner, plus rare access from another of that connection's tasks), with a non-suspending critical section; locks taken only at startup, reload or shutdown. Anything else needs the owner's approval and a contention benchmark (`CONTENTION=1 scripts/bench-servers.sh`, c=16 and c=64, keep-alive and `Connection: close`, CPU per request). Under `Connection: close`, per-connection shared state is per-request state.
- Every lock or atomic declaration in the server's targets is listed with its owner in `scripts/shared-locks-allowlist.txt`; `scripts/check-shared-locks.sh` runs with `swift test` and fails on an unlisted one. Never allowlist a lock that two connections take per request or per connection: remove the sharing.
- Blocking calls (a file `open`/`fstat`/large read on a cache miss, a C library, anything that can sleep) go through `runBlocking` / `blocking { }` (`docs/BLOCKING-WORK.md`). Never block an event-loop or engine thread, or a cooperative-pool thread.
- No unstructured `Task {}` for connection or stream work; lifetimes are task-group trees.
- Protocol state machines are value types: `mutating func handle(_ event:) -> Action`, no I/O, no `await`, return a single action (never `[Action]`).
- `AsyncStream` only for low-rate signals. Byte and frame flows use demand-driven `AsyncSequence`s or `BoundedAsyncQueue`. Never unbounded buffering.
- Hot path (per request/frame): no allocations in our code, no `String`/Foundation, no existentials except `.stream` bodies. Parse bytes directly.
- Every optional feature lives in its own target and registers through the extension points in ROADMAP §5.2. Do not add feature code to `HTTPCore`, `HTTP1`, or `HTTPServer`.
- **Never touch the user's keychain** or trigger any system prompt; see "Never trigger a system prompt" above. Test certificates and keys live in a gitignored folder created by script and are loaded in memory only.
- Tests use Swift Testing (`import Testing`). Protocol logic is tested over in-memory transports; socket tests bind port 0.

## Parallel work (worker protocol)

Work happens in git worktrees, one issue per worker. The orchestrator merges to `main`; workers never merge to or push `main`.

1. **Sync first:** worktrees can start behind local `main`. Run `git checkout -b mNN-<item> && git merge --ff-only main` (or `git rebase main`) before any edit. Re-run `git merge main` before finishing.
2. Read `docs/ROADMAP.md`, `issues/Issues.md`, and `issues/NNNN.md` (if the issue file is missing, the orchestrator's prompt is the spec).
3. Stay inside the targets your issue names (and their test targets). Do not edit `Package.swift` unless the issue requires it — all targets are pre-declared. If you must add a dependency edge, keep the diff to that one line.
4. Verify: `swift build` and `swift test` pass with your new tests visibly running. Add benchmarks to `sws-bench` when the issue touches the hot path.
5. Commit code as `#NNNN <Verb> <title>`. Then, if `issues/NNNN.md` exists, do the resolve workflow from `issues/Issues.md` (status `resolved`, Closed, Commit, Root cause / Fix / Verification / Files changed / Gotchas) as a second commit `#NNNN Resolve: <title>`. Never touch other issue files.
6. End every commit message with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
7. Report back in under 10 lines: branch, commits, test counts, benchmark numbers if any, and deviations or follow-ups. If you can't finish, follow "When the subagent can't finish" in `issues/Issues.md` and say why.
