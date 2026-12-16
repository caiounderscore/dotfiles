---
name: cloudflare-workers
description: "Implement or review TypeScript application behavior in Cloudflare Workers, including Hono routes, scheduled handlers, D1 and Drizzle, KV, R2, Queues and service bindings. Use for runtime contracts and local Workers tests. Frontend styling, DNS, WAF and pipeline-only work are separate."
---

# Cloudflare Workers application changes

## Find the runtime boundary

- Start from the owning package, its Wrangler source, environment types and registered entrypoint.
  Trace the route, service binding, queue or scheduled event to the domain handler and its consumer.
  Respect the pinned compatibility date, flags and target environment. Keep Node or Bun tooling separate
  from the runtime APIs used by the Worker. Regenerate tracked bindings and contracts with the repo tools.
- In Hono, preserve middleware order, input validation and the application's public error contract.
  Resolve identity, role and tenant server-side. Scope both reads and mutations to the authorized resource.
  Test the same identifier under another tenant and confirm the denial leaves state and outbound events unchanged.
- Verify that the test configuration uses local or isolated bindings before running commands. Treat remote
  writes, deployments, secrets, migrations and queue actions as separate operations requiring explicit scope.

## State and delivery

**D1 and Drizzle.** Start with the schema source. Use bound parameters and the project's conditional writes,
uniqueness constraints or atomic batch for related changes. Verify the affected rows on a contested write.
Exercise concurrent requests and retries against the same identity. For schema changes, use the repository
generator, inspect the migration and metadata together, and test old and new readers across rollout.

**KV and R2.** Identify the authoritative record before changing a cached projection. Scope keys to the
tenant and object. Test missing or stale cache entries. Check authorization again before returning content
or a download capability. Keep signed URLs out of logs. For a database change paired with an object write,
specify how a retry finds the object after a partial failure.

**Queues and scheduled work.** Decide what survives a restart between persistence, publication and acknowledgment.
Reuse the durable operation identity and recovery mechanism. Classify permanent failures and transient retries
using the consumer's policy. Verify duplicate delivery, a stale event and a lost acknowledgment after a successful
write. For a batch, check that retrying one item preserves completed work. Reconcile uncertain external effects
before repeating them.

## Prove the changed behavior

Use the project's Workers test pool and isolated bindings for runtime-dependent behavior. Check the actual
response, stored state and downstream effect. Exercise the consumer itself when the test harness drains queues.
If a required dependency is unavailable, identify the untested path.

In BladeCP's `api-backoffice`, follow `AGENTS.md` for the Bun entrypoint to Vitest and `cloudflare:test`.
The gateway suite uses `bun run test`. The standalone Bun runner covers different tests. For a TanStack app,
use its own package manager and check the server function separately from the browser state.
