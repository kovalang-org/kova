# Deadline and task cases

Each case has its own deadline for all test and program variants. Keep the program schedules separate from the larger test groups. The runner requires at least one test in a release case, so each program case keeps its related smoke tests.

| Case | Coverage |
| --- | --- |
| `deadlines` | Simulated fetch, retry, and transfer limits |
| `deadlines_tasks` | Task and resource behavior at a deadline or stop |
| `deadlines_programs` | Real-clock deadline tests and fetcher runs |
| `spawn_borrows` | Borrows from locals, places, and constants |
| `spawn_borrows_values` | Copies, borrowed interfaces, function values, and early exits |
| `spawn_borrows_gallery` | Gallery fetch and resize tests and program runs |
| `waitgroup` | Fetches, profile loading, and per-connection handlers |
| `waitgroup_servers` | Reduction, saving, and signal-driven shutdown |
