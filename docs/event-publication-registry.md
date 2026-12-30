# Durable Event Publication Registry

## 1. Spring Modulith 2.x

### Event Publication Lifecycle

```mermaid
stateDiagram-v2
    [*] --> PUBLISHED: Register publication

    PUBLISHED --> PROCESSING: Dispatch
    PROCESSING --> COMPLETED: Success
    PROCESSING --> FAILED: Failure

    PUBLISHED --> FAILED: Stale
    PROCESSING --> FAILED: Stale
    RESUBMITTED --> FAILED: Stale

    FAILED --> RESUBMITTED: Retry
    RESUBMITTED --> PROCESSING: Dispatch

    PROCESSING --> ABANDONED: Permanent failure
    FAILED --> ABANDONED: applyAbandonPolicy

    COMPLETED --> [*]
    ABANDONED --> [*]
```

`ABANDONED` was introduced in Spring Modulith 2.2.

### Event Publication Registry Schema

```mermaid
erDiagram
    EVENT_PUBLICATION {
        UUID id PK
        string listener_id
        string event_type
        text serialized_event
        string status
        int completion_attempts
        timestamp publication_date
        timestamp completion_date
        timestamp last_resubmission_date
    }
```

### Behaviour

- One publication is registered per event and matching listener.
- Publications are persisted within the publisher's business transaction.
- Initial dispatch takes place after the publisher's transaction commits.
- Each transactional listener executes in an independent transaction.
- Completion attempts are incremented before invoking the listener.
- Failed publications can be independently resubmitted.
- Atomic state transitions coordinate resubmission across application instances.
- A configurable staleness monitor detects publications stuck in `PUBLISHED`, `PROCESSING` or `RESUBMITTED`.
- Completed publications can be retained, deleted or archived.
- Since Spring Modulith 2.2, publication completion is recorded within the listener's transaction by default.

### References

- https://docs.spring.io/spring-modulith/reference/events.html
- https://github.com/spring-projects/spring-modulith/issues/796

## 2. Transfusion — Proposed Design

A durable transactional event bus for Blood, inspired by Spring Modulith 2.x.

### Event Publication Lifecycle

```mermaid
stateDiagram-v2
    [*] --> PUBLISHED: Register publication

    PUBLISHED --> PROCESSING: Claim and dispatch
    PROCESSING --> COMPLETED: Success
    PROCESSING --> FAILED: Failure

    PUBLISHED --> FAILED: Stale
    PROCESSING --> FAILED: Lease expired
    RESUBMITTED --> FAILED: Stale

    FAILED --> RESUBMITTED: Retry
    RESUBMITTED --> PROCESSING: Claim and dispatch

    FAILED --> ABANDONED: Abandon policy
    ABANDONED --> RESUBMITTED: Retry by hand

    COMPLETED --> [*]
    ABANDONED --> [*]
```

### Event Publication Registry Schema

```mermaid
erDiagram
    EVENT_PUBLICATION {
        UUID id PK
        UUID event_id
        string subscriber_id
        string event_type
        text serialized_event
        string status
        int completion_attempts
        timestamp publication_date
        timestamp processing_started_at
        timestamp completion_date
        timestamp last_failure_date
        timestamp last_resubmission_date
        timestamp next_attempt_at
        timestamp lease_until
        UUID attempt_token
        text last_error
    }
```

Unique constraint: `(event_id, subscriber_id)`.

### Additional Fields

| Field | Purpose |
|---|---|
| `event_id` | Stable identity of the original event, shared across publications. |
| `processing_started_at` | Timestamp of the current processing attempt. |
| `last_failure_date` | Timestamp of the most recent failure. |
| `next_attempt_at` | Scheduled retry time, supporting backoff policies. |
| `lease_until` | Expiration of the current processing lease. |
| `attempt_token` | Fencing token preventing stale attempts from completing a reclaimed publication. |
| `last_error` | Diagnostic information about the most recent failure. |

### Claims, Leases and Unknown Listeners

- An expired lease counts as a failed attempt, so a listener that always traps ends as `ABANDONED`. A stale `PUBLISHED` row does not count as an attempt.
- An instance claims a row only if it knows its listener and that listener takes its event type. It does not claim other rows, or mark them stale or failed. It reports them.
- The token check protects listeners that run in a transaction. For a listener outside one, a stale attempt can still repeat its external effect.

### Transactional Lifecycle

```mermaid
sequenceDiagram
    participant P as Event Publisher
    participant R as Publication Registry
    participant D as Event Dispatcher
    participant S as Event Subscriber

    rect rgb(220, 235, 250)
        Note over P,R: Transaction 1 - Publication
        P->>P: Execute business logic
        P->>R: Register publications (PUBLISHED)
        P->>P: Commit
    end

    P->>D: Dispatch after commit

    rect rgb(250, 235, 210)
        Note over D,R: Transaction 2 - Claim
        D->>R: Atomically claim publication
        D->>R: Increment attempts and assign token
        D->>R: Set PROCESSING and lease
        D->>D: Commit
    end

    rect rgb(220, 240, 225)
        Note over D,S: Transaction 3 - Processing
        D->>S: Handle event
        alt Success
            S->>S: Persist business changes
            S->>R: Register new event publications
            D->>R: Mark COMPLETED if attempt token matches
            D->>D: Commit
        else Failure or lost claim
            D->>D: Rollback
        end
    end

    opt Processing failed
        rect rgb(250, 225, 225)
            Note over D,R: Transaction 4 - Failure
            D->>R: Mark FAILED if attempt token matches
            D->>D: Commit
        end
    end
```

### Dispatch and Recovery Architecture

```mermaid
flowchart TD
    P[Event Publisher]
    R[(Event Publication Registry)]
    D[Immediate Dispatcher]
    W[Recovery Worker]
    M[Staleness Monitor]
    RP[Retry Policy]
    S[Transactional Subscriber]

    P -->|Persist within transaction| R
    P -->|After commit| D

    M -->|Detect stale publications| R
    W -->|Find failed publications| R
    W --> RP
    RP -->|Resubmit| D

    D -->|Atomically claim| R
    D -->|Execute| S
    S -->|Complete within transaction| R
    S -->|Publish new events| P
```

### Design Principles

- No external message broker required.
- One durable publication per matching subscriber.
- Atomic registration of business changes and event publications.
- Low-latency, in-process dispatch after transaction commit.
- Independent transactional execution of each subscriber.
- Atomic completion of subscriber business changes and publication status.
- Database-backed coordination across application instances.
- Recovery of interrupted publications.
- Configurable retry, backoff and abandonment policies.
- Stable event and subscriber identifiers.
- At-least-once delivery semantics.
- Idempotency for external side effects.

### As Implemented

- A listener reads `event_id` and the attempt number from the service `events.Delivery`, in its `needs`.
- The last failed attempt sets `ABANDONED` directly, in the transaction that records the failure.
- At startup, `PUBLISHED` and `RESUBMITTED` rows are claimed at once, without waiting to become stale.
- A listener outside a transaction completes in a transaction of its own, after it.
- `events.retry_abandoned` sets `completion_attempts` back to 0. The row keeps its `event_id`.
- On SQLite, identifiers are text and times are UTC milliseconds.

### Verification Contract

- A publisher transaction rollback leaves no event publications.
- A publisher transaction commit persists all matching publications.
- A subscriber failure does not invalidate other subscriber publications.
- Concurrent dispatchers cannot simultaneously acquire the same claim.
- A crash after publication commit does not lose pending deliveries.
- A subscriber transaction rollback cannot leave a completed publication.
- A stale processing attempt cannot commit business changes after losing its claim.
- A completed publication cannot transition back to a processing state.
- An abandoned publication is excluded from automatic retries.
- Interrupted publications can be recovered without restarting the application.
