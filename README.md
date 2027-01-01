# blood-tx-events

Declarative transactions and a durable event bus for [Blood](https://github.com/anomalyco/blood), on SQLite and PostgreSQL. It is made for modular monoliths, and inspired by the [Spring Modulith event publication registry](https://docs.spring.io/spring-modulith/reference/events.html).

Formerly blood-transfusion.

> **This is v0.2, and Blood itself is pre-alpha.** A new version of Blood can break it, and the API can change. Do not trust it with data that you cannot lose.

| Blood | blood-tx-events |
|---|---|
| 0.0.29 | v0.2.1 |
| 0.0.25 | v0.2.0 |

Each version supports one Blood version, and is checked with that one only. [The changelog](CHANGELOG.md) says how to upgrade.

- **Patch:** support for a new Blood version, or bug fixes. It can require new services or capabilities, when Blood requires them. Its changelog says so in the first line, with the `provide` and the grants before and after.
- **Minor:** The library's own API changes or grows.

## The problem

Modules in a modular monolith need to communicate without depending on each other. blood-tx-events lets them exchange events through a transactional event bus. Listeners can run in the same transaction or after it commits. Events for after-commit listeners are stored with the data, so they can be delivered after a restart.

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

You need [Blood 0.0.29](https://github.com/anomalyco/blood/releases/tag/v0.0.29). Save these two files in an empty directory, and run `blood pkg lock && blood run`.

A newer Blood can refuse a project made for an older one. If yours does, run `blood toolchain install 0.0.29` first, and `export BLOOD_TOOLCHAIN=0.0.29` in that terminal.

### SQLite

`package.blood`:

```blood
Package {
    name: "shop"
    entry: "shop.main"
    toolchain: "0.0.29"
    deps: [
        Dep { name: "tx", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/tx" }, caps: [.Clock] }
        Dep { name: "events", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/events" }, caps: [.Clock, .Scheduler] }
        Dep { name: "events.log", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/events_log" }, caps: [.Stdio] }
        Dep { name: "sql", source: .Blood, caps: [.Clock] }
        Dep { name: "sql.sqlite", source: .Blood, caps: [.Clock, .Fs, .Random, .Stdio] }
    ]
    grants: [
        Grant { via: ["sql.sqlite", "bsqlite"], source: .Blood, caps: [.Clock, .Fs, .Random, .Stdio] }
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
    provide { std.sys.Host, std.tasks.PoolTasks, events.log.Stderr,
              sql.sqlite.Open("shop.db", .{}), tx.sqlite.Join,
              events.Live, confirm.Listener } { run()? }
}
```

Normally it prints `order 1 confirmed`, then `order 2 confirmed` on the next run. Delivery is asynchronous. On a busy machine, a confirmation can appear in a later run.

### PostgreSQL

Create a database first and set its connection URL. For example, with PostgreSQL running locally and a `postgres` user with password `postgres`:

```sh
createdb -h 127.0.0.1 -U postgres shop
export DATABASE_URL='postgres://postgres:postgres@127.0.0.1:5432/shop'
```

`package.blood`:

```blood
Package {
    name: "shop"
    entry: "shop.main"
    toolchain: "0.0.29"
    deps: [
        Dep { name: "tx", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/tx" }, caps: [.Clock] }
        Dep { name: "tx.pg", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/tx_pg" }, caps: [.Clock, .Fs, .Net, .Random] }
        Dep { name: "events", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/events" }, caps: [.Clock, .Scheduler] }
        Dep { name: "events.log", source: .Git { url: "https://github.com/ZenWave360/blood-tx-events.git", rev: "v0.2.1", path: "lib/events_log" }, caps: [.Stdio] }
        Dep { name: "sql", source: .Blood, caps: [.Clock] }
        Dep { name: "crypto", source: .Blood }
        Dep { name: "tls", source: .Blood, caps: [.Fs] }
    ]
    grants: [
        Grant { via: ["tx.pg", "sql.pg"], source: .Blood, caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "pg"], source: .Blood, caps: [.Clock, .Fs, .Net, .Random] }
        Grant { via: ["tx.pg", "pg", "tls.io"], source: .Blood, caps: [.Fs, .Net] }
    ]
}
```

`shop.blood` is the same, with two changes. `tx.pg.migrate` is `sql.migrate` with a lock:

```blood
    let _ = tx.pg.migrate([
        sql.Migration { version: 1, name: "events", up: events.SCHEMA_PG },
```

```blood
pub fn main() needs { std.sys.Env } fails { sql.Error, events.ListenerFailed } {
    provide { std.sys.Host, std.tasks.PoolTasks, crypto.Unaudited, tls.Unaudited, events.log.Stderr,
              tx.pg.Open(tx.pg.config(std.sys.Env.var("DATABASE_URL") ?? "postgres://postgres:postgres@127.0.0.1:5432/shop")?),
              events.Live, confirm.Listener } { run()? }
}
```

`tx.pg.Open` needs `crypto.Crypto` for the login and `tls.Tls` for encrypted connections. `crypto.Unaudited` and `tls.Unaudited` are written in Blood, and Blood itself warns that nobody has audited them. `tls.Disabled` accepts only connections without encryption. Blood also has native ones in `crypto.awslc` and `tls.awslc`, which we have not tested. Provide them once, in `main`.

### With `blood pkg add`

The same dependencies, from the command line. The commands go in this order, in a project with its own `package.blood`. Blood does not add the grants: copy the `grants` of the section above into `package.blood` just before the last command, or it refuses and prints them.

```sh
from=github:ZenWave360/blood-tx-events@v0.2.1
blood pkg add sql --caps Clock
blood pkg add $from --path lib/tx --caps Clock
blood pkg add $from --path lib/events --caps Clock,Scheduler
blood pkg add $from --path lib/events_log --name events.log --caps Stdio   # optional: a log on standard error

# SQLite, with the grants for SQLite
blood pkg add sql.sqlite --caps Clock,Fs,Random,Stdio

# or PostgreSQL, with the grants for PostgreSQL
blood pkg add crypto
blood pkg add tls --caps Fs
blood pkg add $from --path lib/tx_pg --name tx.pg --caps Clock,Fs,Net,Random
```

### What each grant is for

The `grants` say what packages that your application does not name may use. Blood asks for each one, and none can be left out:

| Grant | For |
|---|---|
| `sql.sqlite` → `bsqlite` | SQLite itself: its file, the time, random numbers, and its messages |
| `tx.pg` → `sql.pg`, `tx.pg` → `pg` | the connection to PostgreSQL: network, time-outs, certificates, and random numbers for the login |
| `tx.pg` → `pg` → `tls.io` | encrypted connections. Blood asks for it also when the URL does not use TLS |

`blood pkg lock` prints the exact line of a missing one. Blood wants one grant for each package at the end of a path: if another dependency already brings `tls.io`, keep only one of the two lines.

### Notes

- **Use the same `rev` for all the packages of this library.** It is the tag of a release, or the full hash of a commit.
- **`sql.migrate` creates the tables on the first start, and does nothing on the next ones.** The table of the library is one more migration of your application: choose its number, and do not change it later. It allows one migrating process at a time. On PostgreSQL several instances can start together with `tx.pg.migrate`: one works and the others wait. All its migrations are one transaction, so it does not accept statements such as `CREATE INDEX CONCURRENTLY`.
- **`with_delivery` delivers events while its block runs.** An application that publishes and forgets it does not compile. For tests, and for processes that only publish, use `events.Publisher.WithoutDelivery` instead.
- **Provide a real `std.Log`.** The failures of `Independent` listeners only go there. `events.log.Stderr` prints warnings and errors: it is an optional package, `events.log`. Any other layer works. A `main` that just declares `needs { std.Log }` compiles, and loses them.
- **Run `check_listeners.sh` in your CI.** Copy it from the root of this repository into your project. Run `sh check_listeners.sh shop.main` with your entry point. It finds listeners that your program does not provide, but cannot prove that a listener will run. It prints its version: copy it again when you change the `rev`.

## An application with repositories and an HTTP server

`main` provides the program in two steps. The first one has the database, the repositories and the listeners. The second one has the publisher and whatever publishes, such as an HTTP API. It is a function of its own, because Blood 0.0.29 does not accept `with_delivery` directly inside a `provide`:

```blood
namespace shop

@derive(std.Json, events.Event)
pub struct OrderPlaced { pub id: i64 }
@derive(std.Json)
pub struct Order { pub id: i64 }

/// A repository. It joins the open transaction.
pub service Orders { fn add(order: Order) fails { sql.Error } }
pub layer Orders.Sql: Orders needs { sql.Db } {
    fn add(order: Order) fails { sql.Error } { let _ = sql"INSERT INTO orders(id) VALUES(${order.id})".exec()? }
}

@derive(tx.Transactional)
fn place(order: Order) needs { Orders, tx.Current, events.Publisher } fails { sql.Error, events.ListenerFailed } {
    Orders.add(order)?
    events.publish(OrderPlaced { id: order.id })?
}

@derive(events.AfterCommit)
pub fn confirm(e: OrderPlaced) needs { std.sys.Stdio } { std.sys.Stdio.eprintln("order ${e.id} confirmed") }

pub enum OrderError { Duplicate, Unavailable }
impl http.Status for OrderError { fn status(e: Self) -> u16 { match e { .Duplicate => 409, .Unavailable => 503 } } }

@derive(http.Api)
pub service Api {
    @http.post(path: "/orders", status: 201)
    @http.body(order)
    fn place_order(order: Order) -> Order fails { OrderError }
}
/// It publishes, so it is provided where the publisher is: inside `with_delivery`.
pub layer Api.Live: Api needs { sql.Db, tx.Manager, Orders, events.Publisher } {
    fn place_order(order: Order) -> Order fails { OrderError } {
        try { place.in_tx(order)? } catch { sql.Error.UniqueViolation => fail OrderError.Duplicate, _ => fail OrderError.Unavailable }
        order.clone()
    }
}

/// The second step: the publisher and what publishes. `needs` lists the repositories only to let them pass from `main`.
fn serve() needs { events.DeliveryNeeds, Orders, std.sys.Net, std.sys.Poll } fails { sql.Error, events.ListenerFailed, std.sys.IoError, http.RouteConflict } {
    events.with_delivery { worker =>
        provide { events.Publisher.WithDelivery(worker), Api.Live, Api.Http.App } { http.serve(8080)? }
    }?
}

/// The first step: the database, the repositories and the listeners.
pub fn main() needs { std.sys.Env } fails { sql.Error, events.ListenerFailed, std.sys.IoError, http.RouteConflict } {
    provide { std.sys.Host, std.tasks.PoolTasks, crypto.Unaudited, tls.Unaudited, events.log.Stderr,
              tx.pg.Open(tx.pg.config(std.sys.Env.var("DATABASE_URL") ?? "postgres://postgres:postgres@127.0.0.1:5432/shop")?),
              events.Live, Orders.Sql, confirm.Listener } {
        let _ = tx.pg.migrate([
            sql.Migration { version: 1, name: "events", up: events.SCHEMA_PG },
            sql.Migration { version: 2, name: "orders", up: "CREATE TABLE orders(id BIGINT PRIMARY KEY)" },
        ])?
        serve()?
    }
}
```

`package.blood` is the one for PostgreSQL, with `http`. Add its grant first:

```blood
        Grant { via: ["http", "schedule"], source: .Blood, caps: [.Clock] }
```

```sh
blood pkg add http --caps Clock,Fs,Net,Process,Random,Scheduler
```

- **What a layer needs decides its step.** A layer that needs `events.Publisher` goes inside `with_delivery`. The rest goes in `main`.
- **`serve` names the repositories.** Its `needs` must have every service of `main` that the second step uses. A bundle can group them, here and in any function without a derive.
- **With several modules,** each one exports two bundles for the same reason: its repositories and listeners, and its API.

## Listeners

The listener's derive determines when it runs. The compiler checks the dependencies and errors declared in its `needs` and `fails`.

| Derive | Runs | If it fails |
|---|---|---|
| `events.InTransaction` | in the publisher's transaction, and the publisher waits | the error reaches the publisher |
| `events.AfterCommit` | after the commit, in a transaction of its own | it is tried again |
| `events.AfterCommitWithoutTx` | the same, with no transaction open, for slow external calls | it is tried again |
| `events.Independent` | as soon as it can, also if the publisher rolls back | it is logged and lost |

When an `InTransaction` listener fails, the whole transaction rolls back. To go on without it, use `events.try_publish`:

```blood
if events.try_publish(OrderPlaced { id: order.id })?.result() is .Err(failure) {
    // Nothing of the event stays. The order does.
    if failure.error.starts_with("sql.Error.") { fail OrderError.Unavailable }   // a query of the listener is broken
    if failure.error == "inventory.OutOfStock" { ... }                           // a refusal: the listener's own error
}
```

- **It publishes in a savepoint.** A refused event leaves neither what its listeners wrote nor its publications. The function also needs `tx.Manager` and `sql.Db`.
- **A `catch` around `events.publish` does not work.** The listener may have written half of its work, so the transaction can only roll back: everything after it fails with `sql.Error.Transaction`, also the commit.
- **The answer cannot be ignored.** Without `.result()` it does not compile, and `let _ =` does not compile either. `.result()` gives a `Result` with the `events.ListenerFailed`.
- **A refusal and a broken query have different names.** `failure.listener` is the listener that failed, and `failure.error` is the full name of its error, without its fields. When the listener does not handle an error of the database, the name starts with `sql.Error.`, such as `sql.Error.UniqueViolation`. An error of the listener's own has its own name, such as `inventory.OutOfStock`. If the listener turns an error of the database into one of its own, you see that one. The names that start with `events.` are of the library, such as `events.WithoutDelivery`.
- **An error of the database outside the listeners** is not in the result: `try_publish` itself fails with `sql.Error`.
- **Inside a listener the result is always `.Ok`.** What a listener publishes is delivered after it returns, and a refusal then fails the listener.

**Retries.** A failed listener waits 10 s, 20 s, 40 s and so on, up to 10 attempts. Then its publication becomes `ABANDONED` and is logged as an error. `events.abandoned()` lists those, and `events.retry_abandoned.in_tx(id)?` tries one again. In an `events.Publication`, `listener` is the column `subscriber_id` and `attempts` is `completion_attempts`. To read them with your own SQL, use `SELECT *` or the names of the columns: `query_as<events.Publication>()` does not find a column that you rename with `AS`. The first argument of `with_delivery` changes the times:

```blood
events.with_delivery(.{ max_attempts: 5, delete_completed_after: .Some(std.time.seconds(604800)) }) { worker => ... }?
```

**External calls.** A listener can run twice, for example when the process dies after the call. `events.Delivery.event_id()` is the same in every attempt and for every listener of the event. If several listeners call the same external service, combine it with the operation name to form an idempotency key:

```blood
@derive(events.AfterCommitWithoutTx)
pub fn charge(e: orders.OrderPlaced) needs { Payments, events.Delivery } fails { PaymentError } {
    let event_id = events.Delivery.event_id()
    Payments.charge(e.id, "charge:${event_id}")?
}
```

To write or to publish the result, that listener calls an `in_tx` function.

## Transactions

`@derive(tx.Transactional)` writes `<name>.in_tx`. If the function succeeds, the transaction commits. A typed error that leaves the function rolls it back. Repositories and listeners join the open transaction, with nothing to pass around.

- **The function always needs `tx.Current`,** also when it does not use it. Only `in_tx` provides it, so calling `place(id)` instead of `place.in_tx(id)` does not compile. Inside another transactional function, `place(id)` is part of that transaction. `blood lint` can say that the need is unused: it is advice, and you can allow `unused_needs` in `blood-lint.json`.
- **`needs` lists services, not bundles.** Blood does not show a derive what a bundle has. The compiler says which one to replace.
- **One `in_tx` inside another is a savepoint.** If you catch its error, only its own work is undone.
- **Some errors can commit.** Name them in `commit_on`, on any one parameter of the function, because Blood has no options for a function itself:

  ```blood
  @derive(tx.Transactional)
  fn pay(@tx.Transactional(commit_on: "PaymentError.Refused, Expired") id: i64) needs { sql.Db, tx.Current } fails { sql.Error, PaymentError, Expired } { ... }
  ```

  `pay.in_tx(1)?` then keeps what `pay` wrote, publishes its events, and still fails with the same error. The compiler refuses a name that is not in `fails`. If the commit fails, the caller gets the error of the commit.
- **A function without parameters** gets an empty one for the option, and the caller writes `close_day.in_tx(())?`:

  ```blood
  @derive(tx.Transactional)
  fn close_day(@tx.Transactional(commit_on: "Expired") _options: ()) needs { sql.Db, tx.Current } fails { sql.Error, Expired } { ... }
  ```
- **Inside another transaction, `commit_on` only keeps the savepoint.** The error goes on to the outer function, and if it leaves that one too, everything rolls back. So the same function keeps its data when an API calls it and loses it when a listener does. To keep it there, catch the error, or name it in the `commit_on` of the outer function.
- **Ordinary SQL writes need `in_tx`.** Outside it, they fail with `sql.Error.Transaction`. For schema operations, `sql.exec_script` and `sql.migrate` can write outside `in_tx`.
- **`@derive(tx.ReadOnly)`** gives several reads the same snapshot, and refuses to write or publish.

## Tests of your application

`events.testing` does what a running worker does, when the test says it. Provide `events.Publisher.WithoutDelivery`, and nothing else delivers. Here `migrate` is a function of the application that creates its tables:

```blood
test "a confirmation is sent" {
    provide { std.sys.Host, std.tasks.PoolTasks, events.log.Stderr, sql.sqlite.Memory, tx.sqlite.Join, events.Live, confirm.Listener, events.Publisher.WithoutDelivery } {
        migrate()?
        place.in_tx(1)?
        assert events.testing.deliver_pending()? == 1
        assert events.testing.publications("shop.confirm")?[0].status == "COMPLETED"
    }
}
```

- **`deliver_pending` delivers what is waiting now** and returns how many it tried. What the listeners publish waits for the next call.
- **`publications` takes the full name of the listener** and gives its rows, the oldest first, with the status, the attempts and the last error.
- **To test the end of the retries,** call `deliver_pending(.{ max_attempts: 1 })`: a listener that fails is `ABANDONED` at once.
- **`Independent` listeners do not run** without a worker. If the event has one, the test needs a real `std.Log`, such as `events.log.Stderr`: with `std.Log.Null`, publishing fails with `events.WithoutDelivery`.

## Guarantees

They are tested on SQLite and on PostgreSQL. [The specification](docs/spec.md) has the details.

- An event is stored with the data of its transaction, or not at all.
- A listener after the commit never runs for a transaction that rolled back.
- With a running delivery worker and an available database, a stored publication is delivered at least once or ends as `ABANDONED`, where you can see it and retry it. If no running application knows its listener and event type, it stays stored. A delivery worker reports it at warning level. `crash_tests` kills real processes to check recovery.
- The writes of an `AfterCommit` listener, the events it publishes and its `COMPLETED` status are committed together, so they happen once.
- With several processes on one PostgreSQL database, two of them do not complete the same publication.
- A publication is abandoned after the maximum number of failed attempts, including attempts interrupted by a process crash. It does not stop other publications.
- New events and retries take turns, so neither starves the other.
- Normal delivery uses in-memory notifications after the commit. A recovery scan also runs every 60 seconds by default to find missed or stale publications. It can run sooner when a retry or lease is due, or later if the worker is busy.

## Known limits

- **At least once, not exactly once.** An external effect can happen twice. Use the idempotency key.
- **A lost connection during `COMMIT` leaves the result unknown.** `in_tx` fails with `sql.Error.Connection`, but the transaction can be committed. Use a unique key chosen by the caller, or check before you repeat it.
- **One worker per process.** A slow listener delays the others of that process.
- **A lease is not renewed.** The default `lease` is 5 minutes. Set it above your slowest listener. If a listener takes longer, another process can recover the row and the listener can lose its claim. If the claim is still valid, the listener can complete.

  When a claim is lost, an `AfterCommit` listener's transaction is undone. The publication is retried unless it has reached the attempt limit. An `AfterCommitWithoutTx` listener's external effects cannot be undone.
- **Order is not guaranteed.**
- **A new listener does not receive events published before it was added.**
- **The names of the listener and of the event type are stored.** If you rename one, its unfinished rows stay untouched and are reported in the log.
- **The application compiles even if you forget to provide a listener.** `check_listeners.sh` finds listeners that no program provides. It does not prove that the others run.
- **A forked task does not join the transaction.** Its writes are refused, unless it opens its own `in_tx`.
- **A trap cannot be caught.** An index out of range in a listener ends the process.
- **SQLite has one writer.** While a transaction is open, also a read-only one, every other write waits. The rule for ordinary writes is a check of the SQL text there; on PostgreSQL the server enforces it.
- **On SQLite, do not drop or rename the indexes of the library.** Its queries name them.
- **On SQLite, a migration that starts with `PRAGMA foreign_keys` fails** with `sql.Error.Usage` below `tx.sqlite.Join`. Run `sql.migrate` before, in a `provide` that only has `sql.sqlite.Open`.

## Compared with Spring Modulith

This comparison uses the Spring Modulith documentation for version 2.2.

| | Spring Modulith 2.2 | blood-tx-events 0.2 |
|---|---|---|
| Transactions | `@Transactional`, joins the open one by default | `@derive(tx.Transactional)`, a nested one is a savepoint |
| Commit and still fail | `noRollbackFor` | `commit_on` |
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

Spring Modulith is mature and does much more. blood-tx-events only covers transactions and events.

## Ideas for later

Not decided and not promised:

- Several workers per process, so other listeners can run while one is slow.
- Renewing the lease while a listener is still running.
- Archiving completed publications in another table, instead of keeping or deleting them.
- Saying why a listener failed. Today the log, the table and `ListenerFailed` only have the name of the error, not its fields.
- Letting a listener give up at once on an error that a retry cannot solve, or have its own number of attempts. Today all share one `DeliveryOptions`.

## Development

```sh
blood pkg fetch                                  # once, in a new copy of the repository
blood check
blood test --skip-tag postgres                   # no server needed
./test_pg.sh                                     # starts a temporary PostgreSQL in Docker
sh tests/refused.sh                              # wrong uses that must not compile
sh crash_tests/run.sh                            # kills real processes; also on PostgreSQL with TX_EVENTS_PG_URL
sh check_listeners.sh app.main crash_tests.main  # listeners that no program provides
sh tests/check_listeners.sh                      # tests the script above
```

The PostgreSQL tests build programs from the last commit and from the tags `v0.1.0` and `v0.2.0`, so they need a clone with its tags. Those versions need Blood 0.0.25: the test downloads it to a temporary folder, and removes it at the end. [docs/new-blood-version.md](docs/new-blood-version.md) has the steps to support the next version of Blood. On Windows, run the scripts in Git Bash. `lib/tx` and `lib/events` are the library, and `lib/tx_pg` is its PostgreSQL part. [docs/spec.md](docs/spec.md) says how it behaves and why, and [docs/event-publication-registry.md](docs/event-publication-registry.md) has the design of the stored publications.

## License

[MIT](LICENSE).
