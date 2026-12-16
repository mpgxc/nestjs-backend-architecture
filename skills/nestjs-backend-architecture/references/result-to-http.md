# Result to HTTP: the Whole Chain

Contents: [The pipeline](#the-pipeline) · [Where the files live](#where-the-files-live) · [Result and BusinessError](#result-and-businesserror) · [The status map](#the-status-map) · [ResultInterceptor](#resultinterceptor) · [BusinessErrorFilter](#businesserrorfilter) · [ProviderUnavailableError](#providerunavailableerror) · [UnhandledExceptionFilter](#unhandledexceptionfilter) · [problem+json writer](#problemjson-writer) · [RequestValidationPipe](#requestvalidationpipe) · [Header validation](#header-validation) · [Correlation id](#correlation-id) · [HttpCommonsModule: registration order](#httpcommonsmodule-registration-order) · [Adapters translate vendor errors](#adapters-translate-vendor-errors) · [Where each failure ends up](#where-each-failure-ends-up) · [Adding a business error](#adding-a-business-error) · [Testing the chain](#testing-the-chain) · [Pitfalls](#pitfalls) · [Rules](#rules)

The Result pattern only works end to end when every piece below exists. This file is the canonical source for all of them; `controllers.md`, `bootstrap.md` and `result-pattern.md` point here. Build it once in `commons/http/`.

## The pipeline

```
request
  │  ClsMiddleware ............ opens the CLS context, sets the correlation id (x-correlation-id)
  │  Guard .................... auth → throws 401/403 (HttpException)
  │  RequestValidationPipe .... Zod on @Body/@Query/@Param → throws 400 VALIDATION_FAILED
  ▼
controller ................... maps DTO → Input, returns the call. Never references Result
  ▼
use-case / query ............. Result.Ok(view) | Result.Err(<Ctx>Error.<refusal>())
  ▼
domain ....................... Result; invariant broken → throw Error
adapters ..................... vendor refusal → Result.Err; vendor down → throw ProviderUnavailableError
  │
  ▲  returned value
ResultInterceptor ............ Ok → body · Err → throw BusinessErrorException · not a Result → untouched
  │
  ├─ BusinessErrorException ─▶ BusinessErrorFilter ........ status from BusinessErrorStatus (4xx)
  └─ anything else thrown ───▶ UnhandledExceptionFilter ... 400 · 401/403 · 503 · 500 (catch-all)
                                    both write application/problem+json (RFC 9457)
```

Two channels, never mixed: **business refusals are returned values**, everything else is a **thrown exception**. Only the interceptor converts one into the other.

## Where the files live

```
commons/
├─ result.ts                       Result, Result.Ok / Result.Err, isResult
├─ business-error.ts               BusinessErrorType (const + type) + BusinessError base class
├─ provider-unavailable.error.ts   ProviderUnavailableError (infrastructure)
└─ http/
   ├─ http-commons.module.ts       CLS, pipe, interceptor, filters — in order
   ├─ correlation-id.ts            CorrelationId: correlation id from the request headers
   ├─ request-validation.pipe.ts   Zod → 400 VALIDATION_FAILED
   ├─ idempotency-key.decorator.ts header validation (pipes don't reach headers)
   ├─ result.interceptor.ts        ResultInterceptor + BusinessErrorException
   ├─ business-error-status.ts     BusinessErrorStatus: the status map
   ├─ business-error.filter.ts     BusinessErrorException → problem+json
   ├─ unhandled-exception.filter.ts catch-all → problem+json
   └─ problem.ts                   Problem.write + Problem.SCHEMA (OpenAPI) + ProblemCode
contexts/<ctx>/domain/<ctx>.error.ts   <Ctx>Error extends BusinessError, one static factory per refusal
```

`BusinessErrorException` is exported from `result.interceptor.ts` on purpose: it is created there and caught by its filter, nowhere else.

## Result and BusinessError

`Result` and `BusinessError` are in `result-pattern.md`. What matters at the HTTP edge:

- `isResult` tells a `Result` apart from a plain DTO by its `kind` (`ResultKind.OK` / `ResultKind.ERR`). Only `ResultInterceptor` uses it.
- `BusinessError` is a value (never extends `Error`) with `type` and `message`. Each context builds it through its one error class (`PaymentError.notFound()`), never an object literal at the return site.
- The chain reads only `type` and `message`, never `instanceof <Ctx>Error`: a `Result` replayed from the idempotency store comes back as plain JSON.
- `message` goes to the client as the problem `title`, so write it for a human, in the API's language, with no internal detail.

## The status map

```ts
/** Single source of the HTTP status of each business refusal. */
export class BusinessErrorStatus {
  private static readonly STATUS: Record<BusinessErrorType, HttpStatus> = {
    [BusinessErrorType.INVALID_TAX_ID]: HttpStatus.UNPROCESSABLE_ENTITY,
    [BusinessErrorType.PAYMENT_NOT_FOUND]: HttpStatus.NOT_FOUND,
    [BusinessErrorType.INVALID_TRANSITION]: HttpStatus.CONFLICT,
    [BusinessErrorType.LIMIT_EXCEEDED]: HttpStatus.UNPROCESSABLE_ENTITY,
  };

  static of(type: BusinessErrorType): HttpStatus {
    return BusinessErrorStatus.STATUS[type];
  }
}
```

`Record<BusinessErrorType, …>` makes the map exhaustive: a new error type without a status is a compile error. Keys use the const (`BusinessErrorType.X`), never a loose string. Status choice rules are in `controllers.md`.

## ResultInterceptor

```ts
/**
 * Carries the `Err` returned by the controller to `BusinessErrorFilter`; never thrown anywhere else.
 * It is an `HttpException` with the mapped status so whatever wraps the route (the idempotency
 * interceptor, a cache) sees the refusal as 4xx.
 */
export class BusinessErrorException extends HttpException {
  constructor(readonly error: BusinessError) {
    super({ code: error.type, title: error.message }, BusinessErrorStatus.of(error.type));
    this.name = BusinessErrorException.name;
  }
}

/** `Ok` becomes the response body; `Err` becomes `BusinessErrorException`. Anything that is not a `Result` passes untouched. */
@Injectable()
export class ResultInterceptor implements NestInterceptor {
  intercept(_context: ExecutionContext, next: CallHandler): Observable<unknown> {
    return next.handle().pipe(map((data: unknown) => this.unwrap(data)));
  }

  private unwrap(data: unknown): unknown {
    if (!isResult(data)) {
      return data;
    }

    if (data.isErr) {
      throw new BusinessErrorException(data.error as BusinessError);
    }

    return data.value;
  }
}
```

- It decides at **runtime** with `isResult`. The controller's declared type plays no part, which is why controllers carry no `Result` annotation and never import `Result` or `BusinessError`.
- A plain DTO (a list from a query service), an SSE `Observable` of events, or `void` pass through.
- A `Result<void, …>` `Ok` gives an empty body; pair it with `@HttpCode(HttpStatus.NO_CONTENT)`.
- Registered before the idempotency interceptor, so that one runs inside: it stores the `Result` the route returned, `Err` included, and replays it; this interceptor still does the throwing.

## BusinessErrorFilter

```ts
/** Business refusal → problem+json with its mapped status. An expected answer: logged at `debug` only, without the message. */
@Catch(BusinessErrorException)
export class BusinessErrorFilter implements ExceptionFilter {
  constructor(private readonly logger: AppLogger) {
    this.logger = logger.forContext(BusinessErrorFilter.name);
  }

  catch(exception: BusinessErrorException, host: ArgumentsHost): void {
    const status = BusinessErrorStatus.of(exception.error.type);

    this.logger.debug({ message: 'http.business-error', code: exception.error.type, status });

    Problem.write(host, status, { code: exception.error.type, title: exception.error.message });
  }
}
```

A business refusal is not an error of the service: never log it at `warn`/`error` here. The use-case already logged the outcome it cares about (`logging.md`).

## ProviderUnavailableError

```ts
/** The vendors this service talks to. */
export const Provider = { ACME: 'acme', CORE_BANKING: 'core-banking' } as const;

export type Provider = (typeof Provider)[keyof typeof Provider];

/**
 * A vendor did not answer: timeout, network or 5xx after the retries. Infrastructure failure, not
 * business: the adapter throws, nobody catches, and `UnhandledExceptionFilter` answers 503.
 */
export class ProviderUnavailableError extends Error {
  constructor(
    readonly provider: Provider,
    readonly operation: string,
    options?: ErrorOptions,
  ) {
    super(`${provider} unavailable on ${operation}`, options);
    this.name = ProviderUnavailableError.name;
  }
}
```

Always pass `{ cause }` with the original error, so the stack keeps the vendor detail for the log without reaching the client.

## UnhandledExceptionFilter

The catch-all: `@Catch()` with no argument. Everything that is not a `BusinessErrorException` ends here, and it is the single place where unexpected failures are logged at `error`.

```ts
type HttpExceptionBody = {
  code?: string;
  title?: string;
  message?: string | string[];
  error?: string;
  errors?: ProblemBody['errors'];
};

/** Everything that is not a business refusal becomes problem+json. 5xx is logged at `error` (stack on 500) and never exposes an internal message. */
@Catch()
export class UnhandledExceptionFilter implements ExceptionFilter {
  private static readonly UNAVAILABLE_STATUSES = new Set<number>([HttpStatus.SERVICE_UNAVAILABLE, HttpStatus.GATEWAY_TIMEOUT]);
  private static readonly RETRY_AFTER_SECONDS = 30;
  private static readonly UNAVAILABLE_TITLE = 'Serviço temporariamente indisponível';
  private static readonly INTERNAL_TITLE = 'Erro interno';

  constructor(private readonly logger: AppLogger) {
    this.logger = logger.forContext(UnhandledExceptionFilter.name);
  }

  catch(exception: unknown, host: ArgumentsHost): void {
    const [status, body] = this.toProblem(exception);

    if (status >= HttpStatus.INTERNAL_SERVER_ERROR) {
      this.logFailure(exception, status, host);
    }

    if (status === HttpStatus.SERVICE_UNAVAILABLE) {
      host.switchToHttp().getResponse<Response>().setHeader('Retry-After', String(UnhandledExceptionFilter.RETRY_AFTER_SECONDS));
    }

    Problem.write(host, status, body);
  }

  private logFailure(exception: unknown, status: number, host: ArgumentsHost): void {
    const request = host.switchToHttp().getRequest<Request>();

    this.logger.error({
      message: 'http.unhandled-exception',
      method: request.method,
      route: (request.route as { path?: string } | undefined)?.path,
      status,
      error: exception instanceof Error ? exception.name : typeof exception,
      ...(exception instanceof ProviderUnavailableError && {
        provider: exception.provider,
        operation: exception.operation,
      }),
      trace: status === HttpStatus.INTERNAL_SERVER_ERROR && exception instanceof Error ? exception.stack : undefined,
    });
  }

  private toProblem(exception: unknown): [number, ProblemBody] {
    if (exception instanceof ProviderUnavailableError) {
      return [HttpStatus.SERVICE_UNAVAILABLE, { code: ProblemCode.PROVIDER_UNAVAILABLE, title: UnhandledExceptionFilter.UNAVAILABLE_TITLE }];
    }

    if (!(exception instanceof HttpException)) {
      return [HttpStatus.INTERNAL_SERVER_ERROR, { code: ProblemCode.INTERNAL_ERROR, title: UnhandledExceptionFilter.INTERNAL_TITLE }];
    }

    return [exception.getStatus(), this.fromHttpException(exception)];
  }

  private fromHttpException(exception: HttpException): ProblemBody {
    const response = exception.getResponse();
    const body: HttpExceptionBody = typeof response === 'object' ? response : { message: response };
    const code = body.code ?? HttpStatus[exception.getStatus()] ?? ProblemCode.HTTP_ERROR;

    if (UnhandledExceptionFilter.UNAVAILABLE_STATUSES.has(exception.getStatus())) {
      return { code, title: UnhandledExceptionFilter.UNAVAILABLE_TITLE };
    }

    if (exception.getStatus() >= HttpStatus.INTERNAL_SERVER_ERROR) {
      return { code, title: UnhandledExceptionFilter.INTERNAL_TITLE };
    }

    return {
      code,
      title: body.title ?? (typeof body.message === 'string' ? body.message : undefined) ?? body.error ?? exception.message,
      errors: body.errors,
    };
  }
}
```

- `HttpException` from Nest (unknown route 404, guard 401/403, validation 400) keeps its status; a `code` in its body becomes the problem `code`. A replayed `BusinessErrorException` that reaches here (idempotency replay) keeps its status and `code` the same way.
- `4xx` is the client's mistake: formatted, not logged as error.
- `5xx` never exposes the exception message or stack in the body. `503` carries `Retry-After` (`rest-api.md`).

## problem+json writer

Both filters write through one class, so the body never drifts between them.

```ts
/** Edge codes that are not business refusals. */
export const ProblemCode = {
  VALIDATION_FAILED: 'VALIDATION_FAILED',
  PROVIDER_UNAVAILABLE: 'PROVIDER_UNAVAILABLE',
  INTERNAL_ERROR: 'INTERNAL_ERROR',
  HTTP_ERROR: 'HTTP_ERROR',
} as const;

export type ProblemBody = {
  code: string;
  title: string;
  errors?: { field: string; message: string }[];
};

/** RFC 9457 error response (`application/problem+json`). */
export class Problem {
  /** Error body, to document error responses in OpenAPI. */
  static readonly SCHEMA = z
    .object({
      type: z.string(),
      title: z.string(),
      status: z.number().int(),
      code: z.string().meta({ description: 'Stable contract for the client to decide on.' }),
      errors: z.array(z.object({ field: z.string(), message: z.string() })).optional(),
      correlationId: z.string(),
      timestamp: z.iso.datetime(),
    })
    .meta({ id: 'Problem' });

  /** `correlationId` is the request's (same as `x-correlation-id` and the log `traceId`), for the client to quote. */
  static write(host: ArgumentsHost, status: number, body: ProblemBody): void {
    const response = host.switchToHttp().getResponse<Response>();

    response
      .status(status)
      .type('application/problem+json')
      .json({
        type: `https://api.example.com/errors/${body.code.toLowerCase().replaceAll('_', '-')}`,
        ...body,
        status,
        correlationId: String(response.getHeader(CorrelationId.HEADER) ?? randomUUID()),
        timestamp: new Date().toISOString(),
      });
  }
}
```

Document every error response on the route with the same schema: `@ApiNotFoundResponse({ description: '`PAYMENT_NOT_FOUND`', standardSchema: Problem.SCHEMA })`.

## RequestValidationPipe

Zod schemas declared on the parameter (`@Body({ schema })`, `@Query({ schema })`, `@Param('id', { schema })`) are validated by one global pipe that answers in the same problem+json shape:

```ts
/** Validates `@Body`/`@Query`/`@Param` declared with `{ schema }` and answers in problem+json with `errors[]` per field. Zod objects drop unknown fields (tolerant reader). */
@Injectable()
export class RequestValidationPipe extends StandardSchemaValidationPipe {
  constructor() {
    super({
      exceptionFactory: (issues) =>
        new BadRequestException({
          code: ProblemCode.VALIDATION_FAILED,
          title: 'Dados de entrada inválidos',
          errors: issues.map((issue) => ({
            field: (issue.path ?? []).map((segment) => (typeof segment === 'object' ? String(segment.key) : String(segment))).join('.'),
            message: issue.message,
          })),
        }),
    });
  }
}
```

The pipe checks **format** (required, type, length, UUID). Business meaning (a valid CPF, a valid Pix key) is a value object inside the use-case/query and comes back as `Result.Err(<Ctx>Error.invalidTaxId())`, not as `VALIDATION_FAILED`. With `class-validator` instead of Zod, extend `ValidationPipe` with `whitelist: true`, `transform: true` and the same `exceptionFactory` shape.

## Header validation

Pipes do not reach headers. A required header gets its own param decorator that throws the same `VALIDATION_FAILED` body. The header name and schema are static members of a class; only the decorators sit at module level, because Nest needs them there:

```ts
/** `Idempotency-Key` (UUID), required: the same key returns the same response on a resend. */
export class IdempotencyKeyHeader {
  static readonly NAME = 'Idempotency-Key';
  private static readonly SCHEMA = z.uuid();

  static parse(request: Request): string {
    const parsed = IdempotencyKeyHeader.SCHEMA.safeParse(request.header(IdempotencyKeyHeader.NAME));

    if (!parsed.success) {
      throw new BadRequestException({
        code: ProblemCode.VALIDATION_FAILED,
        title: 'Dados de entrada inválidos',
        errors: [{ field: IdempotencyKeyHeader.NAME, message: 'Obrigatório, UUID' }],
      });
    }

    return parsed.data;
  }
}

export const IdempotencyKey = createParamDecorator((_data: unknown, context: ExecutionContext): string =>
  IdempotencyKeyHeader.parse(context.switchToHttp().getRequest<Request>()),
);

/** Documents in OpenAPI the header read by `@IdempotencyKey()`; the two go together. */
export function ApiIdempotencyKey(): MethodDecorator {
  return ApiHeader({ name: IdempotencyKeyHeader.NAME, required: true, schema: { type: 'string', format: 'uuid' } });
}
```

See `idempotency.md` for what the key does.

## Correlation id

```ts
/** Correlation id of the request: the client's `x-correlation-id` when it is a UUID, else a new one. The value comes from the client, so anything else is discarded. */
export class CorrelationId {
  static readonly HEADER = 'x-correlation-id';
  private static readonly SCHEMA = z.uuid();

  static from(headers: IncomingHttpHeaders): string {
    const parsed = CorrelationId.SCHEMA.safeParse(headers[CorrelationId.HEADER]);

    return parsed.success ? parsed.data : randomUUID();
  }
}
```

`ClsModule` (nestjs-cls) opens the context with this id and echoes it in the response header; `Problem.write` reads it back, so the `correlationId` in an error body is the same `traceId` of every log line of that request (`logging.md`). If the platform already propagates a trace (X-Ray, W3C `traceparent`), `from` may fall back to it before generating a new UUID.

## HttpCommonsModule: registration order

```ts
/**
 * HTTP edge, in the order the request goes through: `ClsModule` (correlation id), then
 * `RequestValidationPipe`, `ResultInterceptor` and the error filters (problem+json).
 *
 * Nest tries global filters from the LAST registered to the first: the catch-all goes first,
 * otherwise it swallows business refusals.
 */
@Module({
  imports: [
    ClsModule.forRoot({
      global: true,
      middleware: {
        mount: true,
        generateId: true,
        idGenerator: (req: IncomingMessage) => CorrelationId.from(req.headers),
        setup: (cls, _req, res: ServerResponse) => {
          res.setHeader(CorrelationId.HEADER, cls.getId());
        },
      },
    }),
  ],
  providers: [
    { provide: APP_PIPE, useClass: RequestValidationPipe },
    { provide: APP_INTERCEPTOR, useClass: ResultInterceptor },
    { provide: APP_FILTER, useClass: UnhandledExceptionFilter },
    { provide: APP_FILTER, useClass: BusinessErrorFilter },
  ],
})
export class HttpCommonsModule {}
```

- Providers (`APP_*`) instead of `app.useGlobal*(new …)`: they get dependency injection and also apply in e2e apps built from `AppModule`.
- **Filter order is load-bearing.** If `UnhandledExceptionFilter` were registered last, it would be tried first, catch the `BusinessErrorException` and turn every refusal into a generic error. Keep an e2e that asserts a business 404 in problem+json; it breaks if someone reorders the list.
- `AppModule` imports `HttpCommonsModule` once; contexts never register their own filters.

## Adapters translate vendor errors

The adapter is where a vendor exception is split between the two channels. One `try/catch` per call; the translation is a static method of the adapter's mapper class:

```ts
private async send<T, R>(request: Promise<T>, map: (response: T) => R): Promise<Result<R, BusinessError>> {
  try {
    return Result.Ok(map(await request));
  } catch (error) {
    return Result.Err(AcmePixMapper.toBusinessError(error));
  }
}
```

```ts
/** Vendor refusal → the context's error. Unavailability becomes `ProviderUnavailableError`; anything unknown is rethrown. */
static toBusinessError(error: unknown): BusinessError {
  const rejection = AcmeRejection.from(error);

  if (rejection.isUnavailable()) {
    throw new ProviderUnavailableError(Provider.ACME, rejection.operation, { cause: rejection });
  }

  const known = AcmePixMapper.KNOWN_REJECTIONS.get(rejection.code ?? '');

  if (known) {
    return known();
  }

  throw rejection;
}

private static readonly KNOWN_REJECTIONS = new Map<string, () => PixError>([
  ['KEY_NOT_FOUND', () => PixError.keyNotFound()],
  ['KEY_BLOCKED', () => PixError.keyBlocked()],
]);
```

| Vendor answer | Channel | Ends as |
|---|---|---|
| Known business refusal (key not found, blocked) | `Result.Err(<Ctx>Error.<refusal>())` | 4xx from the status map |
| Timeout, 5xx, network, circuit open, 429 on a write | `throw ProviderUnavailableError` | 503 `PROVIDER_UNAVAILABLE` + `Retry-After` |
| 401/403/unknown code (credential or bug) | rethrow | 500 `INTERNAL_ERROR`, stack logged |

The use-case never catches vendor exceptions; see `integration.md` for the full translation and `resilience.md` for retries.

## Where each failure ends up

| Origin | Caught by | Status · `code` | Log |
|---|---|---|---|
| `Result.Ok(value)` | `ResultInterceptor` | 2xx · body = `value` | none at the edge |
| `Result.Err(<Ctx>Error.x())` | `ResultInterceptor` → `BusinessErrorFilter` | status map · the `type` | `debug`, no message |
| Zod on body/query/params, header decorator | `UnhandledExceptionFilter` | 400 · `VALIDATION_FAILED` + `errors[]` | none |
| Guard | `UnhandledExceptionFilter` | 401 · 403 | none |
| Unknown route | `UnhandledExceptionFilter` | 404 · `NOT_FOUND` | none |
| `ProviderUnavailableError` | `UnhandledExceptionFilter` | 503 · `PROVIDER_UNAVAILABLE` | `error` + provider/operation |
| Anything else (invariant, bug) | `UnhandledExceptionFilter` | 500 · `INTERNAL_ERROR` | `error` + stack |

Outside HTTP (cron, SQS consumer, outbox handler) there is no interceptor: the use-case returns `Result` there too and the worker reads `isErr` to decide the direction; thrown errors reach the worker's own handling, which logs once and moves on or lets the queue redeliver (`workers.md`).

## Adding a business error

1. Add the key to the `BusinessErrorType` const object (`commons/business-error.ts`).
2. Add its status to `BusinessErrorStatus` — the compiler forces it.
3. Add a static factory to the context's error class with the standardized message: `static limitExceeded(): PaymentError { return new PaymentError(BusinessErrorType.LIMIT_EXCEEDED, 'Limite diário excedido'); }`.
4. Return it where the rule lives: `return Result.Err(PaymentError.limitExceeded())`.
5. Document it on the route: `@ApiUnprocessableEntityResponse({ description: '`LIMIT_EXCEEDED`', standardSchema: Problem.SCHEMA })`.
6. The use-case spec asserts `result.isErr && result.error.type`; one e2e asserts status + `code` + `application/problem+json`.

Nothing else changes: no controller, no filter, no new exception class.

## Testing the chain

- **Use-case specs** assert on the `Result` (`error.type`), with fakes of the ports. They never see HTTP.
- **One e2e per contract**, on the whole `AppModule`: a business refusal (status, `code`, `content-type: application/problem+json`, `correlationId`), a validation failure (`VALIDATION_FAILED` with `errors[]`), a vendor down (503, `Retry-After`, no internal detail in the body).
- Do not unit-test the interceptor or the filters in isolation; the e2e covers them through the real registration order.

## Pitfalls

- **Filter order** (above): catch-all registered first.
- **`data.error as BusinessError`**: the interceptor trusts the error type. A use-case returning `Result<T, string>` would reach the filter with an `undefined` status. Use-case signatures always say `BusinessError`.
- **`instanceof <Ctx>Error` at the edge**: breaks on idempotency replays, which come back as plain JSON. Read `type` and `message` only.
- **Lint vs. inferred return types**: a rule demanding explicit return types conflicts with controllers that carry no annotation. Turn it off for `*.controller.ts`, keep it elsewhere.
- **Response cache interceptor**: if a cache runs outside `ResultInterceptor`, it can store a `Result` — including an `Err` — and replay it. Cache only routes that return a plain DTO, or make sure the cache runs inside (after) the unwrap.
- **Throwing `BusinessErrorException` by hand** from a controller or use-case: never. It exists only between the interceptor and its filter.
- **`HttpException` in the domain or use-case** (`throw new NotFoundException()`): never. Not found is `Result.Err(PaymentError.notFound())`.
- **Loose strings for codes**: problem codes come from `ProblemCode`, business codes from `BusinessErrorType`; `src/architecture.spec.ts` flags literals (`code-style.md`).

## Rules

- Business refusal → `Result.Err(<Ctx>Error.<refusal>())`, returned. Infrastructure failure → `throw`. Never mix.
- Controllers never reference `Result` or `BusinessError`; the interceptor unwraps at runtime.
- `BusinessErrorException` is created only in `ResultInterceptor` and caught only by `BusinessErrorFilter` (or the catch-all on a replay).
- `UnhandledExceptionFilter` is the single catch-all and the single place where unexpected failures are logged at `error`.
- One problem+json writer (`Problem.write`) for every error; `correlationId` in every body.
- `BusinessErrorStatus` is the only mapping from business error to status.
- Register pipe, interceptor and filters as `APP_*` providers in one `HttpCommonsModule`, catch-all filter first.
- Constants and helpers are static members of the file's class (`BusinessErrorStatus`, `Problem`, `CorrelationId`, `IdempotencyKeyHeader`); only what Nest needs at module level (decorators, the module) sits outside a class.
