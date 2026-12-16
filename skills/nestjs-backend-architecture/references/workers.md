# Workers: Crons, Queue Consumers and Outbox Handlers

Contents: [Workers are input adapters](#workers-are-input-adapters) · [Placement and naming](#placement-and-naming) · [Cron worker](#cron-worker) · [Batch use-case](#batch-use-case) · [Queue consumer](#queue-consumer) · [Outbox handler](#outbox-handler) · [WORKERS.md](#workersmd) · [Where Result stops](#where-result-stops) · [Rules](#rules)

## Workers are input adapters

A cron trigger, a queue consumer, an outbox handler and an HTTP controller are the same kind of thing: an **input adapter**. Each translates an external trigger — a request, a schedule tick, a queued message — into a call to a use-case with the `Input` already assembled. None of them hold business logic, and the use-case does not know or care which one called it.

If the same reconciliation later also needs a manual "reprocess now" endpoint or a queue trigger, add another thin adapter calling the same use-case. The use-case, the domain service and the repository never change.

## Placement and naming

Business workers live in `contexts/<ctx>/workers/`, one subfolder per kind of trigger, explained by a `WORKERS.md` beside them:

```
contexts/recharges/
├─ recharges.controller.ts
├─ workers/
│  ├─ WORKERS.md
│  ├─ crons/
│  │  └─ reconcile-recharges.cron.ts       ReconcileRechargesCron
│  ├─ consumers/
│  │  └─ capture-recharge.consumer.ts      CaptureRechargeConsumer
│  └─ outbox/
│     └─ notify-customer.handler.ts        NotifyCustomerHandler
├─ use-cases/
│  └─ reconcile-recharges.use-case.ts
└─ ...
```

| Folder | Woken by | Delivery | Failure and retry |
|---|---|---|---|
| `crons/` | The clock (`@Cron`) | One replica per run (lock or claim), no overlap (`waitForCompletion`) | Log and wait for the next tick; progress comes from the state in the database |
| `consumers/` | A message on an external broker (SQS) | At least once, may duplicate | Returning the message acks it. Leaving it lets visibility expire and the message come back. After `maxReceiveCount`, it goes to the broker's DLQ |
| `outbox/` | An outbox event delivered in process by the relay (`@OnOutboxMessage`) | At least once | A throw makes the relay retry with backoff. A non-retryable error goes to the outbox dead-letter, in the database |

The question is "who wakes me up?": the clock, a queue or an outbox event. `workers/` names the kind of entry point, not the process role. An outbox handler runs wherever the relay polls, often the `api` role, so say in `WORKERS.md` and in the module which role registers each file.

A handler that the outbox relay calls is an **input adapter**. It never goes in `adapters/`, which only holds implementations of the context's own outbound ports. If a file in `adapters/` implements no port, it is misplaced.

Operational jobs that are not business (outbox relay, cleanup of published outbox rows, cache warmers) live in `infrastructure/`.

## Cron worker

NestJS 12 covers scheduling with first-party decorators: `@nestjs/schedule` fires the job, `@nestjs/locks` keeps it on one replica. Don't hand-roll either: no `SchedulerRegistry` + `new CronJob()` registrar, no `setInterval`, no `RUN_JOBS=true` replica, no Redis `SET NX` at the top of the job.

### Wiring, once per app

```ts
/**
 * `SCHEDULER_ENABLED=false` agenda nada (e2e chamam o `run()` de cada job à mão).
 * Rodada perdida não é reposta: cada job processa tudo o que está vencido.
 */
@Module({
  imports: [
    ScheduleModule.forRootAsync({
      inject: [ConfigService],
      useFactory: (config: ConfigService<Environment, true>) => {
        const enabled = config.get('SCHEDULER_ENABLED', { infer: true });

        return { cronJobs: enabled, intervals: enabled, timeouts: enabled };
      },
    }),
    LocksModule.forRoot(),
  ],
  providers: [TypeOrmLockStore],
})
export class SchedulingModule {}
```

- `ScheduleModule` is registered **once** (`infrastructure/scheduling/`). Every extra import schedules every job again.
- The on/off switch comes from validated config through `forRootAsync`, not from `process.env` read in the decorator: a `@Cron(process.env.X)` is evaluated at import, before `ConfigModule` (or Secrets Manager) has loaded anything. That timing problem is the only reason to reach for `SchedulerRegistry`; `forRootAsync` removes it.
- `LocksModule` needs a shared store: a provider implementing `LockStore` on the service's own Postgres (one `locks` table + a sequence for fencing tokens; the Drizzle and TypeORM versions are in the docs, `https://docs.nestjs.com/reliability/locks.md`). Run the package's contract suite (`@nestjs/locks/testing`, `concurrent: true`) against it in CI. With `NODE_ENV=production` and no store, the app refuses to start; never set `allowInMemoryStorage` on a service with more than one replica.
- `app.enableShutdownHooks()` in `main.ts`, so a deploy hands the leases over at once instead of waiting `ttl`.

### The worker

```ts
@Injectable()
export class ReconcileRechargesCron {
  private static readonly BATCH_SIZE = 100;

  constructor(private readonly reconcileRecharges: ReconcileRechargesUseCase) {}

  @Cron(CronExpression.EVERY_MINUTE, { name: 'reconcile-recharges', timeZone: 'America/Sao_Paulo' })
  @OnOneInstance({ key: 'recharges:reconcile' })
  @WithoutOverlapping()
  async run(): Promise<void> {
    await this.reconcileRecharges.execute({ batchSize: ReconcileRechargesCron.BATCH_SIZE });
  }
}
```

- **`@OnOneInstance({ key })`** on every job: with N ECS tasks, `@Cron` fires N times. The first replica to fire takes a lease and keeps it while alive; the others skip the tick. If it dies, another takes over after `ttl` (30 s). Always set `key` explicitly: the default is `ClassName.methodName`, so a rename during a rolling deploy runs the job twice.
- **`@WithoutOverlapping()`** when a run can outlast its interval: ticks during a run are skipped on every replica. `waitForCompletion: true` on `@Cron` does the same only inside one process, so it is not enough with more than one replica.
- **`timeZone: 'America/Sao_Paulo'`** for any job tied to the business day (D+1, cut-off, end-of-day). Containers run in UTC.
- **Missed ticks are not caught up.** The use-case processes everything due (`WHERE status = 'pending' AND due_at <= now()`), never "yesterday's" rows.
- **Long runs listen to the lease.** Pass `LocksContext.signal` to outbound calls; a write that must not come from a stale holder carries `LocksContext.fencingToken` in its `WHERE` (`UPDATE ... SET ..., fencing_token = $1 WHERE id = $2 AND fencing_token < $1`).
- No `try/catch` in the worker. `@nestjs/schedule` already wraps the method and logs what it throws; infrastructure failures propagate so the run shows as failed. Correlation id per run comes from the logging context (CLS / `AsyncLocalStorage`), not from code in each worker.
- Alert on `lock-lost` (`LocksEvents.events$` or the `nestjs:locks:lock-lost` diagnostics channel): renewals failed for longer than `ttl` and another replica may be running the same job.

### Items inside the batch

`@OnOneInstance` decides **which replica** runs the job. Claiming the **items** is still the use-case's job, because a manual trigger (an admin endpoint calling the same use-case) or a consumer can touch the same rows: the repository's `claimPending` takes a lease atomically — `UPDATE recharges SET lease_until = now() + interval '2 minutes' WHERE id IN (SELECT id ... WHERE lease_until < now() FOR UPDATE SKIP LOCKED LIMIT $1) RETURNING *` — and each item is guarded by a conditional transition. An admin endpoint that runs a job by hand uses `Locks.withLock('<key>', fn)` with the job's key, so it never runs beside the scheduled tick.

A schedule that must survive a missing app (nightly batch while the service is scaled to zero) runs outside the process instead: EventBridge Scheduler → ECS task or Lambda.

## Batch use-case

A scheduled use-case legitimately processes a batch inside one `execute()`. It is still one use-case per action — the action is "reconcile the pending batch", not "reconcile one row". Do not split it into one use-case per item.

```ts
@Injectable()
export class ReconcileRechargesUseCase {
  constructor(
    private readonly repository: RechargeRepository,
    private readonly provider: TopupGateway,
    private readonly retryPolicy: RechargeRetryPolicy,
    private readonly logger: AppLogger,
  ) {
    this.logger = logger.forContext(ReconcileRechargesUseCase.name);
  }

  async execute(input: ReconcileRechargesInput): Promise<Result<void, BusinessError>> {
    const pending = await this.repository.claimPending(input.batchSize);

    this.logger.log({ message: 'reconcile-recharges.started', count: pending.length });

    for (const recharge of pending) {
      await this.reconcileOne(recharge);
    }

    this.logger.log({ message: 'reconcile-recharges.finished', count: pending.length });

    return Result.Ok();
  }

  private async reconcileOne(recharge: Recharge): Promise<void> {
    const status = await this.provider.consultStatus(recharge.externalId);

    if (status.isErr) {
      const decision = this.retryPolicy.decide(recharge);
      recharge.registerFailedAttempt(decision);
      this.logger.log({ message: 'reconcile-recharges.attempt-failed', rechargeId: recharge.id, reason: status.error.type, decision });
      await this.repository.save(recharge);
      return;
    }

    const applied = recharge.applyProviderStatus(status.value);

    if (applied.isErr) {
      this.logger.log({ message: 'reconcile-recharges.status-rejected', rechargeId: recharge.id, reason: applied.error.type });
      return;
    }

    await this.repository.save(recharge);
  }
}

export type ReconcileRechargesInput = {
  batchSize: number;
};
```

- The loop body is a private method so `execute` stays at one indentation level.
- One item's business failure is logged and skipped; it never aborts the batch.
- The retry-count threshold decision (`RechargeRetryPolicy`) is a domain service — the use-case orchestrates, the domain decides.
- An infrastructure exception on one item propagates and fails the run; the scheduler logs it once, and the next tick picks the remaining items up. If one bad item must not block the others, catch per item in the loop, log at `error` with the item id (this *is* the edge for that item), and continue — but never convert the exception into a business outcome.

## Queue consumer

Same shape: parse the envelope, dedupe, map to `Input`, delegate. Details on topology, routing by event type, DLQ and idempotency are in `messaging-pubsub.md` and `idempotency.md`.

## Outbox handler

The relay reads each committed outbox row and routes it by topic. A topic routed to a **transport** (SQS) reaches a consumer in `consumers/`. A topic routed **local** is delivered in the same process to a method decorated with `@OnOutboxMessage`, which lives in `outbox/`:

```
use-case → aggregate records the event → repository writes state + event in one transaction
                                                      │
                                            outbox relay (polls)
                                                      │
                                         route(message)
                                          ├─ 'sqs'   recharge.reserved ───► queue ─► consumers/capture-recharge.consumer
                                          └─ 'local' recharge.completed ──────────► outbox/notify-customer.handler
```

Route to a queue when the work moves money or is slow: it needs its own role, visibility timeout and DLQ. Route local for a light side effect, such as a customer notice, that can run where the relay runs.

```ts
/** Avisa o cliente do desfecho. Recusa do serviço (4xx) não melhora com retry: vai para a dead-letter. */
@Injectable()
export class NotifyCustomerHandler {
  constructor(
    private readonly recharges: RechargeRepository,
    private readonly notification: NotificationClient,
    private readonly logger: AppLogger,
  ) {
    this.logger = logger.forContext(NotifyCustomerHandler.name);
  }

  @OnOutboxMessage('recharge.completed', { consumer: 'notify-customer-completed' })
  async completed(payload: { rechargeId: string }): Promise<void> {
    const recharge = await this.recharges.findById(payload.rechargeId);

    if (!recharge) {
      throw new NonRetryableMessageError(`recharge ${payload.rechargeId} not found`);
    }

    await this.notification.send(NotifyCustomerHandler.noticeOf(recharge));
    this.logger.log({ message: 'notify-customer.sent', rechargeId: recharge.id });
  }
}
```

- Same rules as a consumer: idempotent, thin, no transaction held across the external call.
- A failure that retrying cannot fix throws `NonRetryableMessageError`. Anything else throws plainly and the relay retries.

## WORKERS.md

Every context with workers keeps a short `workers/WORKERS.md`. It has:
- the table above, filled with the context's real triggers, roles and retry behaviour;
- the routing diagram, if the context uses the outbox;
- one line per file, giving its kind, schedule or topic, and what it does;
- a short checklist for adding a new entry point: pick the folder, use the suffix, register it in the right role and decide the route.

It is the page a reader opens to answer "what runs here without a request?"

## Where Result stops

At an HTTP edge, `Result` maps to a status code. At a worker edge nobody is waiting for a response:

- The **use-case** logs the outcome — start, each business branch, end — so the worker does not inspect the `Result` beyond what it needs.
- A consumer that receives `Err` treats it as a final answer: log, mark processed, acknowledge.
- A thrown infrastructure error propagates out of the worker uncaught: the scheduler marks the run failed; SQS redelivers the message.

## Rules

- Workers are thin: schedule or message in, `Input` out, call the use-case.
- Business workers in `contexts/<ctx>/workers/{crons,consumers,outbox}/`, documented in `workers/WORKERS.md`; operational jobs in `infrastructure/`.
- `<action>.cron.ts` / `<event>.consumer.ts` / `<action>.handler.ts`.
- Outbox handlers are input adapters in `workers/outbox/`, never in `adapters/`.
- Every cron: `@Cron({ name, timeZone })` + `@OnOneInstance({ key })`, plus `@WithoutOverlapping()` when a run can outlast its interval. One `ScheduleModule.forRootAsync` + `LocksModule` with a Postgres store per app.
- Items still claimed with `SKIP LOCKED` or conditional transitions.
- Batch loops delegate the body to a private method; per-item business failures never abort the batch.
