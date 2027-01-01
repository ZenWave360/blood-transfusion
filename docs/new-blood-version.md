# How to support a new version of Blood

One version of blood-tx-events supports one version of Blood. A new Blood version is a patch here: no new features, and no change of our API beyond what Blood requires. If more seems necessary, stop and decide first.

The examples go from Blood 0.0.29 to `NEW`, and from v0.2.1 to `NEXT`.

## 1. Read what changed

- The release notes of every version in between, and its upgrade guide. They come with the toolchain, in `share/migrations`: `UPGRADE.md` and `api-diff.txt`.
- Look for what can change our behaviour even if it compiles: `sql` (transactions, savepoints, `sql.Error`, `sql.migrate`), `std.tasks`, cancellation, clocks, derivers and JSON.
- Look for new versions published while you work. Aim at the last one: a new Blood can refuse projects made for the one before.
- Look for new operations of `sql.Db`. `tx.sqlite.Join` and `tx.pg.Open` implement that service, and an operation with a default compiles without a word. Decide what each one must do below them.

## 2. Work apart

Use a branch and a container with the new version. Do not change the Blood of your machine.

```sh
git worktree add ../blood-tx-events-NEXT -b release/NEXT main
```

Install Blood in the container as `.github/workflows/ci.yml` does: from the commit of the tag, with the checksum verified by the installer.

## 3. Migrate

The new Blood can refuse to work with the old `toolchain`. `BLOOD_TOOLCHAIN=local` skips that, and the lock must be updated before the rewrite:

```sh
export BLOOD_TOOLCHAIN=local
blood pkg update
blood rewrite --from 0.0.29 --to NEW     # review what it changes, and its notes. It can change nothing
unset BLOOD_TOOLCHAIN
```

1. `workspace.blood`: `toolchain`. Then `blood pkg lock`: it prints the exact dependency or grant that is missing. Repeat until it passes.
2. `blood check --all-errors`, and fix what it says. When one of our layers needs a new service, write down what the user must provide: it goes in the changelog.
3. The versions: `lib/*/package.blood`, `version=` in `check_listeners.sh`, and `BLOOD_VERSION` and `BLOOD_COMMIT` in `ci.yml`.
4. `grep -rn '0\.0\.28' README.md docs lib tests .github`. Each sentence that says what Blood cannot do must be tried again in the new version before its number changes. In particular:
   - a partial index of SQLite is used only with `INDEXED BY`: compare the times with many completed rows;
   - `with_delivery` cannot be directly inside a `provide`;
   - `blood lint --dead` does not report a listener that nobody provides;
   - generic services, and traits with `needs`, are rejected.

## 4. Check

Do not weaken a test to make it pass. Compare the number of tests with the version before.

```sh
blood check && blood run app.main
blood test --skip-tag postgres
./test_pg.sh
sh tests/refused.sh
sh crash_tests/run.sh                            # also with TX_EVENTS_PG_URL
sh check_listeners.sh app.main crash_tests.main
sh tests/check_listeners.sh
```

- **`tests/refused.sh`:** read the output too. Each program must fail with one error, and for the reason that its name says, not for a missing service.
- **Data of the versions before:** the test `review: upgrade unfinished …` builds the old applications with their own Blood, in a temporary folder, kills them, and delivers their rows with the new library. Add the last version to its loop. If its Blood is not 0.0.25, each version of the loop needs its own.
- **`sql.migrate` outside a transaction:** if Blood changes the text that creates `schema_migrations`, change it in `lib/tx/internal.blood`. The tests of `sql.migrate` fail in that case.

## 5. Documents

- README: the table of versions, `toolchain`, `rev`, dependencies, grants, `provide`, and the `blood pkg add` commands.
- CHANGELOG: the first line says what Blood newly requires. "Upgrade from" has the code before and after.

Then follow the README as a user, from an empty directory with an empty package cache (`BLOOD_PKG_CACHE`), with the dependencies at the last commit of the branch: SQLite, PostgreSQL, the HTTP example and the `blood pkg add` commands. Upgrade a project of the version before with the changelog alone.

## 6. Release

CI must be green on the branch. Then review, merge, tag `vNEXT` and release. Never move or delete a published tag.
