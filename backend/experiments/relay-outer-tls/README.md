# Outer TLS around the relay connection

`node bench.ts`, about 40 seconds. The real relay in `src/relay.ts`, 15 sessions at 60 fps for 4 seconds, two runs each. Apple M5 Pro, Node 22.23.2, loopback, 2026-12-28.

| Mbit/s each | Outer TLS | p50 ms | p95 ms | Relay CPU of one core |
|---|---|---|---|---|
| 4 | no | 0.09 | 0.14 | 5.9-6.2% |
| 4 | yes | 0.10-0.11 | 0.16 | 7.1-7.3% |
| 30 | no | 0.12 | 0.18 | 7.4% |
| 30 | yes | 0.15-0.18 | 0.27-0.30 | 9.8-11.2% |

Cheap enough to use. Not measured: the extra CPU in the apps, and Linux servers.
