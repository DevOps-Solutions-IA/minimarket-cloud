# ADR-0009 — Owner-selected WhatsApp provisioner

Status: transport decision approved by owner on 2026-12-17; actual adapter and acceptance pending.

The owner specified: “WhatsApp lo vamos a utilizar con el aprovisionador de Baylis”. Interpret Baylis as Baileys; upstream reference https://github.com/WhiskeySockets/Baileys. This replaces the initial B12 requirement for an official adapter, not its delivery, authorization, durability or security gates.

Previous B12 acceptance (preserved): Adaptador oficial, destinatarios autorizados, outbox durable, estados, reintentos, idempotencia y entrega real de PDF en cuenta de prueba autorizada.

Use an adapter boundary to the chosen Baileys-based provisioner. It is not an official Meta Business Cloud API. Connection protocol changes, service/account restrictions and session invalidation are operational risks. Preserve QR/device linking as appropriate to the actual provisioner, encrypted private session storage, bounded reconnection, recipient scope, outbox durability, delivery-state evidence and no duplicate sends. If disconnected, queue the document; never undo a financial closure due to messaging failure. No unsolicited mass messages or attempts to evade platform controls.

D05 remains OPEN for exact provisioner contract, version, authorized account/recipients and observed PDF delivery. No reuse of other project sessions, production account or credentials. No connection or send was performed in this change. Preserve previous evidence and the two-phase governance model.
