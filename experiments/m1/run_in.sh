# In the container: run_in.sh <prototype|ambient|explicit> <sqlite|pg|check> [negative case]
rm -rf /w /tmp/t*.db*; mkdir -p /w; cd /w
[ $1 = prototype ] && cp /events/bus.blood /events/listeners.blood /events/tx.blood .
cp /x/$1/*.blood /x/common/domain.blood /x/common/scenarios.blood .
cp /x/probe_pkg.blood package.blood
[ $2 = check ] || cp /x/common/$2_tests.blood .
# CHECK=<below|exits> runs only that check, not the shared scenarios.
if [ "$CHECK" ]; then
  cp /x/checks/$CHECK.blood /x/checks/${CHECK}_$2_tests.blood .
  awk '/^test "/ { exit } { print }' $2_tests.blood > $2_setup.blood; rm $2_tests.blood
fi
[ "$3" ] && cp /x/negative/$3.blood .
# Today a listener that publishes does not compile. CYCLE=1 shows it.
[ "$CYCLE" ] && sed -i 's#ship(e: OrderPlaced) needs { sql.Db }#ship(e: OrderPlaced) needs { sql.Db, events.EventPublisher }#; s#// PUBLISH#events.publish(OrderShipped { id: e.id })?#' adapter.blood
if [ "$2" != check ] && [ $1 != prototype ] && [ -z "$CHECK" ]; then cp /x/common/tasks.blood /x/common/$2_tasks_tests.blood .; fi
# NEG=1: only compile the negative case, with the packages of $2.
[ "$NEG" ] && rm -f *_tests.blood
if [ $2 = pg ]; then
  sed -i 's/Dep { name: "sql.sqlite".*/Dep { name: "sql.pg", source: .Blood, caps: [.Clock, .Fs, .Net, .Random] }/; s/grants: .*/grants: [ Grant { via: ["sql.pg", "pg"], caps: [.Clock, .Fs, .Net, .Random] }, Grant { via: ["sql.pg", "tls"], caps: [.Fs] }, Grant { via: ["sql.pg", "pg", "tls.io"], caps: [.Fs, .Net] } ]/' package.blood
fi
[ $1 = prototype ] && sed -i 's/, tx.NoTransaction {} => "no transaction"//' scenarios.blood
{ [ $1 = explicit ] || [ $1 = combined ]; } && [ $2 = pg ] && cp /x/extra/fork_pg_tests.blood .
# Design B: SQLite joins a database provided next to it; PostgreSQL is opened by the joining layer itself.
if [ $1 = ambient ] && [ $2 = pg ]; then
  cp /x/pg/open.blood tx_pg.blood
  sed -i 's/^    deps: \[/    deps: [\n        Dep { name: "pg", source: .Blood, caps: [.Clock, .Fs, .Net, .Random] }/; s/Grant { via: \["sql.pg", "pg"\], caps: \[[^]]*\] }, //; s/via: \["sql.pg", "pg", "tls.io"\]/via: ["pg", "tls.io"]/' package.blood
  [ "$CHECK" = below ] || sed -i -E '/let two = /d; /defer two.close/d; s/provide \{ sql.pg.Pooled\(two\), Wiring/provide { tx.pg.Open(tx.pg.config(pg_url(DB))?), Wiring/' *_tests.blood
  for f in *_tests.blood; do awk '/pg_url\("t/ { match($0, /"t[0-9]+"/); db = substr($0, RSTART, RLENGTH) } { gsub(/DB\)/, db ")"); print }' $f > $f.new; mv $f.new $f; done
fi
if [ $1 = ambient ] && [ $2 != pg ]; then sed -i 's/, Wiring/, tx.Joining, Wiring/' *.blood; fi
blood pkg lock || exit 1
if [ $2 = check ] || [ "$NEG" ]; then blood check; elif [ "$ONLY" ]; then blood test "$ONLY"; else blood test; fi
