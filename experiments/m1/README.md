# Milestone 1: how listeners join the transaction

> Kept as it was in milestone 1, with the names of that time. `run_in.sh` needs the `events` folder of commit `6a0c958`.

Experiments for open question 1 of the [spec](../../docs/spec.md). Blood 0.0.25, SQLite on disk and PostgreSQL 16.3. This is not library code.

| Design | Idea |
|---|---|
| prototype | today's library, with the publisher and listeners provided outside `in_tx` |
| B `ambient` | one `sql.Db` layer, `tx.Joining`, knows the open transaction of the running task and sends every call to it |
| C `explicit` | the transaction id travels with the event; each listener is rebound with `sql.InTx` |
| D `combined` | B, and `in_tx` also rebinds `sql.Db` with `sql.InTx` |

| Test (PostgreSQL) | prototype | B | C | D |
|---|---|---|---|---|
| Eight shared scenarios | 0 | 8 | 7 | 8 |
| Parallel transactions stay apart | not run | pass | pass | pass |
| Repository provided outside rolls back (one of the eight) | fail | pass | **fail** | pass |
| Task forked in the transaction | not run | refused at compile time | pass | pass |
| The same, through a repository | not run | refused at compile time | **fail** | **fail** |
| Publishing outside a transaction | compiles | refused at compile time | refused at compile time | refused at compile time |

SQLite, out of the eight plus the parallel one: prototype 0 of 8, B 9, C 1, D 9. C fails there with `Busy` because the repository uses the outer connection.

Without the compile-time refusal, B also let forked tasks write outside the transaction.

**Chosen: B.** It is now in `events/tx.blood` and `tx_pg/`. Two checks came first (`checks/`):

1. **A repository below the layer, on the original `sql.Db`, then a forced rollback.**
   - Listed before the joining layer in the same `provide`: it joins. The order does not matter.
   - In an outer `provide`, PostgreSQL: its write stayed committed (`audit=1`) with no error.
   - In an outer `provide`, SQLite: `Busy`, nothing written.
   - Fix: `tx.pg.Open` owns the pool, so nothing below it has a `sql.Db` and that wiring does not compile (`negative/below.blood`). `tx.Joining` refuses PostgreSQL at startup. `sql.sqlite` has no public pool, so SQLite keeps failing with `Busy`.
2. **The task forgets its transaction in every exit.** Passes in all: 8 exits on SQLite and 11 on PostgreSQL, including a lost connection and a cancellation during `COMMIT`.

Known gap of B: the refusal looks at the function's own `needs`. A layer that starts tasks internally is not detected.

## Layers that fork, and independent listeners that publish

A repository above the joining layer writes from another task (`with_timeout`, or its own `fork`) inside `in_tx`, then the use case fails:
- PostgreSQL: the write stays committed (`audit=1`) with no error, in both cases.
- SQLite: `Busy` after the busy timeout, nothing written.

Blood 0.0.25 offers no way to detect the fork. Tried:

| Idea | Result |
|---|---|
| Wrap `Tasks` and intercept `fork` | refused: only `std` may implement it |
| The same in a local `ffi` package with `std.Unsafe` | `fork` cannot be delegated: it is sealed |
| `in_tx` opens a `scope`; the layer asks `scope_watches(token)` | a deriver cannot build `scope`, and a `CancelToken` is not `Portable`: no `Mutex`, `Shared`, `Channel` or shareable layer accepts it |
| A layer that holds the scope open | `unsupported construct: layer_step` |
| `scope_context`, `std.rt` | sealed |

`pending/` holds two tested patches against milestone 1, now both applied to the library:
- `strict_writes.patch`: a write with no open transaction in its task fails with `sql.Error.Transaction`. It stops both cases on both databases.
- `independent_listeners.patch`: an `Independent` listener can call an `in_tx` function that publishes. Today that does not compile.

`strict_writes` was not enough. It looks at which `sql` function was called, so `INSERT ... RETURNING` through `query_as` or `scalar` escaped it, and it refused the first statement of `sql.migrate`. The library now asks PostgreSQL to refuse writes, and reads the SQL text on SQLite.

Three ways to run one query outside a transaction on PostgreSQL. Median / p95 in microseconds of a primary-key `SELECT`, release build, the three interleaved in one process:

| | Local, 4000 each | Local, second run | 5 ms added delay, 300 each | Server connections after 100 failed queries |
|---|---|---|---|---|
| no protection | 367 / 563 | 389 / 553 | 6056 / 6244 | not measured |
| `BEGIN READ ONLY`, query, `COMMIT` in a batch | 387 / 601 | 409 / 602 | 6107 / 6312 | 100 |
| mark the batch read-only (chosen) | 387 / 588 | 406 / 591 | 6108 / 6281 | 1 |

In the prototype a listener that publishes does not compile (`provider_cycle`). B, C and D queue its events in `events.Outbox`, and the publisher that called it drains them.

Run inside the `zenwave-blood-dev:0.0.25` image, with this folder at `/x` and the library's `events/` at `/events`:
`bash /x/run_in.sh <prototype|ambient|explicit|combined> <sqlite|pg|check> [outside|fork]`. The `pg` run expects PostgreSQL on 127.0.0.1:5432, password `probe`, with databases `t0` to `t32`. `CHECK=below` or `CHECK=exits` runs one of the two checks. `NEG=1 ... pg below` compiles the PostgreSQL negative case.
