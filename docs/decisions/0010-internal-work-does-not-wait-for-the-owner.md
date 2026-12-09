# Decision 0010 — Internal work does not wait for the owner; only external contact does

**Date:** 2026-12-08
**Status:** Accepted (standing rule)
**Author:** [MM]

## Context

Clutch's `AGENTS.md` already told a seat not to wait for the owner to commit or open a PR, and
`scripts/pr_sweep/rules.md` merged by default.  Two rules still made ordinary work wait for
him, and agents read both as "ask first":

1. `AGENTS.md` § Hosted iOS And Mac Ships ended with "Do not dispatch a TestFlight upload from a
   cloud seat unless the owner asks".  That put a ship step behind an owner request even though
   the upload goes to the internal tester list only and the workflow runs on GitHub's own
   runners.
2. The external-contact rule was correct but easy to over-read.  It names third-party
   repositories and services, and agents kept treating anything that touches the owner's own
   accounts — a TestFlight upload, a GitHub release — as external contact.

The owner asked for the rules that make work wait on him to change, so ordinary internal work
does not stop for an owner who is offline.

## Decision

**Internal work does not wait for the owner.**  Committing, pushing, opening a PR, arming
auto-merge, merging on green CI, dispatching the release workflow, and reporting the result are
the seat's own job, on any seat and in any host, with no owner request and no owner online.  The
owner is told what shipped afterwards.

**External contact still does.**  Opening a PR, filing an issue, commenting, or posting to a
third-party repository, organization, or service on the owner's behalf stays gated on explicit
per-case owner approval, and so does anything destructive or irreversible.  This record does not
change decision 0003; it draws the line between the two.

**A seat that finds such a rule amends it.**  A rule that makes ordinary work wait for the owner
is a defect in the rule, not a reason to stop.  The seat that finds it is expected to change it
in a PR of its own and to say in that PR what it changed and why, so the owner can veto it
rather than have to ask for it.

## Consequences

- A TestFlight upload and a Mac release are dispatched by the seat that landed the change, on
  green CI, with the internal tester list unchanged.  A signing failure is reported in the PR and
  the work topic, not waited on.
- Nothing about the ship needs the owner's request first.
- External contact keeps its gate, so the upstream relationship stays the owner's alone.
- A future seat that meets a new owner-gated rule is expected to amend it the same way and to
  record the amendment here as a further decision.

## Related decisions

- 0003 — No external contact without owner approval (unchanged; this record draws its line)
