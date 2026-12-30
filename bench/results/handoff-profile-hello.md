# Dispatched handoff: thread context switches per request

Server: bench/servers/srv_qummy.nim built from the base tree, default dispatched configuration, PORT 8095, wrk with min(4, connections) threads for 10 s. Counts come from /proc (voluntary_ctxt_switches); req/s is context only, the published numbers are in the paired results.

| run | connections | threads | requests | req/s | voluntary switches per request, all threads | busiest thread, switches per request |
| --- | --- | --- | --- | --- | --- | --- |
| dispatched | 1 | 102 | 112848 | 11283.60 | 2.811 | 1.807 |
| dispatched | 16 | 102 | 379779 | 37923.62 | 1.008 | 0.010 |
| dispatched | 128 | 102 | 458972 | 45735.10 | 1.003 | 0.010 |
