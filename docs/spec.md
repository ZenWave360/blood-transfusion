# blood-tx-events: specification

This is how v0.2 behaves, and why. It is checked with Blood 0.0.29, SQLite on disk and PostgreSQL 16.3. For a first look, read the [README](../README.md).

The full design of the publication log is in [event-publication-registry.md](event-publication-registry.md).

## 1. Problem

In a modular monolith, modules must react to each other without knowing each other. Some reactions must succeed or fail with the original operation. Others must happen only after it commits, and must not get lost. Spring solves this with `@Transactional` and Spring Modulith. This library solves it with Blood's own mechanisms: layers, `needs`, `fails` and `@derive`.

It is a general-purpose library. Nothing in it may depend on one application.

## 2. Scope

In scope: declarative transactions on functions, including read-only ones, typed events, four listener modes, a publication log with a status per event and listener, retries, recovery of interrupted publications, SQLite, PostgreSQL, several application instances on one PostgreSQL database.

Out of scope: external brokers, exactly-once delivery, automatic discovery of listeners by the compiler.

One library, three packages:

| Package | Folder | Content |
|---|---|---|
| `tx` | `lib/tx` | transactions, and `tx.sqlite`. It does not know `events` |
| `tx.pg` | `lib/tx_pg` | PostgreSQL. Apart, so SQLite applications do not download its driver |
| `events` | `lib/events` | publishing, listeners, publication log and delivery. It uses `tx` |

A project outside this repository takes them from Git, each with its folder as `path` and all with the same `rev`. Checked on both databases.

`tx.internal` and `events.internal` hold what the generated code needs. The compiler does not stop an application from using them, but they can change at any time. The example is in `examples/shop`, the tests in `tests`.

## 3. Public API

An event is a plain typed struct. A module publishes it without knowing its listeners:

```blood
@derive(std.Json, events.Event)
pub struct OrderPlaced { pub id: i64, pub qty: i64 }

events.publish(OrderPlaced { id, qty })?
```

A listener is a public function with exactly one parameter, the event. Its signature declares its dependencies and errors. The derive chooses the mode. Each module exports its listeners in a bundle:

```blood
@derive(events.AfterCommit)
pub fn send_confirmation(e: orders.OrderPlaced) needs { Mailer } fails { MailError } {
    Mailer.send("order ${e.id} confirmed")?
}

pub bundle Module = { Mailer.Fake, send_confirmation.Listener }
```

A transactional function gets a generated `in_tx` variant:

```blood
@derive(tx.Transactional)
pub fn place(id: i64) needs { sql.Db, tx.Current, events.Publisher } fails { sql.Error, events.ListenerFailed } { ... }

place.in_tx(1)?
```

Only this `in_tx` provides `tx.Current`, and `events.publish` needs it. The derive refuses a transactional function without `tx.Current` in its `needs`, so forgetting `.in_tx` outside a transaction does not compile. `tx.ReadOnly` cannot have it: there, forgetting `.in_tx` compiles, and the reads do not share a snapshot.

An option on one parameter chooses errors that commit: `fn pay(@tx.Transactional(commit_on: "PaymentError.Refused") id: i64)`. `in_tx` commits and fails with the same error.

A function that only reads can ask for one consistent snapshot:

```blood
@derive(tx.ReadOnly)
fn report(id: i64) -> Report needs { sql.Db } fails { sql.Error } { ... }

report.in_tx(1)?
```

The complete `provide`, with the listeners of each module once:

```blood
// SQLite
provide { std.sys.Host, std.tasks.PoolTasks, MyLog,
          sql.sqlite.Open("app.db", .{}), tx.sqlite.Join,
          events.Live, orders.Module, notify.Module } { serve()? }

// PostgreSQL: `tx.pg.Open` opens the database itself
provide { std.sys.Host, std.tasks.PoolTasks, MyLog,
          tx.pg.Open(tx.pg.config(url)?),
          events.Live, orders.Module, notify.Module } { serve()? }

fn serve() needs { events.DeliveryNeeds } fails { sql.Error, events.ListenerFailed, StartError } {
    // Creates what is missing, on every start.
    let _ = sql.migrate([
        sql.Migration { version: 1, name: "events", up: events.SCHEMA_SQLITE },   // PostgreSQL: events.SCHEMA_PG
        sql.Migration { version: 2, name: "orders", up: "CREATE TABLE orders(id BIGINT PRIMARY KEY, qty BIGINT NOT NULL)" },
    ])?
    events.with_delivery { worker => provide { events.Publisher.WithDelivery(worker) } {
        listen()?
    } }?
}
```

`MyLog` is any `std.Log` layer. `events.log.Stderr` is a simple one. `events.Live` is everything else the library needs. `events.DeliveryNeeds` is what a function that calls `with_delivery` needs. It must be a function: Blood does not accept that call directly inside the `provide`.

| If you forget | Result |
|---|---|
| the log, `tx.sqlite.Join` or `events.Live` | it does not compile |
| `events.with_delivery`, and the application publishes | it does not compile: nothing provides `events.Publisher` |
| the bundle of a module | it compiles, and its listeners never run: `check_listeners.sh` fails, with the limit of section 8 |

**`events.with_delivery`**
- A worker delivers events while the block runs.
- When the block ends, also with an error, the worker finishes the listener it is running and the queued `Independent` ones. Publications not started yet stay stored. An `Independent` event published during that last pass is not delivered, and is logged. If nothing receives the log, `with_delivery` fails with `events.ListenerFailed`, error `events.Stopped`.
- An error of the block reaches the caller unchanged. `sql.Error` and `events.ListenerFailed` are added, so the function that calls it declares both. If the publications cannot be read, for example without their table, it fails before running the block.
- If the caller itself is cancelled, the running `AfterCommit` listener is undone and will be tried again.
- A database error during delivery is logged, once until it changes.
- A layer that publishes, such as a service with an `in_tx` function, is provided inside the block, next to `Publisher.WithDelivery`.

**`events.DeliveryOptions`** is the optional first argument: `events.with_delivery(.{ max_attempts: 5 }) { worker => ... }`.

| Option | Default | Why |
|---|---|---|
| `lease` | 5 min | Longer than any reasonable listener. Too short undoes good work; too long only delays recovery after a crash |
| `max_attempts` | 10 | With the backoff, almost an hour and a half of retries: enough for an ordinary outage |
| `first_retry` | 10 s | Does not hammer a service that has just failed |
| `max_retry` | 1 h | Not reached with 10 attempts, whose last wait is 43 min. With more, delivery resumes within an hour of the end of an outage |
| `recover_every` | 60 s | A few indexed queries a minute. It also happens at the start, and when the next retry or lease is due |
| `stale_after` | 5 min | Only for rows of an instance that died and did not come back. A restart does not wait for it |
| `delete_completed_after` | never | Deleting data must be a decision of the application |

**Abandoned publications.** `events.abandoned(limit: 100)` lists them, with the `id`, the listener and the last error of each one, the oldest failure first. `events.retry_abandoned.in_tx(id)` delivers one again, and `events.retry_abandoned(id)` does it inside an open transaction. It returns false when that publication is not abandoned or does not exist.

**`events.Publisher.WithoutDelivery`** is the opt-out, for tests and for processes that only publish. It replaces `with_delivery`. `AfterCommit` publications are stored, and another process must deliver them. Each `Independent` listener that does not run is logged as an error. If nothing receives the log, publishing fails with `events.WithoutDelivery` and the transaction rolls back.

**`events.testing`** is for the tests of an application, with `Publisher.WithoutDelivery`. `deliver_pending()` delivers what is waiting now, and `publications(listener)` reads the rows of one listener.

**`tx.pg.migrate`** is `sql.migrate` for several instances that start together. It takes an advisory lock of the database, and all the migrations of a call are one transaction.

## 4. Listener modes

| Derive | Runs | Publisher waits | On failure |
|---|---|---|---|
| `events.InTransaction` | inside the publishing transaction | yes | the error reaches the publisher |
| `events.AfterCommit` | in the worker, after the outermost commit, in its own transaction | no | status `FAILED`, then retried |
| `events.AfterCommitWithoutTx` | as `AfterCommit`, with no transaction open | no | the same |
| `events.Independent` | in the worker, as soon as it is free | no | logged, no stored status |

- **InTransaction.** The error reaches the publisher, and the innermost open `in_tx` can only roll back, also if the use case catches the error: the listener may have written half of its work. To go on, use `events.try_publish`, which publishes in a savepoint and returns the `events.ListenerFailed`. Its answer is a linear value, so ignoring it does not compile. In `ListenerFailed`, `error` starts with `sql.Error.` when the listener did not handle an error of the database, and otherwise is the name of its own error. A nested `in_tx` with a `catch` does the same and has the error. Blood cannot refuse a `catch` when it compiles.
- **AfterCommit.** If the transaction rolls back, the listener never receives the event. It is retried in every case, so it must tolerate repetition of its external effects.
- **AfterCommitWithoutTx.** For slow external calls, which would otherwise keep a transaction open, and on SQLite block every other write. Its status is committed after it. To write or to publish, it calls an `in_tx` function. That work stays if the listener then fails, so the next attempt can publish the same result again, as a new event with its own `event_id`. Put the received `event_id` in the result, so that its listeners can recognise a repetition.
- **`events.Delivery`** in the `needs` of either of the two gives `event_id()` and `attempt()`. The id is the same for every listener of the event and every attempt. If several listeners call the same external service, combine the id with the operation name to form an idempotency key. In the other modes it does not compile.
- **Independent.** It may run before the transaction ends, so it must not assume that the publisher's data exists. If it needs that data, use `AfterCommit`. Its queue is in memory and is lost on restart. It has no transaction of its own: to write or to publish, it calls an `in_tx` function. Its failures are lost if the application provides no `std.Log` layer.
- **An event with no listener of any mode** is logged as a warning, once for each event type and process. Publishing it succeeds.
- **A listener deployed later does not receive earlier events.** Its rows are written when the event is published, only for the listeners of that moment.
- `AfterCommit` and `Independent` listeners are queued before `InTransaction` ones run. A synchronous failure cannot stop an independent listener.

## 5. Publication log

`events.Publication` is one row, to read. Two fields have shorter names than their columns: `listener` is `subscriber_id`, and `attempts` is `completion_attempts`. The columns do not change.

One row per event and `AfterCommit` listener, written in the publishing transaction. A rollback also removes the row. The registry document calls the listener a "subscriber".

| Status | Meaning |
|---|---|
| `PUBLISHED` | registered, not attempted yet |
| `PROCESSING` | claimed by one attempt, under a lease |
| `COMPLETED` | the listener's writes and this status were committed together |
| `FAILED` | the attempt failed, the payload could not be decoded, or the row became stale |
| `RESUBMITTED` | scheduled again by the retry policy |
| `ABANDONED` | given up; no automatic retry. `events.retry_abandoned` makes it `RESUBMITTED` |

- **Clock.** Every time comes from the database, so instances with different clocks agree.
- **Claim.** A separate transaction counts the attempt, sets the lease and a token, and commits before the listener runs.
- **Completion.** The listener's transaction marks the row `COMPLETED` only if its token still matches. Otherwise it rolls back with `events.LostClaim`.
- **Failure.** The next attempt waits 10 s, then twice as long each time. The last failure sets `ABANDONED` at once, and logs it as an error. A row with no attempts left is never scheduled or claimed again, also after `max_attempts` is lowered.
- **Retry by hand.** `events.retry_abandoned` sets the attempts back to 0, so the listener has all of them again and `events.Delivery.attempt()` restarts at 1. The row and its `event_id` are the same. `last_error` stays until the next failure. The worker is told at the commit.
- **Trap.** A trap, such as an index out of range, ends the process and cannot be caught. The lease expires, which counts as a failed attempt. The row becomes `FAILED`, and after a configured maximum of attempts it becomes `ABANDONED`. One bad event cannot crash the application forever.
- **Unknown listener or event type.** An instance claims a row only if it has its listener and that listener takes its event type. The claim itself checks it, also for a retry by hand. Other rows stay untouched and use no attempts. Each pair of listener and type is logged once, at the start or within `recover_every`.
- **Cancellation.** If the caller of `with_delivery` is cancelled, the listener it interrupts becomes `FAILED` with `events.Cancelled`, due at once. The attempt still counts, so an application cancelled again and again during the same listener can abandon it.
- **Delivery** is at least once while a delivery worker runs and the database is available, unless the publication is abandoned or no running application knows its listener and event type. In the latter case the row stays stored and a delivery worker reports it at warning level. Listeners must tolerate repetition of external effects.

Normal path, using in-memory notifications after commit:
- Publishing stores the row and remembers its id in memory, inside the transaction.
- After the outermost commit, the ids go to an in-memory queue of at most 1000. A rollback sends nothing. A nested commit sends nothing by itself.
- The worker blocks on the queue and claims each row by id. If the claim fails, it does nothing.
- A full queue does not block or fail a transaction that already committed. The worker then searches the table, as it does at the start and after a database error.

Retention of `COMPLETED` rows is configurable: keep them, or delete them after a given age. Archiving is out of scope.

Recovery path, on startup and every 60 seconds by default. It can run sooner when a retry or lease is due, or later if the worker is busy:
- At the start, every `PUBLISHED` and `RESUBMITTED` row, whatever its age.
- `FAILED` rows whose `next_attempt_at` is due.
- Stale rows in `PUBLISHED`, `PROCESSING` or `RESUBMITTED`. A stale `PUBLISHED` row does not count as an attempt.
- It runs when it is due, also while new rows keep arriving. New rows and retries then take turns, so neither starves the other, even if one of them never ends.
- Rows in `PUBLISHED` or `RESUBMITTED` are not taken for stale while the worker still has a backlog, only when it has caught up.

`last_error` is always a qualified name. The fields of the error are not stored.
- Struct error: its type, such as `inventory.OutOfStock`.
- Enum error: its type and variant, such as `notify.MailError.Down`.
- `events.UndecodablePayload`: the stored JSON no longer matches the event.
- `events.LeaseExpired`, `events.Stale`, `events.Cancelled`: set by the library, as described above.

## 6. Transaction semantics

- Success commits. Any typed error that leaves the function rolls back and reaches the caller unchanged. The errors of `commit_on` commit first. If that commit fails, the caller gets its error instead.
- A nested transaction is a savepoint. If its error propagates, everything rolls back. If the caller catches it, only the nested work is undone.
- `commit_on` in a nested function releases its savepoint. The outer transaction still decides: if the error leaves it, everything rolls back.
- `tx.Current.rollback_only()` leaves the innermost open level with one way out. Every later call in it fails with `sql.Error.Transaction`, and its commit too. When it rolls back, the levels around it can go on. A failed `events.publish` calls it.
- If the nested work cannot be undone, because its rollback fails, at any level, the whole transaction is invalid. Every later call in it fails with `sql.Error.Transaction`: reads, writes, publishing and the commit. Everything rolls back, and no after-commit signal is sent.
- Nothing is durable until the outermost commit.
- **A connection lost during `COMMIT` leaves the result unknown.** On PostgreSQL, `in_tx` then fails with `sql.Error.Connection`, but the transaction may be committed. In that case its events are delivered after a restart, or when they become stale. Repeating the operation can duplicate it, with its events. Make it safe to repeat, for example with a unique key chosen by the caller, or check first.
- `tx` offers a generic after-commit signal. It fires once after the outermost commit, never after a rollback, and never before the commit is visible to another connection.
- Publishing an event outside a transaction does not compile.
- A listener's own events join the transaction that called it. If the listener fails, they are forgotten with its other work.
- An `Independent` listener that publishes directly does not compile. It can call an `in_tx` function that publishes.
- On PostgreSQL a failed statement blocks its whole transaction. To catch a database error and continue, put that work in a nested `in_tx`.

**Ordinary SQL writes need `in_tx`.** Outside it, they fail with `sql.Error.Transaction`. For schema operations, `sql.exec_script` and `sql.migrate` can write outside `in_tx`. The ordinary write check also stops a write from a task forked inside a transaction, for example through `with_timeout` in a repository.
- **PostgreSQL enforces it.** A query outside a transaction runs in a read-only one, in the same round trip. The server refuses `INSERT ... RETURNING`, a `WITH` that writes, and a `SELECT` that calls a writing function.
- **On SQLite it is a check of the SQL text.** It accepts one `SELECT`, one `VALUES`, or one `WITH` without writing keywords, not even as names. It rejects everything else, including several statements in one text and unusual reads such as `EXPLAIN` and `PRAGMA`. It is a second barrier for a write hidden in a query: the driver of Blood 0.0.29 refuses the ones we tried, as the tests show.
- **`SELECT ... FOR UPDATE` needs `in_tx`.** PostgreSQL refuses it outside. SQLite has no such statement.
- **Creating the schema at startup.** `sql.migrate` is the recommended way, on every start: it applies only what is missing. The schema of the library is one migration of the application, and its text never changes, because `sql.migrate` checks a checksum. A database that got its table from `sql.exec_script` can start using `sql.migrate`. `sql.migrate` expects one migrating process at a time (from its documentation).
- **How it passes.** It works outside `in_tx` with `sql.exec_script` and with `sql.migrate`. `sql.migrate` creates its own table first, and that one statement is allowed by comparing its whole text, on both databases. If a later Blood version changes that text, `sql.migrate` fails with `sql.Error.Transaction` until the library is updated.

**`tx.ReadOnly`: several reads, one snapshot.** Reads outside `in_tx` cannot write either, but each one sees the newest data. Inside a read-only transaction another connection's commits are not seen. For a single query it is not worth it: it adds the round trips of a transaction.
- A read-only function that needs `tx.Current` or `tx.Manager` does not compile. So it cannot publish, or call an `in_tx` function. It calls other read-only functions without `in_tx`.
- A write that it reaches through a service fails with `sql.Error.Transaction`, also if the service opens its own `in_tx`.
- On PostgreSQL it uses `REPEATABLE READ`, and the server refuses the writes.
- On SQLite it uses the text check described above. **It holds the only write connection while it is open**, so every other write in the application waits: keep it short.
- Inside a writing transaction it is a savepoint. It sees that transaction's uncommitted changes, has no snapshot of its own, and still refuses to write.

Known limits:
- **Forked tasks.** A child task does not join the transaction. It may not see uncommitted changes, and if it opens its own `in_tx`, that commits on its own. A transactional function that needs `std.tasks.Tasks` does not compile, but a layer that forks internally is not detected.
- **`PRAGMA foreign_keys` in a migration.** `sql.migrate` changes it for one transaction when the migration starts with it. `tx.sqlite.Join` does not offer that, so the migration fails with `sql.Error.Usage` and nothing is written. It works before the joining layer, in a `provide` that only has `sql.sqlite.Open`.
- **`exec_script`** is not checked outside a transaction. Inside one it fails with `sql.Error.Usage`.
- **PostgreSQL's own read-only rules apply.** They allow writes to temporary tables and effects outside the database (from its documentation, not tested).
- **Repository below the joining layer.** On PostgreSQL it does not compile, because `tx.pg.Open` never exposes the original `sql.Db`, and `tx.sqlite.Join` refuses PostgreSQL at startup. On SQLite a write fails with `sql.Error.Busy` and nothing is written. With `readers` above 0, a read there can miss the open transaction's changes (not tested).
- **A second database opened on purpose**, with its own pool, is a separate database. Nothing detects it.

## 7. What the tests check

`tests/` checks this, and each transition of section 5, on SQLite and on PostgreSQL:

- With `in_tx`, a synchronous listener failure that leaves the transactional function rolls back the use case's writes, the listener's writes and the publication rows.
- When the use case catches that failure, its transaction cannot commit. With `events.try_publish`, or a nested `in_tx`, only the event is undone, also when the failure came from the database.
- An error of `commit_on` keeps the writes and the events, and sends the after-commit signal once. An outer transaction that fails still undoes them.
- Several instances that call `tx.pg.migrate` at the same time apply each migration once.
- With `in_tx`, an `AfterCommit` listener does not run before the commit, and never runs after a rollback.
- When a nested rollback fails, nothing of the whole transaction is committed.
- An `Independent` listener runs whether the transaction commits or rolls back.
- One `in_tx` inside another: a caught inner error keeps the outer work, and an outer error undoes the inner work.
- A failed listener ends as `FAILED` with its code, and the other rows are still delivered.
- An `AfterCommit` listener that writes, publishes another event and then fails leaves neither the write nor the new publication.
- Publishing outside a transaction is rejected.
- An ordinary write outside a transaction, or from a task forked inside one, is rejected.
- On PostgreSQL, a failed query outside a transaction does not cost its connection.
- `COMPLETED` rows are kept, or deleted after the configured age. Rows in other statuses are never deleted.
- When the connection is lost during `COMMIT`, the caller gets an error and the committed event is still delivered.
- The after-commit signal behaves as section 6 says, for `in_tx` and for the worker's own transactions.
- A row with an undecodable payload ends as `FAILED` with the bus code.
- A row with an unknown listener, or with an event type that its listener does not take, is not claimed or changed, and is reported.
- Normal delivery uses commit notifications. Recovery also queries for missed or stale publications.
- A due retry does not wait for a backlog of new rows, and the backlog is not taken for stale rows.
- New events are delivered while retries never end, and a retry is delivered while new events never end.
- If the process stops after the commit and before the dispatch, the event is delivered after a restart.
- The example of section 3 starts from an empty database, and starts again on the same one.
- A `PUBLISHED` row is delivered after closing and reopening the application.
- A listener that always traps ends as `ABANDONED` after the maximum.
- No row is attempted more than `max_attempts` times, however many are due at once.
- An abandoned row can be listed and retried, with a new set of attempts and the same `event_id`.
- An error of the `with_delivery` block stops the worker cleanly and reaches the caller unchanged.
- An application that publishes without `with_delivery` or the opt-out does not compile.
- No `Independent` event is lost silently, with the opt-out or when the application stops.
- Two reads of a `tx.ReadOnly` function see the same data while another connection commits, and it cannot write or publish.
- `tx` can be used without `events`: the package does not depend on it.

The rest has its own tests:
- **`crash_tests/run.sh`** kills processes with SIGKILL after the commit, during a listener, after its work, after an external call, and before and after the `in_tx` that publishes the answer. It also lets a listener trap until it is abandoned. On PostgreSQL, two processes compete for 300 rows, and one of them is killed.
- **`tests/refused.sh`** checks that twenty wrong uses do not compile, for the expected reason.
- **`tests/check_listeners.sh`** tests `check_listeners.sh` and its version, on copies of the example with and without mistakes.
- **`examples/shop`** has two modules that listen to the same event, and neither depends on the other. Adding a listener changes only its own module.
- After every exit (commit, rollback, typed error, database error, failed commit, cancellation, timeout, lost connection) the task has forgotten its transaction.
- Checked by hand: the projects of the README, each one from an empty directory, with the packages from Git.

## 8. How it works, and limits of Blood 0.0.29

- A layer can wrap its own service: `layer X: S needs { S }`. Blood chains these layers inside one `provide`. Each listener is one such layer over `events.internal.Listeners`, generated by `@derive`. The chain is the registry.
- A layer uses the `sql.Db` of the place where it is provided. So one layer over `sql.Db` keeps the open transaction of each task, by `std.tasks.job_id()`, and sends every call to it.
- A block cannot receive a service from the function that runs it, only a value. That is why `with_delivery` gives a `worker`, and `Publisher.WithDelivery` turns it into the permission to publish.
- A listener cannot need the publisher that calls it (`provider_cycle`). Its events are kept as notes of the transaction, and that publisher collects them.
- Blood's own read-only mode is `READ COMMITTED` on PostgreSQL, a new snapshot for each statement, and nothing enforces it on SQLite. That is why the library adds both.
- `sql.pg` has a public pool, so a layer can own it. `sql.sqlite` does not, which is why SQLite needs `tx.sqlite.Join`.
- `sql` marks each call as a query or a write by the function used, not by the SQL, so `query_as` can send an `INSERT ... RETURNING`. That is why the database, or the text, must decide.
- On PostgreSQL a batch is one transaction that ends by itself, also after an error. `tx.pg.Open` marks it read-only from inside, so the pool gets a clean connection back. With `BEGIN`, a failed query left the transaction open and the pool discarded the connection.
- A task cannot be recognised as the child of another: `fork` cannot be intercepted, and a scope's token cannot be stored in a layer.
- Generic services, `dyn` traits and stored functions with `needs` are rejected. A classic map from type to handlers cannot be written.
- A deriver sees its target and what the target reaches, not the whole program.
- A derive does not see the members of a bundle, so it refuses one in `needs`. An option goes on a parameter, a field or a variant, never on a function, and its value cannot be a list. That is why `commit_on` is a text on a parameter. A function without parameters needs an empty one, `_options: ()`.
- A listener missing from its bundle never runs, and neither `blood check` nor `blood lint` reports it.
- The event and listener names are stored. After renaming either, or changing the event type of a listener, its unfinished rows are left untouched and reported. Finish them first, or update the table.
- **A lease is not renewed.** A listener that takes longer than `lease` can lose its claim when another process recovers the row. With `AfterCommit`, its transaction is undone. With `AfterCommitWithoutTx`, its work stays, and another attempt can start while the first one still runs. The publication is retried unless it has reached the attempt limit. If the claim is still valid, the listener can complete. Set `lease` above the slowest listener.
- **One worker per process.** A slow listener delays the others of that process, also the `Independent` ones. On PostgreSQL, more processes share the work.
- **The table can grow without slowing the delivery down.** Two partial indexes cover the unfinished rows and the completed ones. The SQLite of Blood 0.0.29 is its own implementation. It uses a partial index only in a query that names it with `INDEXED BY` and repeats its condition, so the queries of the library do both on SQLite. Do not drop or rename those indexes: the library would fail.
- **Order is not guaranteed.** A retried event is delivered after later ones, and two instances deliver at the same time.
- **The bus cannot ask the listeners above it who they are,** because they need the bus, and that would be a cycle. So each publisher, which is above all of them, passes their list down with the event. That is how `AfterCommitWithoutTx` listeners can publish. There is no registry.
- `sql.sqlite` has a single writer. While a listener's transaction is open, every other write in the application waits.
- **Blood cannot reject a forgotten listener by itself.** A derive sees one function, not the program. `blood check` accepts a layer that nobody provides. `blood lint --dead` reports a bundle that nobody uses, but treats every function with a derive as used. So `check_listeners.sh` asks the compiler, with `blood show --callers`, which listeners exist and who provides them, directly or through bundles and functions. It fails with the name, the module, the place and the reason. With program names, as in `./check_listeners.sh app.main`, one of those programs must provide each listener. Without them, any function outside the tests is enough.
  - It is a separate command: an application that does not run it is not protected.
  - It does not prove that every listener runs, and its output says so. The compiler tells which function provides a listener, not which code runs inside that `provide`. A listener provided around code that publishes nothing is reported as provided.
