# Top priority: no thread locking on the request path

This is Photon's first architectural requirement. It outranks features, milestones and
convenience. When a change conflicts with it, the change loses.

## The requirement

**No request, stream or connection waits on state that another connection can hold.** Each
connection's state belongs to one owner, and that owner is one thread. Nothing that runs per request, per frame, per
packet or per connection takes a lock, atomic, actor, serial queue or shared thread that other
connections also use.

## Why

Work spread across many cores gains nothing if every item passes through one shared thing:
an actor, a lock, a queue or a thread. Upstream parallelism collapses to serial at that point,
and the coordination often costs far more than the work it guards. Giving each core private
state and merging once removes the bottleneck. Replacing an actor with a lock does not: a lock
still coordinates per item.

Photon has made the same mistake. Lock spinning measured 61–63% of on-CPU time under connection
churn on Linux (#0173). M20 removes it.

## Rules

1. **Shard, don't share.** State is per connection, or per event loop or engine thread (one
   per core). Configuration is immutable. Counters and registries are per shard, merged when
   read.
2. **One owner from socket to response.** A connection's tasks run on the thread that owns its
   socket (a per-loop `TaskExecutor`), with no hand-off to another thread per request.
3. **Synchronize O(shards), never O(requests).** Under `Connection: close`, each connection is
   one request, so per-connection shared state counts as per-request state.
4. **Remove the sharing; don't make it cheaper.** An adaptive mutex, a striped lock, an atomic
   or a faster queue is not a fix for a shared hot path. Striping is allowed only where the
   work can't be partitioned, and only if one hot key can't funnel everyone onto a single
   stripe.
5. **Allowed:** a per-connection lock that only that connection's own tasks touch (one owner,
   rare access from another task); locks taken only at startup, reload or shutdown.
   Anything else needs the owner's approval and a contention benchmark.
6. **Prove it under contention.** Request-path changes are benchmarked at c=16 and c=64,
   keep-alive and `Connection: close`, with CPU per request and a profile showing no lock
   frames on top.

What cannot be fixed inside Photon: Network.framework serializes QUIC on one queue and delivers
I/O on its own queues. The ngtcp2 engine is the multi-core path on macOS.

## Review question

For every change on the request path, ask: *what does this touch that another connection also
touches, and how often?* If the answer is "something, per request or per connection", stop.

## Related docs

- `docs/PERFORMANCE.md`: the full performance principles and review checklist (§1 Shard,
  don't share; §6 concurrency tools).
- `docs/ROADMAP.md` §7 and §8 (M20): where the principles map to code, and the milestone
  that removes the existing shared locks.
- `issues/Issues.md` (Milestones): M20 blocks all other work. Its issues are #0173, #0187–#0195, #0205, #0206, #0207, #0208, #0209, #0211, #0212, #0213, #0214, #0215, #0216, #0217, #0218, #0219, #0220, #0221, #0222 and #0223.
- `docs/BLOCKING-WORK.md`: how to run blocking calls without stalling an event loop (#0205).
- `AGENTS.md` (Code rules): the hard rules agents follow.
