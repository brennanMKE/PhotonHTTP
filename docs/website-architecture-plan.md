# Website plan: design and performance-strategy pages

Plan for five new pages on https://photon-http.sstools.co/ that explain why PhotonHTTP is
built the way it is and how that makes it fast, with nine images that match the existing
benchmark charts. This file is the brief for two later agents: one generates the images
(section 4), one writes the pages (sections 1, 2 and 5).

Rules for both agents:

- **No invented numbers.** Every figure below names its source. Copy the figure from that
  source, not from this plan, and stop if they disagree.
- **Present tense, shipped state.** The gists were written while the work sat on
  `exp/m20-no-locks`. That work is on `main` now (`Sources/HTTPCore/Shards.swift`,
  `WorkerThread.swift`, `HandoffRing.swift`, `Sources/CNGTCP2`). Do not copy the gists'
  "not yet on main" status. For what ships and how it is switched on, `docs/guide/http3.md`
  ("QUIC engines on macOS") and `docs/guide/overview.md` are the authority.
- **`docs/HTTP2.md` is superseded** (ROADMAP line 3). Its architecture sketch wraps HTTP/2
  state in an actor; the shipped rule is no actors on the request path (ROADMAP §2 and §5.4).
  Use it only for limits, never for the concurrency model.
- No keychain, no sudo, no writes outside the worktree except `$TMPDIR`.

## 0. Decision: guide markdown, not hand-written HTML

Write the pages as `docs/guide/<name>.md` and let `scripts/build-website.sh` generate
`Website/docs/<name>.html`. Reasons:

- The script builds the sidebar, the docs index cards, `sitemap.xml`, `llms.txt`,
  `llms-full.txt` and the `.md` copy of every page from its `PAGES` list. A hand-written
  HTML file under `Website/docs/` would be missing from all of them and would have to copy
  the page template by hand.
- Guides already embed images: `![alt](../../Website/images/NAME.png)` renders on GitHub and
  is rewritten to `../images/NAME.png` on the site (script header, lines 13–14;
  `docs/guide/benchmarks.md` does this four times).
- Links to repository files (`../PRIORITY.md`, `../PERFORMANCE.md`) are rewritten to GitHub
  URLs automatically, so the pages can cite their sources.

Only the home page (`Website/index.html`) is edited by hand, for one new section.

## 1. Pages

A new sidebar group, **Design**, placed between "Build your own server" and "Performance".
The five pages read in order but each stands alone. The first is the setup the owner asked
for: the problem (many threads on many cores) before Photon's answer.

Existing pages they must not duplicate: `overview.md` (components, transports, handler chain:
the *what*), `benchmarks.md` (every comparison table), `performance.md` (index of benchmark
records), `http3.md` (HTTP/3 settings and limits). The new pages are the *why*; they link to
those for tables and settings and quote only the few numbers listed below.

### 1.1 `docs/guide/one-thread-per-core.md` → `/docs/one-thread-per-core.html`

- **Title:** One thread per core
- **Description (for `PAGES`):** The problem every server has on a multi-core machine, many
  threads to schedule and locks between them, and Photon's answer: one event loop per core,
  each connection on the core that owns its socket, and nothing shared between them.
- **Audience:** any developer; no Swift or HTTP knowledge assumed. This is the page to send
  someone first.
- **Purpose:** Sets up the whole story. It explains, in plain terms, why a design with many
  threads loses time to switching and locking, what Swift Concurrency changes, how Photon
  leans into one thread per core, and what that has measured. The other four pages are the
  detail behind it.

**This page comes from the owner's brief, not only from the docs.** Sections 1–3 state
general background the repository's docs assume but do not spell out. Keep those claims
qualitative: no figures for context-switch cost, thread counts or scheduler overhead unless
a source below gives one. Sections 4–7 are sourced.

Wording to get right (the owner's intent, stated so it survives a careful reader):

- Say Swift Concurrency runs tasks on a cooperative pool with **about one thread per core**,
  so the number of threads does not grow with the number of connections. Do not say it
  "eliminates" scheduling or locking altogether; say it removes the *excess*: the switching
  between far more threads than cores.
- Photon's connection tasks do not run on the default cooperative pool. Each event loop
  thread (one per core) is a Swift `TaskExecutor`, and a connection's tasks run on the loop
  that owns its socket (`docs/PRIORITY.md` rule 2; `docs/ROADMAP.md` §7 "Pick the
  concurrency tool"). That is "leaning into" the model: the same one-thread-per-core idea,
  with the connection pinned to its core as well.
- The process has a few other threads (the blocking pool; Network.framework's own queues
  for TLS and its QUIC). Do not claim the process has exactly one thread per core.

Outline:

1. **Many cores, many threads** — a modern computer has many cores, and the operating
   system schedules every runnable thread across them. A server built as a thread per
   connection, or as a large thread pool, has far more threads than cores, so the kernel
   keeps switching between them. Each switch costs time and lands the work on a core whose
   caches do not hold its data. Source for the cache point: `docs/PERFORMANCE.md` §6 "Stay
   on one thread per connection". The rest is the owner's framing; keep it qualitative.
2. **And locks between them** — when those threads touch the same state they need a lock,
   an atomic or a queue, and under load they wait on each other. Work that many cores
   started in parallel becomes serial at that point. Source: `docs/PRIORITY.md` "Why";
   `docs/PERFORMANCE.md` §1 (the symptom: one thread at 100% while the other cores idle).
   Image: `arch-threads-per-core.png`.
3. **What Swift Concurrency changes** — tasks, not threads, are the unit of work; a
   cooperative pool about as wide as the machine's core count runs them, and an `await`
   gives the thread to another task instead of blocking it. The thread count stays near the
   core count however many connections are open. State the condition that comes with it:
   the model depends on those threads never blocking (section 6). Source for the condition:
   `docs/BLOCKING-WORK.md` "Rules" 1 and `docs/ROADMAP.md` §8 M20 (#0205: "blocking calls
   run on a bounded blocking pool, never on a loop or cooperative-pool thread"). The
   description of the pool itself is general Swift background, not from the docs.
4. **Photon leans into it** — one event loop per core (kqueue on macOS, epoll on Linux);
   each loop is a `TaskExecutor`; a connection's tasks run on the thread that owns its
   socket, from socket to response, with no hand-off per request; state is per connection
   or per loop, so there is nothing to lock. One QUIC engine per core does the same for
   HTTP/3. Sources: `docs/PRIORITY.md` rules 1–2; `docs/PERFORMANCE.md` §6; `docs/ROADMAP.md`
   §7 and §8 M20 (#0173, #0192, #0206); gist `adf04fb…` "How: one QUIC engine per core".
5. **What it has measured** — three results, each one sentence with its source, no tables:
   - *A thread hop per request, removed.* On a Raspberry Pi 5, Photon switched threads about
     once per request (nginx: once every five) and used 2.4× nginx's CPU per request,
     because a task resumed by the epoll loop hopped to another core (architecture gist
     `095e54b…`, "What it shows", 2026-12-03). After each epoll thread became the task
     executor for its connections, small-file keep-alive rose from 42,503 to 65,992 req/s
     (+55%) and the p99 fell from 4.7 ms to 1.2 ms (gist `fe5a692…`, "HTTP/1.1 against
     Vapor, Apache and nginx", 2026-12-15).
   - *Shared locks, removed.* On the Mac, CPU per request fell 38–50% on HTTP/1.1 and 44% on
     cleartext HTTP/2 (`docs/guide/benchmarks.md` "Mac: CPU per request, after removing
     shared locks"; gist `adf04fb…`, last section). Link to [No shared locks](no-shared-locks.md).
   - *One QUIC engine per core.* HTTP/3 on the Mac went from about 8k requests a second on
     Network.framework's single thread to 147.5k, against nginx's 37.4k
     (`docs/guide/benchmarks.md` "HTTP/3 on the Mac", p1 c=64, 2026-12-16). Link to
     [One QUIC engine per core](quic-engines.md).
6. **The condition: never block a loop** — the caveat, so the page does not overclaim. One
   thread per core only works if those threads never wait. A blocking call on an event loop
   stalls every connection on that core; on a QUIC engine thread it stalls that engine's
   packets, acknowledgements and timers too (`docs/BLOCKING-WORK.md` rule 1). So calls that
   can block (file system calls on a cache miss, synchronous C libraries) run on a small
   separate pool of threads that are allowed to block, and the task then resumes on its own
   loop; that hand-off is used only where a call can actually block, never per request,
   because it costs a thread switch and the pool's queue is shared (rules 5–6; cost "about
   30 to 36 µs per round trip on a two-core test VM", "Behavior to know about": quote it
   with that qualifier or leave it out). Link to
   [blocking calls in handlers](dynamic-sites.md#blocking-calls-in-handlers).
7. **Why owning the code matters** — the default macOS build has no package dependencies
   (`docs/guide/overview.md`, first paragraph; AGENTS.md "Code rules"). The request path is
   therefore code whose threads, hops and locks Photon decides. The counter-example proves
   the point: Network.framework runs every QUIC connection of a process on one serial
   queue, which Photon could not change, so HTTP/3 only scaled once Photon ran its own
   engines (`docs/PRIORITY.md`, last paragraph of "Rules"; `docs/PERFORMANCE.md` §7). State
   the honest limit: TLS and Network.framework QUIC still deliver I/O on the system's
   queues (`docs/ROADMAP.md` §8 M20, "Not fixable inside Photon"), and the ngtcp2 engines
   vendor ngtcp2 and link OpenSSL 3.5.
8. **Read next** — the four pages below, one line each.

### 1.2 `docs/guide/design-goals.md` → `/docs/design-goals.html`

- **Title:** Design goals
- **Description:** What PhotonHTTP is built to do and the rules that follow: a small core
  with opt-in components, cost per request as the only measure, nothing shared between
  connections, and every change measured.
- **Audience:** developers deciding whether to trust or adopt the server; contributors.
- **Purpose:** States the goals in order of priority, shows the arithmetic that makes
  per-request cost the only thing that matters, and maps each goal to the page that
  explains it.

Outline:

1. **(lead paragraph)** What Photon is, and that its speed comes from structure (what a
   request touches), not from tuning. Source: `docs/PERFORMANCE.md` intro; architecture
   gist `095e54b…`, first paragraph.
2. **The goals, in order** — numbered list from `docs/ROADMAP.md` §1 with the top priority
   from `docs/PRIORITY.md` placed first: (0) no request waits on state another connection
   can hold; (1) minimal core, optional components, an unregistered component costs
   nothing; (2) Swift Concurrency with explicit value-type state machines; (3) the request
   is the hot loop; (4) HTTP/3 without writing QUIC: the system or ngtcp2 supplies it;
   (5) measure everything. Omit ROADMAP §1.4 (legacy rewrite): project history.
3. **One idea behind everything: cost per request** — the table from `docs/PERFORMANCE.md`
   "The one idea behind everything" (100 µs → 10,000 req/s per core; 10 µs → 100,000; 1 µs →
   1,000,000; 100 ns → 10,000,000) and its "two buckets" sentence. Image:
   `arch-cost-per-request.png`.
4. **Decisions that follow** — short table, from `docs/ROADMAP.md` §2: BSD sockets + kqueue
   for cleartext TCP (Network.framework accept costs about 665 µs and 409 allocations per
   connection, serialized on one queue; BSD gets about 22k new connections/s; #0113); no
   actors on the request path; `DispatchQueue` only where Network.framework requires it;
   Linux on epoll + OpenSSL + ngtcp2. Add zero package dependencies in the default macOS
   build (`docs/guide/overview.md`, first paragraph).
5. **How the server is layered** — one paragraph plus image `arch-layers.png`; link to
   [Overview and architecture](overview.md) for the component list. Source: architecture
   gist "Architecture" items 1–6; `docs/ROADMAP.md` §5.1 and §5.4.
6. **Optimize in order** — the three steps of `docs/PERFORMANCE.md` §10, one line each.
   Image: `arch-optimize-order.png`.
7. **Measured, and enforced by tools** — `sws-bench` (ns and allocations per operation; a
   regression over 10% blocks a milestone: ROADMAP §1.6), `scripts/bench-servers.sh`,
   `scripts/check-shared-locks.sh` run by `swift test` (`docs/PERFORMANCE.md` "Let the tools
   enforce it"), load average recorded with every result. Link to [Benchmarks](benchmarks.md).
8. **Read next** — links to the other pages.

### 1.3 `docs/guide/no-shared-locks.md` → `/docs/no-shared-locks.html`

- **Title:** No shared locks
- **Description:** The top rule: no request, stream or connection waits on state another
  connection can hold. Why sharing collapses many cores to one, how state is sharded per
  connection and per event loop, and what removing the locks measured.
- **Audience:** developers who write concurrent servers; contributors reviewing request-path
  changes.
- **Purpose:** Explains the project's first architectural requirement as a design choice
  with evidence: the symptom, the rule, what "shard" means in this code base, what is
  allowed, the measured result, and how the rule is kept from regressing.

Outline:

1. **The rule** — the bold sentence from `docs/PRIORITY.md` "The requirement", verbatim, and
   what it forbids per request, frame, packet or connection (lock, atomic, actor, serial
   queue, shared thread).
2. **Why sharing is the expensive mistake** — `docs/PRIORITY.md` "Why" and
   `docs/PERFORMANCE.md` §1. Two cases Photon hit: lock spinning at 61–63% of on-CPU time
   under connection churn on Linux (#0173, `docs/PRIORITY.md`); Network.framework's one
   serial queue giving the same 8,000 req/s at c=16 and c=64 (`docs/PERFORMANCE.md` §1).
   Image: `arch-shard-dont-share.png`.
3. **Shard, don't share** — rules 1–3 of `docs/PRIORITY.md`: state per connection or per
   event loop / engine thread (one per core); immutable configuration; counters per shard,
   merged when read; one owner from socket to response; synchronize O(shards), never
   O(requests); under `Connection: close` per-connection state is per-request state.
4. **Cheaper is not a fix** — rule 4 and the cost table of `docs/PERFORMANCE.md` §1 (private
   state / striped / `Mutex` / atomics / actor). The `wfe` paragraph: on Linux arm64 a
   contended `Mutex` spins in `wfe`, each wait up to the 100 µs timer event; one shared
   cache lock per request on four cores was a third of the server's CPU on the Raspberry Pi
   (#0173); the adaptive `SharedMutex` made the lock cheaper, kept the sharing and was
   deleted (#0206). Source: `docs/PERFORMANCE.md` §1, last paragraph.
5. **What is allowed** — rule 5: a per-connection lock only that connection's tasks touch;
   locks taken only at startup, reload or shutdown; anything else needs a contention
   benchmark. HTTP/2's connection state is a `Mutex` owned by one connection, with
   non-suspending critical sections (`docs/ROADMAP.md` §2 "Actors", AGENTS.md "Code rules").
6. **What it changed** — the kinds of state M20 moved, from `docs/ROADMAP.md` §8 "M20":
   timer per event loop (#0187), per-connection HTTP/3 idle tracking (#0189), per-shard
   shutdown/reload/listener state (#0190), one loop per core as the task executor (#0173,
   #0192), lock-free static-file cache hits (#0193), accept on every event loop (#0206).
   Then the measured result with the existing image `photon-beats-nginx-h3.p4-locks.png`
   (reuse): CPU per request on the Mac fell 38% (HTTP/1.1 new connection per request, 47.7
   → 29.4 µs), 50% (keep-alive, 22.4 → 11.1 µs) and 44% (HTTP/2 cleartext, 36.4 → 20.5 µs);
   nginx 127.7, 44.4 and 44.1 µs. Source: `docs/benchmarks/M20-no-locks.md` Mac section and
   `docs/guide/benchmarks.md` "Mac: CPU per request, after removing shared locks",
   2026-12-15. Link there for the table.
7. **Blocking work without a shared hot path** — from `docs/BLOCKING-WORK.md` "Rules" and
   "In Photon": `runBlocking` to a small pool of plain threads, the caller resumes on its
   own loop; only a static-file cache miss, a revalidation or a `pread` not in the page
   cache; hits answer inline. Image: `arch-blocking-pool.png`. (The setup page states the
   caveat briefly; this section is the detail.)
8. **Keeping it that way** — the contention gate (`docs/PERFORMANCE.md` "The contention
   gate"): c=16 and c=64, keep-alive and `Connection: close`, CPU per request at c=64 within
   noise of c=16, no lock frames on top of the profile; "a shared lock costs little at c=16
   and a third of the CPU at c=64 (#0173)". `scripts/check-shared-locks.sh` with an
   allowlist. Then the review question from `docs/PRIORITY.md` as a blockquote.
9. **What Photon cannot fix** — Network.framework serializes QUIC on one queue
   (`docs/PRIORITY.md`); link to the QUIC engines page.

### 1.4 `docs/guide/request-path.md` → `/docs/request-path.html`

- **Title:** The request path
- **Description:** What one HTTP/1.1 request costs and why: one task per connection, two
  suspensions, a synchronous parser and serializer on raw bytes, no allocations and no
  strings, with a validating reference parser behind it.
- **Audience:** Swift developers interested in a fast parser and connection loop written
  with Swift Concurrency.
- **Purpose:** Walks one request from socket to response and names each technique that
  keeps it cheap, with the micro-benchmark figures that exist. This is "make each request
  cheaper"; the two pages before it are "run more at once".

Outline:

1. **One request, start to finish** — the connection loop pseudo-code from `docs/ROADMAP.md`
   §5.3 in a code block; one task owns the buffer, parser and state machine as locals.
   Image: `arch-request-path.png`.
2. **Two suspensions** — one `await` per read, one per write batch; pipelined requests are
   parsed and answered in one pass. Sources: architecture gist "What makes it fast" (first
   bullet); `docs/PERFORMANCE.md` §2 and §6.
3. **State machines are values** — `mutating func handle(_ event:) -> Action`, no I/O, no
   `await`, one action; the table of state machines per layer from `docs/ROADMAP.md` §5.4
   (Server, HTTP/1.1, HTTP/2, HTTP/3, WebSockets).
4. **No allocations on the hot path** — `docs/PERFORMANCE.md` §3: the hidden allocations
   list, one receive buffer with read and write indices, `removeAll(keepingCapacity:)`.
5. **Bytes, not strings** — `docs/PERFORMANCE.md` §4: method by byte compare into an enum,
   header names as small integer IDs, byte ranges for path/query/values, percent-decode
   only if `%` was seen, scan and hash (FNV-1a) in one pass, pre-rendered status lines and
   a `Date` header rendered once per second.
6. **Use what you know, and keep a validating path** — `docs/PERFORMANCE.md` §5:
   hand-written, fully bounds-checked parsers; limits before allocating; a reference parser
   and a differential test, including input split at every byte offset.
7. **Data layout and unsafe code** — `docs/PERFORMANCE.md` §8 and §9, short.
8. **The handler chain costs nothing you don't use** — nested generic built by a result
   builder, static dispatch. Sources: architecture gist item 5; `docs/ROADMAP.md` §1.1 and
   §5.1. Link to [Overview](overview.md#requests-handlers-and-the-chain).
9. **Static files** — small files cached in memory with pre-rendered headers, revalidated
   with `stat` at most once per second; large files via `sendfile(2)` or bounded reads.
   Source: architecture gist "What makes it fast".
10. **What it measures** — from `docs/guide/performance.md` row "Per-request CPU" (records
    `docs/benchmarks/M-final-micro.md`, `M3-micro.md`): head parse of 10 headers about
    133 ns; serialize under 100 ns; zero allocations; static-file cache hit about 75 ns.
    Row "Components": an unregistered component costs nothing, a disabled `if` component
    about 2 ns. Link to [Benchmarks](benchmarks.md); quote no end-to-end numbers here.
11. **Watch the costs below your code** — `docs/PERFORMANCE.md` §7 in three bullets, as the
    bridge to the QUIC page.

### 1.5 `docs/guide/quic-engines.md` → `/docs/quic-engines.html`

- **Title:** One QUIC engine per core
- **Description:** Why Network.framework's QUIC tops out near 8,000 HTTP/3 requests a second
  on a server, and how Photon's ngtcp2 engines, one per core with a connected UDP socket per
  client and nothing shared, reached 147.5k against nginx's 37.4k on the same Mac.
- **Audience:** developers interested in HTTP/3 and QUIC on Apple platforms; readers of the
  two gists.
- **Purpose:** The case study that applies the other pages: find the per-request cost, find
  the shared thing, remove it, measure each step.

Outline:

1. **The symptom** — about 8,000 req/s at c=16 and c=64 alike (8.1k and 7.8k); one thread,
   `com.apple.network.connections`, at 99–100% while the other 11 cores idle; the same Mac
   did 60,381–78,763 req/s over cleartext HTTP/2 and nginx's HTTP/3 44,918–47,316. Source:
   gist `fe5a692…` "Summary" and "The comparison that exposed it", 2026-12-04.
2. **Why: one thread, and a full connection per stream** — the three numbered causes of the
   gist's "Summary"; the profile (about 55% of that thread on the per-stream
   `nw_connection` life cycle plus `os_log`; about 11% on MAX_STREAMS per stream). Per-stream
   cost about 590 allocations and 0.4–0.8 ms (`docs/ROADMAP.md` §6 "Spike result"). One
   paragraph from "Why it's built this way".
3. **What tuning could and could not do** — short table from the gist's "Every option I
   tried, measured": silent context +30%; batched MAX_STREAMS +7–11%; both 11.3k/11.7k
   (+40–51%), the ceiling; second context: ignored; several listeners with `SO_REUSEPORT`:
   impossible on macOS. Say that two of these used private calls for measurement only
   (gist "Method").
4. **The design: engines that share nothing** — the three numbered steps of gist
   `adf04fb…` "How: one QUIC engine per core". Linux uses `SO_REUSEPORT` sockets, and the
   first byte of each connection ID names its engine (gist `fe5a692…` "Linux: shards").
   Image: `arch-quic-engines.png`.
5. **What engines buy, and where it stops** — image `arch-engine-scaling.png` and two
   sentences from `docs/guide/benchmarks.md` "Engines and cores" (2026-12-16):
   Network.framework 9.1k req/s at 200 µs; one engine 62.5k at 16 µs, ahead of nginx's one
   worker (45.9k at 22 µs); four engines 150k at 24 µs; twelve 131k at 40 µs, the load
   client being the limit past four; later work brought the twelve-engine default to
   20–23 µs.
6. **One change at a time** — existing image `photon-beats-nginx-h3.p3-journey.png` (reuse)
   and bullets condensed from the gist's "How it got there": #0214 (9k → 130k req/s);
   #0217 packing (53 → 31 µs at c=16); #0218 a load client that measures handshakes;
   #0219/#0221 the Darwin quirk (stalls to zero, new-connection rate doubled); #0223
   (5.2 → 3.4 system calls per request); #0224 (29 → 20.4 µs).
7. **The result** — existing image `photon-beats-nginx-h3.p1-hero.png` (reuse) and three
   bullets from `docs/guide/benchmarks.md` "HTTP/3 on the Mac": 3.4× (c=16) and 3.9× (c=64)
   nginx's requests on open connections at 13–23% less CPU per request; 1.6× and 2.6–2.8×
   its new connections; no 900 ms stalls. Link to
   [Benchmarks](benchmarks.md#http3-on-the-mac); do not repeat the table.
8. **What it costs** — the engines need OpenSSL 3.5's QUIC TLS API, so on macOS they are
   opt-in with the `NGTCP2` package trait and the default build stays dependency-free on
   Network.framework; certificates still load in memory with no keychain access. Source and
   link for the build command and settings: `docs/guide/http3.md` "QUIC engines on macOS".
9. **Where it is not ahead** — Linux: nginx still leads on HTTP/3
   (`docs/guide/benchmarks.md` "The short version"). Loopback, load client on the same
   machine: relative numbers.
10. **Further reading** — the two gists
    (`https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510`,
    `https://gist.github.com/brennanMKE/adf04fb39542f7db798b1a9ecc54291f`),
    [HTTP/3](http3.md), `docs/benchmarks/M20-no-locks.md`.

## 2. Navigation

- **Sidebar and docs index:** automatic from `PAGES`. Add `"Design"` to `GROUPS` after
  `"Build your own server"`, and five `PAGES` rows (source `"guide"`, group `"Design"`)
  after `choosing-components`, in the order one-thread-per-core, design-goals,
  no-shared-locks, request-path, quic-engines.
- **Home page (`Website/index.html`):** add one section between `#performance` and
  `#two-ways`, keeping the band alternation. Content: `section-head` with
  `<h2>Why it is fast</h2>` and two sentences that give the setup in brief (many threads on
  many cores cost switching and locking; Photon runs one event loop per core and shares
  nothing between connections); then
  `<img src="images/arch-threads-per-core.png" alt="…" width="2200" height="1150" loading="lazy">`;
  then `<div class="cards">` with five `<a class="card">` links (strong = page title, span =
  one line), reusing the existing `.cards`/`.card` classes, the first with class
  `card featured`. Also add `· <a href="docs/one-thread-per-core.html">Why it is fast</a>`
  to the `.fine` line of `#performance`.
- **Top nav:** unchanged (Docs, Get started, Benchmarks, GitHub); see open questions.
- **Each new page:** ends with a "Read next" list linking the other four, plus
  [Benchmarks](benchmarks.md) and [Overview and architecture](overview.md).
- **Existing guides, one line each:**
  - `docs/guide/overview.md` "Concurrency model": "The reasons are in
    [One thread per core](one-thread-per-core.md) and [No shared locks](no-shared-locks.md)."
  - `docs/guide/performance.md`, after the intro: link to [Design goals](design-goals.md).
  - `docs/guide/benchmarks.md` "Mac: CPU per request, after removing shared locks": link to
    [No shared locks](no-shared-locks.md); "HTTP/3 on the Mac": link to
    [One QUIC engine per core](quic-engines.md).
  - `docs/guide/http3.md` "QUIC engines on macOS": link to
    [One QUIC engine per core](quic-engines.md).
  - `docs/guide/README.md`: five rows in the guide table.

## 3. Visual style guide

### 3.1 The site (`Website/assets/site.css`)

Light and dark by `prefers-color-scheme`; no toggle.

| Token | Light | Dark |
|---|---|---|
| `--bg` page | `#fbfaf7` | `#0e1014` |
| `--bg-soft` bands, table heads | `#f3f1ea` | `#14171d` |
| `--surface` cards | `#ffffff` | `#171a21` |
| `--ink` | `#16181d` | `#ecebe6` |
| `--ink-soft` | `#4b5160` | `#b4b8c2` |
| `--ink-faint` | `#6b7180` | `#8a909c` |
| `--line` borders | `#e3e0d6` | `#272b34` |
| `--accent` links | `#0a66c2` | `#6cc9ff` |
| `--accent-strong` | `#084e94` | `#a8defd` |
| `--accent-glow` | `#22c5ee` | `#22c5ee` |
| `--warm` | `#f5b04c` | `#f5b04c` |
| `--code-bg` / `--code-ink` | `#14161b` / `#e8e6df` | `#0a0b0e` / `#e8e6df` |

- Fonts (Google Fonts): body Inter 400/500/600/700, 16px/1.65; headings Space Grotesk
  500/700 with negative letter-spacing; code JetBrains Mono.
- Radius: `--radius: 12px` cards; 10px `pre`, tables, buttons; 8px nav items.
- Hero: `#03050b` with `images/hero.png` (1600×900, a glass prism splitting a warm beam into
  cyan, violet and white rays on a near-black grid); gradient text `#7dd3fc → #a78bfa`.
- Layout: `.wrap` 1160px; `.prose` 820px. A docs image is shown at most 820 CSS px wide, so
  a 2200 px source is about 2.7× and stays sharp on Retina.
- `img { max-width: 100%; height: auto; }` is the only image rule: images in prose have
  square corners and no border.

### 3.2 The existing charts (the style the new images must match)

The four `photon-beats-nginx-h3.p*.png` files are hand-written SVG rendered with
`rsvg-convert`. Verified: rendering the gist's `photon-beats-nginx-h3.p4-locks.svg` with the
installed `rsvg-convert` 2.63.5 gives a PNG pixel-identical to
`Website/images/photon-beats-nginx-h3.p4-locks.png`. All values below are read from those
SVGs or sampled from the PNGs.

- **One dark theme for both site modes.** The charts are dark navy on the light and on the
  dark page; there are no light variants. Keep that.
- **Canvas:** 2200 px wide; height 1000–1220 (existing: 2200×1150, ×1150, ×1220, ×1080).
  Background `#0f1729`, full bleed, square corners.
- **Font:** `font-family="Helvetica Neue, Helvetica, Arial, sans-serif"` (system font at
  `/System/Library/Fonts/HelveticaNeue.ttc`; face 0 Regular, face 1 Bold). Weights 400 and
  700 only. Not Inter: it is not installed, and the existing charts do not use it.
- **Text:** title 58px/700 `#ffffff` at x=58, baseline y=96. Subtitle 31px/400 `#b4bfd4` at
  x=58, y=148. Card title 40px/700 white; card subtitle 25px/400 `#b4bfd4`. Row label
  28px/700 white. Value label 30px/700 in the bar's colour, 16 px right of the bar, then an
  optional qualifier in 400 `#b4bfd4`. Axis ticks 24px/400 `#b4bfd4`, centred. Footnotes
  24px/400 `#b4bfd4` at x=58, 40 px line spacing, last line about 55 px above the bottom.
  Sentence case; `µs`, `×`, `→`, en dashes for ranges; thousands as `147.5k` in charts.
- **Cards:** `#18233b`, `rx=28`, starting y=196. One card: x=58, width 2084. Two cards:
  x=58 and x=1122, width 1020 each (44 px gutter). Inner padding 40 px (content x=98 / 1162).
- **Bars:** horizontal, height 38 (grouped) or 48 (single), `rx=6`, left-aligned to the
  card's content edge. Grid lines `#2b3754`, 2 px, vertical only, behind the bars.
  Reference line: 3 px, dash `8 6`, in the reference series' colour.
- **Series colours (meaning is fixed across all images):**

  | Colour | Meaning |
  |---|---|
  | `#52e3a4` green | Photon now; the good state; sharded; one thread per core |
  | `#ff7a59` coral | the baseline or the problem: Network.framework, a shared lock, waiting |
  | `#b39bff` purple | nginx |
  | `#55d6ff` cyan | intermediate steps; neutral data flow; other servers |
  | `#b4bfd4` | secondary text, arrows |

- **Callout:** `#183d33`, `rx=14`, height 70, text 30px/700 `#52e3a4`, 30 px inset.
- **Diagram boxes** (sampled from the gist's `network-framework-quic.png` and
  `network-framework-quic.profile.svg`): node fill `#263b5b`, stroke `#6684aa` 2 px,
  `rx=12`, label 28px/700 white; small node fill `#203554`, label 24px/400 white; inset
  strip `#21314d` with a 20px/700 `#94b9ee` caption; idle/neutral block `#3a4866`; "hot" box
  fill `#35263a`, stroke `#ff7a59` 3 px, `rx=20`; connectors `#6684aa` 2 px with a
  `#b4bfd4` arrowhead marker (7×7).
- **No** gradients, shadows, icons, emoji, logos or photographic elements.

## 4. Image briefs

Nine images. Required: 4.1–4.7. Optional, can follow: 4.8 and 4.9. Reused as they are (do
not regenerate): `photon-beats-nginx-h3.p1-hero.png`, `.p3-journey.png`, `.p4-locks.png`.

**All nine are code-drawn.** They carry exact labels and measured values, so none is an
AI-generated illustration. Method: one Python 3 standard-library script writes SVG text;
`rsvg-convert` renders the PNG. This is how the existing charts were made.

Tools checked on this Mac:

| Tool | State |
|---|---|
| `/usr/bin/python3` 3.9.6 | present; use `python3 -I` |
| `rsvg-convert` 2.63.5 (`/opt/homebrew/bin`) | present; renders the existing SVGs pixel-identically |
| Pillow 11.3.0 for `/usr/bin/python3` | present; use only to measure text width and check output size |
| matplotlib, cairosvg | not installed; not needed, do not install |
| ImageMagick, Inkscape | not installed; not needed |
| `codex` (`/opt/homebrew/bin/codex`) | present |

Files:

- Generator: `scripts/website-images/arch_images.py` (new, committed, so the images can be
  rebuilt when a number changes). Run as
  `python3 -I scripts/website-images/arch_images.py [name …]`. It writes
  `$TMPDIR/arch-images/<name>.svg` and `Website/images/<name>.png`
  (`rsvg-convert <svg> -o <png>`, no scaling flags: the SVG's width and height are the pixel
  size).
- No SVGs in `Website/images/`.

### 4.0 Shared prompt (give Codex this first, then one image prompt at a time)

```text
You are drawing diagrams and charts for the PhotonHTTP website. Work only in this git
worktree. Create scripts/website-images/arch_images.py: Python 3 standard library only (no
pip installs), run as `python3 -I scripts/website-images/arch_images.py [name ...]`. Each
image is a function that returns SVG text; the script writes
$TMPDIR/arch-images/<name>.svg and renders Website/images/<name>.png with
`rsvg-convert <svg> -o <png>` (subprocess, timeout 60 s). With no arguments it builds all.
Do not commit. Do not touch any other file. No network access is needed.

House style, exact (it must match Website/images/photon-beats-nginx-h3.p1-hero.png and
p4-locks.png; open both and look at them before you start):
- Canvas 2200 px wide, height as given per image; <rect> background #0f1729, no rounding.
- Every <text> uses font-family="Helvetica Neue, Helvetica, Arial, sans-serif", weights 400
  and 700 only.
- Title: x=58 y=96, 58px, 700, #ffffff. Subtitle: x=58 y=148, 31px, 400, #b4bfd4.
- Cards: fill #18233b, rx=28, top at y=196. One card: x=58 w=2084. Two cards: x=58 and
  x=1122, w=1020 each. Content starts 40 px inside a card. Card title 40px/700 #ffffff,
  card subtitle 25px/400 #b4bfd4.
- Bars: horizontal, rx=6, height 48 (or 38 when grouped). Row label above the bar, 28px/700
  #ffffff. Value 16 px right of the bar end, 30px/700 in the bar's colour; a qualifier after
  it is 30px/400 #b4bfd4. Vertical grid lines #2b3754, 2 px, drawn before the bars; tick
  labels 24px/400 #b4bfd4, text-anchor middle. Bar width = value / axis_max * plot_width,
  computed in code from the data, never typed by hand.
- Colours and their fixed meaning: green #52e3a4 = Photon now / sharded / good; coral
  #ff7a59 = baseline or problem (Network.framework, a shared lock, waiting); purple #b39bff
  = nginx; cyan #55d6ff = intermediate steps and neutral data flow; #b4bfd4 = secondary
  text.
- Callout: rect fill #183d33 rx=14 height 70, text 30px/700 #52e3a4 inset 30 px.
- Diagram nodes: fill #263b5b, stroke #6684aa 2 px, rx=12, label 28px/700 #ffffff centred.
  Small nodes: fill #203554, same stroke, label 24px/400 #ffffff. Inset strip: fill #21314d
  rx=12, caption 20px/700 #94b9ee. Neutral/idle block: #3a4866 rx=12. Problem box: fill
  #35263a, stroke #ff7a59 3 px, rx=20. Connectors: #6684aa 2 px, arrowhead marker 7x7 filled
  #b4bfd4.
- Footnotes: 24px/400 #b4bfd4 at x=58, 40 px apart, below the cards; leave 55 px under the
  last line.
- No gradients, shadows, icons, emoji or logos. Sentence case. Use the characters µ × → –
  exactly as written in the brief. XML-escape &, < and >.

Text must be exactly the strings in the brief: do not reword, add, round or drop anything,
and do not add numbers that are not in the brief. If a string does not fit, make the box
wider or move it; if it still cannot fit, stop and report, do not shorten it.

Fit check, required: measure every string with Pillow
(`ImageFont.truetype('/System/Library/Fonts/HelveticaNeue.ttc', size, index=0)` for 400,
index=1 for 700; `getlength`) in a separate check mode (`--check`), and fail if any text
extends past its card's or box's inner edge or overlaps another text's bounding box. Pillow
is only for this check; the drawing itself stays standard library.

When done: run the script, confirm with Pillow that each PNG has the stated pixel size, open
each PNG and look at it, fix overlaps and clipped text, and report the size of each file.
```

### 4.1 `Website/images/arch-threads-per-core.png` — 2200×1150, diagram

Used on: One thread per core §2; home page. Alt: "Many threads time-sliced across four
cores switch constantly and wait on shared locks; with one thread per core each core runs
its own event loop and its own connections without switching or locking".

Sources: the owner's brief for the left side (qualitative; **no numbers anywhere in this
image**); right side `docs/PRIORITY.md` rules 1–2 and `docs/PERFORMANCE.md` §6. The diagram
is schematic: the footnote says so.

```text
Image name: arch-threads-per-core. Size 2200x1150. Two cards. This image contains NO
numbers other than the core labels.
Title: "Many threads on many cores, or one thread per core"
Subtitle: "Every switch and every lock is time a core does not spend answering requests"

Both cards show the same four cores as four horizontal lanes (timelines running left to
right), each lane about 70 px high with 26 px between lanes, each preceded by a 24px/400
#b4bfd4 lane label: "core 1", "core 2", "core 3", "core 4". The lane track is a neutral
block (#21314d, rx=8). Leave 110 px for the lane labels.

Left card title: "A thread per connection, or a big thread pool"
Left card subtitle: "more threads than cores: the kernel keeps switching between them"
In each lane draw 9 to 11 short segments of UNEQUAL width (40–110 px), each a rounded
rect (rx=6) filled with one of five thread colours used as flat fills at 85% opacity:
#55d6ff, #b39bff, #6684aa, #94b9ee, #3a4866. The same colour must appear on different
lanes at different times (a thread moves between cores). Between consecutive segments
leave a 10 px gap filled coral (#ff7a59): these are the switches. In each lane make 2 of
the segments "waiting": fill #35263a, stroke #ff7a59 2 px, with a small 20px/700 coral
label "wait" centred inside (make those segments at least 90 px wide). Use a fixed
random seed so the output is reproducible.
Under the lanes a legend row, 24px/400 #b4bfd4, each item a 28x28 swatch then text:
  [cyan swatch] "a thread running"   [coral 10 px bar] "context switch"
  [#35263a swatch with coral stroke] "waiting on a shared lock"
Under the legend, three lines of 28px/700 coral:
  "Threads move between cores and lose their caches"
  "Shared state needs locks, and threads queue on them"
  "More connections means more threads to schedule"

Right card title: "One thread per core"
Right card subtitle: "each core runs its own event loop and its own connections"
In each lane draw ONE continuous green bar (#52e3a4, rx=6) the full lane length, with no
gaps. On top of each bar draw 7 thin vertical divider lines (#0f1729, 3 px) at unequal
spacing, the same positions in no two lanes, so the bar reads as one thread serving one
request after another. Centred in each bar, 24px/700 #0f1729: "event loop 1" (then 2, 3,
4).
Under the lanes a legend row, 24px/400 #b4bfd4:
  [green swatch] "one thread, never switched out for another"
  [#0f1729 3 px line on a green swatch] "next request, same thread"
Under the legend, three lines of 28px/700 green:
  "A connection stays on the core that owns its socket"
  "State belongs to one connection or one loop: nothing to lock"
  "More connections means more work per loop, not more threads"

Footnote line 1: "Schematic, not a measurement. Swift Concurrency runs tasks on about one thread per core; Photon makes each core's event loop the executor for its connections."
Footnote line 2: "Calls that can block run on a small separate pool, so a loop never waits (docs/BLOCKING-WORK.md)."
```

### 4.2 `Website/images/arch-cost-per-request.png` — 2200×1080, chart

Used on: Design goals §3. Alt: "At 100 µs per request a core serves 10,000 requests a
second, at 1 µs a million; Photon's measured CPU per request is 20.4 µs over HTTP/3 and
11.1 µs over HTTP/1.1".

Sources: left card, `docs/PERFORMANCE.md` "The one idea behind everything" (table). Right
card: HTTP/3 rows from `docs/guide/benchmarks.md` "HTTP/3 on the Mac", p1 c=64
(Network.framework 235 / 227: use **227**; nginx 26.6 / 26.5: use **26.5**; Photon ngtcp2
20.4 / 20.5: use **20.4**; these are the values the existing p1 and p3 charts and gist
`adf04fb…` show); HTTP/1.1 rows from `docs/guide/benchmarks.md` "Mac: CPU per request,
after removing shared locks", keep-alive c=16 (Photon 11.1, nginx 44.4).

```text
Image name: arch-cost-per-request. Size 2200x1080. Two cards.
Title: "Cost per request is the only cost that matters"
Subtitle: "Whatever a server spends once per request is multiplied by the request rate"

Left card title: "What one core can do"
Left card subtitle: "CPU per request → most requests per second on that core"
Four rows, each a row label, then a bar on a LOG scale whose length shows requests per
second (axis ticks "10k", "100k", "1M", "10M" at equal spacing; the 10k bar must still be
visibly long, so start the axis at 1k without labelling it), then the value:
  "100 µs per request"  bar cyan   value "10,000"
  "10 µs per request"   bar cyan   value "100,000"
  "1 µs per request"    bar cyan   value "1,000,000"
  "100 ns per request"  bar cyan   value "10,000,000"
Callout at the bottom of the card: "Make each request cheaper, or run more at once"

Right card title: "Measured: server CPU per request"
Right card subtitle: "Mac mini M4 Pro, loopback; shorter is better"
Linear axis 0 to 250 µs, ticks "0 µs", "50 µs", "100 µs", "150 µs", "200 µs", "250 µs".
The plot area must end early enough that the label after the 227 bar fits in the card.
Two groups, each with a 28px/700 white group label and 38 px bars with the value and a
qualifier after it:
  Group "HTTP/3, 64 open connections"
    227   coral   value "227 µs"   qualifier "Photon on Network.framework"
    26.5  purple  value "26.5 µs"  qualifier "nginx"
    20.4  green   value "20.4 µs"  qualifier "Photon on its ngtcp2 engines"
  Group "HTTP/1.1 keep-alive, 16 connections"
    44.4  purple  value "44.4 µs"  qualifier "nginx"
    11.1  green   value "11.1 µs"  qualifier "Photon"

Footnote line 1: "Left: arithmetic, 1 second ÷ CPU per request. Right: server CPU time (user + system) divided by requests served, December 2026."
Footnote line 2: "Sources: docs/PERFORMANCE.md; docs/benchmarks/M20-no-locks.md. Load client on the same Mac; treat the numbers as relative."
```

### 4.3 `Website/images/arch-shard-dont-share.png` — 2200×1150, diagram

Used on: No shared locks §2. Alt: "With one shared lock every core waits in the same queue;
with state sharded per core each event loop owns its connections, timer, cache and counters
and nothing is shared".

Sources: `docs/PRIORITY.md` "Why" and "Rules" 1–3 (61–63% figure: "Why", #0173);
`docs/PERFORMANCE.md` §1.

```text
Image name: arch-shard-dont-share. Size 2200x1150. Two cards.
Title: "Shard, don't share"
Subtitle: "No request, stream or connection waits on state that another connection can hold"

Left card title: "Shared: every request passes one point"
Left card subtitle: "an actor, a lock, a serial queue, a shared thread"
Diagram, top to bottom: a row of four small nodes "core 1" "core 2" "core 3" "core 4";
from each a connector down to ONE problem box (coral stroke) spanning the card width,
containing "one shared lock" (36px/700 white) and under it "every request takes it; the
others wait" (25px/400 #b4bfd4); from the problem box ONE connector down to a node
"shared state". Draw the four connectors converging so the funnel is obvious.
Below the diagram, two lines of 28px/700 coral text:
  "Many cores in, one at a time out"
  "Lock spinning: 61–63% of on-CPU time under connection churn (Linux, #0173)"

Right card title: "Sharded: one owner per core"
Right card subtitle: "state belongs to one connection, or to one event loop"
Diagram: four columns, one per core, no connectors between columns. Each column, top to
bottom: a node "event loop 1" (then 2, 3, 4) with a green 3 px stroke instead of the
default stroke; under it a stack of four small nodes "connections", "timer",
"file cache", "counters". Under all four columns, one thin inset strip spanning the card
with caption "IMMUTABLE, SHARED FREELY" and text "configuration" (24px/400 white).
Below the diagram, a callout: "Synchronize per shard, never per request"

Footnote line 1: "Rules from docs/PRIORITY.md. Counters and registries are per shard and merged when read."
Footnote line 2: "Removing the sharing is the fix; an adaptive mutex, a striped lock or an atomic only makes it cheaper."
```

### 4.4 `Website/images/arch-request-path.png` — 2200×1150, diagram

Used on: The request path §1. Alt: "One connection task reads, parses, calls the handler
chain, serializes and writes: two suspensions per batch of requests, everything between
them synchronous on raw bytes".

Sources: `docs/ROADMAP.md` §5.3 (the loop); architecture gist `095e54b…` "What makes it
fast"; figures from `docs/guide/performance.md` row "Per-request CPU"
(`docs/benchmarks/M-final-micro.md`).

```text
Image name: arch-request-path. Size 2200x1150. One card.
Title: "The request path: two suspensions, no shared state"
Subtitle: "HTTP/1.1: one task per connection owns the buffer, the parser and the state machine"

Inside the card, one horizontal pipeline of five nodes joined by arrows left to right,
each node about 340 px wide and 150 px tall, with a 28px/700 white name and a second line
24px/400 #b4bfd4:
  1 "receive"        / "await: suspension 1"          (cyan 3 px stroke)
  2 "parse head"     / "synchronous, no allocation"
  3 "handler chain"  / "static dispatch"
  4 "serialize"      / "synchronous"
  5 "send"           / "await: suspension 2"          (cyan 3 px stroke)
A right-angled arrow from node 4 back to node 2, drawn below the pipeline, labelled
"next pipelined request: no await" (24px/400 #b4bfd4).
Above the pipeline, a thin inset strip spanning the card: caption
"ONE CONNECTION TASK, ONE THREAD" and text "socket → response without a hand-off"
(24px/400 white).

Below the pipeline, a row of four equal blocks (fill #21314d, rx=12), each with a
28px/700 green heading and one 24px/400 white line:
  "about 133 ns"      / "parse a head with 10 headers"
  "under 100 ns"      / "serialize a response"
  "0 allocations"     / "in Photon's code, per request"
  "about 75 ns"       / "static-file cache hit"

Below that, a row of five small nodes (fill #203554) in one line, 24px/400 white:
  "bytes, not strings"  "one receive buffer, reused"  "header names as integer IDs"
  "scan and hash in one pass"  "Date header rendered once a second"

Footnote line 1: "Loop from docs/ROADMAP.md §5.3. Micro-benchmarks: sws-bench, docs/benchmarks/M-final-micro.md, Apple M4 Pro."
Footnote line 2: "No actors, no per-request tasks and no Foundation on this path."
```

### 4.5 `Website/images/arch-layers.png` — 2200×1150, diagram

Used on: Design goals §5. Alt: "Four layers: transports, the server's task tree, protocol
state machines and the handler chain; protocol selection happens once per connection".

Sources: architecture gist `095e54b…` "Architecture" 1–6; `docs/guide/overview.md`
"Transports" and "Concurrency model"; `docs/ROADMAP.md` §5.1, §5.4. Check the Linux and
ngtcp2 wording against `docs/guide/overview.md` paragraph 1.

```text
Image name: arch-layers. Size 2200x1150. One card.
Title: "How PhotonHTTP is layered"
Subtitle: "A small core; every feature is an optional component that costs nothing when absent"

Inside the card, four full-width layers stacked top to bottom. Each layer is an inset
strip (fill #21314d, rx=12) with a 20px/700 #94b9ee caption at its top left, a row of
nodes inside, and a note (24px/400 #b4bfd4) on its own line under the nodes.

Layer 1 (top) caption "HANDLER CHAIN: A NESTED GENERIC TYPE, STATIC DISPATCH"
  small nodes: "AccessLog" "Compression" "VirtualHosts" "Auth" "Router" "StaticFiles" "Proxy"
  note: "a component you don't use isn't compiled in"
Layer 2 caption "PROTOCOLS: VALUE-TYPE STATE MACHINES, NO I/O"
  nodes: "HTTP/1.1" "HTTP/2" "HTTP/3" "WebSockets"
  note: "chosen once per connection, by ALPN or the cleartext preface"
Layer 3 caption "SERVER: A STRUCTURED TASK TREE"
  nodes joined by arrows: "server" → "listener" → "connection" → "stream"
  note: "no unstructured tasks, no actors"
Layer 4 (bottom) caption "TRANSPORTS: ONE EVENT LOOP PER CORE"
  nodes: "BSD sockets + kqueue (macOS)" "BSD sockets + epoll (Linux)"
         "TLS: Network.framework or OpenSSL" "QUIC: Network.framework or ngtcp2 engines"

Between each pair of layers draw one arrow pointing UP (from transports toward the
handler chain): that is the direction a request travels.

Footnote line 1: "Bodies are demand-driven: nothing reads ahead of the handler, and no buffer is unbounded."
Footnote line 2: "Sources: docs/ROADMAP.md §5; docs/guide/overview.md."
```

### 4.6 `Website/images/arch-quic-engines.png` — 2200×1220, diagram

Used on: One QUIC engine per core §4. Alt: "Network.framework runs every QUIC stream of the
process on one thread; Photon's engines each own a core, a kqueue, a TLS context and a
connected UDP socket per client".

Sources: left, gist `fe5a692…` "Summary" and "What the profile shows"; right, gist
`adf04fb…` "How: one QUIC engine per core" and `docs/guide/http3.md` "QUIC engines on
macOS"; figures, `docs/guide/benchmarks.md` "HTTP/3 on the Mac" p1 c=64 (8.0k, 227 µs;
147.5k, 20.4 µs; nginx 37.4k, 26.5 µs, as in the existing p1 chart).

```text
Image name: arch-quic-engines. Size 2200x1220. Two cards.
Title: "HTTP/3 on macOS: from one thread to one engine per core"
Subtitle: "Same machine, same HTTP/3 layer: what changed is who owns each connection"

Left card title: "Network.framework QUIC"
Left card subtitle: "every connection and stream of the process on one serial thread"
Diagram top to bottom: a node "one UDP socket"; connectors down to a row of six small
nodes each labelled "stream"; an inset strip with caption "EACH STREAM IS A FULL
NWCONNECTION" and text "create → start → path eval → ready → cancel → log" (24px/400
white); a connector down into a problem box (coral stroke) containing
"com.apple.network.connections" (34px/700 white), "one serial thread" (25px/400 #b4bfd4)
and a full-width coral bar 38 px high with centred text "100% CPU" (24px/700 #0f1729);
under the box a row of eleven small idle squares (#3a4866, 28 px, rx=6) followed by the
text "11 other cores: idle" (24px/400 #b4bfd4).
At the bottom of the card, 30px/700 coral: "8.0k requests a second · 227 µs of CPU each"

Right card title: "Photon's ngtcp2 engines"
Right card subtitle: "one engine per core; no lock, atomic or queue shared between connections"
Diagram: at the top left a node "engine 0" with a small node under it "listening socket";
from engine 0 an arrow to the right labelled "first packet, over a lock-free ring"
(22px/400 #b4bfd4) fanning out to three engine columns "engine 1", "engine 2",
"engine 3 … 11" (green 3 px stroke). Under each engine column a stack of three small
nodes: "its own kqueue", "its own TLS context", "connected UDP socket per client". Under
the columns an inset strip with caption "FROM THE SECOND PACKET ON" and text "the kernel
delivers each client's datagrams straight to its engine" (24px/400 white).
At the bottom of the card, a callout: "147.5k requests a second · 20.4 µs of CPU each"

Footnote line 1: "Mac mini M4 Pro, 12 cores, HTTP/3, 64 open connections, 2026-12-16; nginx on the same Mac: 37.4k requests a second, 26.5 µs."
Footnote line 2: "macOS does not spread UDP datagrams across SO_REUSEPORT sockets, so the engines share the port through connected sockets."
```

### 4.7 `Website/images/arch-engine-scaling.png` — 2200×1080, chart

Used on: One QUIC engine per core §5. Alt: "One ngtcp2 engine serves 62.5k HTTP/3 requests a
second against Network.framework's 9.1k and nginx's 45.9k; four engines serve 150k".

Source: `docs/guide/benchmarks.md` "Engines and cores", column "p1 c=64" (record
`docs/benchmarks/M20-no-locks.md`, "Mac HTTP/3 on all cores", exp at ce3403e, 2026-12-16).
Values: Network.framework 9.1k, 200 µs; 1 engine 62.5k, 16 µs; 4 engines 150k, 24 µs;
12 engines 131k, 40 µs; nginx 1 worker 45.9k, 22 µs. Re-read the table before drawing.

```text
Image name: arch-engine-scaling. Size 2200x1080. One card.
Title: "What an engine per core buys"
Subtitle: "Mac HTTP/3, 64 open connections, one request at a time each: requests per second, then server CPU per request"

Linear axis 0 to 160k, ticks "0", "40k", "80k", "120k", "160k". The plot area ends about
600 px before the card's right edge so the labels after the longest bar fit.
Five rows, 48 px bars, each with a row label, the value in the bar's colour, and a
qualifier:
  "Photon on Network.framework"    9.1    coral   value "9.1k"    qualifier "200 µs per request"
  "nginx 1.31.11, 1 worker"        45.9   purple  value "45.9k"   qualifier "22 µs"
  "Photon, 1 ngtcp2 engine"        62.5   cyan    value "62.5k"   qualifier "16 µs"
  "Photon, 4 ngtcp2 engines"       150    green   value "150k"    qualifier "24 µs"
  "Photon, 12 ngtcp2 engines"      131    cyan    value "131k"    qualifier "40 µs"
Callout under the rows: "One engine alone is ahead of nginx's single worker"

Footnote line 1: "oha 1.17 over HTTP/3, loopback, Mac mini M4 Pro, 2026-12-16, load average 3.4–10.2. Past 4 engines the load client, at about 5 cores, is the limit."
Footnote line 2: "Later work (engine packing, socket reuse, fewer engine jobs per request) brought the 12-engine default to 20–23 µs per request."
```

### 4.8 `Website/images/arch-optimize-order.png` — 2200×1000, diagram (optional)

Used on: Design goals §6. Alt: "Optimize in order: structure first, then allocations and
conversions, then micro-tuning, measuring each step".

Sources: `docs/PERFORMANCE.md` §10; step 1 figure from gist `adf04fb…` "How it got there"
(#0214: 9k → 130k requests a second); step 2 figure from `docs/guide/performance.md` (zero
allocations).

```text
Image name: arch-optimize-order. Size 2200x1000. One card.
Title: "Optimize in order, and measure every step"
Subtitle: "The big multiples come from structure; micro-tuning comes last and only with measurements"

Three columns of equal width joined by right-pointing arrows. Each column is a node-style
box about 600 px wide and 520 px tall with: a large numeral ("1", "2", "3", 72px/700, in
the column colour), a heading 36px/700 white, three lines of 25px/400 white, and at the
bottom one line 26px/700 in the column colour.
  Column 1, green: heading "Structure"
    lines "remove shared state" / "no per-item async or objects" / "spread work across cores"
    bottom "9k → 130k HTTP/3 requests a second"
  Column 2, cyan: heading "Allocations and conversions"
    lines "bytes instead of strings" / "integers instead of floating point" / "indices instead of copies"
    bottom "0 allocations per request"
  Column 3, #b4bfd4: heading "Micro-tuning"
    lines "SWAR or SIMD scanning" / "custom hashing" / "specialized tables"
    bottom "only after 1 and 2"
Callout under the columns: "Measure before and after each change; record the machine and the load average"

Footnote line 1: "Order from docs/PERFORMANCE.md §10. 9k → 130k: one QUIC engine per core on the Mac (#0214), 2026-12-16."
```

### 4.9 `Website/images/arch-blocking-pool.png` — 2200×1000, diagram (optional)

Used on: No shared locks §7 (and may be shown on One thread per core §6). Alt: "Event loop
threads never block: a cache hit answers inline, a miss runs on a small pool of blocking
threads and the task resumes on its own loop".

Source: `docs/BLOCKING-WORK.md` "Rules" and "In Photon (#0205)". No numbers.

```text
Image name: arch-blocking-pool. Size 2200x1000. One card. No numbers in this image.
Title: "Blocking work never stalls an event loop"
Subtitle: "Only calls that can actually block leave the loop, and the task comes back to the loop that owns it"

Left half: a tall node "event loop thread" (green 3 px stroke) containing two stacked
small nodes "connection task" and "connection task". From the upper task a short arrow to
a callout-style green box: "cache hit: answered inline, no hop".
Right half: an inset strip with caption "BLOCKING POOL: PLAIN THREADS THAT MAY BLOCK"
containing a row of four small nodes "thread" "thread" "thread" "thread".
Between them two arrows: one from the lower connection task to the pool labelled
"runBlocking { open, stat, read }" (24px/400 #b4bfd4, above the arrow); one from the pool
back to the same task labelled "result; resumes on its own loop" (below the arrow).
Under the diagram two lines, 28px/700:
  cyan:  "Leaves the loop: a file-cache miss, a revalidation, a read that is not in the page cache"
  green: "Stays inline: cache hits, remembered 404s, sendfile from the page cache"

Footnote line 1: "Never per request: each call costs a thread hand-off and the pool's queue is shared. Source: docs/BLOCKING-WORK.md (#0205, #0207)."
```

### 4.10 Acceptance for the image agent

- Nine PNGs in `Website/images/` (seven if the optional two are deferred), each exactly the
  stated pixel size (Pillow or `sips -g pixelWidth -g pixelHeight`), each under 400 KB.
- Background pixel at (10,10) is `#0f1729`; a card pixel is `#18233b`.
- Every string appears exactly as written in the brief; no extra numbers; nothing clipped
  or overlapping (the `--check` mode passes, and each PNG has been opened and looked at).
- Side by side with `photon-beats-nginx-h3.p1-hero.png` the title, subtitle, cards and
  footnotes sit at the same positions and sizes.
- `git status` shows only `scripts/website-images/arch_images.py` and the PNGs.

## 5. Build steps for the page writer

Start after the images exist (or write the pages first and add image lines after; the
build does not fail on a missing image, but the link check below will).

1. **Create** `docs/guide/one-thread-per-core.md`, `design-goals.md`, `no-shared-locks.md`,
   `request-path.md`, `quic-engines.md` from section 1. Each starts with `# <Title>` and a
   lead paragraph. Images go on their own line as
   `![<alt from section 4>](../../Website/images/<name>.png)`; alt text must not contain `]`
   or `)`. Link other guides as `name.md` and repository files as `../PERFORMANCE.md`; the
   build rewrites both. `h2`/`h3` headings get anchors and a table of contents
   automatically.
2. **Edit `scripts/build-website.sh`:** add `"Design"` to `GROUPS` after
   `"Build your own server"`; add five rows to `PAGES` after `choosing-components` with the
   titles and descriptions from section 1, group `"Design"`, source `"guide"`. Nothing else
   in the script changes.
3. **Edit existing guides** as listed in section 2 (one link each in `overview.md`,
   `performance.md`, `benchmarks.md` twice, `http3.md`; five rows in `README.md`).
4. **Edit `Website/index.html`:** the new section and the `.fine` link from section 2.
   Keep the existing classes; add no CSS unless the owner answers open question 2.
5. **Run** `scripts/build-website.sh`. Expect "wrote 44 files under Website/" (34 today
   plus an `.html` and an `.md` for each of five pages) and no "guides not on the site"
   warning. Do not edit files under `Website/docs/` by hand.
6. **Checks:**
   - `git status`: ten new files under `Website/docs/`; changed `Website/docs/*.html`
     (sidebar), `llms.txt`, `llms-full.txt`, `sitemap.xml`.
   - Link crawl, offline: for every `href` and `src` in `Website/index.html` and
     `Website/docs/*.html` that is not `http(s):`, `mailto:` or a bare `#`, the target file
     exists under `Website/` (a directory target means its `index.html`), and every
     `#fragment` matches an `id` in the target page. A short `python3 -I` script with
     `html.parser` does it; zero misses required.
   - Every `<img>` in the five new pages points at a file in `Website/images/` whose pixel
     width is 2200.
   - Numbers: `grep` each figure used on the new pages in its cited source file; the
     strings must match. The setup page's sections 1–3 must contain no figures.
   - Serve locally on loopback with a free port through the guard
     (`scripts/guarded.sh -t 120 -- photon serve Website --port 0`, or the orchestrator's
     `batty server serve Website`), then `curl -sf` each new page and each new image and
     check for `200`. Stop the server; `pgrep -fl "$PWD/.build"` must print nothing.
   - Light and dark: the site switches on `prefers-color-scheme`. Look at one new page and
     the home section in both. The images are dark in both; in light mode check that the
     page reads well around them.
   - Narrow screen (about 400 px): images scale to the column; the alt text and the
     surrounding prose carry the same facts as the image.
7. **Do not** deploy, tag or commit; the orchestrator decides. Deployment targets, when it
   does: photon-http.sstools.co and swift.sstools.co.

## 6. Open questions for the owner

1. **Wording of the one-thread-per-core claim.** The plan says Swift Concurrency keeps
   "about one thread per core" and removes the *excess* switching and locking, and that
   Photon's connections run on its own per-core event loops (each a `TaskExecutor`), not on
   the default cooperative pool. It avoids "totally eliminates": the process also has a
   small blocking pool and Network.framework's queues. Say if stronger wording is wanted.
2. **Image corners.** Existing chart images sit square-cornered on the page. One CSS line
   (`.prose img, section img { border-radius: var(--radius); }` in `site.css`) would round
   all of them, the benchmarks page included. Not in the plan unless approved.
3. **Group name, placement and top nav.** "Design", between "Build your own server" and
   "Performance"; top nav unchanged (a fifth item is tight at 560 px).
4. **Private API mention.** The QUIC page says two Network.framework experiments used
   private calls for measurement only, as the public gist does. Drop it if that should not
   be on the product site.
5. **Generator in the repository.** The plan commits `scripts/website-images/arch_images.py`.
   The script that drew the existing four charts is not in the repository; if it exists
   elsewhere, the image agent should extend it instead.
6. **Gist image.** `network-framework-quic.png` in the gist already shows the left half of
   `arch-quic-engines.png`. The plan draws a new before/after image rather than copying it.
