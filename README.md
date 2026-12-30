# Event bus en Blood: API de suscripción

Prototipo comprobado con Blood 0.0.25, SQLite y PostgreSQL 16.3, en Linux x86-64. Repositorio de Blood leído en el commit `339c55a` (2026-12-28).

```sh
blood pkg lock && blood check
blood test --skip-tag postgres    # sin servidor
./test_pg.sh                      # arranca un PostgreSQL temporal en Docker
./tests/refused.sh                # usos incorrectos que no deben compilar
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

fn serve() needs { events.DeliveryNeeds } fails { sql.Error, StartError } {
    events.with_delivery { worker => provide { events.Publisher.WithDelivery(worker) } {
        listen()?
    } }?
}
```

- `MiLog` es cualquier capa de `std.Log`. El esquema está en `events.SCHEMA_SQLITE` y `events.SCHEMA_PG`.
- `with_delivery` entrega los eventos mientras dura el bloque. Si el bloque falla, el worker termina lo que tiene en curso y el error llega intacto.
- **Si la aplicación publica y se olvida `with_delivery`, no compila.** Para tests, y para procesos que solo publican, se renuncia de forma explícita con `events.Publisher.WithoutDelivery`: las filas `AfterCommit` quedan guardadas para otro proceso, y cada listener `Independent` que no se ejecuta queda en el log. Si nadie recibe el log, publicar falla.
- Las capas propias que publican van dentro del bloque, junto a `Publisher.WithDelivery`.

Desde otro repositorio, los tres paquetes con el mismo `rev`:

```blood
Dep { name: "tx", source: .Git { url: "https://github.com/ZenWave360/blood-transfusion.git", rev: "SHA", path: "lib/tx" }, caps: [.Clock] }
Dep { name: "events", source: .Git { url: "...", rev: "SHA", path: "lib/events" }, caps: [.Clock, .Scheduler] }
// solo con PostgreSQL
Dep { name: "tx.pg", source: .Git { url: "...", rev: "SHA", path: "lib/tx_pg" }, caps: [.Clock, .Fs, .Net, .Random] }
```

Con `tx.pg`, el proyecto debe dar permisos a sus dependencias:

```blood
grants: [
    Grant { via: ["tx.pg", "sql.pg"], caps: [.Clock, .Fs, .Net, .Random] }
    Grant { via: ["tx.pg", "pg"], caps: [.Clock, .Fs, .Net, .Random] }
    Grant { via: ["tx.pg", "sql.pg", "tls"], caps: [.Fs] }
    Grant { via: ["tx.pg", "pg", "tls.io"], caps: [.Fs, .Net] }
]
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
| `events.AfterCommit` | en el worker, tras el commit | estado `error` |
| `events.Independent` | en el worker, haya commit o rollback | se registra en `std.Log`, sin estado guardado |

**Los fallos de un listener `Independent` se pierden si la aplicación no provee una capa de `std.Log`.** Un `main` que solo declara `needs { std.Log }` compila y usa una capa que lo descarta todo.

## Alternativa C: un servicio de listeners por módulo (sin comprobar)

Sería el estilo de `@derive(http.Api)`: un `service` con una operación por listener y el modo como atributo de cada operación. El módulo registraría una sola capa. A cambio, el código de cada listener queda separado de su declaración, en otra capa.

## Qué da cada parte

| | |
|---|---|
| Blood hoy | `needs`/`fails`, capas encadenadas, `bundle`, `@derive` sobre funciones que genera capas, `sql.tx_write`, `sql.InTx`, `std.tasks` |
| Librería (`lib/`, unas 780 líneas) | los tres derives, el publicador, la tabla de publicaciones, la entrega y los estados |
| Herramienta externa | registro automático: `gen_listeners.sh` escribe un bundle por módulo |
| Cambio en el compilador | que un deriver enumere los listeners de todo el programa: solo ve su propio destino y lo que este alcanza |

El compilador rechaza `service Handler<E>`, `Vec<dyn Listener>` y guardar en una lista funciones con `needs`. El registro clásico `Map<Tipo, List<Handler>>` no se puede escribir.

## Transacciones declarativas

`@derive(tx.Transactional)` sobre una función genera `<nombre>.in_tx`: abre la transacción, ejecuta la función y hace commit o rollback. Todo lo provisto encima de la capa que se une a la transacción (publicador, listeners, repositorios) participa en ella.

- Anidada, se comporta como `NESTED` de Spring (savepoint), no como `REQUIRED`.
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
- **En SQLite es una comprobación del texto del SQL.** Rechaza lecturas poco comunes, como `EXPLAIN` o `PRAGMA`.
- **`SELECT ... FOR UPDATE` necesita `in_tx`.**
- **Crear el esquema al arrancar** funciona sin `in_tx`, con `sql.exec_script` o con `sql.migrate`.

## Límites

- **Un listener que no está en el bundle no se ejecuta y nadie avisa.** Ni `blood check` ni `blood lint` lo detectan. `gen_listeners.sh` lo cubre.
- **Un `trap` no es un error capturable.** Un índice fuera de rango en un listener cierra el proceso con código 101.
- **Entrega al menos una vez.** El trabajo del listener y su cambio de estado van en la misma transacción, pero un efecto externo puede repetirse.
- **Una tarea hija no se une a la transacción.** Si abre su propio `in_tx`, hace commit por su cuenta. Puede no ver los cambios aún sin confirmar.
- **`exec_script` no se comprueba** fuera de una transacción.
- **Sin hacer:** varios workers, reintentos y recuperación. El nombre del tipo del evento queda guardado, así que renombrarlo rompe las filas pendientes.

## Licencia

[MIT](LICENSE).
