<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Name the ticket in hints outside its folder

## Motivation

- `gg did review -i my_ticket` in the workspace root answered with
  `Please run gg do review.` Copied as it is, that command fails there:
  `Not inside a ticket folder`
- The same held for the hints of `did commit`, `did push`, `do push` and
  `do review`
- A hint should be a command one can copy and run

## Strategy

- Outside the ticket folder a hint names the ticket:
  `Please run gg do review -i my_ticket.`
- Inside the ticket folder nothing changes
- Every hint goes through `ticketCommand` of gg_multi_core, so all of them
  follow the same rule

## The did commands

- `did review` prints its own hint and completes it directly
- The hints of `did commit` and `did push` come from the commands of the
  single repos, which know nothing about tickets. They get a function per run
  that completes the command they name

## do push and do review

- `do push`: the hint to push again with `--force`, the refusal of
  uncommitted changes and the command that ends a merge conflict
- `do review`: the hint to review again with `--force`, the one to finish an
  interrupted publish and the one to repeat the review when a pull request
  could not be created

## Dependency updates

- gg_multi_core: `ticketCommand` appends `-i <ticket>` outside the ticket
  folder
- gg_one_core: `DidCommand.exec` takes a function that completes the commands
  of its suggestion

## Tests

- The tests run the commands from the ticket folder and from the folder above
  it and compare the hints
- `did commit` and `did push` are also tested with real repos

## Open Points

- The hint `gg do add transitive` stays as it is: `gg do add` has no `-i`
