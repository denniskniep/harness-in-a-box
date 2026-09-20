---
name: clean-architecture
description: Use when writing or refactoring Go or Java code — enforces clean architecture and SOLID principles. Trigger on any nontrivial new type, package/module, or a switch/if-else chain branching on a type or kind.
---

Companion to ponytail: ponytail says don't add structure you don't need yet; this skill says
when you DO need structure, shape it right. If they seem to conflict, the rule is variation —
one implementation with no planned second one is YAGNI (ponytail wins), a real second case or
an explicit extension point is a design decision (this skill wins).

## SOLID, applied

- **SRP** — a type/file/package changes for one reason. A struct/class doing persistence AND
  business rules AND formatting is three reasons; split it.
- **OCP** — a `switch`/`if-else` chain on a type or kind that already has 3+ cases, or that a
  ticket/comment implies will grow, should be an interface with one implementation per case
  (Go: interface + concrete types; Java: interface + classes), dispatched via a map/registry
  instead of adding another `case`. A 2-branch switch that isn't going to grow stays a switch —
  don't do this preemptively (ponytail rung 1: does this need to exist at all).
- **LSP** — an implementation must honor its interface's contract: no throwing on inputs the
  interface allows, no narrower return guarantees than callers already rely on.
- **ISP** — define interfaces at the consumer, sized to what that consumer calls (Go idiom:
  small interfaces, e.g. `io.Reader`-sized). Don't hand a caller a fat interface it uses 20% of.
- **DIP** — business/domain logic depends on interfaces, not concrete infra (DB client, HTTP
  client, filesystem). Concrete types get wired at the entrypoint (`main.go`, the
  `Application`/`Main` class), not constructed deep inside domain code.

## Clean architecture (module boundaries)

- Each package/module exposes ONE clear entrypoint (a constructor/factory function, or a small
  set of exported methods) — not every internal type exported.
- Domain/business logic has zero import of frameworks, DB drivers, or transport code. Dependency
  direction points inward: infra → domain, never domain → infra.
- Package by feature/domain concept, not by technical layer (`billing/`, not `services/` +
  `repositories/` + `controllers/` scattered across the tree) — keeps each module's blast radius
  visible from its own directory.

## Fixing an existing violation

Root-cause it the same way ponytail fixes bugs: refactor at the one place the branching/coupling
lives, not by patching every call site. If a switch spans multiple files, introduce the
interface once and migrate all call sites in the same change — a half-migrated switch is worse
than the original.
