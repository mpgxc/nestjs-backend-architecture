---
name: "nestjs-backend-architecture"
description: "Pragmatic architecture and code-style conventions for TypeScript/NestJS backend services in Brazilian fintech. Picks the lightest architecture level that fits (CRUD → domain rules → integration/events → distributed) and covers contexts/ layout, use-cases, CQS with query services, Result pattern with global interceptor/filter, abstract-class ports, DDD, outbox, SQS consumers, idempotency, cron workers, vendor ACL, circuit breaker, logging, REST/RFC 9457, transactions, testing and project bootstrap, preferring NestJS 12 first-party packages (schedule+locks, outbox, idempotency, resilience, http-client, workflows, webhooks) over hand-rolled ones. Enforces braces on every block, fail-fast guard clauses, no else, no nested ifs, docstring-only comments. Trigger for any NestJS code writing, structuring, review or refactor task."
---

# NestJS Backend Architecture

Conventions for backend services in TypeScript + NestJS. The guiding principle is **pragmatism over ceremony**: start with the simplest structure that works and add abstraction only when concrete pressure justifies it.

## Architecture levels — pick the lowest that fits

Before writing code for a context or feature, decide its level and **state it in one line** ("Nível 1: há regra de transição, sem integração"). Generate only what that level needs. Promote when a new need appears, never in advance.

| Level | When | What it uses | What it does **not** use |
|-------|------|--------------|--------------------------|
| **0 — CRUD** | No invariants, no integration (preferences, catalog, configuration) | Controller, simple use-cases, plain domain `type` + repository port, TypeORM adapter, query service | Value objects, entity classes, domain services, events, outbox |
| **1 — Business rules** | Invariants, state transitions, limits | Entity with factory and transitions, value objects **only for values with rules**, domain services for cross-entity rules | Events, outbox, vendor ports |
| **2 — Integration / publishing** | Calls a vendor or another service, or other services consume its facts | Vendor port + ACL adapter, timeout/retry/circuit breaker, `AggregateRoot` + outbox, idempotent SQS consumers, workers | Sagas, replicated read models |
| **3 — Distributed flow** | A flow spans services and needs compensation, or reads must survive another service's outage | Orchestrated saga with persisted state, event-replicated read models, FIFO ordering, service auth | — |

Most contexts are level 0 or 1. Level 3 is a platform decision, usually already made; its references live in `references/platform/`.

## The defaults (every level)

Apply these unless the user says otherwise:

1. **Contexts, feature-first.** One folder per bounded context in `src/contexts/<ctx>/`. `infrastructure/` and `commons/` are global.
2. **Port only for external I/O.** Database, vendor, another service, queue → port. Internal collaborator with no I/O → plain concrete class. Never abstract for symmetry.
3. **Ports are `abstract class`, never `interface`** — the class is its own DI token. No `Symbol`, no `@Inject(...)`. Ports live flat in `domain/`.
4. **Business errors are values.** Return `Result<T, BusinessError>`, built with `Result.Ok(...)` / `Result.Ok()` / `Result.Err(<Ctx>Error.<refusal>())`, where `<Ctx>Error extends BusinessError` is the context's one standardized error class, with a static factory per refusal. Guard with `if (x.isErr) { return x; }`. Controllers return the call as-is and never declare, import or inspect `Result` (return type inferred); a global `ResultInterceptor` + `BusinessErrorFilter` turn it into HTTP. `throw` only for infrastructure failures.
5. **CQS.** Commands → one use-case per journey, with a single public `execute`, through the repository port; every use-case returns `Result`, `Result<void, BusinessError>` when there is nothing to return. A use-case never injects another use-case: a business step several journeys share (debit and complete, release and cancel, escalate) is a method of a domain service, one public method per step. Queries → one query service per context in `services/`, injecting TypeORM's `DataSource`.
6. **Code style.** Braces on every block, fail fast with guard clauses, no `else`, no nested `if`, no inline comments (docstrings only), structured logs inline for business facts, `try/catch` only to react to a failure. No loose string literals: every closed set (status, outcome, kind, reason, role, word-valued `Output`) is a `const` object + derived type, never TS `enum`, enforced by `src/architecture.spec.ts`. Nothing loose beside a class: helpers and constants are `private static` members. `execute` reads `input.x`, never destructures it. The logger is injected as a parameter property and scoped in the constructor with `forContext`. See `references/code-style.md` — every generated example must pass its checklist.
7. **Entities have one shape (level 1+).** `Entity<Props>` base with `id: string` and a `props` object; private constructor; `create(id, input)` validates and decides derived state (status never comes from the caller); `restore(id, props)` rebuilds without validating; getters only for what is read outside; transitions mutate `props` and call `touch(now)`. Data shapes are `type`; `interface` only for its own reasons (merging, augmentation). See `references/domain.md`.
8. **Correctness rules are not ceremony** and apply at any level: money in integer cents, no PII in logs, `Idempotency-Key` on money-moving endpoints, idempotent consumers, outbox for every published event.

If a request conflicts with these, follow the user's instruction — but say once, briefly, what the convention would have been and why.

## Orientation

```
src/
├─ contexts/
│  └─ payments/
│     ├─ payments.controller.ts     # ONE controller per context
│     ├─ payments.dto.ts            # HTTP DTOs — edge only
│     ├─ payments.module.ts         # composition root of the context
│     ├─ use-cases/                 # COMMANDS — flat, one file per action (+ .spec.ts)
│     ├─ domain/                    # flat: types/entities, value objects, domain services, ports
│     ├─ workers/                   # level 2+: crons/ (*.cron.ts), consumers/ (*.consumer.ts), outbox/ (*.handler.ts), WORKERS.md
│     ├─ services/                  # only if needed — the query service, domain services that inject ports
│     └─ adapters/                  # only if needed — implementations of this context's outbound ports
├─ infrastructure/                  # GLOBAL: database, http, logger, messaging, outbox, integrations/<vendor>, health
├─ commons/                         # GLOBAL: Result, BusinessError, UnitOfWork, Entity, AggregateRoot, HTTP error mapping
└─ app.module.ts
```

**Where does this file go?** Write action → `use-cases/`. Read → query service in `services/`. Business rule, value object or port → `domain/` (flat). Business step shared by several use-cases that needs ports → domain service in `services/`. Implementation of this context's outbound port → `adapters/`. Shared concrete or operational job → `infrastructure/`. Cron → `workers/crons/`; queue consumer → `workers/consumers/`; outbox handler → `workers/outbox/` (an input adapter, never `adapters/`). HTTP concern → context root, beside the controller.

## NestJS 12: first-party before hand-rolled

This skill decides **architecture** (levels, contexts, Result, ports). For **framework APIs** it defers to Nest's official skills (`nestjs`, `nestjs-feature`, `nestjs-data`, `nestjs-testing`, `nestjs-production`, `nestjs-auth`, plugin `nestjs@nestjs`): load the one for the topic, and fetch the docs chapter (`https://docs.nestjs.com/llms.txt` → `<page>.md`) when unsure. New packages are announced at `https://trilon.io/blog`; check it when this table looks stale. Since Nest 12 a first-party package exists for most of what older references here built by hand. Check the repo first (`npm ls @nestjs/core`): the packages below need Nest 11+ and Node 20.19+, ship **ESM only** (a CommonJS app loads them through `require(esm)`, so the Node floor is not optional), and target 12.

| Need | Use | Instead of | Reference |
|------|-----|-----------|-----------|
| Cron on one replica, no overlap | `@nestjs/schedule` + `@nestjs/locks` (`@OnOneInstance({ key })`, `@WithoutOverlapping()`) | `SchedulerRegistry` + `new CronJob()`, `RUN_JOBS` flag, Redis `SET NX` | `workers.md` |
| Lock around a critical section, leader election | `@nestjs/locks` (`withLock(key, fn, { wait })`, `@LeaderElection`, `LocksContext.fencingToken`) | advisory locks by hand | `workers.md` |
| Transactional outbox | `@nestjs/outbox` (`outbox.add(tx, msgs)` + `notify()`, own `OutboxTransport` for SNS) | own `outbox` table + relay | `outbox.md` |
| Consumer dedupe (SQS included) | `OutboxInbox.processInTransaction(tx, consumer, id, work)` | `processed_messages` + `contains`/`add` | `idempotency.md` |
| `Idempotency-Key` on routes / Nest microservice handlers | `@nestjs/idempotency` (`@Idempotent({ required })`, own `IdempotencyStore`) | hand-built key table and interceptor | `idempotency.md` |
| Vendor HTTP client | `@nestjs/http-client` (named clients, built-in retry for idempotent methods, typed errors) | `@nestjs/axios` + `firstValueFrom` | `integration.md` |
| Timeout, retry, circuit breaker, bulkhead | `@nestjs/resilience` (presets; `ResilienceService.preset()` in clients, decorators only on entrypoints) | `cockatiel` / `opossum` | `resilience.md` |
| Multi-step process with compensation, long waits, signals | `@nestjs/workflows` (`@Workflow`, `ctx.step(name, fn, { compensate })`, `ctx.waitForSignal`) | saga table + cron + state columns | `platform/saga.md` |
| Sending webhooks to partners / verifying incoming ones | `@nestjs/webhooks` (`dispatch(tx, …)` on top of the outbox, Standard Webhooks signing; `@VerifyWebhook`, needs `rawBody: true`) | HMAC check and retry loop by hand | — |
| Files (S3, local) | `@nestjs/storage` (`S3Disk`, `signedUrl`, `signedUpload`, `uploadToDisk` checks content type by bytes) | own S3 wrapper + multer config | — |
| E-mail | `@nestjs/mail` (`Mailable<T>`, `SesTransport`/`SmtpTransport`; send from an `@OnOutboxMessage` handler with `retry: false`) | own SES wrapper | — |
| End-user auth (sessions, JWT, API keys, MFA) and policies | `@nestjs/authentication` + `@nestjs/authorization` (global deny-by-default guards, `@Public()`, `@Can(Policy, 'ability')`) | Passport + hand guards | official `nestjs-auth` skill |
| Request validation | `@Body({ schema })` + `StandardSchemaValidationPipe` (Zod 4); env: `ConfigModule` `validationSchema` takes any Standard Schema | custom Zod pipe | `bootstrap.md` |
| Stable error codes in HTTP errors | `HttpException` option `errorCode` | code in the message string | `result-to-http.md` |
| JSON logs | `ConsoleLogger({ json: true })`, extended once as `AppLogger` (+ `forContext`, redaction) in `infrastructure/logger/`; extra object args become structured `params` | a logger wrapper per service | `logging.md` |

The architecture rules still hold on top of them: the use-case stays transport-agnostic, the outbox is written in the aggregate's save transaction, the vendor client is the only place resilience policies live, Result stops at the edge. Every stateful package (locks, outbox, idempotency, workflows, webhooks, auth) refuses to start in production without a shared store: register the Postgres store on the service's own database and run its migrations in the deploy step. The write pattern is always the same: pass the transaction, call `notify()` after commit. Retry at one layer only: `@nestjs/http-client`, a resilience preset and an outbox/workflow step all retry by default.

Existing services keep their working mechanism until a task touches it; don't migrate for its own sake. References still keep the hand-rolled version for Nest ≤ 10.

Project conventions for Nest 12 apps: ESM (`"type": "module"`, relative imports end in `.js`), Vitest, never `import type` a class you inject, `app.enableShutdownHooks()` (locks, outbox and workflows hand off leases on `SIGTERM`).

## Reference files

Read the file for the topic at hand — do not load them all.

**Start here for any code**
- `references/code-style.md` — braces, fail fast, no else, no nested ifs, no loose string literals (+ the `architecture.spec.ts` guard), nothing loose beside a class, `input.x` without destructuring, Object Calisthenics as review signals, comments, inline logging, try/catch only to react, checklist.
- `references/bootstrap.md` — day-1 setup of a new project: env validation, the HTTP edge (`result-to-http.md`), migrations, health, graceful shutdown, ESLint rules that enforce the style.

**Levels 0–1: structure and rules**
- `references/project-structure.md` — full tree, context folders, placement questions, dependency rule, naming.
- `references/use-cases.md` — one journey per use-case, single `execute`, `Input`/`Output` at the end of the file, use-case examples per level, logging and failure policy, batch use-cases.
- `references/controllers.md` — one controller that only forwards the use-case call (never references `Result`), how status codes are chosen, Output as response contract.
- `references/result-to-http.md` — every piece of the Result → HTTP chain with canonical code: `ResultInterceptor`, `BusinessErrorException`, `BusinessErrorFilter`, `BusinessErrorStatus`, catch-all `UnhandledExceptionFilter`, `ProviderUnavailableError`, `Problem` (problem+json), `RequestValidationPipe`, header decorator, `CorrelationId`, `HttpCommonsModule` order, adapter translation, pitfalls.
- `references/cqs.md` — query service with `DataSource`, cursor pagination, why the repository is write-side only.
- `references/repositories.md` — abstract-class ports, TypeORM adapter, wiring, test fakes; outbox drain only when publishing.
- `references/result-pattern.md` — `Result` with `isOk`/`isErr`, threading, `BusinessError` and the per-context error class, where Result stops.
- `references/domain.md` — matching the model to the level, value objects with rules, the `Entity` base and entity anatomy (`create`/`restore`, immutable aggregates, `type` vs `interface`), transitions, domain services, events when publishing.
- `references/transactions.md` — when one transaction must cover several writes; the `UnitOfWork` port.
- `references/testing.md` — domain unit tests, use-case specs with fakes, integration tests on real Postgres, few e2e.
- `references/rest-api.md` — URIs, statuses, headers, payload, pagination, RFC 9457, versioning.
- `references/design-patterns.md` — SOLID, DRY/KISS/YAGNI, rule of three, the GoF patterns that actually appear, when not to.

**Level 2: integration and publishing**
- `references/integration.md` — `@nestjs/http-client` for new clients; vendor client in `infrastructure/integrations/<vendor>/` + ACL adapter in the context, error translation, wiring.
- `references/resilience.md` — `@nestjs/resilience` presets inside the client; timeout, retry, circuit breaker with `cockatiel`, what the domain sees.
- `references/outbox.md` — `@nestjs/outbox` with an SNS transport, then the hand-rolled version; dual write, drain in the repository, envelope, relay.
- `references/messaging-pubsub.md` — SNS → SQS per consumer, event design, consumers, failure kinds, DLQ.
- `references/idempotency.md` — `OutboxInbox` in consumers and `@Idempotent` on routes; two layers, the claim-before-process trap, API idempotency keys.
- `references/workers.md` — `workers/{crons,consumers,outbox}` and `WORKERS.md`, cron with `@nestjs/schedule` + `@nestjs/locks`, outbox handlers vs queue consumers, multi-replica safety, batch processing.
- `references/logging.md` — structured events, who logs what, `AppLogger` scoped with `forContext`, correlation id, PII redaction.
- `references/bounded-contexts.md` — domain vs integration events, choosing events / replicas / sync calls, ACL.
- `references/hexagonal.md` — driving vs driven, gateway vs adapter, service-to-service as the same pattern.

**Level 3: platform (decided once, not per project)**
- `references/platform/saga.md` — `@nestjs/workflows` for new sagas; orchestrated saga with persisted state, uncertain steps, reconciliation, compensation rules.
- `references/platform/read-models.md` — event-replicated shadows (ECST), guarded fallback, reference vs decision reads.
- `references/platform/service-auth.md` — Client Credentials between services, JWT guard with `aud` and scopes.

## When to escalate

Promote a context only under real pressure: an invariant appears (0 → 1); a vendor call or a consumer of your facts appears (1 → 2); a flow needs compensation across services or reads must survive another service being down (2 → 3). Extract a port when a second implementation appears, a test fake is genuinely needed, or the collaborator starts doing I/O. CQRS with separate stores almost never.

## Style

Match the existing codebase over these conventions when they conflict — consistency within a project beats global purity — except for the correctness rules in default 8, which always apply. Prefer explicit, readable code over clever code: no wrapper layers that only forward calls, no helpers that hide logs, no comments restating the code, nothing the context's level does not need.
