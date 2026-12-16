# Code Style

Contents: [Non-negotiables](#non-negotiables) · [Braces on every block](#braces-on-every-block) · [Fail fast with guard clauses](#fail-fast-with-guard-clauses) · [No else](#no-else) · [No nested ifs](#no-nested-ifs) · [Object Calisthenics](#object-calisthenics) · [Comments](#comments) · [Logging inline](#logging-inline) · [try/catch only to react](#trycatch-only-to-react) · [No loose string literals](#no-loose-string-literals) · [Nothing loose beside a class](#nothing-loose-beside-a-class) · [Read the input, do not unpack it](#read-the-input-do-not-unpack-it) · [No clever code](#no-clever-code) · [Review checklist](#review-checklist)

Every code example in this skill follows these rules. Generated code must follow them too, unless the existing codebase clearly uses a different convention. Rules 1–4 are enforced by ESLint (`curly`, `no-else-return`, `no-lonely-if`, `max-depth`) — see `bootstrap.md`.

## Non-negotiables

1. Every `if`, `for`, `while` and `else` has opening and closing braces, even with one statement.
2. Validate first and leave early (fail fast). The happy path runs at the bottom, unindented.
3. No `else` after a `return`, `throw`, `continue` or `break`.
4. No nested `if`. One level of indentation per method.
5. No inline comments. Comments live only in docstrings (TSDoc).
6. Logs are written inline, structured, at the call site. No helpers that hide them.
7. `try/catch` only to react to a failure (compensate, record state), never just to log and rethrow.
8. No loose string literal as a value of a closed set: a `const` object + derived type, used by name. Enforced by `src/architecture.spec.ts`.
9. Nothing loose beside a class: helpers and constants are members of the class the file exists for.
10. `execute(input)` reads `input.x`; never destructure the input.

## Braces on every block

A one-line `if` hides where the block ends, and the next person who adds a second line introduces a bug. Always open and close the block.

```ts
// ✗
if (payment.isErr) return payment;
if (!account) return Result.Err(AccountError.notFound());
for (const item of items) total += item.cents;

// ✓
if (payment.isErr) {
  return payment;
}

if (!account) {
  return Result.Err(AccountError.notFound());
}

for (const item of items) {
  total += item.cents;
}
```

The `// ✗` / `// ✓` markers in this skill are labels for the reader of the reference, not comments to reproduce in real code.

## Fail fast with guard clauses

Check every reason to stop at the top of the method, each in its own guard, and return immediately. What remains below the guards is the happy path, flat and readable top to bottom.

```ts
async execute(input: RefundPaymentInput): Promise<Result<void, BusinessError>> {
  const payment = await this.repository.findById(input.paymentId);

  if (!payment) {
    return Result.Err(PaymentError.notFound());
  }

  const refunded = payment.refund(new Date());

  if (refunded.isErr) {
    return refunded;
  }

  await this.repository.save(payment);

  return Result.Ok();
}
```

Rules:
- One condition per guard. Do not merge unrelated checks with `||` just to save lines — each failure deserves its own error type and log.
- The guard returns the failing `Result` as-is (`return refunded`). No re-wrapping.
- Order guards from cheapest to most expensive: input shape, value objects, then I/O-backed checks.
- Leave a blank line after each guard block so the steps of the flow are visible.

## No else

After a block that leaves the method, `else` only adds indentation. Invert the condition and return early instead.

```ts
// ✗
if (account.isBlocked()) {
  return Result.Err(AccountError.blocked());
} else {
  await this.repository.save(account);
  return Result.Ok();
}

// ✓
if (account.isBlocked()) {
  return Result.Err(AccountError.blocked());
}

await this.repository.save(account);

return Result.Ok();
```

When the branch chooses a value rather than a flow, use a lookup map instead of an `if/else` chain or a `switch` that keeps growing:

```ts
const FEE_PERCENT_BY_METHOD: Record<PaymentMethod, number> = {
  PIX: 0,
  BOLETO: 0.015,
  CARD: 0.0299,
};

const feePercent = FEE_PERCENT_BY_METHOD[payment.method];
```

A ternary is acceptable only to pick between two simple values with no side effect. Never nest ternaries.

## No nested ifs

Nesting forces the reader to keep every outer condition in their head. Flatten it with guard clauses, or extract the inner block into a method with a name.

```ts
// ✗
if (shadow) {
  if (shadow.updatedAt < event.occurredAt) {
    if (event.data.status !== shadow.status) {
      await this.shadows.upsert(toShadow(event));
    }
  }
}

// ✓
if (shadow && shadow.updatedAt >= event.occurredAt) {
  return;
}

await this.shadows.upsert(toShadow(event));
```

A loop whose body has a decision is a sign that the body is its own operation. Extract it:

```ts
async execute(input: ReconcileRechargesInput): Promise<Result<void, BusinessError>> {
  const pending = await this.repository.findPending(input.batchSize);

  for (const recharge of pending) {
    await this.reconcile(recharge);
  }

  return Result.Ok();
}

private async reconcile(recharge: Recharge): Promise<void> {
  const status = await this.provider.consultStatus(recharge.externalId);

  if (status.isErr) {
    this.logger.warn({ message: 'reconcile.consult-failed', rechargeId: recharge.id, reason: status.error.type });
    return;
  }

  recharge.applyProviderStatus(status.value);
  await this.repository.save(recharge);
}
```

## Object Calisthenics

The nine rules by Jeff Bay, adapted. Rules 1 and 2 are hard rules here (sections above). Rules 3 and 9 are strong defaults where a rule exists to protect. The rest are **review signals**: when code trips one, look for a missing concept or a class doing two jobs — but never add structure just to satisfy the table. A level-0 context (`SKILL.md`) has nothing to wrap and nothing to tell.

| # | Rule | How it shows up in this codebase |
|---|------|----------------------------------|
| 1 | One level of indentation per method | Guard clauses + extracted private methods. See [No nested ifs](#no-nested-ifs). |
| 2 | Don't use `else` | Return early. See [No else](#no-else). |
| 3 | Wrap primitives **that have rules** | `Money`, `Cpf`, `PixKey`, `Barcode` as value objects in `domain/`; money and documents never travel as raw primitives inside the domain. A `name`, `description` or `externalId` with no rule stays a `string` — a wrapper with nothing to validate is ceremony. |
| 4 | First-class collections | A list with its own rules becomes a class (`Installments`, `LedgerEntries`) that owns the invariant ("sum must equal total"). A plain list with no rules stays an array. |
| 5 | One dot per line | No `payment.account.owner.document.value`. Ask the nearest object for what you need. Fluent builders and query builders are the accepted exception. |
| 6 | Don't abbreviate | `rechargeAmount`, not `rAmt`; `repository`, not `repo` in new code. A clear name replaces the comment you were about to write. |
| 7 | Keep entities small | A class that does not fit on one screen is doing more than one thing. A use-case `execute` that grows past one screen is orchestrating two actions — split it. |
| 8 | Few instance variables | More than ~5 constructor dependencies in a use-case means it is doing too much. |
| 9 | Tell, don't ask | Call `payment.refund()`; do not read `payment.status` in the use-case and decide the transition there. The rule lives with the data. |

Tell, don't ask, in practice:

```ts
// ✗ the use-case asks for the state and decides the transition
if (recharge.status === RechargeStatus.PENDING && recharge.amount.cents > 0) {
  recharge.status = RechargeStatus.CONFIRMED;
}

// ✓ the entity owns the transition and protects the rule
export class Recharge {
  confirm(): Result<void, BusinessError> {
    if (this.status !== RechargeStatus.PENDING) {
      return Result.Err(RechargeError.notPending());
    }

    this.status = RechargeStatus.CONFIRMED;

    return Result.Ok();
  }
}
```

## Comments

- No inline comments. Not on call lines, not above blocks, not at the end of lines. If the code needs one, rename the variable, extract a method, or introduce a value object.
- Docstrings (TSDoc) are allowed on exported classes and public methods when they explain **why** or a non-obvious contract — never to restate the signature.
- Port docstrings are the right place to state the contract: what goes in the `Result`, what is thrown.

```ts
/**
 * Gateway de liquidação PIX.
 *
 * Desfechos de negócio (chave inválida, conta destino encerrada) voltam em `Result.Err`.
 * Indisponibilidade do provedor (timeout, 5xx, circuito aberto) é lançada como exceção
 * para que retry, fila ou saga tratem.
 */
export abstract class PixGateway {
  abstract dispatch(payment: Payment): Promise<Result<void, BusinessError>>;
}
```

## Logging inline

Logs are written where the event happens, as a structured object, through the injected `AppLogger`, scoped to the class in the constructor (`logging.md`). No `logReceived()`, `logFailure()` or other helpers that hide what is logged.

```ts
this.logger.log(
  { message: 'create-payment.started', accountId: input.accountId, amountCents: input.amountCents },
  CreatePaymentUseCase.name,
);
```

- `message` is a stable, dot-separated event name (`<action>.<stage>`), not a sentence.
- Business fields go as keys (`paymentId`, `amountCents`), never interpolated into the message.
- A use-case logs business facts: `started` with identifiers, each `rejected` with its `reason`, `finished`. Infrastructure failures are logged once at the edge, not in the use-case.
- Request-level access logs (method, route, status, duration) come from the request-logging middleware, not from code.
- Levels: `log` for lifecycle and business outcomes support will ask about; `debug` for detail; `warn` for anomalies the system survived (retry, circuit opened); `error` only for failures nobody expected. A handled business rejection is never `error`.
- Never log CPF, full card number, tokens, secrets or authorization headers. See `logging.md`.

## try/catch only to react

An infrastructure failure is logged **once**, at the edge: `UnhandledExceptionFilter` for HTTP, the consumer's error handler or the scheduler for workers. That line carries the `correlationId`, which links it to the use-case's `started` log with the business identifiers. A `try/catch` that only logs and rethrows produces a second copy of the same error and doubles the size of every use-case.

So a `try/catch` appears when the code **does something** with the failure — compensates, records a failure state, releases a reservation — and then rethrows:

```ts
try {
  await this.boletoGateway.register(boleto);
} catch (error) {
  boleto.markRegistrationPending();
  await this.repository.save(boleto);
  this.logger.warn({ message: 'issue-boleto.registration-deferred', boletoId: boleto.id });
  throw error;
}
```

- Keep the `try` tight around the one call whose failure you handle. Business guards stay outside it.
- Never swallow an infrastructure failure and never convert it into a business error — retry, queue or saga machinery needs to see it.
- Adapters are the exception to "do not catch": they catch to **translate** vendor errors (`integration.md`).

## No loose string literals

Every closed set of values is a `const` object plus a type derived from it. That covers status, outcome, kind, reason, action, category, role, and a use-case `Output` that is a word. It is never a TS `enum` and never a bare union of string literals. The literal is written once, in the object. Everywhere else, the value is used by name, so a typo does not compile and a rename is one edit.

```ts
/** Desfecho de cada operação no core banking. `UNKNOWN` nunca é "não aconteceu". */
export const CoreBankingOutcome = {
  HELD: 'HELD',
  DEBITED: 'DEBITED',
  REFUSED: 'REFUSED',
  UNKNOWN: 'UNKNOWN',
} as const;

type Outcome = typeof CoreBankingOutcome;

export type HoldOutcome =
  | { outcome: Outcome['HELD'] }
  | { outcome: Outcome['REFUSED']; reason: string }
  | { outcome: Outcome['UNKNOWN'] };

if (hold.outcome === CoreBankingOutcome.REFUSED) {
  return Result.Err(RechargeError.holdRefused(hold.reason));
}
```

- A flat set is `export type X = (typeof X)[keyof typeof X]`. In a discriminated union, members reference `Outcome['HELD']` through a local alias, so narrowing keeps working.
- Why not `enum`: a string `enum` is nominal. Every fake and test that builds `{ outcome: 'HELD' }` would have to import it. It also emits a TS-only runtime object that Node's type stripping rejects. The `const` object gives the same names without either cost.
- Zod takes the object directly: `z.enum(RechargeCategory)`. Do not keep a second list.
- A use-case `Output` that is a word (`CANCELLED`, `PENDING`) follows the same rule. The pair lives at the end of the use-case file with the other types.
- Vendor codes (`'GLOBEX_SALDO_INSUFICIENTE'`) are `private static readonly` constants of the wire/ACL class that reads them.
- What stays a string: log event names, config keys, outbox topics, routes, header names, cron expressions, SQL, `Pick`/`Omit` key lists.
- Specs may keep literals: the const types accept them, and a test asserting the wire value is reading the contract.

The rule is enforced, not only reviewed. A spec in `src/` scans every non-spec `.ts` file and fails with `file:line` on a forbidden shape. Exceptions live in an explicit allowlist, each with its reason:

```ts
const FORBIDDEN = [
  /[!=]==\s*'[A-Za-z_][A-Za-z0-9_]*'/,
  /case\s+'/,
  /Result\.Ok\(\s*'/,
  /\b(kind|outcome|state|action|status|reason|decision|class|severity|category|role):\s*'[A-Za-z_][A-Za-z0-9_]*'/,
  /'[A-Za-z_][A-Za-z0-9_]*'\s*\||\|\s*'[A-Za-z_][A-Za-z0-9_]*'/,
];

/** Exceções justificadas: o que não é discriminante de domínio. */
const ALLOWED: { file: string; pattern: RegExp; why: string }[] = [
  { file: 'domain/recharge.ts', pattern: /^\s*\| '[a-z][A-Za-z]*'$/, why: 'chaves de Omit' },
];

describe('architecture: sem literais soltos como discriminante', () => {
  it('usa objetos const em vez de strings literais', () => {
    const violations = (readdirSync(SRC, { recursive: true }) as string[])
      .filter((file) => file.endsWith('.ts') && !IGNORED.test(file))
      .flatMap((file) => violationsOf(file));

    expect(violations).toEqual([]);
  });
});
```

Keep the allowlist narrow: pin each entry to one file and to the exact shape it permits, never to "any union in this file". Check that the guard bites by adding a probe file with `x === 'NOT_FOUND_061'`. It must fail, and then you delete the probe.

## Nothing loose beside a class

A file exists for one class. Its helpers become `private static` methods of that class, and its constants become `private static readonly` members. That holds everywhere: `domain/`, use-cases, adapters, workers, infrastructure. A rule with no natural class gets one, such as `OpenRechargeDecision.decide` or `StatementFile.index(...).classify`.

```ts
export class TaxId {
  private static readonly CPF = /^\d{11}$/;
  private static readonly CPF_WEIGHTS = [11, 10, 9, 8, 7, 6, 5, 4, 3, 2];

  private constructor(private readonly value: string) {}

  static from(raw: string): Result<TaxId, BusinessError> {
    if (!TaxId.CPF.test(raw) || !TaxId.hasValidDigits(raw, TaxId.CPF_WEIGHTS)) {
      return Result.Err(RechargeError.invalidTaxId());
    }

    return Result.Ok(new TaxId(raw));
  }

  private static hasValidDigits(raw: string, weights: readonly number[]): boolean {
    ...
  }
}
```

What stays at module level is what the framework requires there or what is not a member by nature:
- types;
- the `const` + type pair of a closed set;
- DI tokens, decorators and module registrations;
- zod schemas of DTOs and env;
- ORM tables.

## Read the input, do not unpack it

`execute(input)` reads `input.recharge` and `input.notify` where it uses them, logs included. Do not write `const { recharge, notify } = input`. The origin of each value stays visible, there is one name per value, and shorthand keys in logs cannot silently pick up a local of the same name.

```ts
async execute(input: CancelRechargeInput): Promise<Result<CancelRechargeOutput, BusinessError>> {
  this.logger.log({ message: 'cancel-recharge.started', rechargeId: input.recharge.id, notify: input.notify });

  const allowed = input.recharge.canMoveTo(RechargeStatus.CANCELLED);
  ...
}
```

## No clever code

- Write explicit, boring TypeScript. No chained ternaries, no `&&` used as an `if`, no `reduce` where a `for` reads better, no metaprogramming to save lines.
- Build the error through the context's error class: `return Result.Err(PaymentError.notFound())`. No object literal at the return site, no `new BusinessError(...)` outside the error class, no loose factory objects (`const PaymentErrors = { notFound: () => ... }`).
- No wrapper layer that only forwards calls.
- Named constants for magic numbers, as members of the class that uses them: `private static readonly DAILY_LIMIT_CENTS = 500_000`.

## Review checklist

- [ ] Every block has braces.
- [ ] Guards at the top, one condition each, blank line after each.
- [ ] No `else` after a leaving statement; no nested `if`.
- [ ] No inline comment; docstrings only where they explain a contract or a why.
- [ ] Money and documents are value objects; values without rules stay primitives.
- [ ] The use-case does not read entity state to decide a rule (tell, don't ask).
- [ ] Logs are inline, structured, at the right level, without PII; business facts only.
- [ ] No log-and-rethrow `try/catch`; a catch exists only to react, and rethrows.
- [ ] Data shapes are `type`, not `interface`; ports are `abstract class`.
- [ ] Entities: private constructor, `create(id, input)` decides derived state, `restore(id, props)` trusts; `id` and clock come from outside.
- [ ] No loose string literal in a comparison, `case`, `Result.Ok`, discriminant field or type union; closed sets are `const` + type, used by name, and `architecture.spec.ts` passes.
- [ ] Nothing loose beside the class: helpers and constants are `private static` members.
- [ ] `execute` reads `input.x`; no destructuring of the input.
- [ ] Logger injected as a parameter property and scoped with `forContext` in the constructor; no separate field, no context per call.
- [ ] Controllers do not declare, import or inspect `Result`.
- [ ] Nothing added that the context's level does not need.
