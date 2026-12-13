# HOWTO: Integrating promy-event-bus in a Yokai Service

> **Version**: 2.10 - catalog run events (November 2026)
>
> **Changelog:**
> - v2.10: `events:catalog-runs` registered (owner `promy-market-catalog`, Tier 2): `catalog.run.completed`, `catalog.run.failed`
> - v2.9: publisher injects W3C `traceparent`/`tracestate` into metadata; subscriber starts a `<stream>.process` consumer span; `redis.WithLogger` / `redis.WithTracerProvider` options; logger is the default sink behind `OnError`
> - v2.8: `SubscriptionConfig.OnError` reports errors the subscriber swallows (DLQ publish, retry requeue, ACK, metadata); delivery unchanged
> - v2.7: `events:identifications` dropped; `promy-identifier` owns no stream until it publishes an event
> - v2.6: `product.identified` moved from `events:identifications` to `events:products` (owner `promy-product`, Tier 2)
> - v2.5: DLQ publish contract aligned with the subscriber code (#58); CI/automation and pre-commit sections refreshed
> - v2.4: Quick Start (plain Go) and "Developing promy-event-bus" moved here from the README; DLQ replay flags and semantics; per-stream override accessor; "add event" and "add stream" FAQ steps now go through the registry
> - v2.3: DLQ routing is now automatic via `DLQPublisher` on `SubscriptionConfig`; added DLQ section; updated worker example with DLQ fields; removed stale `Data()` prerequisite warning; fixed `EventTime()` method name in examples
> - v2.2: Tier 1 publish pattern documented as "publish-before-commit" (publish inside open DB transaction, commit only after Redis confirms); replaces naive synchronous publish that had a partial-failure window; transactional outbox deferred to Phase 7
> - v2.1: Stream ownership map - consumers column removed (each service manages its own subscriptions independently); `events:products` ownership corrected to `promy-product`; `events:identifications` added as `promy-identifier`'s own stream; single-owner rule made explicit
> - v2.0: `promy-event-bus` scope reduced to infrastructure only - event payload structs moved to each service; `Data() string` added to `Event` interface; tiers renamed (Tier 1 = critical, Tier 2 = best-effort); DLQ introduced; consumer DTOs replace shared event structs; per-stream config structure cleaned up

---

## Table of Contents

1. [Scope Split: What promy-event-bus Owns vs. What Your Service Owns](#scope-split)
2. [Stream Ownership Map](#stream-ownership-map)
3. [Prerequisites](#prerequisites)
4. [Dependency Installation](#dependency-installation)
5. [Quick Start (plain Go)](#quick-start-plain-go)
6. [Configuration](#configuration)
7. [Docker Compose Setup](#docker-compose-setup)
8. [Event Criticality Tiers](#event-criticality-tiers)
9. [Dead-Letter Queue (DLQ)](#dead-letter-queue-dlq)
10. [Publisher Integration](#publisher-integration)
11. [Subscriber Integration](#subscriber-integration)
12. [Multi-Stream Worker Topology](#multi-stream-worker-topology)
13. [FX Wiring & Registration](#fx-wiring--registration)
14. [Bootstrap & TestBootstrapper](#bootstrap--testbootstrapper)
15. [Testing Strategy](#testing-strategy)
16. [Graceful Degradation](#graceful-degradation)
17. [Developing promy-event-bus](#developing-promy-event-bus)
18. [Reference: Naming Conventions](#reference-naming-conventions)
19. [Reference: Config Keys](#reference-config-keys)
20. [FAQ](#faq)

---

## Scope Split

This is the most important section to understand before writing any code.

### What `promy-event-bus` owns

`promy-event-bus` is a **pure infrastructure library**. It owns:

| Responsibility | Examples |
|---|---|
| Redis connection management | Publisher, Subscriber, connection pool config |
| The `Event` interface | `EventID()`, `EventType()`, `Data() string` (see prerequisite below) |
| Stream name constants | `StreamUsers`, `StreamPromotions`, etc. |
| Naming conventions | Consumer group pattern, consumer ID pattern (documented, not enforced) |

`promy-event-bus` does **NOT** own:

- Event payload struct definitions (e.g., `UserRegisteredEvent`, `PromotionCreatedEvent`)
- Event type string constants (e.g., `"user.registered"`, `"promotion.created"`)
- Any business logic

### What each service owns

Each service owns its **domain events** - the schema and the constants:

```
promy-user/
  internal/
    events/
      types.go              <-- const EventUserRegistered = "user.registered"
      user_registered.go    <-- struct UserRegisteredEvent { UserID, Email, ... }
      user_prefs_updated.go <-- struct UserPrefsUpdatedEvent { ... }

promy-product/
  internal/
    events/
      types.go
      promotion_created.go
      product_created.go

promy-subscription/
  internal/
    events/
      types.go
      subscription_started.go
      subscription_cancelled.go
```

### What each consumer owns

Each consuming service defines its **own DTOs** for the events it cares about.
It does NOT import event structs from the producing service.

```
promy-crm/
  internal/
    dto/
      user_registered_dto.go   <-- CRM's own view of a user.registered payload
      promotion_created_dto.go <-- CRM's own view of a promotion.created payload
```

**Why not import from the producer?**
Importing `promy-user`'s event struct in `promy-crm` creates a hard dependency:
every schema change in `promy-user` forces a `promy-crm` update, even for fields
CRM does not use. Consumer DTOs only declare the fields the consumer actually needs -
unknown fields are silently ignored during JSON unmarshalling.

---

## Stream Ownership Map

**One stream, one owner.** Each stream is owned by exactly one service.
Only the owning service publishes to it. Which services consume a given stream
is each consuming service's own concern - it is not tracked here.

| Stream | Owner (Producer) | Default Tier |
|---|---|---|
| `events:users` | `promy-user` | Tier 1 + Tier 2 (mixed - see Event Criticality Tiers) |
| `events:subscriptions` | `promy-subscription` | Tier 1 |
| `events:promotions` | `promy-product` | Tier 2 |
| `events:products` | `promy-product` | Tier 2 (`product.created`, `product.identified`) |
| `events:catalog-runs` | `promy-market-catalog` | Tier 2 |
| `events:dlq` | platform (subscriber failure path only) | n/a |

**Rules:**
- A service publishes **only to its own stream**. Never to another service's stream.
- **One stream, one owner** - two services must never publish to the same stream. If two services produce events in the same domain, each gets its own stream (see FAQ: "Can two services share a stream?").
- `events:dlq` is the only exception, and it is a failure sink only. The subscriber publishes to it when retries are exhausted and `SubscriptionConfig.DLQPublisher` is set (see [Dead-Letter Queue](#dead-letter-queue-dlq)). Handler code never writes to it.
- When you add a new stream, add it to this table and open a PR on `promy-event-bus` to register its name constant.

---

## Prerequisites

- Your service is built with Yokai (`fxcore`, `fxhttpserver`, `fxsql`, etc.)
- The shared Redis instance is running via `promy-event-bus`'s docker-compose (`eventbus-network`)
- You have identified whether your service is a **publisher**, a **subscriber**, or **both**
- You have identified the **criticality tier** of each event your service produces (see Event Criticality Tiers)
- `promy-event-bus` exposes `Data() string` on its `Event` interface (already shipped)

---

## Dependency Installation

```bash
go get github.com/tclavelloux/promy-event-bus
go get github.com/redis/go-redis/v9
```

If your service subscribes to events (not just publishes), you also need the Yokai worker module:

```bash
go get github.com/ankorstore/yokai/fxworker
```

---

## Quick Start (plain Go)

Minimal publisher and subscriber without Yokai. For FX wiring see [Publisher Integration](#publisher-integration) and [Subscriber Integration](#subscriber-integration). Runnable versions: [`examples/`](examples/) (`make example-publisher`, `make example-subscriber`).

### Publishing

```go
package main

import (
    "context"
    "log"

    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    "github.com/tclavelloux/promy-event-bus/redis"
    "github.com/tclavelloux/promy-event-bus/streams"
)

func main() {
    publisher, err := redis.NewPublisher(eventbus.RedisConfig{
        DSN:      "redis://localhost:6379/0",
        PoolSize: 10,
    })
    if err != nil {
        log.Fatal(err)
    }
    defer publisher.Close()

    // Event structs live in each service (not in this library).
    // They must implement eventbus.Event.
    event := myservice.NewUserRegisteredEvent("user-123", "john@example.com")

    if err := publisher.Publish(context.Background(), streams.StreamUsers, event); err != nil {
        log.Printf("Failed to publish: %v", err)
    }
}
```

### Subscribing

```go
package main

import (
    "context"
    "log"
    "os"
    "os/signal"
    "syscall"
    "time"

    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    "github.com/tclavelloux/promy-event-bus/redis"
    "github.com/tclavelloux/promy-event-bus/streams"
)

func main() {
    config := eventbus.Config{
        Redis: eventbus.RedisConfig{DSN: "redis://localhost:6379/0", PoolSize: 10},
        Consumer: eventbus.ConsumerConfig{
            Group:      "notification-service",
            ConsumerID: "worker-1",
            Defaults: eventbus.ConsumerStreamConfig{
                BatchSize:      10,
                BlockDuration:  2 * time.Second,
                MaxConcurrency: 5,
            },
        },
    }

    subscriber, err := redis.NewSubscriber(config)
    if err != nil {
        log.Fatal(err)
    }
    defer subscriber.Close()

    // Optional: create a publisher for DLQ routing on exhausted retries
    dlqPublisher, _ := redis.NewPublisher(config.Redis)

    handler := func(ctx context.Context, event eventbus.Event) error {
        log.Printf("Processing: %s (%s)", event.EventID(), event.EventType())
        // return error to trigger retry; nil = success
        return nil
    }

    ctx, cancel := context.WithCancel(context.Background())
    defer cancel()

    sigChan := make(chan os.Signal, 1)
    signal.Notify(sigChan, syscall.SIGINT, syscall.SIGTERM)
    go func() { <-sigChan; cancel() }()

    streamCfg := config.Consumer.StreamConfig(streams.StreamUsers)

    err = subscriber.Subscribe(ctx, eventbus.SubscriptionConfig{
        Stream:         streams.StreamUsers,
        ConsumerGroup:  config.Consumer.Group,
        ConsumerID:     config.Consumer.ConsumerID,
        Handler:        handler,
        BatchSize:      streamCfg.BatchSize,
        BlockDuration:  streamCfg.BlockDuration,
        MaxConcurrency: streamCfg.MaxConcurrency,
        DLQPublisher:   dlqPublisher, // nil = drop after max retries
        DLQService:     "notification-service",
        OnError: func(ctx context.Context, e eventbus.SubscriberError) {
            log.Printf("eventbus: %v", e)
        },
    })
    if err != nil && err != context.Canceled {
        log.Fatal(err)
    }
}
```

---

## Configuration

All event bus configuration lives under `modules.event_bus` in `configs/config.yaml`.

```yaml
modules:
  event_bus:
    redis:
      dsn: redis://default:${REDIS_TRACKING_PASSWORD}@${REDIS_TRACKING_HOST}:${REDIS_TRACKING_PORT}/${REDIS_TRACKING_DB}
      pool_size: 20
      max_retries: 5
      min_retry_backoff: 100ms
      max_retry_backoff: 5s
      dial_timeout: 10s
      read_timeout: 5s
      write_timeout: 5s
    consumer:
      group: <your-service>-consumers    # e.g., "crm-service-consumers"
      consumer_id: ${RAILWAY_REPLICA_ID:-${HOSTNAME:-<your-service>-worker-1}}
      defaults:
        batch_size: 50
        block_duration: 2s
        max_concurrency: 10
      streams:
        # Per-stream overrides -- only specify what differs from defaults
        events:users:
          max_concurrency: 1   # strict ordering: user.registered before user.preferences.updated
        # events:promotions:   # inherits defaults, no override needed
```

Read the effective values in Go. Non-zero fields in `streams.<name>` override `defaults`; zero fields inherit:

```go
cfg := config.Consumer.StreamConfig("events:users")
// cfg.MaxConcurrency == 10 (overridden), cfg.BatchSize == 10 (default)
```

### Key rules

| Key | Convention | Example |
|---|---|---|
| `consumer.group` | `<service-name>-consumers` | `crm-service-consumers` |
| `consumer.consumer_id` | Railway replica ID -> hostname -> static fallback | `${RAILWAY_REPLICA_ID:-${HOSTNAME:-crm-worker-1}}` |
| `consumer.defaults.*` | Applies to all streams unless overridden | n/a |
| `consumer.streams.<name>.*` | Per-stream overrides | `events:users.max_concurrency: 1` |

### Why `RAILWAY_REPLICA_ID` first?

The consumer ID **must be unique per replica**. Two consumers sharing the same ID
in the same group means Redis delivers messages to only one of them - the other sits idle.

- **Railway**: use `${RAILWAY_REPLICA_ID}` - stable, unique per replica, survives restarts
- **Kubernetes**: use `${HOSTNAME}` (pod name) - unique per pod
- **Local dev**: the static fallback is fine (single replica)

### `.env` file additions

```env
REDIS_TRACKING_HOST=promy-redis
REDIS_TRACKING_PORT=6379
REDIS_TRACKING_PASSWORD=
REDIS_TRACKING_DB=0
# RAILWAY_REPLICA_ID is injected automatically by Railway in production
```

---

## Docker Compose Setup

```yaml
services:
  <your-service>-app-server:
    networks:
      - <your-service>-app-network
      - eventbus-network
    volumes:
      - .:/app
      - ../promy-event-bus:/promy-event-bus

networks:
  <your-service>-app-network:
    driver: bridge
  eventbus-network:
    external: true   # owned by promy-event-bus/docker-compose.yaml
```

Start `promy-event-bus` first so the network exists:
```bash
cd ../promy-event-bus && docker compose up -d
```

The same stack runs the shared trace backend `promy-jaeger` (UI at http://localhost:16686). Point the service's dev tracer at it, gRPC on the container port 4317:

```yaml
# configs/config.dev.yaml
modules:
  trace:
    processor:
      type: otlp-grpc
      options:
        host: promy-jaeger:4317
```

Do not run a per-service Jaeger: one backend shows a producer → consumer trace in a single view.

---

## Event Criticality Tiers

Before writing any producer or consumer code, classify every event your service
emits into one of two tiers. The tier determines the publish pattern and the
subscriber's failure handling.

| | **Tier 1 - Business-Critical** | **Tier 2 - Best-Effort** |
|---|---|---|
| **Definition** | Event loss = broken user contract or data inconsistency | Event loss = degraded experience, self-healing |
| **Acceptable loss?** | No | Yes |
| **Publish pattern** | Synchronous (blocks until Redis confirms) | Fire-and-forget goroutine |
| **Subscriber on failure** | Set `DLQPublisher`: routed to `events:dlq` after retries exhausted | Leave `DLQPublisher` nil: dropped after retries |
| **Examples** | `subscription.started`, `user.registered` (onboarding) | Push notifications, analytics, search indexing |

### Event tier reference

| Event | Stream | Tier | Rationale |
|---|---|---|---|
| `user.registered` | `events:users` | **Tier 1** | Drives onboarding - welcome email must be sent |
| `user.preferences.updated` | `events:users` | Tier 2 | Personalization - stale for a moment is acceptable |
| `user.location.updated` | `events:users` | Tier 2 | High-frequency, self-correcting |
| `subscription.started` | `events:subscriptions` | **Tier 1** | Triggers access grant and welcome flow |
| `subscription.cancelled` | `events:subscriptions` | **Tier 1** | Triggers access revocation |
| `promotion.created` | `events:promotions` | Tier 2 | Push notification - user can discover promotion later |
| `product.created` | `events:products` | Tier 2 | Enrichment pipeline trigger |
| `product.identified` | `events:products` | Tier 2 | Emitted by `promy-product` when a promotion is linked to a product - missing event caught on next pass |
| `catalog.run.completed` | `events:catalog-runs` | Tier 2 | Run analytics - loss acceptable; failure alerting does not depend on it |
| `catalog.run.failed` | `events:catalog-runs` | Tier 2 | Run analytics - loss acceptable; failure alerting does not depend on it |

### [WARNING] Rule: Tier 1 events must not use `PublishEvent()` (fire-and-forget)

The `PublishEvent()` helper (see Publisher Integration) is **Tier 2 only**.
For Tier 1 events, use the synchronous publish path and handle errors explicitly.

```go
// Tier 2 -- fire-and-forget, loss acceptable
eb.PublishEvent(ctx, s.publisher, promystreams.StreamPromotions, event)

// Tier 1 -- publish-before-commit (see pattern below)
if err := s.publisher.Publish(ctx, promystreams.StreamSubscriptions, event); err != nil {
    return fmt.Errorf("failed to publish critical event, rolling back: %w", err)
}
```

### Tier 1 pattern: Publish-Before-Commit

For Tier 1 events, use the **publish-before-commit** pattern to avoid the partial-failure
window where the DB commits but the event is lost.

```go
func (s *DefaultService) StartSubscription(ctx context.Context, sub *Subscription) error {
    tx, err := s.db.BeginTx(ctx, nil)
    if err != nil {
        return err
    }
    defer tx.Rollback()

    if err := s.repository.CreateWithTx(ctx, tx, sub); err != nil {
        return err
    }

    // Publish BEFORE commit -- if Redis fails, the DB transaction rolls back cleanly.
    // No data is persisted, no event is orphaned. The caller gets an error and can retry.
    event := localevents.NewSubscriptionStartedEvent(sub.ID, sub.UserID)
    if err := s.publisher.Publish(ctx, promystreams.StreamSubscriptions, event); err != nil {
        return fmt.Errorf("publish failed, rolling back: %w", err)
    }

    // Only commit after the event is durably persisted in Redis.
    return tx.Commit()
}
```

**Failure matrix:**

| Publish | Commit | Outcome | Acceptable? |
|---|---|---|---|
| Fails | Not attempted | Clean rollback, caller gets error, can retry | Yes |
| Succeeds | Fails | Orphaned event (entity doesn't exist yet) | Rare; consumers must handle "entity not found" gracefully |
| Succeeds | Succeeds | Happy path | Yes |

**Tradeoffs:**
- You hold a DB transaction open during a Redis round-trip (~1-5ms). Negligible at current scale.
- The "Commit fails after Publish" edge case is extremely rare (disk full, connection drop mid-commit). Consumers that encounter a missing entity should log a warning and skip -- the event is effectively a no-op.
- Long-term: a transactional outbox (Phase 7) eliminates even this edge case.

**[WARNING] Rule:** Never use `PublishEvent()` (fire-and-forget) for Tier 1 events. Always use the synchronous publish-before-commit pattern above.

---

## Dead-Letter Queue (DLQ)

DLQ routing is built into the subscriber. When an event exhausts all 3 retry attempts and `SubscriptionConfig.DLQPublisher` is set,
the subscriber wraps it in a `DLQEntry` ([`eventbus/dlq.go`](eventbus/dlq.go)) and publishes it to `events:dlq`. Without `DLQPublisher` the event is dropped.
The handler only returns its error.

### Enabling DLQ routing

Set `DLQPublisher` and `DLQService` on your `SubscriptionConfig`:

```go
dlqPublisher, _ := redis.NewPublisher(redisConfig)

subscriber.Subscribe(ctx, eventbus.SubscriptionConfig{
    Stream:       promystreams.StreamUsers,
    // ... other fields ...
    DLQPublisher: dlqPublisher, // nil = silent drop (Tier 2 default)
    DLQService:   "promy-crm",
})
```

- **Tier 1 streams:** always set `DLQPublisher` so failed events are preserved for replay.
- **Tier 2 streams:** leave `DLQPublisher` as `nil` — events are dropped after max retries (acceptable for best-effort).

### What happens automatically

1. Handler returns error 3 times (backoff: 0 ms, 100 ms, 500 ms)
2. Subscriber creates a `DLQEntry` via `eventbus.NewDLQEntry(stream, event, err, service, attempts)`
3. `DLQEntry` is published to `streams.StreamDLQ` (`events:dlq`)
4. Original message is ACKed

The handler does not need to handle DLQ logic itself — just return errors for retriable failures.

### Observing swallowed errors

The subscriber handles these failures itself and returns no error for them. Set `SubscriptionConfig.OnError` to see them:

| Stage | What failed | What happened to the message |
|---|---|---|
| `metadata_unmarshal` | `metadata` field missing, not a string, or invalid JSON | ACKed and dropped |
| `metadata_marshal` | Re-encoding metadata for a retry | ACKed and dropped |
| `retry_requeue` | `XADD` of the retry copy | Original ACKed; retry lost |
| `dlq_publish` | `DLQPublisher.Publish` after retry exhaustion | ACKed; event lost |
| `ack` | `XACK` | Stays pending; never redelivered (no reclaim loop) |

- `OnError` never changes delivery.
- `OnError` runs synchronously in the processing goroutine, concurrently when `MaxConcurrency > 1`: keep it cheap (log, increment a metric).
- A panic inside `OnError` is recovered and discarded.
- Handler errors are not reported: the handler already has them.
- `SubscriberError` carries `Stage`, `Stream`, `ConsumerGroup`, `ConsumerID`, `MessageID`, `EventID`, `EventType`, `Attempt`, `Err`. `EventID`, `EventType` and `Attempt` are zero when metadata could not be decoded.
- No-loss delivery (no ACK on failure plus a pending-reclaim loop) is not implemented: [#71](https://github.com/tclavelloux/promy-event-bus/issues/71).

Logger as default sink (`redis.WithLogger`, subscriber only):

- `OnError` nil: each swallowed error is logged. `Warn` for `metadata_unmarshal`, `Error` for every other stage.
- `OnError` set: only the callback runs for that error. Nothing is logged: no double logging.
- Fields: `stage`, `stream`, `consumerGroup`, `consumerId`, `messageId`, `eventId`, `eventType`, `attempt`, `error`, plus `traceId` / `spanId` when a consumer span exists.
- Exhausted retries with `DLQPublisher == nil` is a documented drop, not an `OnError` stage. It is always logged at `Warn` (`event dropped after max attempts without dlq`), whatever `OnError` is.
- Default logger is `zerolog.Nop()`: nothing is logged until you pass `WithLogger`.

### Tracing

- Publish: span `<stream>.publish` (producer) with `messaging.system`, `messaging.destination.name`, `messaging.message.id`, `messaging.operation.type=send`. `PublishBatch` starts one span per event.
- The publisher injects `traceparent` / `tracestate` of the producer span into the message `metadata`. It uses `propagation.TraceContext{}`, not the global propagator.
- Consume: span `<stream>.process` (consumer), child of the producer span. Extra attributes: `messaging.consumer.group.name`, `messaging.operation.type=process`, `eventbus.event.type`, `eventbus.attempt`.
- The handler `ctx` carries the consumer span, so handler spans join the producer trace.
- A message without a valid `traceparent` starts a new root trace, never a child of the Subscribe context's span.
- Handler error: `RecordError` + `SetStatus(codes.Error)` on the consumer span.
- Retries keep the original producer `traceparent`: every attempt is a sibling consumer span under the producer.
- Unparseable metadata: no span, only the `OnError` report / log.
- Provider: `redis.WithTracerProvider(tp)`, else the global `otel.GetTracerProvider()` captured at construction. Tracer name: `github.com/tclavelloux/promy-event-bus/redis`.

### Operator tooling

```bash
make dlq-inspect                          # stats: length, breakdown by stream/type/service
make dlq-replay stream=events:users       # replay all entries for a stream
make dlq-replay type=user.registered      # replay by event type
make dlq-replay id=1685000000000-0        # replay single entry by Redis message ID
make dlq-replay all=true dry-run=true     # dry-run: list without replaying
make dlq-replay stream=events:subscriptions dry-run=true   # dry-run for one stream
```

- Replay re-publishes the original payload to the original stream, then deletes the DLQ entry. Delivery is at-least-once.
- Both `dlq-inspect` and `dlq-replay` accept `redis=<dsn>` and `limit=<n>`. Scan caps differ per command (inspect 10000, replay 1000; see [`cmd/dlq/main.go`](cmd/dlq/main.go)).

---

## Publisher Integration

### Defining events in your service

Event structs and type constants live in your service, not in `promy-event-bus`.

```
promy-user/
  internal/
    events/
      types.go
      user_registered.go
      user_prefs_updated.go
```

**`internal/events/types.go`** - type constants owned by the producer:
```go
package events

const (
    EventUserRegistered         = "user.registered"
    EventUserPreferencesUpdated = "user.preferences.updated"
    EventUserLocationUpdated    = "user.location.updated"
)
```

**`internal/events/user_registered.go`** - event struct owned by the producer:
```go
package events

import (
    "encoding/json"
    "time"

    "github.com/google/uuid"
)

type UserRegisteredEvent struct {
    id        string
    userID    string
    email     string
    createdAt time.Time
}

func NewUserRegisteredEvent(userID, email string) *UserRegisteredEvent {
    return &UserRegisteredEvent{
        id:        uuid.NewString(),
        userID:    userID,
        email:     email,
        createdAt: time.Now(),
    }
}

// Implement eventbus.Event interface
func (e *UserRegisteredEvent) EventID() string      { return e.id }
func (e *UserRegisteredEvent) EventType() string    { return EventUserRegistered }
func (e *UserRegisteredEvent) EventTime() time.Time { return e.createdAt }
func (e *UserRegisteredEvent) Data() string {
    b, _ := json.Marshal(map[string]string{
        "user_id": e.userID,
        "email":   e.email,
    })
    return string(b)
}
func (e *UserRegisteredEvent) Validate() error { return nil }
```

### File: `internal/infra/eventbus/publisher.go`

```go
package eventbus

import (
    "context"

    "github.com/ankorstore/yokai/config"
    "github.com/ankorstore/yokai/log"
    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    "github.com/tclavelloux/promy-event-bus/redis"
    oteltrace "go.opentelemetry.io/otel/trace"
)

// NewEventPublisher creates a publisher from configuration.
// Returns nil if Redis DSN is empty (graceful degradation for test/dev environments).
func NewEventPublisher(cfg *config.Config, tp oteltrace.TracerProvider) eventbus.EventPublisher {
    dsn := cfg.GetString("modules.event_bus.redis.dsn")
    if dsn == "" {
        return nil
    }

    publisher, err := redis.NewPublisher(eventbus.RedisConfig{
        DSN:             dsn,
        PoolSize:        cfg.GetInt("modules.event_bus.redis.pool_size"),
        MaxRetries:      cfg.GetInt("modules.event_bus.redis.max_retries"),
        MinRetryBackoff: cfg.GetDuration("modules.event_bus.redis.min_retry_backoff"),
        MaxRetryBackoff: cfg.GetDuration("modules.event_bus.redis.max_retry_backoff"),
        DialTimeout:     cfg.GetDuration("modules.event_bus.redis.dial_timeout"),
        ReadTimeout:     cfg.GetDuration("modules.event_bus.redis.read_timeout"),
        WriteTimeout:    cfg.GetDuration("modules.event_bus.redis.write_timeout"),
    }, redis.WithTracerProvider(tp))
    if err != nil {
        return nil
    }
    return publisher
}

// PublishEvent publishes a Tier 2 (best-effort) event asynchronously.
//
// [WARNING] DO NOT use this for Tier 1 (business-critical) events.
// For Tier 1, call publisher.Publish() synchronously and handle the error.
//
// KNOWN LIMITATION: under sustained Redis outage at high request rate, goroutines
// accumulate (bounded by dial_timeout x req/s). Acceptable at current scale.
// Future improvement: replace with a bounded channel + single background drainer.
func PublishEvent(ctx context.Context, publisher eventbus.EventPublisher, stream string, event eventbus.Event) {
    logger := log.CtxLogger(ctx)

    if publisher == nil {
        logger.Warn().
            Str("eventId", event.EventID()).
            Str("eventType", event.EventType()).
            Msg("publisher not available, skipping event publication")
        return
    }

    //nolint:contextcheck,gosec
    go func() {
        if err := publisher.Publish(context.Background(), stream, event); err != nil {
            logger.Error().Err(err).
                Str("eventId", event.EventID()).
                Str("eventType", event.EventType()).
                Msg("failed to publish event")
        } else {
            logger.Info().
                Str("eventId", event.EventID()).
                Str("eventType", event.EventType()).
                Msg("event published successfully")
        }
    }()
}
```

### Usage in a domain service

```go
package user

import (
    "fmt"

    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    promystreams "github.com/tclavelloux/promy-event-bus/streams"
    localevents "github.com/tclavelloux/promy-user/internal/events"
    eb "github.com/<org>/promy-user/internal/infra/eventbus"
)

type DefaultService struct {
    repository Repository
    publisher  eventbus.EventPublisher
}

func (s *DefaultService) Register(ctx context.Context, user *User) error {
    tx, err := s.db.BeginTx(ctx, nil)
    if err != nil {
        return err
    }
    defer tx.Rollback()

    if err := s.repository.CreateWithTx(ctx, tx, user); err != nil {
        return err
    }

    // user.registered is Tier 1 -- publish-before-commit pattern
    event := localevents.NewUserRegisteredEvent(user.ID, user.Email)
    if err := s.publisher.Publish(ctx, promystreams.StreamUsers, event); err != nil {
        return fmt.Errorf("publish failed, rolling back: %w", err)
    }

    return tx.Commit()
}

func (s *DefaultService) UpdateLocation(ctx context.Context, userID string, lat, lng float64) error {
    if err := s.repository.UpdateLocation(ctx, userID, lat, lng); err != nil {
        return err
    }

    // user.location.updated is Tier 2 -- fire-and-forget
    event := localevents.NewUserLocationUpdatedEvent(userID, lat, lng)
    eb.PublishEvent(ctx, s.publisher, promystreams.StreamUsers, event)

    return nil
}
```

---

## Subscriber Integration

### Architecture: Yokai Worker pattern

Subscribers run as **Yokai Workers** (`fxworker`). This is not optional.
Workers are long-running goroutines managed by the Yokai worker pool:
integrated with health checks, started on boot, stopped on shutdown,
and excluded from tests via `TestBootstrapper`.

### Consumer DTOs - define what you need, nothing more

Each consuming service defines its own structs for the event payloads it uses.
Do not import event structs from the producing service.

```
promy-crm/
  internal/
    dto/
      user_registered_dto.go
      subscription_started_dto.go
      promotion_created_dto.go
```

**`internal/dto/user_registered_dto.go`:**
```go
package dto

// UserRegisteredDTO is CRM's view of a user.registered event payload.
// Only declare fields CRM actually needs -- unknown fields are safely ignored
// during JSON unmarshalling.
type UserRegisteredDTO struct {
    UserID string `json:"user_id"`
    Email  string `json:"email"`
}
```

### File: `internal/infra/eventbus/subscriber.go`

```go
package eventbus

import (
    "github.com/ankorstore/yokai/config"
    "github.com/ankorstore/yokai/log"
    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    "github.com/tclavelloux/promy-event-bus/redis"
    oteltrace "go.opentelemetry.io/otel/trace"
)

// NewEventSubscriber creates a subscriber from configuration.
// Returns nil if Redis DSN is empty (graceful degradation).
func NewEventSubscriber(cfg *config.Config, logger *log.Logger, tp oteltrace.TracerProvider) eventbus.EventSubscriber {
    dsn := cfg.GetString("modules.event_bus.redis.dsn")
    if dsn == "" {
        return nil
    }

    sub, err := redis.NewSubscriber(eventbus.Config{
        Redis: eventbus.RedisConfig{
            DSN:             dsn,
            PoolSize:        cfg.GetInt("modules.event_bus.redis.pool_size"),
            MaxRetries:      cfg.GetInt("modules.event_bus.redis.max_retries"),
            MinRetryBackoff: cfg.GetDuration("modules.event_bus.redis.min_retry_backoff"),
            MaxRetryBackoff: cfg.GetDuration("modules.event_bus.redis.max_retry_backoff"),
            DialTimeout:     cfg.GetDuration("modules.event_bus.redis.dial_timeout"),
            ReadTimeout:     cfg.GetDuration("modules.event_bus.redis.read_timeout"),
            WriteTimeout:    cfg.GetDuration("modules.event_bus.redis.write_timeout"),
        },
        Consumer: eventbus.ConsumerConfig{
            Group:      cfg.GetString("modules.event_bus.consumer.group"),
            ConsumerID: cfg.GetString("modules.event_bus.consumer.consumer_id"),
        },
    },
        redis.WithLogger(logger.ToZerolog()),
        redis.WithTracerProvider(tp),
    )
    if err != nil {
        return nil
    }
    return sub
}
```

### File: `internal/worker/subscriber/<stream>_worker.go`

One worker file per stream. The worker handles ALL event types on its stream
and dispatches internally. See Multi-Stream Worker Topology for the rationale.

```go
package subscriber

import (
    "context"
    "encoding/json"
    "fmt"

    "github.com/ankorstore/yokai/config"
    "github.com/ankorstore/yokai/log"
    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    promystreams "github.com/tclavelloux/promy-event-bus/streams"
    "github.com/<org>/promy-crm/internal/dto"
)

// UsersWorker subscribes to all events on events:users.
type UsersWorker struct {
    subscriber   eventbus.EventSubscriber
    dlqPublisher eventbus.EventPublisher
    config       *config.Config
    // emailService email.Service  <-- inject domain services here
}

func NewUsersWorker(
    subscriber eventbus.EventSubscriber,
    dlqPublisher eventbus.EventPublisher,
    config *config.Config,
) *UsersWorker {
    return &UsersWorker{subscriber: subscriber, dlqPublisher: dlqPublisher, config: config}
}

func (w *UsersWorker) Name() string { return "users-subscriber" }

func (w *UsersWorker) Run(ctx context.Context) error {
    logger := log.CtxLogger(ctx)

    if w.subscriber == nil {
        logger.Warn().Msg("users-subscriber disabled: Redis not available")
        return nil
    }

    logger.Info().Msg("starting users event subscriber")

    return w.subscriber.Subscribe(ctx, eventbus.SubscriptionConfig{
        Stream:         promystreams.StreamUsers,
        ConsumerGroup:  w.config.GetString("modules.event_bus.consumer.group"),
        ConsumerID:     w.config.GetString("modules.event_bus.consumer.consumer_id"),
        Handler:        w.handleEvent,
        BatchSize:      w.config.GetInt("modules.event_bus.consumer.defaults.batch_size"),
        BlockDuration:  w.config.GetDuration("modules.event_bus.consumer.defaults.block_duration"),
        // Per-stream override: events:users requires strict ordering
        MaxConcurrency: w.config.GetInt("modules.event_bus.consumer.streams.events:users.max_concurrency"),
        // Tier 1 stream: route to DLQ after exhausting retries
        DLQPublisher: w.dlqPublisher,
        DLQService:   "promy-crm",
        OnError: func(ctx context.Context, e eventbus.SubscriberError) {
            log.CtxLogger(ctx).Error().Err(e.Err).Str("stage", string(e.Stage)).
                Str("stream", e.Stream).Str("message_id", e.MessageID).
                Str("event_id", e.EventID).Msg("event bus swallowed error")
        },
    })
}

// handleEvent dispatches by event type.
// ALWAYS return nil for unknown or unimplemented event types -- never return
// an error for an event you do not handle, as it triggers retries and
// eventually DLQ routing for an event you intentionally ignore.
func (w *UsersWorker) handleEvent(ctx context.Context, event eventbus.Event) error {
    switch event.EventType() {
    case "user.registered":
        return w.handleUserRegistered(ctx, event)
    case "user.preferences.updated":
        // Not yet implemented -- ACK silently
        return nil
    default:
        log.CtxLogger(ctx).Warn().
            Str("type", event.EventType()).
            Msg("unknown user event type -- ACKing to prevent redelivery")
        return nil
    }
}

func (w *UsersWorker) handleUserRegistered(ctx context.Context, event eventbus.Event) error {
    // Deserialize using CRM's own DTO -- not promy-user's struct
    var payload dto.UserRegisteredDTO
    if err := json.Unmarshal([]byte(event.Data()), &payload); err != nil {
        return fmt.Errorf("failed to deserialize user.registered payload: %w", err)
    }

    // Your business logic here
    // return w.emailService.SendWelcomeEmail(ctx, payload.Email)
    return nil
}
```

---

## Multi-Stream Worker Topology

### Rule 1: One worker per stream

`Subscribe()` is a **blocking call**. You cannot call it twice in the same `Run()`.
Each stream needs its own worker (one goroutine per stream in the Yokai worker pool).

```
internal/worker/subscriber/
    users_worker.go         <-- subscribes to events:users
    promotions_worker.go    <-- subscribes to events:promotions
    subscriptions_worker.go <-- subscribes to events:subscriptions
```

**Why NOT one worker per event type on the same stream?**

If `UserRegisteredWorker` and `UserPrefsWorker` both subscribe to `events:users`
with the same consumer group, Redis distributes messages between them randomly.
Each worker receives ~50% of messages - including messages of the wrong type
that it discards. Half your events are silently no-op'd. This is wrong.

[OK] **Correct**: one worker owns the full stream, dispatches via `switch event.EventType()`.

### Rule 2: One consumer group per service, reused across all streams

The group name is the same for all workers in the same service.
On different streams, the same group name creates independent groups in Redis -
they do not interfere.

```yaml
consumer:
  group: crm-service-consumers   # same name for events:users, events:promotions, etc.
```

Fan-out between services works because each service uses a **different group name**:

```
events:promotions
    +-- group: crm-service-consumers     -> promy-crm gets every message
    +-- group: product-service-consumers -> promy-product gets every message (independently)
```

### Rule 3: One consumer ID per replica, shared across all workers

Two workers in the same process share the same consumer ID. This is correct:
the `(stream, group, consumerID)` triple is what Redis uses to track state.
Workers on different streams with the same consumer ID are independent.

```
promy-crm replica A (consumer_id: crm-abc)
  +-- UsersWorker         -> (events:users,         crm-service-consumers, crm-abc)
  +-- PromotionsWorker    -> (events:promotions,     crm-service-consumers, crm-abc)  <-- different stream, safe
  +-- SubscriptionsWorker -> (events:subscriptions,  crm-service-consumers, crm-abc)
```

### Rule 4: `max_concurrency: 1` for streams requiring event ordering

With `max_concurrency > 1`, messages in the same batch are processed concurrently
and may complete out of order. For `events:users`, this matters:

```
user.registered  must be processed BEFORE  user.preferences.updated
```

Set `max_concurrency: 1` on `events:users` in your config. The throughput cost
is negligible at current scale.

### Rule 5: Error handling by tier

| Event tier | Handler returns error | Outcome |
|---|---|---|
| Tier 1 | `error` | Subscriber retries (3x), then routes to `events:dlq` when `DLQPublisher` is set |
| Tier 2 | `error` | Subscriber retries (3x), then drops when `DLQPublisher` is nil |
| Any tier | `nil` for unknown type | ACKed immediately, no retry |

DLQ routing is done by the subscriber, never the handler. Mechanics, setup, and operator tooling: [Dead-Letter Queue](#dead-letter-queue-dlq).
Return an error to trigger retries:

```go
func (w *SubscriptionsWorker) handleEvent(ctx context.Context, event eventbus.Event) error {
    // Return error = subscriber retries (3x), then handles the DLQ.
    // Return nil = ACK immediately.
    return w.processEvent(ctx, event)
}
```

### Topology diagram

```
promy-crm (1 replica, consumer_id: crm-abc)
+--------------------------------------------------------------------+
|  Yokai Worker Pool                                                 |
|                                                                    |
|  UsersWorker         PromotionsWorker       SubscriptionsWorker    |
|  stream:events:users  stream:events:promo   stream:events:subs     |
|  concurrency: 1       concurrency: 10       concurrency: 5         |
|                                                                    |
|  Shared *redis.Subscriber (one TCP connection pool)                |
+----------+-------------------+----------------------+--------------+
           | XREADGROUP        | XREADGROUP           | XREADGROUP
           v                   v                      v
+--------------------------------------------------------------------+
|  Redis                                                             |
|  events:users              events:promotions  events:subscriptions |
|  +-- crm-svc-consumers     +-- crm-svc-cons.  +-- crm-svc-cons.   |
|                             +-- product-svc-consumers              |
+--------------------------------------------------------------------+
```

---

## FX Wiring & Registration

### File: `internal/infra/register.go`

```go
package infra

import (
    eventbus "github.com/tclavelloux/promy-event-bus/eventbus"
    eb "github.com/<org>/<repo>/internal/infra/eventbus"
    "go.uber.org/fx"
)

func RegisterInfraComponents() fx.Option {
    return fx.Options(
        fx.Provide(
            fx.Annotate(eb.NewEventPublisher, fx.As(new(eventbus.EventPublisher))),
            fx.Annotate(eb.NewEventSubscriber, fx.As(new(eventbus.EventSubscriber))),
        ),
    )
}
```

Omit `NewEventSubscriber` if your service only publishes; omit `NewEventPublisher` if it only subscribes.

### File: `internal/worker/register.go`

```go
package worker

import (
    "github.com/ankorstore/yokai/fxhealthcheck"
    "github.com/ankorstore/yokai/fxworker"
    "github.com/ankorstore/yokai/worker/healthcheck"
    "github.com/<org>/<repo>/internal/worker/subscriber"
    "go.uber.org/fx"
)

func RegisterWorkerComponents() fx.Option {
    return fx.Options(
        fxhealthcheck.AsCheckerProbe(healthcheck.NewWorkerProbe),
        fxworker.AsWorker(subscriber.NewUsersWorker),
        fxworker.AsWorker(subscriber.NewPromotionsWorker),
        fxworker.AsWorker(subscriber.NewSubscriptionsWorker),
    )
}
```

---

## Bootstrap & TestBootstrapper

Workers **must not run during tests**. They try to connect to Redis and block
on `Subscribe()`. Tests have no Redis available.

```go
// internal/bootstrap.go

// Bootstrapper -- production (includes workers)
var Bootstrapper = fxcore.NewBootstrapper().WithOptions(
    fxsql.FxSQLModule,
    fxhttpserver.FxHttpServerModule,
    fxworker.FxWorkerModule,               // PRODUCTION ONLY

    domain.RegisterDomainComponents(),
    infra.RegisterInfraComponents(),
    worker.RegisterWorkerComponents(),      // PRODUCTION ONLY

    Register(),
    Router(),
)

// TestBootstrapper -- tests (workers excluded)
var TestBootstrapper = fxcore.NewBootstrapper().WithOptions(
    fxsql.FxSQLModule,
    fxhttpserver.FxHttpServerModule,
    // NO fxworker.FxWorkerModule
    // NO worker.RegisterWorkerComponents()

    domain.RegisterDomainComponents(),
    infra.RegisterInfraComponents(),  // publisher/subscriber return nil gracefully (no DSN in test config)

    Register(),
    Router(),
)
```

---

## Testing Strategy

### Unit tests for event handlers

Test handlers directly - no Redis needed, no worker bootstrapping.

```go
package subscriber_test

func TestUsersWorker_HandleUserRegistered(t *testing.T) {
    mockEmailService := &emailmock.MockService{}
    mockEmailService.On("SendWelcomeEmail", mock.Anything, "thomas@example.com").Return(nil)

    worker := subscriber.NewUsersWorker(nil, cfg, mockEmailService)

    // Construct a fake event using a test helper implementing the Event interface
    event := testhelper.NewFakeEvent("user.registered", `{"user_id":"u-1","email":"thomas@example.com"}`)

    err := worker.HandleEventForTest(ctx, event)  // export handler for testing
    require.NoError(t, err)
    mockEmailService.AssertExpectations(t)
}
```

### What `make test` guarantees

- Handler logic is correct (unit tests with mocks)
- FX wiring compiles and resolves (TestBootstrapper boots without workers)
- No Redis connection is attempted (empty DSN -> nil constructors -> graceful skip)

---

## Graceful Degradation

Redis is an **optional dependency at boot time** for Tier 2 events.
For Tier 1 events, Redis unavailability at publish time causes the request to fail
(this is intentional - the caller must know the event was not delivered).

| Scenario | Tier 1 behavior | Tier 2 behavior |
|---|---|---|
| Redis DSN empty (test/dev) | Publisher returns nil, `Publish()` not called, request proceeds | `PublishEvent()` no-ops with warning log |
| Redis unreachable at publish | `Publish()` returns error, request returns 500 | Fire-and-forget goroutine logs error, drops event |
| Redis unreachable at subscribe | Worker logs warning, exits `Run()` cleanly | Same |
| Redis recovers | Next publish/subscribe succeeds automatically | Same |

---

## Developing promy-event-bus

Applies to contributors to this library, not to consuming services.

```bash
make test              # all tests (Redis on localhost:6389/15 — `make up` starts it via docker-compose;
                        # override with REDIS_TEST_DSN if pointing at a different instance)
make test-short        # unit tests only
make test-integration  # start Redis via Docker, run tests, stop Redis
make coverage          # generate coverage.html
make check-coverage    # race suite + thresholds from .testcoverage.yml (same gate as pre-push)
make lint              # golangci-lint
make fmt               # go fmt
make vet               # go vet
make vuln              # govulncheck via the shared `go-vuln` hook (manual stage); same check as the CI `vuln` job
make tidy              # go mod tidy
make up                # start Redis, RedisInsight GUI at :5540 and Jaeger UI at :16686 (docker-compose)
make down              # stop Redis
make dlq-inspect       # show DLQ stats
make dlq-replay        # replay DLQ entries (flags: see Dead-Letter Queue > Operator tooling)
make example-publisher   # run examples/publisher
make example-subscriber  # run examples/subscriber
make help              # list all targets

# Setup
make setup             # pre-commit install --install-hooks (pre-commit, commit-msg, pre-push)
```

### Local quality gate

`make setup` is not optional. Without it no git hooks are installed, so nothing lints, formats or scans for secrets until CI does.

- Install `pre-commit` first (`brew install pre-commit`); `make setup` fails without it.
- `make setup` installs all three hook types (`default_install_hook_types` in [`.pre-commit-config.yaml`](.pre-commit-config.yaml)).
- A hand-written `.git/hooks/pre-commit` is moved to `pre-commit.legacy` and keeps running. Delete it after setup.

| Stage | Checks |
|---|---|
| `pre-commit` | `no-direct-commit-to-main` (shared hook, blocks commits on `main`), `workflow-sync` (shared hook, fleet workflow drift check), golangci-lint (pinned), `golangci-lint fmt --diff`, config verify, `go mod tidy` check, gitleaks, whitespace/YAML/JSON hygiene, merge-conflict markers, large-file guard (every file, not only added ones) |
| `commit-msg` | Conventional Commits |
| `pre-push` | `make check-coverage`: full race suite, then thresholds from [`.testcoverage.yml`](.testcoverage.yml) (also read by the CI `coverage` job). Runs on every push, including pushes without `.go` files. Also `go-vuln` (shared hook) |

The Go hooks call [`scripts/golangci-lint.sh`](scripts/golangci-lint.sh) and [`scripts/go-mod-tidy.sh`](scripts/go-mod-tidy.sh), which install the version in `.golangci-version` and exec it directly — the same version [`go-lint.yml`](https://github.com/tclavelloux/promy-github-workflows) runs in CI. A locally installed `golangci-lint` is neither needed nor consulted. The Go lint and tidy hooks only report: they fail without touching your files. The `trailing-whitespace` and `end-of-file-fixer` hooks rewrite files and fail the commit; re-stage the fixed files and commit again.

### CI

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on `pull_request` to `main` (opened, synchronize, ready_for_review, reopened). Draft PRs skip every job. No `push: main` trigger.

- `lint`, `vuln`: reusable workflows from `promy-github-workflows` (`go-lint/v1`, `go-vuln/v1`). `lint` runs with `workflow-sync: true` (fails when `.github/workflows/` drifts from the fleet copies) and `zizmor: true` (audits workflows; config in [`.github/zizmor.yml`](.github/zizmor.yml)).
- `test`: reusable `go-test/v1` with `redis: true`: `go test -race` against a Redis container (`REDIS_TEST_DSN=redis://localhost:6379/15`); uploads the coverage profile.
- `coverage`: reusable `go-coverage/v2`; needs `test`; thresholds from [`.testcoverage.yml`](.testcoverage.yml).
- `gitleaks`: reusable `gitleaks/v1`; scans the PR commit range. No `docker` job: this is a library.
- `automerge`: runs only for PRs from `dependabot[bot]` or `promy-fleet-bot[bot]`; needs every other job green.
- [`registry.yaml`](.github/workflows/registry.yaml): on every PR; runs `scripts/validate-registry.sh` (see the workflow for the change detection).
- [`release-please.yml`](.github/workflows/release-please.yml): reusable release-please workflow on push to `main`.
- [`vuln-fix.yml`](.github/workflows/vuln-fix.yml): weekly and on `workflow_dispatch`; opens a fix PR for failing `govulncheck`.
- [`dependabot.yml`](.github/dependabot.yml): weekly gomod and github-actions updates; minor and patch grouped, majors stay individual PRs.
- [`pr-title.yml`](.github/workflows/pr-title.yml) is a separate workflow.
- Squash-merge only: the PR title becomes the commit on `main`. It must be a Conventional Commits string; release-please parses it.

---

## Reference: Naming Conventions

### Package layout

```
internal/
+-- events/                    # Producer only: event structs + type constants
|   +-- types.go
|   +-- user_registered.go
|   +-- ...
+-- dto/                       # Consumer only: deserialization structs
|   +-- user_registered_dto.go
|   +-- ...
+-- infra/
|   +-- eventbus/
|   |   +-- publisher.go       # NewEventPublisher + PublishEvent helper
|   |   +-- subscriber.go      # NewEventSubscriber
|   +-- register.go
+-- worker/
    +-- subscriber/
    |   +-- users_worker.go
    |   +-- promotions_worker.go
    |   +-- ...
    +-- register.go
```

### Naming rules

| Entity | Convention | Example |
|---|---|---|
| Event type constant | `"<domain>.<verb>"` in past tense | `"user.registered"` |
| Stream constant (in promy-event-bus) | `Stream<Domain>` | `StreamUsers` |
| Stream value | `"events:<domain>"` | `"events:users"` |
| Consumer group | `<service-name>-consumers` | `crm-service-consumers` |
| Consumer ID | `${RAILWAY_REPLICA_ID:-${HOSTNAME:-<svc>-worker-1}}` | `crm-abc123` |
| Worker struct | `<StreamDomain>Worker` | `UsersWorker` |
| Worker constructor | `New<StreamDomain>Worker` | `NewUsersWorker` |
| Worker file | `<stream_domain>_worker.go` | `users_worker.go` |
| Worker `Name()` | `"<stream-domain>-subscriber"` | `"users-subscriber"` |
| Producer event package | `internal/events/` | n/a |
| Consumer DTO package | `internal/dto/` | n/a |

---

## Reference: Config Keys

| YAML Path | Go accessor | Type |
|---|---|---|
| `modules.event_bus.redis.dsn` | `cfg.GetString(...)` | string |
| `modules.event_bus.redis.pool_size` | `cfg.GetInt(...)` | int |
| `modules.event_bus.redis.max_retries` | `cfg.GetInt(...)` | int |
| `modules.event_bus.redis.min_retry_backoff` | `cfg.GetDuration(...)` | duration |
| `modules.event_bus.redis.max_retry_backoff` | `cfg.GetDuration(...)` | duration |
| `modules.event_bus.redis.dial_timeout` | `cfg.GetDuration(...)` | duration |
| `modules.event_bus.redis.read_timeout` | `cfg.GetDuration(...)` | duration |
| `modules.event_bus.redis.write_timeout` | `cfg.GetDuration(...)` | duration |
| `modules.event_bus.consumer.group` | `cfg.GetString(...)` | string |
| `modules.event_bus.consumer.consumer_id` | `cfg.GetString(...)` | string |
| `modules.event_bus.consumer.defaults.batch_size` | `cfg.GetInt(...)` | int |
| `modules.event_bus.consumer.defaults.block_duration` | `cfg.GetDuration(...)` | duration |
| `modules.event_bus.consumer.defaults.max_concurrency` | `cfg.GetInt(...)` | int |
| `modules.event_bus.consumer.streams.<name>.max_concurrency` | `cfg.GetInt(...)` | int |
| `modules.event_bus.consumer.streams.<name>.batch_size` | `cfg.GetInt(...)` | int |

---

## FAQ

### Q: Can I use `PublishEvent()` for a `subscription.started` event?

**No.** `subscription.started` is Tier 1. Use synchronous `publisher.Publish()` and
return the error to the caller if it fails. The user's HTTP request should return 500
rather than silently losing a business-critical event.

### Q: Where do event type string constants live now?

In the **producing service**, under `internal/events/types.go`. They are not in
`promy-event-bus`. If you are a consumer, hardcode the string in your switch statement
(e.g., `case "user.registered":`) or define your own local constants - do not
import from the producing service.

### Q: Are events delivered in order?

Within a single consumer with `max_concurrency: 1`, yes. With higher concurrency,
messages in the same batch may complete out of order. Use `max_concurrency: 1`
for streams where event ordering matters (see `events:users`).

### Q: What happens if my handler returns an error?

The subscriber retries up to 3 attempts with exponential backoff, then ACKs the message.
- `DLQPublisher` set: the subscriber first publishes a `DLQEntry` to `events:dlq`.
- `DLQPublisher` nil: the subscriber drops the event.

Return the error from the handler. Do not publish to `events:dlq` yourself and do not return `nil` to swallow the failure: `nil` ACKs the message with no retry and no DLQ entry.
See [Dead-Letter Queue](#dead-letter-queue-dlq).

Design your handlers to be **idempotent** - they may be called more than once
for the same event (Redis delivers at-least-once).

### Q: How do I make my handler idempotent?

Use `event.EventID()` as a deduplication key stored in your DB with a unique constraint.
Check before processing; skip (return nil) if already seen.

### Q: How do I add a new event type?

1. Open a PR on `promy-event-bus` adding `registry/streams/<domain>/events/<event-name>.yaml` (contract; validated by CI). See README > Event Schema Registry.
2. Add the event struct to `internal/events/` in the **producing service**
3. Add the type constant to `internal/events/types.go` in the producing service
4. Publish using the new struct
5. Notify consuming teams of the new event type and its payload schema
6. Consuming services add a new `case` in their worker's `handleEvent` switch
   (and add a DTO if they need the payload)

### Q: How do I add a new stream?

1. Add a row to the Stream Ownership Map
2. Open a PR on `promy-event-bus` adding the constant in `streams/streams.go` and `registry/streams/<domain>/stream.yaml` (`stream`, `owner`, `description`).
3. Implement producer and/or subscriber as described in this guide

### Q: Can two services share a stream (multiple producers)?

**No.** One stream, one owner. If `promy-product` and a hypothetical second service both need
to publish product-related events, they each own their own stream:

```
events:products   -> owned by promy-product        (product.created, product.identified)
events:<domain>   -> owned by the second service   (hypothetical)
```

Consumers subscribe to whichever streams they need independently.
Mixing two producers on one stream breaks ownership accountability:
there is no single team responsible for the stream's contract, schema evolution,
or incident response.

### Q: How do I know if Tier 1 events are being lost in production?

Monitor the `events:dlq` stream length (`XLEN events:dlq`) and alert when it grows.
Also monitor error logs for `"failed to publish event"` (Tier 1 synchronous path
returns 500, which is already surfaced in HTTP metrics).
Set `OnError` on the subscription: stage `dlq_publish` or `retry_requeue` means an
event was lost (see [Observing swallowed errors](#observing-swallowed-errors)).
