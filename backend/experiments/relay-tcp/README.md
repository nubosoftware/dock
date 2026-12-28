# TCP relay experiment (throwaway)

Can a TypeScript relay forward sessions cheaply enough? It checks no tickets, so never expose it to a network.

    node bench.ts                          # about a minute
    SECS=8 SESSIONS=1,10,30 node bench.ts  # the run below, about 4 minutes

## Results, 2026-12-28

Apple M5 Pro, Node 22.23.2, Bun 1.4.2, everything on one Mac over loopback. Synthetic 60 fps sessions, 8 seconds, one run each.

| Sessions x Mbit/s | Direct p50 / p95 ms | Node p50 / p95 ms | Bun p50 / p95 ms | CPU of one core, Node / Bun |
|---|---|---|---|---|
| 1 x 4 | 0.12 / 0.19 | 0.20 / 0.33 | 0.19 / 0.29 | 1.0% / 1.1% |
| 10 x 4 | 0.06 / 0.11 | 0.10 / 0.17 | 0.09 / 0.14 | 3.9% / 3.9% |
| 30 x 4 | 0.05 / 0.09 | 0.09 / 0.14 | 0.09 / 0.14 | 7.2% / 8.4% |
| 1 x 30 | 0.14 / 0.22 | 0.24 / 0.40 | 0.25 / 0.42 | 1.2% / 1.5% |
| 10 x 30 | 0.08 / 0.12 | 0.12 / 0.17 | 0.13 / 0.20 | 4.3% / 5.8% |
| 30 x 30 | 0.07 / 0.11 | 0.12 / 0.20 | 0.13 / 0.24 | 9.1% / 12.9% |

Real app through `adapter.ts` and the relay, 1080p at 3.0 Mbit/s, one run each, capture to decoded p50 / p95: direct 6.1 / 7.2 ms, Node 6.5 / 7.5 ms, Bun 6.5 / 7.3 ms. All held 60 fps with no skipped frames. The relayed runs also include the adapter's two extra hops.

Data accepted from a host when the viewer stops reading, 5 runs: direct 0.8-1.5 MiB, Node 1.5-2.6 MiB, Bun 2.5-7.6 MiB. Direct shows that much of this is operating system socket buffering.

## What it means

- CPU and added delay are no reason to leave TypeScript.
- Node queued less than Bun for a stalled viewer, and used less CPU at the higher load.
- At 4 Mbit/s, 1.5 MiB is about 3 seconds of video. The host's limit of 3 to 12 unacknowledged frames must keep queues short; the relay's backpressure alone will not.

Not measured: real networks, packet loss, distance, Linux servers, network card and TLS cost, more than 30 sessions.
