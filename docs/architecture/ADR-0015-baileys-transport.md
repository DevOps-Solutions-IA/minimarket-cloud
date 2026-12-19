# ADR-0015 — Baileys document socket adapter

Status: B12 partial; no account linked or real PDF sent.

Read-only provenance discovery in the authorized Burger Co source identified the public MIT library @whiskeysockets/baileys 7.0.0-rc13. The installed upstream module was imported without creating a socket; actual exported factory, message-ID generator and ACK enum were checked. No other product source, session, account, keys or credentials are copied or activated. The owner-selected provisioner must explicitly supply its isolated connected socket and message-ID generator. No dependency on an existing live provisioner instance is introduced into the API runtime.

The adapter verifies the actual PDF header, digest, filename, size and exact explicitly configured JID format. No guessed JIDs, status broadcasts or contacts are generated. It invokes the documented sendMessage PDF interface only when the provisioner reports connected, and listens for matching outbound message IDs, recipient and delivery/read/played status. SERVER_ACK alone is UNKNOWN, as are unrelated events, timeout, abort or an exception after invocation. Definite failure before invocation is NOT_SENT. A group delivery acknowledgement does not establish delivery/read by all members. The existing durable dispatcher prevents blind resend and preserves uncertain jobs.

Six no-network tests use a synthetic socket and actual adapter behavior. These are not real provider confirmations. Remaining: exact provisioner instance/interface admission, isolated persistent session custody, QR linking, reconnect supervision, authorized recipient and actual delivery receipt, and provider dependency/advisory review. No live transport or credentials configured.
