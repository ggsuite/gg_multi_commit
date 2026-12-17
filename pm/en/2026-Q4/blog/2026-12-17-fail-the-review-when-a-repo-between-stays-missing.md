<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Fail the review when a repo between stays missing

## Motivation

- When a release breaks its dependents, `gg do review` adds the repos
  between to the ticket through `TicketLocalizer.addMissingBetween` of
  gg_multi_core
- When such a repo could not be added — its ocean copy could not be
  refreshed — the review still passed and opened the pull requests
- `gg do publish` then refused the ticket with `The ticket lacks <repo>`,
  after the pull requests had been reviewed

## Change

- The review calls `addMissingBetween` with `strict: true`
- A repo that stays missing now fails the review with the same message as
  the publish gate, before any pull request is opened, together with the
  reports that name the cause and the command to run
- `gg do commit` and `gg do push` keep the lenient mode: they report the
  repo and go on

## Tests

- The review test checks that the review asks `addMissingBetween` with
  `strict: true`
