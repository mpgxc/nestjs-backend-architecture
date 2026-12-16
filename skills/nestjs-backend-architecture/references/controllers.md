# Controllers & DTOs

Contents: [One controller per context](#one-controller-per-context) · [Result to HTTP: interceptor + filter](#result-to-http-interceptor--filter) · [The status map](#the-status-map) · [Output is the response contract](#output-is-the-response-contract) · [DTO vs Input](#dto-vs-input) · [Rules](#rules)

## One controller per context

The controller belongs to the **context**, not to a use-case. It routes writes to use-cases and reads to the query service. It lives at the context root: `contexts/payments/payments.controller.ts`.

```ts
@Controller('v1/payments')
export class PaymentsController {
  constructor(
    private readonly createPayment: CreatePaymentUseCase,
    private readonly refundPayment: RefundPaymentUseCase,
    private readonly queries: PaymentsQueryService,
  ) {}

  @Post()
  @HttpCode(HttpStatus.CREATED)
  @ApiCreatedResponse({ type: CreatePaymentResponse })
  create(@Body() body: CreatePaymentRequest) {
    return this.createPayment.execute({
      accountId: body.accountId,
      amountCents: body.amountCents,
      pixKey: body.pixKey,
    });
  }

  @Post(':id/refunds')
  @HttpCode(HttpStatus.NO_CONTENT)
  refund(@Param('id', ParseUUIDPipe) id: string) {
    return this.refundPayment.execute({ paymentId: id });
  }

  @Get()
  list(@Query() query: ListPaymentsQuery) {
    return this.queries.listByAccount(query.accountId, query.cursor, query.limit);
  }
}
```

Why not one controller per use-case: the HTTP surface of a context is one cohesive thing (`/v1/payments`, `/v1/payments/:id/refunds`). Splitting it scatters routing and hides the API shape.

The controller does two things only: map DTO → `Input` and return what the use-case returns. No `if` on the `Result`, no business decision, no repository, no `try/catch` — the global interceptor and filters handle the rest.

URI, status, header, pagination and error-body conventions are in `rest-api.md`.

## Result to HTTP: interceptor + filter

A filter alone cannot see a `Result`: filters catch thrown exceptions, and the controller *returns* a value. Two global pieces in `commons/http/` do the translation, so no controller ever knows a business status code:

1. **`ResultInterceptor`** inspects what the handler returned. `Ok` → its `value` becomes the response body. `Err` → it throws `BusinessErrorException` carrying the `BusinessError`. Anything that is not a `Result` (a query-service DTO) passes untouched.
2. **`BusinessErrorFilter`** catches `BusinessErrorException`, looks the status up in `BusinessErrorStatus` and writes an RFC 9457 `application/problem+json` body through `Problem.write`.

Everything else thrown ends in the catch-all `UnhandledExceptionFilter` (400 validation, 401/403, 503 with `Retry-After` for `ProviderUnavailableError`, 500). All of it is registered once in `HttpCommonsModule`, catch-all filter first. The canonical code of every piece, the registration order and the pitfalls are in `result-to-http.md`.

The interceptor only applies to HTTP. Workers never see it: at a worker edge the use-case `Result` is read by the worker (`workers.md`).

## The status map

One class in `commons/http/business-error-status.ts` (`BusinessErrorStatus.of(type)`) maps every business error type to a status, over a `Record<BusinessErrorType, HttpStatus>`: adding a new error type without a status is a compile error, so the mapping cannot drift (code in `result-to-http.md`).

Choosing statuses:
- Input that fails a value-object rule → `400`.
- Resource missing, **or existing but owned by someone else** → `404`. Never `403` for another customer's resource; it confirms existence.
- State conflict (invalid transition, duplicate, idempotency key reused with a different payload) → `409`.
- Valid input rejected by a business rule (limit, eligibility) → `422`.

## Output is the response contract

With the interceptor, the use-case `Output` becomes the response body as-is. Design it as the API contract:

- Minimal: only what the client needs (`{ paymentId }`), never the aggregate, never internal ids or flags.
- Named for the client: the field the client receives is the field the `Output` declares.
- A command with no `Output` returns `Result<void, BusinessError>` and pairs with `@HttpCode(HttpStatus.NO_CONTENT)`.
- `@nestjs/swagger` cannot read `Promise<Result<...>>`: declare the response type explicitly with `@ApiCreatedResponse` / `@ApiOkResponse` and a response DTO class mirroring the `Output`.

Escape hatch, the exception and not the rule: when an endpoint genuinely needs a body different from the `Output`, the controller awaits the result, throws `new BusinessErrorException(result.error)` on `isErr`, and builds the response explicitly. The same filter handles it.

## DTO vs Input

The DTO is an HTTP concern: wire shape plus `class-validator` decorators (or a Zod schema). It lives in `<ctx>.dto.ts`, beside the controller. Validation of format (required, type, max length, UUID) happens here; validation of business meaning happens in value objects.

The use-case's `Input` is a domain-facing type. The controller maps DTO → `Input` field by field — never passes the DTO itself. They often look similar, and that is fine: the DTO changes when the API contract changes; the `Input` changes when the use-case's needs change.

## Rules

- One controller per context, at the context root.
- Map DTO → `Input` explicitly; never pass the DTO to the use-case.
- Controllers return the use-case call directly and never mention `Result`: no return-type annotation (it is inferred), no `Result`/`BusinessError` import, no `isErr`. `ResultInterceptor` + `BusinessErrorFilter` are the only place `Result` is handled and becomes HTTP.
- The status map is the single source of truth for business error → status.
- The use-case `Output` is the response contract: minimal, client-named, documented with an explicit Swagger response type.
- No business logic, no repository, no `try/catch` in the controller.
