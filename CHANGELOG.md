# Changelog

## v0.1.0 (not released yet)

The first version. It needs Blood 0.0.25.

### Transactions (`tx`, `tx.pg`)

- `@derive(tx.Transactional)` writes `<name>.in_tx`. Any typed error rolls back. A nested one is a savepoint.
- `@derive(tx.ReadOnly)` gives several reads one snapshot, and refuses to write or publish.
- Repositories and listeners join the open transaction. A write outside a transaction is refused.
- If a nested rollback fails, the whole transaction is lost, never half stored.
- An after-commit signal, `tx.CommitSignal`, that other code can use without `events`.
- SQLite with `tx.sqlite.Join`, and PostgreSQL with `tx.pg.Open`.

### Events (`events`)

- Typed events, and four kinds of listener: `InTransaction`, `AfterCommit`, `AfterCommitWithoutTx` and `Independent`.
- A stored publication for each event and listener after the commit, with its status, attempts and last error.
- `events.with_delivery` delivers them, retries with growing waits, recovers what a crash interrupted, and gives up after a maximum of attempts.
- `events.abandoned` and `events.retry_abandoned`, for the publications given up.
- `events.Delivery`, with the event id and the attempt, for idempotent external calls.
- Completed publications are kept, or deleted after some time.
- `events.Publisher.WithoutDelivery`, for tests and for processes that only publish.
- `events.SCHEMA_SQLITE` and `events.SCHEMA_PG`, the table as a migration of the application. Their text will not change.

### Tools

- `check_listeners.sh` finds the listeners that no program provides.
