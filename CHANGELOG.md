# Changelog

## Unreleased

### Changed

- Name the ticket in hints outside its folder

did commit, did push, did review, do push and do review name
commands with -i <ticket> when gg runs outside the ticket folder

## 4.15.0 - 2026-12-17

### Changed

- Fail the review when a repo between stays missing
- Write the blog post on the strict review

## 4.14.3 - 2026-12-08

### Changed

- Read the operating system of OpenInBrowser from the delegate
- Name GgPlatformDelegate in index.jsonc

## 4.14.2 - 2026-12-06

### Changed

- Name a missing ticket folder instead of reporting not inside a ticket

## 4.14.1 - 2026-12-03

### Changed

- Count checks that were switched off as not passed: switched on again, they wait for a slot like every other test run

## 4.14.0 - 2026-12-02

## 4.13.1 - 2026-12-02

### Changed

- Upgrade the SDK and the DNA and run migrate_doc_structure.dart
- Commit and push git repositories without a manifest in tickets

## 4.13.0 - 2026-11-24

### Changed

- Offer to open the review pull requests in the browser

## 4.12.1 - 2026-11-19

### Added

- Add the repos between on breaking commit and push

## 4.12.0 - 2026-11-15

### Changed

- Upgrade in gg do push only with --upgrade
- Name the commit status of a push without upgrade

## 4.11.1 - 2026-11-15

### Added

- Add the blog post about --no-log

### Changed

- Honor --no-log in gg do commit
- Use example.com in the --no-log tests

## 4.11.0 - 2026-11-14

### Added

- Add the blog post and describe the limits

### Changed

- Check and push the repos of a ticket at once

## 4.10.0 - 2026-11-12

### Changed

- Let each repository's .gg/gg_rc decide on major upgrades
- Depend on gg_one_commit directly

## 4.9.2 - 2026-11-10

## 4.9.1 - 2026-11-06

### Changed

- Tighten dependencies

## 4.9.0 - 2026-10-30

### Changed

- Let gg do review add the repos between a breaking release and the ticket repos depending on it

## 4.8.2 - 2026-10-29

### Changed

- Report the dependencies gg cannot see, and name the probable cause and the next step in every missing-repo message

## 4.8.1 - 2026-10-29

### Changed

- Make sure the organization repos a ticket depends on are in the ocean
- Merge main

## 4.8.0 - 2026-10-29

### Changed

- Edit commit messages, merge messages and version increments of all repos in one JSON file in VS Code

## 4.7.2 - 2026-10-19

### Changed

- Mention both streams in the review test

## 4.7.1 - 2026-10-16

## 4.7.0 - 2026-10-14

### Changed

- Report unlocalized dependencies in can commit; localize them in do commit and do push

## 4.6.2 - 2026-10-14

## 4.6.1 - 2026-10-06

### Changed

- Upgrade_dependencies

## 4.6.0 - 2026-10-06

### Changed

- Allow commit messages with a first line of any length

## 4.5.0 - 2026-09-30

### Changed

- do push retries its git network commands (fetch, ls-remote, pull --rebase, lease-protected force push) on transient transport errors via gg_git's GitRetry

## 4.4.0 - 2026-09-30

### Added

- Add --force to gg can commit
- Add --force to gg do commit

## 4.3.0 - 2026-09-23

### Changed

- Hide the publish config do review writes

## 4.2.3 - 2026-09-14

## 4.2.2 - 2026-09-11

### Fixed

- `gg do push` detects an obsolete remote branch against the repository's default branch instead of `origin/main`
- `gg do push` records the commit state anew after the merge of the default branch, so a ticket whose default branch moved on no longer fails the publish with "Not committed yet"

## 4.2.1 - 2026-09-11

### Fixed

- `can review` accepts repositories whose default branch is not `main` or `master`; only a detached HEAD is refused

## 4.2.0 - 2026-09-02

### Changed

- Install the dna_ggsuite DNA

## 4.1.2 - 2026-09-02

### Fixed

- Fix Windows-specific test failures that blocked the review

## 4.1.1 - 2026-08-18

### Changed

- Improve error messages. Add --reeask-version
- Use ggwsm in pipelines

### Fixed

- Fix issues in gg

## 4.1.0 - 2026-08-14

### Changed

- Rework copyright headers

### Fixed

- Cleanup copy right headers. Update to dart 3.13. Auto fixes.
- Cleanup copy right headers. Update to dart 3.13. Auto fixes. Setup quick-check pipeline.

## 4.0.0 - 2026-08-13

## 3.1.1 - 2026-08-11

### Changed

- Provide gg via npm
- Fix shell changes

## 3.1.0 - 2026-08-10

### Changed

- `do commit` proposes a repository's own `nextCommitMessage`, enforces the 60-character first line and records the commit in that repository's `commits`
- `do review` stores the answers per repository and passes the recorded commits as the pull-request description
- Refactor commit messages, version increment

## 3.0.1 - 2026-08-10

### Changed

- Make sure »dart pub upgrade --tighten --major-versions« is called before publishing

## 3.0.0 - 2026-08-10

## 2.3.1 - 2026-08-10

### Fixed

- Various log and color fixes across the gg command output

## 2.3.0 - 2026-08-10

### Changed

- Don't review skipped packages
- Merge origin/main

## 2.2.1 - 2026-08-10

### Removed

- Merge .ticket with ticket.json. Remove usage of .ticket

## 2.2.0 - 2026-08-09

### Changed

- Improve commit behavior
- Move gg commit conventions from gg_git to gg_one_core
- Move the git and process plumbing to gg_git
- Record the doCommit state in system commits again

## 2.1.0 - 2026-08-09

## 2.0.0 - 2026-08-08

### Changed

- Allow to pass custom options to exec of dir commands.

## 1.0.2 - 2026-08-07

### Fixed

- Fix issue with azure URLs
- Fix: The pull request for »dna« was created, but its url could not be read

## 1.0.1 - 2026-08-05

### Changed

- Make pana work: 1.0.0 changelog headings, examples, shorter description

## 1.0.0 - 2026-08-05

### Added

- Initial boilerplate.

### Changed

- Split gg_multi into multiple packages
