# Domain: Entities, Value Objects, Domain Services

Contents: [Purity](#purity) · [Match the model to the problem](#match-the-model-to-the-problem) · [Value objects](#value-objects) · [Entity](#entity) (base class, anatomy, immutable aggregates, `type` vs `interface`) · [Recording events](#recording-events) · [Transitions: tell, don't ask](#transitions-tell-dont-ask) · [First-class collections](#first-class-collections) · [Domain services](#domain-services) · [Entity vs domain service](#entity-vs-domain-service)

All files below live flat in `contexts/<ctx>/domain/`.

## Purity

The domain imports nothing from NestJS, TypeORM, Axios or `infrastructure/`. It may import `commons/` (`Result`, `BusinessError`) and other domain files. That is what makes it testable with `new` and nothing else.

Consequences:
- No `@Injectable()` in `domain/`. A domain service with no constructor dependencies is registered as a plain provider in the module and Nest instantiates it without the decorator.
- No ORM decorators on entities. The persistence model (`payment.model.ts`) lives in `adapters/` and the repository adapter maps between the two.
- Props types that the domain needs are declared in the domain, never imported from a use-case.

## Match the model to the problem

Model only as much as the rules demand (architecture levels in `SKILL.md`):

- **Level 0 — no invariants** (preferences, catalog entries, configuration): the domain is a plain exported `type` plus the repository port. No class, no factory, no `restore`, no value objects, no events. The use-case validates nothing beyond what the DTO already validated.
- **Level 1 — real rules**: an entity class with a factory and transition methods. Value objects **only where a value has its own rule** — money, CPF/CNPJ, PIX key, barcode, phone. A `name`, a `description`, an `externalId` stay strings.
- **Level 2+ — the context publishes events**: the entity also extends `AggregateRoot` and records events for the outbox.

Promote a context to the next level when a rule appears, not before.

```ts
export type NotificationPreferences = {
  accountId: string;
  emailEnabled: boolean;
  pushEnabled: boolean;
  updatedAt: Date;
};

export abstract class NotificationPreferencesRepository {
  abstract findByAccountId(accountId: string): Promise<NotificationPreferences | null>;
  abstract save(preferences: NotificationPreferences): Promise<void>;
}
```

That is a complete level-0 domain. Do not wrap it in a class to look like the rest.

## Value objects

Immutable, no identity, validated on construction, compared by value. Private constructor plus a static factory returning `Result` — an invalid value cannot exist.

```ts
export class Money {
  private constructor(private readonly cents: number) {}

  static fromCents(cents: number): Result<Money, BusinessError> {
    if (!Number.isInteger(cents)) {
      return Result.Err(PaymentError.invalidAmount('valor deve ser inteiro em centavos'));
    }

    if (cents < 0) {
      return Result.Err(PaymentError.invalidAmount('valor não pode ser negativo'));
    }

    return Result.Ok(new Money(cents));
  }

  static restore(cents: number): Money {
    return new Money(cents);
  }

  static zero(): Money {
    return new Money(0);
  }

  add(other: Money): Money {
    return new Money(this.cents + other.cents);
  }

  percentage(rate: number): Money {
    return new Money(Math.round(this.cents * rate));
  }

  isGreaterThan(other: Money): boolean {
    return this.cents > other.cents;
  }

  isZero(): boolean {
    return this.cents === 0;
  }

  equals(other: Money): boolean {
    return this.cents === other.cents;
  }

  toCents(): number {
    return this.cents;
  }
}
```

- Money is always **integer cents**. Floats are never acceptable for currency. Conversion to a vendor's decimal format happens in the adapter.
- `Money` itself accepts zero; "a payment must be positive" is a rule of `Payment`, not of money in general.
- `add` and `percentage` (with a non-negative rate) cannot break the invariant, so they return `Money`, not `Result`. Rounding happens once, inside the value object. Only operations that can break an invariant return `Result`.
- `restore` rebuilds from persistence without validating — only the mapper calls it.
- `Cpf`, `Cnpj`, `PixKey`, `Barcode`, `PhoneNumber` follow the same shape. Validate once at the edge of the domain; trust them everywhere after.
- No value object without a rule. A wrapper that only holds a string adds a file and an indirection and protects nothing.

## Entity

An entity has identity and protects its invariants. Every entity follows the same small shape, on top of one base class in `commons/domain/entity.ts`.

### Base class

```ts
export type EntityProps = {
  createdAt: Date;
  updatedAt: Date;
};

export abstract class Entity<P extends EntityProps> {
  protected constructor(
    readonly id: string,
    protected readonly props: P,
  ) {}

  get createdAt(): Date {
    return this.props.createdAt;
  }

  get updatedAt(): Date {
    return this.props.updatedAt;
  }

  protected touch(now: Date): void {
    this.props.updatedAt = now;
  }
}
```

- `id` is always a `string`, never `string | null`: every entity is born with an id, so no subclass needs `override get id()` or `this._id!`.
- State lives in one `props` object; the subclass exposes only what is read outside.
- `touch(now)` receives the clock, so transitions stay deterministic in tests.

### Anatomy

```ts
export const PaymentStatus = {
  PENDING: 'PENDING',
  SETTLED: 'SETTLED',
  REFUNDED: 'REFUNDED',
} as const;

export type PaymentStatus = (typeof PaymentStatus)[keyof typeof PaymentStatus];

export type PaymentProps = {
  accountId: string;
  amount: Money;
  pixKey: PixKey;
  status: PaymentStatus;
  settledAt?: Date;
  createdAt: Date;
  updatedAt: Date;
};

type CreatePayment = Omit<PaymentProps, 'status' | 'settledAt' | 'updatedAt'>;

export class Payment extends Entity<PaymentProps> {
  private constructor(id: string, props: PaymentProps) {
    super(id, props);
  }

  static create(id: string, input: CreatePayment): Result<Payment, BusinessError> {
    if (input.amount.isZero()) {
      return Result.Err(PaymentError.invalidAmount('pagamento deve ter valor positivo'));
    }

    return Result.Ok(
      new Payment(id, {
        ...input,
        status: PaymentStatus.PENDING,
        updatedAt: input.createdAt,
      }),
    );
  }

  static restore(id: string, props: PaymentProps): Payment {
    return new Payment(id, props);
  }

  get accountId(): string {
    return this.props.accountId;
  }

  get amount(): Money {
    return this.props.amount;
  }

  get status(): PaymentStatus {
    return this.props.status;
  }
}
```

The pieces and why each one exists:

| Piece | Rule |
|---|---|
| `PaymentProps` | A `type` with the full internal state, including `createdAt`/`updatedAt`. Exported because the mapper builds it for `restore`. |
| Private constructor | Nobody does `new Payment(...)` outside the class. The only ways in are `create` and `restore`. |
| `CreatePayment` | Derived from the props with `Omit` — what the caller informs. Never a hand-written copy of the props. Not exported unless the use-case needs to name it. |
| `create(id, input)` | Validates and **decides** the derived state (`status`, `updatedAt`). The caller never passes `status`. `id` and `createdAt` come from outside (use-case), so the domain has no `randomUUID()` and no `new Date()`. |
| `restore(id, props)` | Rebuilds from persistence: no validation, no recomputing, no events. It receives domain props — converting columns to value objects is the mapper's job. |
| Getters | Only for what is read outside the entity. No getter for every field "just in case". |
| Status and every other closed set | `const` object + derived union type, not TS `enum`, used by name (`PaymentStatus.SETTLED`), never as a loose literal. Discriminated unions reference members through an alias (`{ outcome: Outcome['HELD'] }`). Zod reuses the object (`z.enum(PaymentStatus)`). Add an `isX` type guard only when an edge needs to validate raw input. See `code-style.md`. |

Use-case and mapper:

```ts
const now = new Date();
const created = Payment.create(randomUUID(), {
  accountId: input.accountId,
  amount: amount.value,
  pixKey: pixKey.value,
  createdAt: now,
});

if (created.isErr) {
  return created;
}

await this.payments.save(created.value);
```

```ts
export class PaymentMapper {
  static toDomain(row: PaymentModel): Payment {
    return Payment.restore(row.id, {
      accountId: row.accountId,
      amount: Money.restore(row.amountCents),
      pixKey: PixKey.restore(row.pixKey),
      status: row.status,
      settledAt: row.settledAt ?? undefined,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
    });
  }
}
```

Value objects that get rebuilt from persistence expose a `restore` next to their validating factory: `fromCents` validates, `restore` trusts.

### Immutable aggregates

Some aggregates never change after creation — a log of intent, a ledger entry, a delivery record. Same shape, minus the transitions:

- No transition methods and no `touch()`.
- Derived state is computed by a `private static` function called inside `create` and never accepted from the caller.
- `restore` keeps whatever was persisted; it does not recompute.

```ts
static create(id: string, input: CreateNotification): Notification {
  return new Notification(id, {
    ...input,
    status: Notification.statusOf(input.outcomes),
    updatedAt: input.createdAt,
  });
}

private static statusOf(outcomes: readonly RecipientOutcome[]): NotificationStatus {
  const failed = outcomes.some((o) => o.status === RecipientStatus.FAILED);
  const sent = outcomes.some((o) => o.status === RecipientStatus.SENT);

  if (failed && sent) {
    return NotificationStatus.PARTIALLY_FAILED;
  }

  if (failed) {
    return NotificationStatus.FAILED;
  }

  return NotificationStatus.COMPLETED;
}
```

Children without identity (`RecipientOutcome`) are a `type` with `readonly` fields, exposed as `readonly T[]` — immutability by type, not by convention.

### `type`, not `interface`

Every data shape in the domain is a `type`: props, create inputs, children without identity, snapshots, event payloads. `interface` is reserved for its own reasons (declaration merging, augmenting a library type) — never as the default for a data shape. Ports stay `abstract class` (`repositories.md`).

### Aggregate rules

- **One transaction, one aggregate.** Needing to change two atomically usually means the boundary is wrong; when it is not, use a unit of work (`transactions.md`); across services, a saga.
- **Reference other aggregates by id**, never by object.
- **Keep them small.** Fields that are only read for screens belong to the query service, not the entity.

## Recording events

Only when the context **publishes** integration events (level 2+). Until then, entities extend only `Entity` and repositories do not touch an outbox.

When it does, the entity extends the project's own small `AggregateRoot` in `commons/` (not `@nestjs/cqrs`, so the domain stays free of framework imports) and records events in its factory and transitions:

```ts
export type DomainEvent = {
  type: string;
  payload: Record<string, unknown>;
};

export abstract class AggregateRoot<P extends EntityProps> extends Entity<P> {
  private events: DomainEvent[] = [];

  protected record(event: DomainEvent): void {
    this.events.push(event);
  }

  pullEvents(): DomainEvent[] {
    const pulled = this.events;
    this.events = [];

    return pulled;
  }
}
```

```ts
export class Payment extends AggregateRoot<PaymentProps> {
  static create(id: string, input: CreatePayment): Result<Payment, BusinessError> {
    if (input.amount.isZero()) {
      return Result.Err(PaymentError.invalidAmount('pagamento deve ter valor positivo'));
    }

    const payment = new Payment(id, { ...input, status: PaymentStatus.PENDING, updatedAt: input.createdAt });
    payment.record({ type: 'payment.created', payload: { paymentId: id, amountCents: input.amount.toCents() } });

    return Result.Ok(payment);
  }
}
```

- **Events are recorded, not published.** The repository drains `pullEvents()` into the outbox in the same transaction. See `outbox.md`.
- `restore` never re-records events.

## Transitions: tell, don't ask

Every state change is a method on the entity that checks its own precondition. The use-case tells; it never reads the status and decides.

```ts
refund(now: Date): Result<void, BusinessError> {
  if (this.props.status !== PaymentStatus.SETTLED) {
    return Result.Err(PaymentError.notSettled());
  }

  this.props.status = PaymentStatus.REFUNDED;
  this.touch(now);

  return Result.Ok();
}
```

The transition mutates `props`, calls `touch(now)` and returns `Result<void, ...>`. The use-case then saves the same instance. In a context that publishes events, the transition also calls `this.record(...)` right after changing the state.

## First-class collections

When a list carries a rule, wrap it so the rule has a home:

```ts
export class Installments {
  private constructor(private readonly items: Installment[]) {}

  static create(items: Installment[], total: Money): Result<Installments, BusinessError> {
    if (items.length === 0) {
      return Result.Err(PaymentError.invalidInstallments('informe ao menos uma parcela'));
    }

    let sum = Money.zero();

    for (const item of items) {
      sum = sum.add(item.amount);
    }

    if (!sum.equals(total)) {
      return Result.Err(PaymentError.invalidInstallments('soma das parcelas difere do total'));
    }

    return Result.Ok(new Installments(items));
  }

  count(): number {
    return this.items.length;
  }
}
```

A plain list with no rule stays a plain array — do not wrap for symmetry. Same for the other Object Calisthenics rules: they are signals for review, not quotas to fill (`code-style.md`).

## Domain services

Stateless. For a rule that spans two or more aggregates, needs data the entity does not hold, or is a business step several use-cases share. What makes it a domain service is applying the business rule, not where it lives or whether it has dependencies: a pure one (below) can sit in `domain/`; one that needs ports to apply the rule (`RechargeSettlement`: check the transition, debit, escalate when the hold is gone) is `@Injectable`, receives the ports by DI and lives in `services/`.

```ts
export class PaymentLimitService {
  assertWithinDailyLimit(payment: Payment, todayTotal: Money, dailyLimit: Money): Result<void, BusinessError> {
    const projected = todayTotal.add(payment.amount);

    if (projected.isGreaterThan(dailyLimit)) {
      return Result.Err(PaymentError.dailyLimitExceeded());
    }

    return Result.Ok();
  }
}
```

Here the use-case fetches `todayTotal` through a port and passes it in, so the service stays pure. When the rule itself needs ports, inject them into the service instead of spreading the step across use-cases.

## Entity vs domain service

- Rule uses only **one** aggregate's state → method on the entity (`Payment.create`, `payment.refund()`).
- Rule spans **two or more** aggregates, or needs external data (daily limit, another account's balance) → domain service.
- A retry threshold, an eligibility decision, a fee calculation: still domain — entity method or domain service, never inline in the use-case.
- A business step several use-cases share (debit and complete, release and cancel, escalate) → domain service with one public method per step, injected by the use-cases. Never a use-case injected by another use-case. N public methods do not break SRP: the service applies the rules of one concept, it does not orchestrate a journey.

Never put the rule in the use-case. If the use-case grows `if`s about *what is allowed*, the logic escaped the domain.
