# Transfusion

Transactions and durable events for modular monoliths in [Blood](https://github.com/anomalyco/blood), on SQLite and PostgreSQL.

> **This is v0.1, and Blood itself is pre-alpha.** It is checked with Blood 0.0.25 only. A new version of Blood can break it, and the API can change. Do not trust it with data that you cannot lose. "Transfusion" is a working name.

## The problem

In a modular monolith, modules must react to each other without knowing each other. When an order is placed, the stock must go down, and a confirmation must be sent:

- The stock must change **with** the order: both are stored, or neither.
- The confirmation must go out only **after** the order is stored, and it must not get lost if the process dies in between.

With Transfusion, `orders` publishes an event and does not know who listens. Each listener chooses how it runs. The events that must not get lost are stored in the same transaction as the order.

## A short example

```blood
// orders
@derive(std.Json, events.Event)
pub struct OrderPlaced { pub id: i64, pub qty: i64 }

@derive(tx.Transactional)
pub fn place(id: i64, qty: i64) needs { sql.Db, tx.Current, events.Publisher } fails { sql.Error, events.ListenerFailed } {
    let _ = sql"INSERT INTO orders(id, qty) VALUES($id, $qty)".exec()?
    events.publish(OrderPlaced { id, qty })?
}

// inventory: in the same transaction. If it fails, there is no order.
@derive(events.InTransaction)
pub fn reserve_stock(e: orders.OrderPlaced) needs { sql.Db } fails { OutOfStock, sql.Error } { ... }

// notify: after the commit. If it fails, it is tried again.
@derive(events.AfterCommit)
pub fn send_confirmation(e: orders.OrderPlaced) needs { Mailer } fails { MailError } { ... }

pub bundle Module = { Mailer.Live, send_confirmation.Listener }
```

`orders.place.in_tx(1, 4)?` runs `place` in a transaction. Each module exports its listeners in a bundle, and the application provides the bundles. The whole example is in [examples/shop](examples/shop): `blood run app.main`.

## Installation

You need [Blood 0.0.25](https://github.com/anomalyco/blood/releases/tag/v0.0.25). Save these two files in an empty directory, and run `blood pkg lock && blood run`.

### SQLite

`package.blood`:

```blood
Package {
    name: "shop"
    entry: "shop.main"
    toolchain: "0.0.25"
    deps: [
        Dep { name: "tx", source: .Git { url: "https://github.com/ZenWave360/blood-transfusion.git", rev: "8d3395ba7773fcc153bc197eafeda49e970d5b42", path: "lib/tx" }, caps: [.Clock] }
        Dep { name: "events", source: .Git { url: "https://github.com/ZenWave360/blood-transfusion.git", rev: "8d3395ba7773fcc153bc197eafeda49e970d5b42", path: "lib/events" }, caps: [.Clock, .Scheduler] }
        Dep { name: "sql", source: .Blood, caps: [.Clock] }
        Dep { name: "sql.sqlite", source: .Blood, caps: [.Clock, .Fs, .Stdio] }
    ]
    grants: [
        Grant { via: ["sql.sqlite", "bsqlite"], caps: [.Clock, .Fs, .Stdio] }
    ]
}
```

`shop.blood`:

```blood
namespace shop

/// The event. The module that publishes it does not know who listens.
@derive(std.Json, events.Event)
pub struct OrderPlaced { pub id: i64 }

/// `place.in_tx(id)` runs this function in a transaction: the order and its event are stored together, or neither.
@derive(tx.Transactional)
fn place(id: i64) needs { sql.Db, tx.Current, events.Publisher } fails { sql.Error, events.ListenerFailed } {
    let _ = sql"INSERT INTO orders(id) VALUES($id)".exec()?
    events.publish(OrderPlaced { id })?
}

/// Runs after the commit, in its own transaction. If it fails, it is tried again.
@derive(events.AfterCommit)
pub fn confirm(e: OrderPlaced) needs { std.sys.Stdio } { std.sys.Stdio.eprintln("order ${e.id} confirmed") }

/// Prints warnings and errors. Without a log, the failures of the library would be silent.
layer Log: std.Log needs { std.sys.Stdio } {
    fn enabled(level: std.log.Level, _target: str) -> bool { level.severity() >= std.log.Level.Warn.severity() }
    fn emit(_level: std.log.Level, _target: str, _ctx: Option<std.log.SpanContext>, msg: str, _fields: [std.log.Field]) { std.sys.Stdio.eprintln(msg) }
    fn begin_span(_level: std.log.Level, _target: str, _parent: Option<std.log.SpanContext>, _name: str, _fields: [std.log.Field]) -> Option<std.log.SpanOpen> { .None }
    fn end_span(move open: std.log.SpanOpen, _status: std.log.SpanStatus, _fields: [std.log.Field]) { let _ = std.log.SpanOpen.into_parts(move open) }
}

fn run() needs { events.DeliveryNeeds } fails { sql.Error, events.ListenerFailed } {
    // Creates what is missing, on every start.
    let _ = sql.migrate([
        sql.Migration { version: 1, name: "events", up: events.SCHEMA_SQLITE },
        sql.Migration { version: 2, name: "orders", up: "CREATE TABLE orders(id BIGINT PRIMARY KEY)" },
    ])?
    // Events are delivered while this block runs. A real application would listen for requests here.
    events.with_delivery { worker => provide { events.Publisher.WithDelivery(worker) } {
        place.in_tx(sql.scalar<i64>("SELECT count(*) + 1 FROM orders", [])?)?
        std.tasks.sleep(std.time.millis(200)) ?? ()
    } }?
}

pub fn main() fails { sql.Error, events.ListenerFailed } {
    provide { std.sys.Host, std.tasks.PoolTasks, Log,
              sql.sqlite.Open("shop.db", .{}), tx.sqlite.Join,
              events.Live, confirm.Listener } { run()? }
}
```

It prints `order 1 confirmed`. The next run prints `order 2 confirmed`.

### PostgreSQL

`package.blood`:

```blood
Package {
    name: "shop"
    entry: "shop.main"
    toolchain: "0.0.25"
    deps: [
        Dep { name: "tx", source: .Git { url: "https://github.com/ZenWave360/blood-transfusion.git", rev: "8d3395ba7773fcc153bc197eafeda49e970d5b42", path: "lib/tx" }, caps: [.Clock] }
        Dep { name: "tx.pg", source: .Git { url: "https://github.com/ZenWave360/blood-transfusion.git", rev: "8d3395ba7773fcc153bc197eafeda49e970d5b42", path: "lib/tx_pg" }, caps: [.Clock, .Fs, .Net, .Random] }
        Dep { name: "events", source: .Git { url: "https://github.com/ZenWave360/blood-transfusion.git", rev: "8d3395ba7773fcc153bc197eafeda49e970d5b42", path: "lib/events" }, caps: [.Clock, .Scheduler] }
        Dep { name: "sql", source: .Blood, caps: [.Clock] }
    ]
    grants: [
        Grant { via: ["tx.pg", "sql.pg"], caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "pg"], caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "sql.pg", "tls"], caps: [.Fs] }
        Grant { via: ["tx.pg", "pg", "tls.io"], caps: [.Fs, .Net] }
    ]
}
```

`shop.blood` is the same, with two changes:

```blood
        sql.Migration { version: 1, name: "events", up: events.SCHEMA_PG },
```

```blood
pub fn main() needs { std.sys.Env } fails { sql.Error, events.ListenerFailed } {
    provide { std.sys.Host, std.tasks.PoolTasks, Log,
              tx.pg.Open(tx.pg.config(std.sys.Env.var("DATABASE_URL") ?? "postgres://postgres:postgres@127.0.0.1:5432/shop")?),
              events.Live, confirm.Listener } { run()? }
}
```

### Notes

- **Use the same `rev` for all the packages of this library.** There is no release yet, so it is a commit.
- **`sql.migrate` creates the tables on the first start, and does nothing on the next ones.** The table of the library is one more migration of your application: choose its number, and do not change it later. It allows one migrating process at a time. If several instances start together on an empty database, one can fail and must be started again.
- **`with_delivery` delivers events while its block runs.** An application that publishes and forgets it does not compile. For tests, and for processes that only publish, use `events.Publisher.WithoutDelivery` instead.
- **Provide a real `std.Log`.** The failures of `Independent` listeners only go there. A `main` that just declares `needs { std.Log }` compiles, and loses them.
- **Run `check_listeners.sh` in your CI.** Copy it into your project. It fails when a listener is in no bundle that your program provides.

## Listeners

The derive on the function chooses the mode. `needs` and `fails` of the function are its real dependencies and errors, and the compiler checks them.

| Derive | Runs | If it fails |
|---|---|---|
| `events.InTransaction` | in the publisher's transaction, and the publisher waits | the error reaches the publisher and rolls everything back |
| `events.AfterCommit` | after the commit, in a transaction of its own | it is tried again |
| `events.AfterCommitWithoutTx` | the same, with no transaction open, for slow external calls | it is tried again |
| `events.Independent` | as soon as it can, also if the publisher rolls back | it is logged and lost |

**Retries.** A failed listener waits 10 s, 20 s, 40 s and so on, up to 10 attempts. Then its publication becomes `ABANDONED` and is logged as an error. `events.abandoned()` lists those, and `events.retry_abandoned.in_tx(id)?` tries one again. The first argument of `with_delivery` changes the times:

```blood
events.with_delivery(.{ max_attempts: 5, delete_completed_after: .Some(std.time.seconds(604800)) }) { worker => ... }?
```

**External calls.** A listener can run twice, for example when the process dies after the call. `events.Delivery` gives it an id that is the same in every attempt, to use as an idempotency key:

```blood
@derive(events.AfterCommitWithoutTx)
pub fn charge(e: orders.OrderPlaced) needs { Payments, events.Delivery } fails { PaymentError } {
    Payments.charge(e.id, key: events.Delivery.event_id())?
}
```

To write or to publish the result, that listener calls an `in_tx` function.

## Transactions

`@derive(tx.Transactional)` writes `<name>.in_tx`. A success commits, and any typed error rolls back. Repositories and listeners join the open transaction, with nothing to pass around.

- **One `in_tx` inside another is a savepoint.** If you catch its error, only its own work is undone.
- **Every write needs `in_tx`.** Outside it you can only read. A write there fails with `sql.Error.Transaction` and stores nothing.
- **`@derive(tx.ReadOnly)`** gives several reads the same snapshot, and refuses to write or publish.

## Guarantees

They are tested on SQLite and on PostgreSQL. [The specification](docs/spec.md) has the details.

- An event is stored with the data of its transaction, or not at all.
- A listener after the commit never runs for a transaction that rolled back.
- A stored event is not lost, also after a crash: it is delivered at least once, or it ends as `ABANDONED`, where you can see it and retry it. `crash_tests` kills real processes to check it.
- The writes of an `AfterCommit` listener, the events it publishes and its `COMPLETED` status are committed together, so they happen once.
- With several processes on one PostgreSQL database, two of them do not complete the same publication.
- A listener that always fails, or that always kills the process, is abandoned after the maximum of attempts. It does not stop the others.
- New events and retries take turns, so neither starves the other.
- With no failures, nothing polls the table for committed events.

## Known limits

- **At least once, not exactly once.** An external effect can happen twice. Use the idempotency key.
- **A lost connection during `COMMIT` leaves the result unknown.** `in_tx` fails with `sql.Error.Connection`, but the transaction can be committed. Use a unique key chosen by the caller, or check before you repeat it.
- **One worker per process.** A slow listener delays the others of that process.
- **A lease is not renewed.** A listener that takes longer than `lease`, 5 minutes by default, does not complete. Set `lease` above your slowest listener.
- **Order is not guaranteed.**
- **A listener deployed later does not receive earlier events.**
- **The names of the listener and of the event type are stored.** If you rename one, its unfinished rows stay untouched and are reported in the log.
- **A forgotten listener compiles.** `check_listeners.sh` finds the ones that no program provides. It does not prove that the others run.
- **A forked task does not join the transaction.** Its writes are refused, unless it opens its own `in_tx`.
- **A trap cannot be caught.** An index out of range in a listener ends the process.
- **SQLite has one writer.** While a transaction is open, also a read-only one, every other write waits. The rule that only `in_tx` writes is a check of the SQL text there; on PostgreSQL the server enforces it.
- **On SQLite, do not drop or rename the indexes of the library.** Its queries name them.

## Compared with Spring Modulith

The idea comes from [Spring Modulith](https://docs.spring.io/spring-modulith/reference/events.html), compared here with its documentation for version 2.2.

| | Spring Modulith 2.2 | Transfusion 0.1 |
|---|---|---|
| Transactions | `@Transactional`, joins the open one by default | `@derive(tx.Transactional)`, a nested one is a savepoint |
| Listener in the publisher's transaction | `@EventListener` | `events.InTransaction` |
| Listener after the commit | `@ApplicationModuleListener` | `events.AfterCommit` |
| How listeners are found | by the framework, at startup | each module exports a bundle, and the application provides it |
| A listener's missing dependency | found at startup | found by the compiler |
| Statuses of a publication | `PUBLISHED`, `PROCESSING`, `COMPLETED`, `FAILED`, `RESUBMITTED`, `ABANDONED` | the same |
| Retries | your code calls the API that resubmits | automatic, with growing waits |
| Publications left by a crash | a staleness monitor and republishing at the start, both off by default | recovered by default, with leases |
| Giving up | no limit by default; policies and a maximum can be set | after 10 attempts by default |
| Completed publications | kept, deleted or archived | kept, or deleted after some time |
| Databases | JDBC, JPA, MongoDB, Neo4j | SQLite, PostgreSQL |
| Sending events to Kafka and other brokers | yes | no |
| Checks of the module structure, documentation, test support | yes | no |

Spring Modulith is mature and does much more. Transfusion only covers transactions and events.

## Ideas for v0.2

Not decided and not promised:

- Several workers per process, so a slow listener does not delay the others.
- Renewing the lease while a listener is still running.
- Archiving completed publications in another table, instead of keeping or deleting them.

## Development

```sh
blood pkg fetch                                  # once, in a new copy of the repository
blood check
blood test --skip-tag postgres                   # no server needed
./test_pg.sh                                     # starts a temporary PostgreSQL in Docker
sh tests/refused.sh                              # wrong uses that must not compile
sh crash_tests/run.sh                            # kills real processes; also on PostgreSQL with TRANSFUSION_PG_URL
sh check_listeners.sh app.main crash_tests.main  # listeners that no program provides
sh tests/check_listeners.sh                      # tests the script above
```

On Windows, run the scripts in Git Bash. `lib/tx` and `lib/events` are the library, and `lib/tx_pg` is its PostgreSQL part. [docs/spec.md](docs/spec.md) says how it behaves and why, and [docs/event-publication-registry.md](docs/event-publication-registry.md) has the design of the stored publications.

## License

[MIT](LICENSE).
