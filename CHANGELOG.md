# Changelog

## v0.2.1 (2027-01-01)

**It needs Blood 0.0.29, and Blood now asks for more:** on PostgreSQL the services `crypto.Crypto` and `tls.Tls`, on SQLite the capability `.Random`, and a `source` in each grant. The [`provide` and the grants before and after](#upgrade-from-v020) are below.

Nothing else changes in blood-tx-events: the API, the table, `events.SCHEMA_*` and the behaviour are the ones of v0.2.0. For Blood 0.0.25, stay on v0.2.0.

Formerly blood-transfusion: the repository is now `https://github.com/ZenWave360/blood-tx-events`. The names of the packages do not change.

### Upgrade from v0.2.0

**The database does not change.** Unfinished publications of v0.1.0 and v0.2.0 stay in the table, and this version delivers them. One that was being delivered when its process died is tried again when its lease ends.

**1. The versions.** In `package.blood`, change `toolchain: "0.0.25"` to `toolchain: "0.0.29"`, and `rev: "v0.2.0"` to `rev: "v0.2.1"` in every package of the library. Change their `url` too, to `https://github.com/ZenWave360/blood-tx-events.git`, in all of them at once: GitHub still redirects the old one. Copy `check_listeners.sh` again.

**2. On SQLite,** `.Random` and `source`:

```blood
// Before
        Dep { name: "sql.sqlite", source: .Blood, caps: [.Clock, .Fs, .Stdio] }
        Grant { via: ["sql.sqlite", "bsqlite"], caps: [.Clock, .Fs, .Stdio] }

// After
        Dep { name: "sql.sqlite", source: .Blood, caps: [.Clock, .Fs, .Random, .Stdio] }
        Grant { via: ["sql.sqlite", "bsqlite"], source: .Blood, caps: [.Clock, .Fs, .Random, .Stdio] }
```

`std.sys.Host` already provides `std.sys.Random`. A function of yours that opens the database with `sql.sqlite.Open` or `sql.sqlite.Memory` needs it in its `needs`.

**3. On PostgreSQL,** two dependencies, one grant less, and `source`:

```blood
// Before
        Grant { via: ["tx.pg", "sql.pg"], caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "pg"], caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "sql.pg", "tls"], caps: [.Fs] }
        Grant { via: ["tx.pg", "pg", "tls.io"], caps: [.Fs, .Net] }

// After
        Dep { name: "crypto", source: .Blood }
        Dep { name: "tls", source: .Blood, caps: [.Fs] }

        Grant { via: ["tx.pg", "sql.pg"], source: .Blood, caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "pg"], source: .Blood, caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "pg", "tls.io"], source: .Blood, caps: [.Fs, .Net] }
```

And in `main`:

```blood
// Before
    provide { std.sys.Host, std.tasks.PoolTasks, events.log.Stderr, tx.pg.Open(...), ... } { ... }

// After
    provide { std.sys.Host, std.tasks.PoolTasks, crypto.Unaudited, tls.Unaudited, events.log.Stderr, tx.pg.Open(...), ... } { ... }
```

These two are what Blood 0.0.25 used by itself. The README says which others there are.

**4. Run `blood pkg lock`.** It prints the exact line of anything that is still missing. Your other dependencies may ask for more too: that is Blood 0.0.29, not this library. If you set `BLOOD_DB`, give it a new path: Blood 0.0.29 cannot open the cache of 0.0.25 (`DiskFault.Corrupt`). Without it, each version has its own.

**5. Migrations on SQLite.** With `sql.migrate` below `tx.sqlite.Join`, a migration that starts with `PRAGMA foreign_keys` now fails with `sql.Error.Usage`. On Blood 0.0.25 it ran, but SQLite ignored that line. Run `sql.migrate` before the joining layer:

```blood
provide { sql.sqlite.Open("shop.db", .{}) } { let _ = sql.migrate(MIGRATIONS)? }
provide { sql.sqlite.Open("shop.db", .{}), tx.sqlite.Join, ... } { ... }
```

## v0.2.0 (2026-12-31)

From what the first application found. It needs Blood 0.0.25. The table and `events.SCHEMA_*` do not change.

### Changes that can break an application

- A transactional function must have `tx.Current` in its `needs`. Without it, it does not compile. Forgetting `.in_tx` outside a transaction does not compile either.
- After a failed `events.publish`, the transaction can only roll back, also when the error is caught. Before, it committed what the listener had written until then. Use `events.try_publish`.
- `tx.Current` and `tx.Manager` have one more operation, `rollback_only`. Only a layer of your own for one of them must change.
- New names: `events.Publication` has `listener` and `attempts` instead of `subscriber_id` and `completion_attempts`, and `tx.CommitSignal.None` is `tx.CommitSignal.Ignore`. The columns of the table keep theirs.

### Upgrade from v0.1.0

**The database does not change,** so there is no migration to write or to run. Unfinished publications stay in the table, and the new version delivers them. One that was being delivered when its process died is tried again when its lease ends. This needs the same names for the listener and the event type as before. An application of v0.1.0 and one of v0.2.0 can share the database.

**1. The version.** Change `rev: "v0.1.0"` to `rev: "v0.2.0"` in every package of the library, run `blood pkg lock`, and copy `check_listeners.sh` again.

**2. `tx.Current` in every transactional function.** The compiler names each function that does not have it.

```blood
// Before
@derive(tx.Transactional)
fn rename(id: i64, name: str) needs { sql.Db } fails { sql.Error } { ... }

// After
@derive(tx.Transactional)
fn rename(id: i64, name: str) needs { sql.Db, tx.Current } fails { sql.Error } { ... }
```

If the compiler then says that a call needs `tx.Current`, that call has no `.in_tx`, and ran without a transaction of its own. Write `rename.in_tx(id, name)?`, or add `tx.Current` to the `needs` of the function that calls it if it is always part of a transaction.

**3. A `catch` around `events.publish`.** The compiler does not find these: look for them. If the function goes on after the `catch`, it now fails with `sql.Error.Transaction`.

```blood
// Before: committed the order, and what the listener had written until it failed
let accepted = try { events.publish(OrderPlaced { id })?; true } catch { events.ListenerFailed { .. } => false, e => fail e }

// After: keeps the order, and nothing of the event
let accepted = events.try_publish(OrderPlaced { id })?.result().is_ok()
```

The function also needs `tx.Manager`. A `catch` around `publish_order.in_tx(...)`, with the `events.publish` inside, still works.

**4. New names.** The compiler finds these.

```blood
// Before
for p in events.abandoned()? { std.sys.Stdio.eprintln("${p.subscriber_id} ${p.completion_attempts}") }
provide { tx.CommitSignal.None, sql.sqlite.Memory, tx.sqlite.Join } { ... }

// After
for p in events.abandoned()? { std.sys.Stdio.eprintln("${p.listener} ${p.attempts}") }
provide { tx.CommitSignal.Ignore, sql.sqlite.Memory, tx.sqlite.Join } { ... }
```

Your SQL does not change: the columns are still `subscriber_id` and `completion_attempts`, also in a query that returns `events.Publication`.

**5. Optional.** `tx.pg.migrate` instead of `sql.migrate` on PostgreSQL, `events.log.Stderr` instead of a log of your own, and `events.testing.deliver_pending` instead of `events.internal.deliver_pending` in tests.

### New

- `events.try_publish` publishes in a savepoint, and returns the `events.ListenerFailed` of an `InTransaction` listener instead of failing with it.
- The answer of `events.try_publish` is an `events.Tried`, and its `.result()` gives a `Result<(), events.ListenerFailed>`. Ignoring an `events.Tried` does not compile.
- `tx.Current.rollback_only()` makes the open transaction, or the open savepoint, able only to roll back.
- `commit_on`, an option of `tx.Transactional`, for errors that commit and still fail.
- `events.testing.deliver_pending` and `events.testing.publications`, for the tests of an application.
- `tx.pg.migrate`, for several instances that start together.
- `events.log.Stderr`, an optional log for warnings and errors. It is a package of its own, `events.log`, because it needs `.Stdio`.

### Clearer errors

- A bundle in the `needs` of a function with a derive is refused with its name and what to write instead.

### Tools

- `check_listeners.sh` 0.2.0 prints its version. Copy it again.

## v0.1.0 (2026-12-30)

The first version. It needs Blood 0.0.25.

### Transactions (`tx`, `tx.pg`)

- `@derive(tx.Transactional)` writes `<name>.in_tx`. A typed error that leaves the function rolls back. A nested one is a savepoint.
- `@derive(tx.ReadOnly)` gives several reads one snapshot, and refuses to write or publish.
- Repositories and listeners join the open transaction. Ordinary SQL writes outside a transaction are refused. `sql.exec_script` and `sql.migrate` can write outside one for schema operations.
- If a nested rollback fails, the whole transaction is lost, never half stored.
- An after-commit signal, `tx.CommitSignal`, that other code can use without `events`.
- SQLite with `tx.sqlite.Join`, and PostgreSQL with `tx.pg.Open`.

### Events (`events`)

- Typed events, and four kinds of listener: `InTransaction`, `AfterCommit`, `AfterCommitWithoutTx` and `Independent`.
- A stored publication for each event and listener after the commit, with its status, attempts and last error.
- `events.with_delivery` delivers them, retries with growing waits, recovers what a crash interrupted, and gives up after a maximum of attempts.
- `events.abandoned` and `events.retry_abandoned`, for the publications given up.
- `events.Delivery`, with the event id and the attempt, for idempotent external calls. The event id is shared by all listeners and attempts of an event.
- Completed publications are kept, or deleted after some time.
- `events.Publisher.WithoutDelivery`, for tests and for processes that only publish.
- `events.SCHEMA_SQLITE` and `events.SCHEMA_PG`, the table as a migration of the application. Their text will not change.

### Tools

- `check_listeners.sh` finds the listeners that no program provides.
