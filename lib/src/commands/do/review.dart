// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:path/path.dart' as path;

import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_commit/src/commands/can/review.dart';
import 'package:gg_multi_commit/src/commands/did/review.dart';
import 'package:gg_multi_commit/src/commands/do/push.dart';
import 'package:gg_multi_commit/src/tools/open_in_browser.dart';

/// Command to review all repos in the ticket.
///
/// Reviewing brings the ticket in front of a reviewer:
///
/// 1. `can review` validates that every repo is on a feature branch and
///    committed.
/// 2. `do push` brings every repo onto the remote — merging the main branches
///    into the feature branches on the way (see [DoPushCommand]).
/// 3. The run is **planned** ([PublishPlanner]): which repos does the ticket
///    actually release, and with which version increment and merge message?
/// 4. A pull request is opened (or reused) for each of *those* repos and its
///    url printed — titled with the repo's merge message.
/// 5. The ticket hash is stored as `didReview` in `<ticket>/.gg.json`, so
///    `gg did review` can answer whether the current state was reviewed and
///    `gg do publish` refuses a state that was not.
/// 6. Run from the command line on a terminal, the review offers to open the
///    pull requests in the browser, one tab each — last, so that nothing the
///    review has to record waits for the answer.
///
/// **The recorded hash also skips the run.** A state that was reviewed
/// already is reviewed again by nobody: the second `gg do review` reads the
/// hash as soon as it knows the repos and returns — before the push, the plan
/// and the pull requests — the same short-circuit `gg can commit` and
/// `gg can review` have. `--force` ignores the hash, runs every step and
/// forces `can review` along with it.
///
/// **Why the questions are asked here.** A ticket carries repos that are only
/// part of it because they sit between two changed packages; they are neither
/// released nor worth reviewing. Asking their version increment — as the
/// publish used to — asked about a release that never happens, and opening
/// their pull request sent a reviewer to an empty diff. The plan answers both
/// at once, and its answers are stored in each repository's own
/// `<repo>/.gg/publish_config.json`, so `gg do publish` finds them and asks
/// nothing again. **A recorded answer is not asked for twice**: a review that
/// runs again — because the ticket moved on, or because `--force` says so —
/// reuses what the last one recorded and only asks what is still open.
/// `--reask-version` is how an answer is corrected: it asks every question
/// afresh, with the recorded one pre-selected. The questions of all repos are
/// asked at once, on one sheet in the editor (see [PublishPlanner.plan]);
/// `--no-interactive` asks none of them. It also runs a review the hash
/// would otherwise skip, because a question nobody reaches is a question
/// nobody can correct.
///
/// **A breaking release brings its dependents along.** When the plan gives a
/// repository an increment that leaves the caret range of its last version,
/// every ocean repo between it and a ticket repo depending on it has to be
/// released too — its published constraint cannot take the new version. The
/// review adds those repos (`gg do add transitive for <repo>`, handed over
/// as [AddReposBetween]) and runs steps 2–7 again with them, until no
/// release strands anything. That is what keeps a ticket lean: it holds the
/// repos between only when a release needs them.
///
/// The review does not touch the repos' dependency references: the feature
/// branches keep their local path references. Whoever checks the branch out
/// recreates the whole setup from the ticket's `ticket.json`
/// (`gg do import ticket`) instead of resolving siblings via git references.
class DoReviewCommand extends DirCommand<void> {
  /// Constructor
  DoReviewCommand({
    required super.ggLog,
    super.name = 'review',
    super.description = 'Review all repos of the current ticket',
    CanReviewCommand? canReviewCommand,
    SortedProcessingList? sortedProcessingList,
    DoPushCommand? doPushCommand,
    gg.CreatePullRequest? createPullRequest,
    TicketState? ticketState,
    PublishPlanner? publishPlanner,
    gg.EnsurePublishConfigIgnored? ensureIgnored,
    AddReposBetween? addReposBetween,
    TicketLocalizer? ticketLocalizer,
    OpenInBrowser? openInBrowser,
    gg.HasTerminal? hasTerminal,
  }) : _addBetween = addReposBetween,
       _openInBrowser = openInBrowser ?? OpenInBrowser(),
       _hasTerminal = hasTerminal ?? gg.stdioHasTerminal,
       _ticketLocalizer = ticketLocalizer ?? TicketLocalizer(ggLog: ggLog),
       _canReviewCommand = canReviewCommand ?? CanReviewCommand(ggLog: ggLog),
       _sortedProcessingList =
           sortedProcessingList ?? SortedProcessingList(ggLog: ggLog),
       _doPushCommand = doPushCommand ?? DoPushCommand(ggLog: ggLog),
       _createPullRequest =
           createPullRequest ?? gg.CreatePullRequest(ggLog: ggLog),
       _ticketState = ticketState ?? TicketState(ggLog: ggLog),
       _publishPlanner = publishPlanner ?? PublishPlanner(ggLog: ggLog),
       _ensureIgnored =
           ensureIgnored ?? gg.EnsurePublishConfigIgnored(ggLog: ggLog) {
    _addArgs();
  }

  /// Instance of CanReviewCommand
  final CanReviewCommand _canReviewCommand;

  /// Instance of SortedProcessingList
  final SortedProcessingList _sortedProcessingList;

  /// Merges the main branches into the feature branches and pushes all repos.
  final DoPushCommand _doPushCommand;

  /// Opens the pull request of a repository's feature branch — without the
  /// auto-merge flag, which only `do publish` adds.
  final gg.CreatePullRequest _createPullRequest;

  /// Persists the `didReview` flag in `<ticketDir>/.gg.json`.
  final TicketState _ticketState;

  /// Decides which repos the ticket releases and asks their publish questions.
  final PublishPlanner _publishPlanner;

  /// Lists the files a publish writes beside the release — the publish config
  /// among them — in each repository's `.gitignore`.
  final gg.EnsurePublishConfigIgnored _ensureIgnored;

  /// Adds the repos a breaking release strands; null adds none and only says
  /// which command would.
  final AddReposBetween? _addBetween;

  /// Finds the repos a breaking release strands and adds them with
  /// [_addBetween].
  final TicketLocalizer _ticketLocalizer;

  /// Opens the pull requests in the browser when the user asks for it.
  final OpenInBrowser _openInBrowser;

  /// Whether a user can answer the question to open the pull requests.
  final gg.HasTerminal _hasTerminal;

  @override
  Future<void> exec({
    required Directory directory,
    required GgLog ggLog,
    bool? verbose,
    bool? force,
    bool? reaskVersion,
    bool? interactive,
    Map<String, dynamic> options = const {},
  }) => get(
    directory: directory,
    ggLog: ggLog,
    verbose: verbose,
    force: force,
    reaskVersion: reaskVersion,
    interactive: interactive,
    offerToOpen: true,
  );

  @override
  Future<void> get({
    required Directory directory,
    required GgLog ggLog,
    bool? verbose,
    bool? force,
    bool? reaskVersion,
    bool? interactive,
    bool offerToOpen = false,
  }) async {
    ggLog(cH1('\nPrepare review'));

    verbose ??= argResults?['verbose'] as bool? ?? false;
    // Local `final`s and not `force ??= …`: the flags are read inside the
    // closure of the status printer below, where a mutable variable does not
    // promote to non-null.
    final bool isForced = force ?? argResults?['force'] as bool? ?? false;
    final bool reask =
        reaskVersion ?? argResults?['reask-version'] as bool? ?? false;
    final bool asks =
        interactive ?? !(argResults?['no-interactive'] as bool? ?? false);

    // Step 1: Detect ticket folder -------------------------------------------
    final String ticketPath = WorkspaceUtils.requireTicketPath(
      path.absolute(directory.path),
      ggLog: ggLog,
    );

    final ticketDir = Directory(ticketPath);
    final ticketName = path.basename(ticketDir.path);

    // Step 2: Collect repos in processing order ------------------------------
    var subs = await _sortedProcessingList.get(
      directory: ticketDir,
      ggLog: ggLog,
    );

    if (subs.isEmpty) {
      ggLog(cWarn('⚠️ No repos in this ticket'));
      return;
    }

    // Step 3: Was this very state reviewed already? --------------------------
    // The hash step 9 recorded answers it. Nothing below would change
    // anything — the push has nothing to push, the plan asks what it asked
    // before and the pull requests are open already — so the run ends here.
    // `--reask-version` skips the skip: the question it wants asked lives in
    // step 7, which a short-circuited run never reaches.
    if (!isForced &&
        !reask &&
        await _ticketState.readSuccess(
          ticketDir: ticketDir,
          subs: subs,
          key: DidReviewCommand.stateKey,
        )) {
      ggLog(
        cDetail(
          '\n✓ Already reviewed. Review again with '
          '"${ticketCommand('gg do review --force', ticketDir: ticketDir)}"'
          '.\n',
        ),
      );
      return;
    }

    final GgLog taskLog = verbose ? ggLog : <String>[].add;

    // Steps 4–7 run again while a breaking release brings in new repos.
    final handled = <String>{};
    PublishPlan plan;
    while (true) {
      // Step 4: Can review? ---------------------------------------------------
      await GgStatusPrinter<void>(
        message: 'Can review?',
        ggLog: ggLog,
        dark: true,
      ).run(
        () async => _runCanReview(
          ticketDir: ticketDir,
          ggLog: taskLog,
          errorLog: ggLog,
          force: isForced,
        ),
      );

      // Step 5: Hide what the plan will write ---------------------------------
      // Step 7 writes a `publish_config.json` into every repo it plans, and it
      // does so *after* the push — nothing commits it afterwards. In a repo
      // whose `.gitignore` predates the config/state split the file therefore
      // stays behind as an untracked change, and the next `is committed` check
      // — `do push`, `do publish`, the `.gg/gg.json` state commit — trips over
      // it. Healing the `.gitignore` here, before the push, is what keeps the
      // bootstrap commit from being left unpushed.
      await _hidePublishFiles(subs: subs, ggLog: taskLog);

      // Step 6: Push ----------------------------------------------------------
      // `do push` merges the main branches into the feature branches and
      // brings every repo onto the remote. A merge conflict bubbles up as
      // [MergeConflictException] with the full report; the half-merged
      // working tree survives for the user to resolve.
      await _doPushCommand.exec(
        directory: ticketDir,
        ggLog: ggLog,
        verbose: verbose,
      );

      // Step 7: Plan the release ----------------------------------------------
      // Only now is the state the reviewer will see final: `do push` merged the
      // main branches in and refreshed the dependencies, so only now can the
      // skip check be trusted. The pass decides which repos the ticket releases
      // and asks their version increment and merge message.
      plan = await _planRelease(
        ticketDir: ticketDir,
        subs: subs,
        ggLog: ggLog,
        // A later round asks only the repos it added: what the first one
        // asked again is answered now.
        reask: reask && handled.isEmpty,
        interactive: asks,
      );

      // Step 7b: A breaking release brings its dependents along ---------------
      if (!await _addReposBetweenBreaking(
        ticketDir: ticketDir,
        plan: plan,
        handled: handled,
        ggLog: ggLog,
      )) {
        break;
      }
      subs = await _sortedProcessingList.get(
        directory: ticketDir,
        ggLog: ggLog,
      );
    }

    // Step 8: Open a pull request per released repo and print its url --------
    // Everything is on the remote now, so the work can be reviewed right
    // away instead of only when it is published.
    final urls = await _createPullRequests(
      ticketDir: ticketDir,
      ticketName: ticketName,
      plan: plan,
      ggLog: ggLog,
      taskLog: taskLog,
    );

    // Step 9: Persist the review ---------------------------------------------
    // `gg did review` answers with this hash whether the *current* state was
    // reviewed, and `gg do publish` refuses a state that was not.
    await _ticketState.writeSuccess(
      ticketDir: ticketDir,
      subs: subs,
      key: DidReviewCommand.stateKey,
    );

    // Step 10: Offer to open the pull requests -------------------------------
    // Only a review run from the command line on a terminal asks: a command
    // that runs the review as one of its steps keeps its own flow free of
    // the question, and without a terminal nobody could answer.
    if (offerToOpen && asks && urls.isNotEmpty && _hasTerminal()) {
      await _offerToOpen(urls, ggLog);
    }
  }

  /// Adds the repos between the breaking releases of [plan] and the ticket
  /// repos depending on them; returns whether any was added, which makes the
  /// review run its steps again.
  ///
  /// Throws when a repo between cannot be added — e.g. its ocean copy cannot
  /// be refreshed —, as the publish would refuse the ticket without it.
  ///
  /// A release in [handled] was asked about before: its repos are in the
  /// ticket now, so only a release that turned breaking since — an answer
  /// given for a repo just added — asks again. That is what ends the loop.
  Future<bool> _addReposBetweenBreaking({
    required Directory ticketDir,
    required PublishPlan plan,
    required Set<String> handled,
    required GgLog ggLog,
  }) async {
    final addReposBetween = _addBetween;
    final releases = plan.breaking.difference(handled);
    if (releases.isEmpty) {
      return false;
    }
    handled.addAll(releases);

    final sorted = releases.toList()..sort();
    final names = sorted.join(', ');
    if (addReposBetween == null) {
      // Nobody handed the command over: say what is missing, the publish
      // gate would only name it later.
      ggLog(
        cWarn(
          '⚠️ The release of $names breaks its dependents. Add the repos '
          'between with gg do add transitive for ${sorted.join(' ')}.',
        ),
      );
      return false;
    }
    final added = await _ticketLocalizer.addMissingBetween(
      ticketDir: ticketDir,
      addReposBetween: addReposBetween,
      ggLog: ggLog,
      breaking: releases,
      // A repo that stays missing would stop the publish: stop here instead,
      // before the pull requests are opened.
      strict: true,
    );
    if (added.isEmpty) {
      return false;
    }
    ggLog(addedBetweenMessage(added));
    return true;
  }

  /// Lists the files a publish writes — the answered `publish_config.json`
  /// among them — in every repository's `.gitignore`, before anything is
  /// pushed.
  ///
  /// A repository whose `.gitignore` already names them is not touched and
  /// produces no commit. Nothing here may fail the review: a repository that
  /// cannot be healed — no write permission, a `.gitignore` in a state the
  /// guard rejects — is reported and left alone, because a `.gitignore` entry
  /// is not worth losing a reviewable push over. The publish repeats the same
  /// call before it writes, so an unhealed repository gets a second chance.
  Future<void> _hidePublishFiles({
    required List<Node> subs,
    required GgLog ggLog,
  }) async {
    for (final node in subs) {
      try {
        await _ensureIgnored.ensure(directory: node.directory);
      } catch (e) {
        ggLog(cWarn('⚠️ Could not update .gitignore of ${node.name}: $e'));
      }
    }
  }

  /// Plans what the ticket releases and stores the answers for the publish.
  ///
  /// Each repository's `publish_config.json` is read back first, and what it
  /// records is **not asked again**: a review that runs a second time —
  /// because the ticket moved on — asks only the repositories whose version
  /// increment or merge message is still open. Being asked the same version
  /// increment on every review is what made the question feel like a toll on
  /// the flow. [reask] asks all of them again, with the recorded answer
  /// pre-selected, because a choice made earlier has to stay correctable.
  /// A repository still carrying the progress of an unfinished publish is
  /// left exactly as it is: its answers are used, nothing is asked and
  /// nothing is written, because overwriting it would strand the `--continue`
  /// that is supposed to finish that run.
  ///
  /// Nothing here may fail the review: the push already succeeded, and a
  /// plan that cannot be made is one the publish makes later.
  Future<PublishPlan> _planRelease({
    required Directory ticketDir,
    required List<Node> subs,
    required GgLog ggLog,
    required bool reask,
    required bool interactive,
  }) async {
    final unfinishedPublish = anyRepoHasStatus(
      repoDirs: subs.map((node) => node.directory),
      ticketDir: ticketDir,
    );
    if (unfinishedPublish) {
      ggLog(
        cWarn(
          '⚠️ An unfinished publish is in progress — leaving the publish '
          'configuration untouched. Finish it with '
          '"${ticketCommand('gg do publish --continue', ticketDir: ticketDir)}"'
          '.',
        ),
      );
    }

    Future<PublishPlan> plan({required bool ask}) => _publishPlanner.plan(
      ticketDir: ticketDir,
      subs: subs,
      ggLog: ggLog,
      // A recorded answer is reused; only `--reask-version` asks it again,
      // with the recorded one pre-selected — that is how an answer is
      // corrected. A `--force` alone re-runs the review, not the questions.
      reconfigure: reask,
      // A review is not a release: it never forces one, and it never fails
      // for a question a headless run cannot answer — `do publish` asks it.
      ask: ask,
      // --no-interactive asks nothing: a merge message takes its default,
      // an open increment is left to `do publish`.
      interactive: interactive,
      requireAnswers: false,
      wording: PublishPlanWording.review,
    );

    final PublishPlan answered;
    try {
      answered = await plan(ask: !unfinishedPublish);
    } catch (e) {
      // The questions failed — an editor that crashed, a prompt that broke.
      // The pull requests are still worth opening: plan once more without
      // asking, and leave the answers to `do publish`.
      ggLog(
        cWarn(
          '⚠️ Could not ask the publish questions — `gg do publish` asks '
          'them: $e',
        ),
      );
      return plan(ask: false);
    }

    if (!unfinishedPublish && answered.anyPublishes) {
      // A merge message nobody gave is not recorded: `do publish` derives
      // the same default itself, and its `-m` must still win over it.
      await answered.save(keepDefaultedMessages: false);
    }

    return answered;
  }

  /// Opens — or reuses — the pull request of every repo the ticket **releases**
  /// and prints its url, so a reviewer can be pointed at it immediately. The
  /// printed url links directly to the **changes** of the pull request — see
  /// [_changesUrl] — because looking at the diff is what a review starts
  /// with.
  ///
  /// A repo the plan leaves unpublished gets **no pull request**: it carries
  /// no change of its own — it is in the ticket because it sits between two
  /// changed packages — so a reviewer would land on an empty diff.
  ///
  /// The title is the repo's merge message, the very text that will describe
  /// the change when it lands; the ticket description and finally the ticket
  /// name stand in when the plan has none. The description lists the commits
  /// the ticket made in that repository, as recorded in its
  /// `publish_config.json`. An already open pull request keeps what it has.
  ///
  /// The pull requests are created **without** the auto-merge flag: the
  /// ticket is under review, not ready to land. `gg do publish` reuses them
  /// and sets auto-merge when the release is complete.
  ///
  /// Returns the printed urls. The pull requests are **not** opened in the
  /// browser on their own — see [_offerToOpen].
  ///
  /// A repo whose pull request cannot be opened does **not** fail the review:
  /// the push has succeeded already, and the branch is on the remote either
  /// way. The reason is reported and the remaining repos are still processed.
  Future<List<String>> _createPullRequests({
    required Directory ticketDir,
    required String ticketName,
    required PublishPlan plan,
    required GgLog ggLog,
    required GgLog taskLog,
  }) async {
    // The ticket description is what the ticket is about, so it is the
    // fallback pull-request title — the same default `do commit` uses for its
    // commit message. Without one the ticket (and branch) name is left.
    final fallbackMessage = readTicketDescription(ticketDir) ?? ticketName;

    final released = plan.entries.where((entry) => entry.publishes).toList();
    if (released.isEmpty) {
      ggLog(
        cDetail(
          '\nNo pull requests — the ticket releases nothing. Every repo is '
          'already published.',
        ),
      );
      return const [];
    }

    final urls = <String, String>{};
    final failures = <String, String>{};

    // Collected first, printed afterwards: the status printer overwrites its
    // own line, so nothing may be logged while it runs.
    //
    // Every pull request belongs to a repository of its own, so they are
    // created side by side and reported in the order of the repos — ten at
    // a time (GgParallelism.pullRequests). A provider counts the requests
    // that create something per client, per minute and per hour, and locks
    // a client out that sends more: the command that creates a pull request
    // keeps that count for the whole process and waits when it is used up.
    // A request that is turned away all the same is repeated after a wait.
    await GgStatusPrinter<void>(
      message: 'Creating pull requests',
      ggLog: ggLog,
      dark: true,
    ).run(() async {
      final results = await gg.runInParallel<({String? url, String? failure})>(
        count: released.length,
        maxParallel: gg.GgParallelism.pullRequests,
        ggLog: taskLog,
        task: (index, taskLog) async {
          final entry = released[index];
          try {
            final url = await _createPullRequest.get(
              directory: entry.directory,
              ggLog: taskLog,
              message: entry.mergeMessage ?? fallbackMessage,
              body: entry.pullRequestBody,
            );
            return (url: url, failure: null);
          } catch (e) {
            return (url: null, failure: _reason(e));
          }
        },
      );

      for (var i = 0; i < released.length; i++) {
        final (:url, :failure) = results[i];
        if (url != null) {
          urls[released[i].name] = _changesUrl(url);
        }
        if (failure != null) {
          failures[released[i].name] = failure;
        }
      }
    });

    if (urls.isNotEmpty) {
      ggLog(cAction('\n✓ Please open and review:'));
      for (final entry in urls.entries) {
        ggLog('  ${cPath(entry.value)}');
      }
      ggLog('\n');
    }

    for (final entry in failures.entries) {
      // The reason comes last: it is an error message of its own and brings
      // its own final period, so nothing may be appended behind it.
      ggLog(
        cWarn(
          'No pull request for ${entry.key}. Create it manually, or run '
          '"${ticketCommand('gg do review', ticketDir: ticketDir)}" again. '
          'Reason: ${entry.value}',
        ),
      );
    }

    return urls.values.toList();
  }

  /// Asks whether the [urls] are opened in the browser and opens each of them
  /// in a tab of its own when the user says so.
  ///
  /// Neither a prompt that breaks nor a browser that cannot be started fails
  /// the review: it is recorded already, and the urls are printed.
  Future<void> _offerToOpen(List<String> urls, GgLog ggLog) async {
    final count = urls.length;
    try {
      final choice = await gg.GgPrompts.current.select(
        prompt: 'Open the pull requests?',
        options: [
          'Open $count ${count == 1 ? 'PR' : 'PRs'} in Browser',
          'Skip',
        ],
      );
      if (choice == 0) {
        await _openInBrowser.open(urls);
      }
    } catch (e) {
      ggLog(cWarn('⚠️ Could not open the pull requests: ${_reason(e)}'));
    }
  }

  /// The message of [error] as it is shown to the user: the `Exception: `
  /// prefix `toString` prepends says nothing the sentence around it does not
  /// already say.
  String _reason(Object error) =>
      error.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');

  /// Returns [url] pointing directly at the changes of the pull request, so
  /// the reviewer lands on the diff instead of the conversation.
  ///
  /// GitHub appends `/changes` (`…/pull/59` → `…/pull/59/changes`), Azure
  /// DevOps selects the Files tab via `?_a=files`. Urls of other providers
  /// are printed untouched.
  String _changesUrl(String url) {
    if (url.startsWith('https://github.com/')) {
      return '$url/changes';
    }
    // Azure DevOps pull request urls end in `/pullrequest/<id>`.
    if (url.contains('/pullrequest/')) {
      return '$url?_a=files';
    }
    return url;
  }

  /// Executes `gg_multi can review` for the given ticket directory.
  ///
  /// [force] is handed on: a forced review re-runs the checks even when their
  /// own cached success still matches.
  Future<void> _runCanReview({
    required Directory ticketDir,
    required GgLog ggLog,
    required GgLog errorLog,
    required bool force,
  }) async {
    try {
      await _canReviewCommand.exec(
        directory: ticketDir,
        ggLog: ggLog,
        force: force,
      );
    } catch (e) {
      errorLog(cError('${(e as dynamic).message}'));
      rethrow;
    }
  }

  /// Adds command line arguments for this command.
  void _addArgs() {
    argParser.addFlag(
      'verbose',
      abbr: 'v',
      help: 'Show detailed log output.',
      defaultsTo: false,
      negatable: true,
    );
    argParser.addFlag(
      'force',
      abbr: 'f',
      negatable: false,
      help: 'Review again even if the current state was reviewed before.',
      defaultsTo: false,
    );
    argParser.addFlag(
      'reask-version',
      negatable: false,
      help: 'Ask the version increment and merge message again.',
      defaultsTo: false,
    );
    argParser.addFlag(
      'no-interactive',
      negatable: false,
      help:
          'Ask nothing: keep the recorded answers, take the ticket '
          'description as merge message.',
      defaultsTo: false,
    );
  }
}

/// Mock for [DoReviewCommand]
class MockDoReviewCommand extends MockDirCommand<void>
    implements DoReviewCommand {}
