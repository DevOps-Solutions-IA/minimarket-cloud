# ADR-0020 — Credit term amendments and discounted mixed suspended checkout

B06: immutable original credit terms plus append-only numbered amendments. Order row lock serializes changes; expected version prevents lost updates. Original due date/reference, administrator and reason remain auditable. No payment, stock or principal changes result from amendments. External agreement remains administrator-attested.

B07: focal real PostgreSQL/HTTP test covers exact approved discount on a suspended cart paid by independently recorded synthetic transfer evidence and cash. Missing approval/payment, insufficient cash and concurrent replay preserve reservations and prevent duplicate sale; receipt and blind closing reconcile net cash and electronic amounts. No external provider settlement or offline discount acceptance is inferred.

Migration 0019 is additive. Prior 18 migrations unchanged. Physical, fiscal, provider and independent acceptance remain required; F02 remains locked.
