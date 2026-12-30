# Event bus en Blood: API de suscripción

Prototipo comprobado con Blood 0.0.25, SQLite y PostgreSQL 16.3, en Linux x86-64. Repositorio de Blood leído en el commit `339c55a` (2026-12-28).

```sh
blood pkg lock && blood check
blood test --skip-tag postgres    # sin servidor
./test_pg.sh                      # arranca un PostgreSQL temporal en Docker
sh crash_tests/run.sh             # mata procesos de verdad; con TRANSFUSION_PG_URL, también en PostgreSQL
./tests/refused.sh                # usos incorrectos que no deben compilar
./check_listeners.sh app.main crash_tests.main   # listeners que ningún programa provee
./tests/check_listeners.sh        # prueba el script anterior
blood run app.main
```

## Uso

```blood
// SQLite
provide { std.sys.Host, std.tasks.PoolTasks, MiLog,
          sql.sqlite.Open("app.db", .{}), tx.sqlite.Join,
          events.Live, orders.Module, notify.Module } { serve()? }

// PostgreSQL
provide { std.sys.Host, std.tasks.PoolTasks, MiLog,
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

- `MiLog` es cualquier capa de `std.Log`.
- **`sql.migrate` crea las tablas la primera vez y no hace nada en los demás arranques.** `events.SCHEMA_SQLITE` o `events.SCHEMA_PG` es una migración más de tu aplicación: elige su número y no cambies las ya aplicadas. Solo admite un proceso migrando a la vez. Si varias instancias arrancan juntas con la base de datos vacía, alguna puede fallar y hay que volver a arrancarla.
- `with_delivery` entrega los eventos mientras dura el bloque. Si el bloque falla, el worker termina lo que tiene en curso y el error llega intacto.
- **Al parar, un evento `Independent` que ya no se puede entregar queda en el log.** Si nadie recibe el log, `with_delivery` falla con `events.ListenerFailed` y el error `events.Stopped`.
- **Si la aplicación publica y se olvida `with_delivery`, no compila.** Para tests, y para procesos que solo publican, se renuncia de forma explícita con `events.Publisher.WithoutDelivery`: las filas `AfterCommit` quedan guardadas para otro proceso, y cada listener `Independent` que no se ejecuta queda en el log. Si nadie recibe el log, publicar falla.
- Las capas propias que publican van dentro del bloque, junto a `Publisher.WithDelivery`.

### En un proyecto nuevo

En un directorio vacío, guarda `package.blood` y `shop.blood`, y ejecuta `blood pkg lock && blood run`. Todos los paquetes de esta librería llevan el mismo `rev`.

`package.blood` para SQLite:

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

`package.blood` para PostgreSQL:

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

En `shop.blood` cambian la migración, que usa `events.SCHEMA_PG`, y `main`:

```blood
pub fn main() needs { std.sys.Env } fails { sql.Error, events.ListenerFailed } {
    provide { std.sys.Host, std.tasks.PoolTasks, Log,
              tx.pg.Open(tx.pg.config(std.sys.Env.var("DATABASE_URL") ?? "postgres://postgres:postgres@127.0.0.1:5432/shop")?),
              events.Live, confirm.Listener } { run()? }
}
```

## Idea

Una capa que envuelve su propio servicio (`layer X: S needs { S }`) se encadena con las demás dentro de un `provide`. Cada listener es una de esas capas sobre `events.internal.Listeners`. La cadena de capas hace de registro, y el compilador comprueba las dependencias de cada listener.

## Alternativa A: solo lenguaje, un servicio por evento

Comprobada aparte. Vale para listeners síncronos. No necesita librería ni JSON.

```blood
pub service OnOrderPlaced { fn on(e: OrderPlaced) fails { OutOfStock } }
pub layer OnOrderPlaced.None: OnOrderPlaced { fn on(e: OrderPlaced) {} }

pub layer ReserveStock: OnOrderPlaced needs { OnOrderPlaced, Stock } {
    fn on(e: OrderPlaced) fails { OutOfStock } {
        if !Stock.reserve(e.id, e.qty) { fail OutOfStock { id: e.id } }
        OnOrderPlaced.on(e)?   // llama al siguiente; si se olvida, la cadena se corta
    }
}
```

En contra: hay que repetir la llamada al siguiente, el servicio del evento fija los errores de todos los listeners, y no hay identidad de listener para guardar un estado.

## Alternativa B: `@derive` sobre la función (la de este prototipo)

```blood
@derive(events.AfterCommit)
pub fn send_confirmation(e: orders.OrderPlaced) needs { Mailer } fails { MailError } {
    Mailer.send("order ${e.id} confirmed")?
}
pub bundle Module = { Mailer.Fake, send_confirmation.Listener }
```

El deriver lee la firma (evento, `needs`, `fails`) y genera la capa `send_confirmation.Listener`.

| Derive | Cuándo se ejecuta | Si falla |
|---|---|---|
| `events.InTransaction` | dentro de la transacción, el publicador espera | rollback |
| `events.AfterCommit` | en el worker, tras el commit, en su propia transacción | se reintenta |
| `events.AfterCommitWithoutTx` | igual, pero sin transacción abierta, para llamadas externas lentas | se reintenta |
| `events.Independent` | en el worker, haya commit o rollback | se registra en `std.Log`, sin estado guardado |

**Los fallos de un listener `Independent` se pierden si la aplicación no provee una capa de `std.Log`.** Un `main` que solo declara `needs { std.Log }` compila y usa una capa que lo descarta todo.

### Entrega duradera

Cada evento guarda una fila por listener `AfterCommit`, en la misma transacción que lo publica. Tras el commit, el worker la reserva, ejecuta el listener y la marca `COMPLETED` en la transacción del listener.

- **Si falla**, se reintenta a los 10 s, 20 s, 40 s... hasta 10 intentos. Después queda `ABANDONED` y se registra como error. `events.abandoned()` lista esas filas, y `events.retry_abandoned.in_tx(id)` vuelve a intentar una, con todos sus intentos de nuevo y el mismo `event_id`.
- **Si el proceso muere**, la fila se entrega al arrancar de nuevo, o en otra instancia. Si murió dentro del listener, hay que esperar a que venza su reserva, de 5 minutos.
- **La entrega es al menos una vez.** Para que una llamada externa no se repita, el listener puede usar `events.Delivery.event_id()` como clave de idempotencia:

```blood
@derive(events.AfterCommitWithoutTx)
pub fn charge(e: orders.OrderPlaced) needs { Payments, events.Delivery } fails { PaymentError } {
    Payments.charge(e.id, key: events.Delivery.event_id())?
}
```

Para escribir o publicar el resultado, ese listener llama a una función `in_tx`. Si el proceso muere entre la llamada y el `in_tx`, la llamada se repite. Si muere justo después, también se publica otra vez el resultado, así que conviene incluir en él el `event_id` recibido.

Los tiempos se cambian con el primer argumento de `with_delivery`, por ejemplo `events.with_delivery(.{ max_attempts: 5, delete_completed_after: .Some(std.time.seconds(604800)) }) { worker => ... }`. Por defecto las filas `COMPLETED` no se borran. Todos los valores y sus razones están en la [especificación](docs/spec.md).

## Alternativa C: un servicio de listeners por módulo (sin comprobar)

Sería el estilo de `@derive(http.Api)`: un `service` con una operación por listener y el modo como atributo de cada operación. El módulo registraría una sola capa. A cambio, el código de cada listener queda separado de su declaración, en otra capa.

## Qué da cada parte

| | |
|---|---|
| Blood hoy | `needs`/`fails`, capas encadenadas, `bundle`, `@derive` sobre funciones que genera capas, `sql.tx_write`, `sql.InTx`, `std.tasks` |
| Librería (`lib/`, unas 1200 líneas) | los cuatro derives, el publicador, la tabla de publicaciones, la entrega y los estados |
| Herramienta externa | listeners olvidados: `check_listeners.sh` pregunta al compilador qué función provee cada uno, sin saber para qué código |
| Cambio en el compilador | que un deriver enumere los listeners de todo el programa: solo ve su propio destino y lo que este alcanza |

El compilador rechaza `service Handler<E>`, `Vec<dyn Listener>` y guardar en una lista funciones con `needs`. El registro clásico `Map<Tipo, List<Handler>>` no se puede escribir.

## Transacciones declarativas

`@derive(tx.Transactional)` sobre una función genera `<nombre>.in_tx`: abre la transacción, ejecuta la función y hace commit o rollback. Todo lo provisto encima de la capa que se une a la transacción (publicador, listeners, repositorios) participa en ella.

- Anidada, se comporta como `NESTED` de Spring (savepoint), no como `REQUIRED`. Si el rollback anidado falla, toda la transacción queda inválida: lo que venga después falla con `sql.Error.Transaction` y no se guarda nada.
- Cualquier error tipado hace rollback.
- Publicar fuera de una transacción no compila.

### Transacciones de solo lectura

```blood
@derive(tx.ReadOnly)
fn report(id: i64) -> Report needs { sql.Db } fails { sql.Error } { ... }

report.in_tx(1)?
```

Todas las lecturas ven la misma foto de los datos, aunque otra conexión confirme cambios en medio. No puede escribir ni publicar: si lo declara, no compila; si llega a través de un servicio, falla con `sql.Error.Transaction`. En PostgreSQL usa `REPEATABLE READ`. **En SQLite ocupa la única conexión de escritura mientras dura**, y las demás escrituras esperan. Para una sola consulta no compensa.

### Toda escritura necesita `in_tx`

Fuera de `in_tx` solo se puede leer. Cualquier escritura falla con `sql.Error.Transaction` y no escribe nada:

```blood
fn rename(id: i64, name: str) needs { sql.Db } fails { sql.Error } {
    let _ = sql"UPDATE customer SET name = $name WHERE id = $id".exec()?
}

rename(1, "Ana")?          // sql.Error.Transaction
```

Se arregla con el derive y llamando a `in_tx`:

```blood
@derive(tx.Transactional)
fn rename(id: i64, name: str) needs { sql.Db } fails { sql.Error } { ... }

rename.in_tx(1, "Ana")?
```

Si el error aparece en un listener `Independent`, llega al log como `independent listener orders.notify failed: sql.Error.Transaction`. El listener debe llamar a una función `in_tx`.

- **PostgreSQL lo garantiza:** rechaza también `INSERT ... RETURNING`, un `WITH` que escribe y un `SELECT` que llama a una función que escribe.
- **En SQLite es una comprobación del texto del SQL.** Rechaza varias sentencias en un mismo texto y lecturas poco comunes, como `EXPLAIN` o `PRAGMA`.
- **`SELECT ... FOR UPDATE` necesita `in_tx`.**
- **Crear el esquema al arrancar** funciona sin `in_tx`, con `sql.exec_script` o con `sql.migrate`.

## Límites

- **Un listener que no está en el bundle compila y no se ejecuta.** Ni `blood check` ni `blood lint` lo detectan. Lo detecta `./check_listeners.sh app.main`, que falla con su nombre, su módulo y el motivo. **No demuestra que los demás se ejecuten:** el compilador dice qué función provee cada listener, no qué código corre dentro de ese `provide`. Si es otro código, el listener no recibe nada y el script no lo ve. Hay que ejecutarlo aparte, por ejemplo en CI. En Windows, desde Git Bash.
- **Un listener desplegado después no recibe los eventos anteriores.** Las filas se crean al publicar, solo para los listeners que existen en ese momento.
- **Publicar un evento que nadie escucha funciona,** pero deja un aviso en el log, una vez por tipo de evento.
- **Si la conexión se pierde durante el `COMMIT`, no se sabe si se guardó.** `in_tx` falla con `sql.Error.Connection`, pero la transacción puede estar confirmada y sus eventos se entregarán. Repetir la operación puede duplicarla. Usa una clave única que elija quien llama, o compruébalo antes de repetir.
- **Un `trap` no es un error capturable.** Un índice fuera de rango en un listener cierra el proceso con código 101.
- **La reserva no se renueva.** Un listener que siempre tarda más que `lease` no termina nunca: su trabajo se deshace y acaba abandonado. Pon `lease` por encima del listener más lento.
- **Hay un worker por proceso,** así que un listener lento retrasa a los demás de ese proceso.
- **Si se cancela desde fuera el bloque de `with_delivery`,** el listener interrumpido se reintenta, pero ese intento cuenta.
- **Entrega al menos una vez.** El trabajo del listener y su cambio de estado van en la misma transacción, pero un efecto externo puede repetirse.
- **Una tarea hija no se une a la transacción.** Si abre su propio `in_tx`, hace commit por su cuenta. Puede no ver los cambios aún sin confirmar.
- **`exec_script` no se comprueba** fuera de una transacción.
- **Los nombres del listener y del tipo del evento quedan guardados.** Si cambias uno, sus filas pendientes no se entregan: quedan intactas y se avisa en el log.

## Licencia

[MIT](LICENSE).
