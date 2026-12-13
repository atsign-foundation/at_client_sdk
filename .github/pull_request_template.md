<!--
Keep it short and neutral: the whole description fits on one screen, and the commits and the diff
carry the detail. Say what changes for users and callers, and word follow-ups as "Follow-ups to ...".
-->
Stacked on `<branch>`: merge into it, not trunk.   <!-- only when this PR is stacked on another; otherwise delete this line -->

## Why
<!-- The most important section. Each problem this PR solves, a short bullet each: what went wrong,
     for whom, and the cause. Never the change itself. "Fixes #N" / "Closes #N" when there is an issue. -->

## What
<!-- A short bullet list of what this PR does. Not a file-by-file tour. -->

## Anything else you should know
<!-- Only what changes, a bullet each; leave this section empty when nothing does.
     Scope: a component's or service's scope or responsibilities.
     Assumptions: conditions other code or tests may have assumed that no longer hold.
     Environment: deployment, mounts, versions, devices or other dependencies. -->

## Public API changes
<!-- Each contract change (public API, wire or at-rest format, config, defaults, exit codes, errors),
     with its why and a migration note. New dependencies and their reason go here too. Delete this
     section if there are none. -->

## Flow-of-control changes in existing code
<!-- Delete this section if the PR changes no library code. Otherwise set N to the number of changes to
     existing library code's flow of control (branching, exception handling, conditional logic, a
     thrown type), excluding tests and new files; say how many of them change what an existing caller
     sees; then one row per change. Past about ten rows, group changes that share a cause or an
     effect, and say how many each row covers. -->
Flow-of-control changes: N

| Where | Before | Now |
| --- | --- | --- |
|  |  |  |

## How
<!-- "See commits" unless a complicated change needs a sentence or two: where to start reading,
     decisions a reviewer might question, what is deliberately left out and its follow-up issue, how
     unfinished work stays dark. -->
See commits

## How to verify
<!-- "Tests pass", or one short concrete observation where that is what happened. -->
Tests pass

**Kinds (all that apply):** Pure refactor / Change to existing library code / New code / Tests / CI or tooling / Docs / Other

## Skills impact

If this PR changes a public API in `at_client`, `at_client_flutter`, or `at_auth`,
consider whether `packages/at_client_skills/` needs a follow-up release.

- [ ] No public API change — skill unaffected
- [ ] Public API changed — I have opened or will open an `at_client_skills` PR to reflect this

## Architecture

The rules are in `docs/architecture/invariants.md`. A pin move goes in a PR of
its own, ahead of the change that needs it, and needs a code owner's review.
Tick exactly one.

- [ ] `tools/check_architecture.sh` passes, and this PR moves no pin
- [ ] This PR is a pin move. Invariant: … Existing mechanism I could not use, and why: … Row in `docs/architecture/decisions.md`: …

## Description for the changelog
<!-- One line on what changes for users or developers. Delete this section when nothing ships. -->

<!-- Before requesting review, comment on the diff at each change to existing code's flow of control
     that the diff doesn't make obvious, and justify each changed or deleted functional or end-to-end
     test. New code, and changes that speak for themselves, need none. -->
