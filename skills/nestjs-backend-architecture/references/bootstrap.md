# Bootstrap: What Every Project Needs on Day 1

Contents: [main.ts](#maints) · [Environment validation](#environment-validation) · [HTTP edge](#http-edge-validation-errors-correlation-id) · [Migrations](#migrations) · [Health checks](#health-checks) · [Graceful shutdown](#graceful-shutdown) · [Lint enforces the style](#lint-enforces-the-style) · [Checklist](#checklist)

Build these before the first business feature. They are cheap now and painful to retrofit — and none of them is over-engineering.

## main.ts

```ts
async function bootstrap(): Promise<void> {
  const app = await NestFactory.create(AppModule, { logger: new AppLogger({ json: true }) });

  app.useGlobalPipes(app.get(RequestValidationPipe));
  app.enableShutdownHooks();

  await app.listen(app.get(ConfigService).getOrThrow<number>('PORT'));
}

void bootstrap();
```

Global interceptor and filters are registered as `APP_*` providers in `HttpCommonsModule`, imported by `AppModule` (`result-to-http.md`), so they get dependency injection.

## Environment validation

Fail at boot, not on the first request that reads a missing variable. Validate the whole environment once with a schema:

```ts
const environmentSchema = z.object({
  NODE_ENV: z.enum(['development', 'test', 'production']),
  PORT: z.coerce.number().default(3000),
  LOG_LEVEL: z.enum(['debug', 'info', 'warn', 'error']).default('info'),
  DATABASE_URL: z.string().url(),
  ACME_BASE_URL: z.string().url(),
  ACME_TIMEOUT_MS: z.coerce.number().default(8000),
});

export type Environment = z.infer<typeof environmentSchema>;

@Module({
  imports: [
    ConfigModule.forRoot({
      isGlobal: true,
      validate: (raw) => environmentSchema.parse(raw),
    }),
  ],
})
export class InfrastructureModule {}
```

Secrets come from Secrets Manager / Parameter Store injected as environment variables by ECS or Lambda, never from committed `.env` files.

## HTTP edge: validation, errors, correlation id

Build `commons/http/` on day 1, as described in `result-to-http.md`: `RequestValidationPipe` (validation failures in the same problem+json as every other error), `ResultInterceptor` + `BusinessErrorFilter`, the catch-all `UnhandledExceptionFilter` (the single place where unexpected failures are logged at `error`; `5xx` never leaks a message or stack), `Problem.write`, `CorrelationId`, all registered in `HttpCommonsModule` with the catch-all filter first. `AppModule` imports it once.

## Migrations

- TypeORM migrations in `infrastructure/database/migrations/`, generated from the models and **reviewed by a human** before commit.
- `synchronize: false` in every environment except throwaway local databases.
- Run as a separate deploy step (one-off ECS task or pipeline stage) before the new version takes traffic — never on application boot with several replicas racing.
- Backward compatible by default (expand → migrate → contract): add the column, deploy code that writes both, backfill, then drop the old column in a later release. A rollback must not need a reverse migration.

## Health checks

With `@nestjs/terminus`, in `infrastructure/health/`:

- `GET /health/live` — the process is up. No dependencies. This is what the ECS/ALB health check calls; failing it restarts the task.
- `GET /health/ready` — can serve traffic: database reachable. Do **not** check vendors here — a Acme outage must not take every task out of the load balancer.

Exclude health routes from access logs and from authentication.

## Graceful shutdown

ECS sends `SIGTERM` and waits `stopTimeout` (default 30 s) before `SIGKILL`.

- `app.enableShutdownHooks()` so `onModuleDestroy` / `beforeApplicationShutdown` run.
- Stop SQS consumers first (stop polling), let in-flight messages finish, then close the `DataSource`.
- Keep `stopTimeout` longer than the slowest in-flight request or message.
- Anything interrupted anyway is redelivered (SQS) or retried (client with `Idempotency-Key`) — which is why idempotency matters here too.

## Lint enforces the style

Make the house style a build failure instead of a review comment:

```js
rules: {
  curly: ['error', 'all'],
  'no-else-return': ['error', { allowElseIf: false }],
  'no-lonely-if': 'error',
  'no-nested-ternary': 'error',
  'max-depth': ['error', 2],
  'no-console': 'error',
  'max-params': ['error', 5],
  '@typescript-eslint/no-floating-promises': 'error',
  '@typescript-eslint/explicit-function-return-type': 'error',
}
```

`max-depth: 2` allows an `if` inside a loop body; deeper nesting has to be extracted (`code-style.md`). Use TypeScript `strict: true`. Turn `explicit-function-return-type` off for `*.controller.ts` (override by file pattern): controllers return the use-case call with an inferred type and never name `Result`.

## Checklist

- [ ] Environment validated at boot with a schema.
- [ ] `AppLogger` (JSON `ConsoleLogger` + `forContext`) with redaction, correlation id via CLS, request-logging middleware for the access log.
- [ ] `HttpCommonsModule` with `RequestValidationPipe`, `ResultInterceptor`, `UnhandledExceptionFilter` then `BusinessErrorFilter` (`result-to-http.md`), and an e2e asserting a business refusal in problem+json.
- [ ] Migrations reviewed, `synchronize: false`, run as a deploy step.
- [ ] `/health/live` and `/health/ready`.
- [ ] Shutdown hooks enabled; consumers stop before the database closes.
- [ ] ESLint rules above and `strict: true`.
- [ ] One integration test running against a real Postgres (`testing.md`).
- [ ] `src/architecture.spec.ts` guarding against loose string literals, run by `pnpm test` (`code-style.md`).
- [ ] Each context with workers has `workers/{crons,consumers,outbox}/` as needed and a `workers/WORKERS.md`.
