<!--
Delete these comments, keep every heading. Keep the description short and neutral: say what
changes for users and callers, and word follow-ups as "Follow-ups to ...".
-->
Stacked on `<branch>`: merge into it, not trunk.   <!-- only when this PR is stacked on another; otherwise delete this line -->

## Why

<!-- The most important section. What problem does this solve, for whom, which spec or issue does
     it serve, and why this approach? Several purposes means the PR is too big.
     "Fixes #N" / "Closes #N" when there is an issue. -->

## Public API changes

<!-- One bullet per contract change (public API, wire or at-rest format, config, defaults, exit codes,
     errors), each with its why and a migration note. "None." when there is none. New dependencies
     and their reason go here. -->

None.

## What

<!-- The end state against the base branch, per component: what it does now that it did not, and what
     it removes. No history. Then the docs, CHANGELOG, decisions and tests that moved with it. -->

-

## How

<!-- "See diffs." is fine for a small PR. Otherwise, a line each on: where to start reading, and what
     is mechanical or generated; decisions a reviewer might question, and what you rejected; what is
     deliberately left out, and its follow-up issue; how unfinished work stays dark; whether to read
     the commits in order or just the final diff. -->

See diffs.

## How to verify

<!-- The commands, their results, and the commit they ran on. If you changed or deleted an existing
     functional or end-to-end test, justify each one here. -->

At `<sha12>`:

1. `<command>`: <result>
2. `<command>`: <result>

New tests:
-

**Kinds (all that apply):** Pure refactor / Change to existing library code / New code / Tests / CI or tooling / Docs / Other

<!-- Before requesting review, add your own review comments on any change to existing code's flow of
     control (branching, exception handling, conditional logic) that the diff alone doesn't make obvious. -->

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
