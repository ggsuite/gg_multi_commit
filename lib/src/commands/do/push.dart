// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_console_colors/gg_console_colors.dart';
import 'package:gg_lang/gg_lang.dart';
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_git/gg_git.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_one_commit/gg_one_commit.dart' show DoUpgradeDeps;
import 'package:gg_publish/gg_publish.dart' as gg_publish;
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:path/path.dart' as path;

import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_commit/src/commands/can/commit.dart';
import 'package:gg_multi_commit/src/commands/do/upgrade/deps.dart';

/// Thrown when merging the default branch into a feature branch ends in
/// conflicts.
///
/// The conflicts are deliberately left in the working tree so the user can
/// resolve them; the message therefore carries the full report — conflicting
/// files and the command to continue with — because the callers (`do review`,
/// `do publish`) let it bubble up to the top-level error output.
class MergeConflictException implements Exception {
  /// Constructor
  MergeConflictException(this.message);

  /// The error message.
  final String message;

  @override
  String toString() => message;
}

/// Command to push changes across all repositories in the current ticket.
///
/// Pushing is what brings the ticket onto the remote, so everything that has
/// to happen before the remote sees the branches lives here:
///
/// 1. All repos must be committed (checked via gg_git's `IsCommitted`).
/// 2. The remote default branch is merged into every feature branch, so the
///    pushed state always contains the current default branch.
/// 3. References the merge left unlocalized (a new edge between two ticket
///    repos) are localized and committed as `#gg:` commits. The ocean repos
///    between a ticket repo and a recorded release that breaks its
///    dependents — the merge may just have put one there — are added to the
///    ticket with [AddReposBetween], when it is handed over, and pushed
///    along; without it, step 5 only warns about them.
/// 4. Only with `--upgrade`: the dependencies of every repo are upgraded
///    (»dart pub upgrade [--major-versions] --tighten«). A push upgrades
///    nothing by default — new versions of the dependencies arrive through
///    maintenance, so a push changes only what the merge of the default
///    branch brought in.
/// 5. `gg can commit` re-verifies every repo — the merge (and an upgrade)
///    bring in changes, so the checks only make sense after them. Their
///    output stays visible on the command line.
/// 6. What the merge's `pub get` or an upgrade changed is recorded as a
///    `#gg:` system commit (no CHANGELOG entry).
/// 7. Commits that already exist on the remote feature branch are integrated
///    (`git pull --rebase`; an obsolete leftover branch of an already merged
///    ticket is replaced instead — see [_remoteBranchIsObsolete]), and every
///    repo is pushed via gg_one's `gg do push`.
/// 8. The ticket hash is stored as `doPush` in `<ticket>/.gg.json`.
///
/// **A state that was pushed already is skipped.** Step 8's hash is read
/// before step 1, so a second `gg do push` on an unchanged ticket returns
/// right away instead of merging the default branch, upgrading and
/// verifying again — the
/// same short-circuit `gg can commit` has. `--force` ignores the hash and
/// runs everything; `--git-force` is what force-pushes.
///
/// `gg do review` runs this automatically before it opens the pull requests.
class DoPushCommand extends DirCommand<void> {
  /// Constructor
  DoPushCommand({
    required super.ggLog,
    super.name = 'push',
    super.description =
        'Merge the default branch into the ticket repos and push them',
    gg.DoPush? ggDoPush,
    gg.GgSystemCommit? systemCommit,
    IsCommitted? isCommitted,
    UpgradeDepsCommand? upgradeDependencies,
    CanCommitCommand? canCommit,
    SortedProcessingList? sortedProcessingList,
    ProcessRunner? processRunner,
    gg_publish.MainBranch? mainBranch,
    TicketState? ticketState,
    gg.GgState? ggState,
    TicketLocalizer? ticketLocalizer,
    AddReposBetween? addReposBetween,
    this._gitRetry = const GitRetry(),
  }) : _addBetween = addReposBetween,
       _ticketLocalizer = ticketLocalizer ?? TicketLocalizer(ggLog: ggLog),
       _ticketState = ticketState ?? TicketState(ggLog: ggLog),
       _ggState = ggState ?? gg.GgState(ggLog: ggLog),
       _ggDoPush = ggDoPush ?? gg.DoPush(ggLog: ggLog),
       _systemCommit = systemCommit ?? gg.GgSystemCommit(ggLog: ggLog),
       _isCommitted = isCommitted ?? IsCommitted(ggLog: ggLog),
       _upgradeDependencies =
           upgradeDependencies ?? UpgradeDepsCommand(ggLog: ggLog),
       _canCommit = canCommit ?? CanCommitCommand(ggLog: ggLog),
       _sortedProcessingList =
           sortedProcessingList ?? SortedProcessingList(ggLog: ggLog),
       _processRunner = processRunner ?? defaultProcessRunner,
       _mainBranch = mainBranch ?? gg_publish.MainBranch(ggLog: ggLog) {
    _addArgs();
  }

  /// State key used to persist the successful push in `<ticketDir>/.gg.json`.
  static const String stateKey = 'doPush';

  /// Caches successful runs at ticket level.
  final TicketState _ticketState;

  /// Localizes the references a merged default branch brought in.
  final TicketLocalizer _ticketLocalizer;

  /// Adds the repos a breaking release strands; null adds none.
  final AddReposBetween? _addBetween;

  /// Instance of gg DoPush to perform the push action
  final gg.DoPush _ggDoPush;

  /// Records the changes of the upgrade phase as a `#gg:` system commit.
  final gg.GgSystemCommit _systemCommit;

  /// The per-repo state behind `gg did commit` — recorded anew after the
  /// merge changed a tree that is otherwise clean.
  final gg.GgState _ggState;

  /// Checks whether everything in a repository is committed.
  final IsCommitted _isCommitted;

  /// Upgrades the dependencies of every ticket repo.
  final UpgradeDepsCommand _upgradeDependencies;

  /// Re-verifies every repo after the merge and upgrade phases.
  final CanCommitCommand _canCommit;

  /// Sorted processing of repositories within a ticket
  final SortedProcessingList _sortedProcessingList;

  /// Runs git commands (merge, fetch, integrate).
  final ProcessRunner _processRunner;

  /// Retries a git network command the remote dropped.
  final GitRetry _gitRetry;

  /// Detects the name of a repository's default branch — what the remote
  /// declares as `origin/HEAD`, else `main`/`master`.
  final gg_publish.MainBranch _mainBranch;

  @override
  Future<void> exec({
    required Directory directory,
    required GgLog ggLog,
    bool? force,
    bool? gitForce,
    bool? verbose,
    bool? majorVersions,
    bool? upgrade,
    Map<String, dynamic> options = const {},
  }) => get(
    directory: directory,
    ggLog: ggLog,
    force: force,
    gitForce: gitForce,
    verbose: verbose,
    majorVersions: majorVersions,
    upgrade: upgrade,
  );

  @override
  Future<void> get({
    required Directory directory,
    required GgLog ggLog,
    bool? force,
    bool? gitForce,
    bool? verbose,
    bool? majorVersions,
    bool? upgrade,
  }) async {
    // Read the flags from CLI if not provided programmatically. [force]
    // bypasses the recorded state, [gitForce] force-pushes — two different
    // things, so they are two different flags.
    verbose ??= argResults?['verbose'] as bool? ?? false;
    force ??= argResults?['force'] as bool? ?? false;
    gitForce ??= argResults?['git-force'] as bool? ?? false;
    majorVersions ??= _majorVersionsFromArgs;
    upgrade ??= argResults?['upgrade'] as bool? ?? false;

    // Detect if we are inside a ticket folder
    final String ticketPath = WorkspaceUtils.requireTicketPath(
      path.absolute(directory.path),
      ggLog: ggLog,
    );

    final ticketDir = Directory(ticketPath);

    // Collect all repository directories
    // in the ticket using SortedProcessingList
    var nodes = await _sortedProcessingList.get(
      directory: ticketDir,
      ggLog: ggLog,
    );

    if (nodes.isEmpty) {
      ggLog(cWarn('⚠️ No repos in this ticket'));
      return;
    }

    // Was this very state pushed already? -----------------------------------
    // Nothing below would change anything: the tree is the one the last push
    // left on the remote, so the merge, the upgrade and the checks would all
    // reach the same result again.
    if (!force &&
        await _ticketState.readSuccess(
          ticketDir: ticketDir,
          subs: nodes,
          key: stateKey,
        )) {
      ggLog(
        cDetail(
          '\n✓ Already pushed. Push again with '
          '"${ticketCommand('gg do push --force', ticketDir: ticketDir)}".\n',
        ),
      );
      return;
    }

    // List repositories that will be pushed ---------------------------------
    final repoNames = nodes
        .map((node) => path.basename(node.directory.path))
        .toList();

    // Only the output of `gg do push` per repo is verbose. The repo headers
    // and the summary are what the user needs either way, so they go to
    // ggLog — a taskLog for all of it would swallow them without --verbose.
    final GgLog taskLog = verbose ? ggLog : <String>[].add;

    ggLog(cH1('\nPushing ...'));
    for (final name in repoNames) {
      ggLog(cDetail(' - $name'));
    }

    // Merging mutates the repos, so nothing may be dirty: a merge into a
    // repo with uncommitted changes can fail halfway or sweep the changes
    // into the merge commit.
    await GgStatusPrinter<void>(
      message: 'Uncommitted changes?',
      ggLog: ggLog,
      dark: true,
    ).run(
      () async => _checkUncommittedChanges(
        ticketDir: ticketDir,
        nodes: nodes,
        ggLog: taskLog,
      ),
    );

    // Merge the remote default branch into every feature branch, so the
    // pushed state always contains the current default branch. No repo is
    // pushed unless every repo merged cleanly.
    await GgStatusPrinter<void>(
      message: 'Merging the default branch into the feature branches',
      ggLog: ggLog,
      dark: true,
    ).run(
      () async => _mergeMainIntoRepos(
        ticketDir: ticketDir,
        nodes: nodes,
        ggLog: taskLog,
        errorLog: ggLog,
      ),
    );

    // A merged default branch can bring in a new edge between ticket repos.
    // Silent when in sync; a status line would overwrite what it reports.
    // Missing repos are added below or left to `can commit`, which warns.
    await _ticketLocalizer.localizeUnlocalized(
      ticketDir: ticketDir,
      repos: nodes,
      ggLog: ggLog,
      warnMissingRepos: false,
    );

    // A breaking release brings the repos between into the ticket — the
    // merge may just have put one there. They are copied from the refreshed
    // ocean, so they need no merge; everything below includes them.
    if ((await _ticketLocalizer.addMissingBetween(
      ticketDir: ticketDir,
      addReposBetween: _addBetween,
      ggLog: ggLog,
    )).isNotEmpty) {
      nodes = await _sortedProcessingList.get(
        directory: ticketDir,
        ggLog: ggLog,
      );
    }

    // The merge brings the manifests of the default branch into the feature
    // branches, so
    // the resolved dependencies of every repo can be outdated now. Resolve
    // them again before the upgrade runs — a stale `pubspec.lock` would
    // otherwise make the resolution below start from broken state.
    await GgStatusPrinter<void>(
      message: 'Running dart pub get',
      ggLog: ggLog,
      dark: true,
    ).run(() async => _pubGet(nodes: nodes, ggLog: taskLog));

    // Upgrade the dependencies of every repo — only when asked for with
    // `--upgrade`: new versions arrive through maintenance, not through a
    // push. The output stays visible — the user must see what the upgrade
    // changed.
    if (upgrade) {
      await _upgradeDependencies.exec(
        directory: ticketDir,
        ggLog: ggLog,
        majorVersions: majorVersions,
      );
    }

    // Re-verify every repo after merge + upgrade — the checks only make
    // sense after those changes came in. The output stays visible.
    await _canCommit.exec(directory: ticketDir, ggLog: ggLog);

    // Record what the resolution or the upgrade changed as a »#gg:« system
    // commit.
    await GgStatusPrinter<void>(
      message: upgrade
          ? 'Committing upgrade changes'
          : 'Committing the resolved dependencies',
      ggLog: ggLog,
      dark: true,
    ).run(
      () async => _commitUpgradeChanges(
        nodes: nodes,
        ggLog: taskLog,
        majorVersions: majorVersions,
        upgrade: upgrade!,
      ),
    );

    await _pushingRepos(
      nodes: nodes,
      ggLog: ggLog,
      verbose: verbose,
      gitForce: gitForce,
    );

    // Persist the push so the next invocation can short-circuit. Written
    // last and from the state the flow leaves behind — the merge, the
    // upgrade and its system commit all changed the tree, and it is *that*
    // state which is now on the remote.
    await _ticketState.writeSuccess(
      ticketDir: ticketDir,
      subs: nodes,
      key: stateKey,
    );
  }

  // ...........................................................................
  /// --[no-]major-versions when it was given on the command line, else null:
  /// then the `.gg/gg_rc` of each repository decides.
  bool? get _majorVersionsFromArgs {
    final args = argResults;
    if (args == null || !args.wasParsed('major-versions')) {
      return null;
    }
    return args['major-versions'] as bool;
  }

  // ...........................................................................
  /// Commits the changes the upgrade phase left behind as a gg system
  /// commit — »#gg: dart pub upgrade …« with no CHANGELOG entry.
  Future<void> _commitUpgradeChanges({
    required List<Node> nodes,
    required GgLog ggLog,
    required bool? majorVersions,
    required bool upgrade,
  }) async {
    // Without the upgrade phase only the post-merge `pub get` can have
    // changed something — name the commit after what actually ran. Whether
    // the upgrade crossed majors is decided per repository: the flag when it
    // was given, else the repository's .gg/gg_rc.
    String messageFor(Node repo) {
      final repoDir = repo.directory;
      // Nothing resolves in a repo without a manifest: gg's files changed.
      if (repo.isGitOnly) {
        return ggUpdatedFilesCommitMessage;
      }
      if (!upgrade) {
        return '${gg.ggCommitPrefix}dart pub get';
      }
      final majors = DoUpgradeDeps.effectiveMajorVersions(
        repoDir,
        explicit: majorVersions,
      );
      return '${gg.ggCommitPrefix}dart pub upgrade '
          '${majors ? '--major-versions ' : ''}--tighten';
    }

    // A commit touches its own repo only: the repos are committed at the
    // same time.
    await gg.runInParallel<void>(
      count: nodes.length,
      maxParallel: gg.GgParallelism.light,
      ggLog: ggLog,
      task: (index, ggLog) async {
        final repoDir = nodes[index].directory;
        final isCommitted = await _isCommitted.get(
          directory: repoDir,
          ggLog: ggLog,
        );
        if (isCommitted) {
          // The merge of the default branch leaves the tree clean but
          // changed: the recorded »everything is committed« hash no longer
          // matches, and `can merge` and `can publish` would refuse the repo
          // right after this push with »Not committed yet«. `can commit`
          // verified the merged tree a moment ago, so record it. A hash that
          // still matches is left alone.
          await _ggState.writeSuccess(
            directory: repoDir,
            key: gg.GgState.doCommitKey,
          );
          return;
        }
        // A system commit, not »gg do commit«: it must contain gg's own
        // files only. Anything else the user left dirty is saved in its own,
        // prefix-less commit first — the ticket description names it.
        await _systemCommit.commit(
          directory: repoDir,
          ggLog: ggLog,
          message: messageFor(nodes[index]),
          userCommitMessage: gg.readTicketDescriptionForRepo,
          // The upgrade tightened the constraints in pubspec.yaml, so the
          // recorded »everything is committed« hash is stale — and
          // `can merge` reads it through `did commit` right after this push.
          stateKey: gg.GgState.doCommitKey,
        );
      },
    );
  }

  // ...........................................................................
  /// Runs `dart pub get` (`flutter pub get` in a Flutter repo) in all [nodes].
  ///
  /// A repo without a `pubspec.yaml` — a pure TypeScript package — has no Dart
  /// dependencies to resolve and is skipped. A failure is reported and fails
  /// the push: an unresolvable dependency after the merge is exactly what the
  /// user has to fix before the branch reaches the remote.
  ///
  /// Several repos resolve at the same time where that is safe, see
  /// gg_multi_core's `runInstalls`; the lines still follow the order of
  /// [nodes].
  Future<void> _pubGet({required List<Node> nodes, required GgLog ggLog}) =>
      runInstalls<void>(
        dirs: <Directory>[
          for (final repo in nodes)
            if (checkProjectType(repo.directory).isDartFamily) repo.directory,
        ],
        ggLog: ggLog,
        install: (repoDir, ggLog) async {
          final repoName = path.basename(repoDir.path);
          final type = checkProjectType(repoDir);
          final executable = type == ProjectType.flutter ? 'flutter' : 'dart';
          final result = await _processRunner(executable, <String>[
            'pub',
            'get',
          ], workingDirectory: repoDir.path);

          if (result.exitCode != 0) {
            final stderrStr = result.stderr?.toString() ?? '';
            final stdoutStr = result.stdout?.toString() ?? '';
            throw Exception(
              cError(
                '"$executable pub get" failed in $repoName: '
                '${stderrStr.isNotEmpty ? stderrStr : stdoutStr}',
              ),
            );
          }

          ggLog(cDetail('✓ Resolved dependencies of $repoName'));
        },
      );

  // ...........................................................................
  /// Throws when one of the [nodes] has uncommitted changes.
  Future<void> _checkUncommittedChanges({
    required Directory ticketDir,
    required List<Node> nodes,
    required GgLog ggLog,
  }) async {
    // Read-only and per repo: the repos are asked at the same time.
    final isCommitted = await gg.runInParallel<bool>(
      count: nodes.length,
      maxParallel: gg.GgParallelism.light,
      ggLog: ggLog,
      task: (index, ggLog) =>
          _isCommitted.get(directory: nodes[index].directory, ggLog: ggLog),
    );
    final uncommitted = <String>[
      for (var i = 0; i < nodes.length; i++)
        if (!isCommitted[i]) path.basename(nodes[i].directory.path),
    ];
    if (uncommitted.isNotEmpty) {
      ggLog(cWarn('Uncommitted changes in'));
      for (final name in uncommitted) {
        ggLog(cDetail(' - $name'));
      }
      throw Exception(
        cError('Uncommitted changes in ${uncommitted.join(', ')}. ') +
            cAction('Please run ') +
            cCmd(ticketCommand('gg do commit', ticketDir: ticketDir)) +
            cAction(' first.'),
      );
    }
  }

  // ...........................................................................
  /// Merges `origin/<main>` into the current branch of all [nodes].
  ///
  /// `<main>` is the repo's detected default branch (`origin/HEAD`, else
  /// `main`/`master`); a repo without one has nothing to integrate and is
  /// skipped.
  Future<void> _mergeMainIntoRepos({
    required Directory ticketDir,
    required List<Node> nodes,
    required GgLog ggLog,
    required GgLog errorLog,
  }) async {
    // Make sure `origin/<main>` points to the remote's current default
    // branch. Without this the merges below would silently merge a stale
    // one. Fetching is what takes time here, and the fetch of one repo
    // needs nothing of another: all repos fetch at the same time. The
    // merges follow one by one — the first that fails ends the run.
    final fetches = await gg.runInParallel<_MainBranchFetch>(
      count: nodes.length,
      maxParallel: gg.GgParallelism.network,
      ggLog: ggLog,
      task: (index, _) async {
        final repoDir = nodes[index].directory;
        final mainBranch = await _mainBranchName(repoDir);
        if (mainBranch == null) {
          return const _MainBranchFetch(null);
        }
        try {
          await _runGitNetwork(<String>[
            'fetch',
            'origin',
            mainBranch,
          ], repoDir: repoDir);
          return _MainBranchFetch(mainBranch);
        } catch (e) {
          // Reported where the merge of this repo would have followed.
          return _MainBranchFetch(mainBranch, error: e);
        }
      },
    );

    for (var i = 0; i < nodes.length; i++) {
      final repoDir = nodes[i].directory;
      final repoName = path.basename(repoDir.path);

      final mainBranch = fetches[i].mainBranch;
      if (mainBranch == null) {
        ggLog(cDetail('✓ $repoName has no default branch — nothing to merge'));
        continue;
      }

      try {
        final fetchError = fetches[i].error;
        if (fetchError != null) {
          throw fetchError;
        }

        final result = await _processRunner('git', <String>[
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/$mainBranch into the feature branch',
          'origin/$mainBranch',
        ], workingDirectory: repoDir.path);

        if (result.exitCode != 0) {
          final stderrStr = result.stderr?.toString() ?? '';
          final stdoutStr = result.stdout?.toString() ?? '';
          final errMsg = stderrStr.isNotEmpty ? stderrStr : stdoutStr;

          // Conflicts are not an error the push can fix — the merge stays in
          // the working tree and the user resolves it. The exception carries
          // the full report because the callers let it bubble to the
          // top-level error output.
          final conflicts = await _conflictingFiles(repoDir);
          if (conflicts.isNotEmpty) {
            throw MergeConflictException(
              _mergeConflictReport(
                ticketDir: ticketDir,
                repoName: repoName,
                mainBranch: mainBranch,
                conflicts: conflicts,
              ),
            );
          }

          // Any other failure happens before the merge touched the tree —
          // end a possibly half-started merge and report.
          await _runGit(
            <String>['merge', '--abort'],
            repoDir: repoDir,
            allowFailure: true,
          );
          throw Exception(cError(errMsg));
        }

        ggLog(cDetail('✓ Merged $mainBranch into $repoName'));
      } on MergeConflictException {
        rethrow;
      } catch (e) {
        // The reason is printed once, right under the repo it belongs to.
        errorLog(
          [
            cDetail('✗ Failed to merge $mainBranch into $repoName'),
            cError(rmControls('$e')),
          ].join('\n'),
        );
        throw Exception(cDetail('Failed to merge the default branch.'));
      }
    }
  }

  // ...........................................................................
  /// The name of the default branch of [repoDir] — what the remote declares
  /// as `origin/HEAD`, else `main`/`master` — or null when the repository has
  /// none.
  Future<String?> _mainBranchName(Directory repoDir) async {
    try {
      return await _mainBranch.get(directory: repoDir, ggLog: <String>[].add);
    } catch (_) {
      return null;
    }
  }

  // ...........................................................................
  /// The report a merge conflict aborts the push with: the conflicting files
  /// and the command to continue with after resolving them.
  String _mergeConflictReport({
    required Directory ticketDir,
    required String repoName,
    required String mainBranch,
    required List<String> conflicts,
  }) => [
    cError('Merging origin/$mainBranch into $repoName produced conflicts:'),
    for (final file in conflicts) cPath(' - $repoName/$file'),
    cAction('Please resolve the conflicts. Then execute: ') +
        cCmd(
          ticketCommand(
            "gg do commit -m 'Merge $mainBranch' --no-log",
            ticketDir: ticketDir,
          ),
        ),
  ].join('\n');

  // ...........................................................................
  /// Returns the files [repoDir] currently has merge conflicts in.
  Future<List<String>> _conflictingFiles(Directory repoDir) async {
    final out = await _runGit(
      <String>['diff', '--name-only', '--diff-filter=U'],
      repoDir: repoDir,
      allowFailure: true,
    );
    return out
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
  }

  // ...........................................................................
  /// Returns the current branch of [repoDir] — the literal `HEAD` when the
  /// repository is in detached HEAD state.
  Future<String> _currentBranch(Directory repoDir) =>
      _runGit(<String>['rev-parse', '--abbrev-ref', 'HEAD'], repoDir: repoDir);

  // ...........................................................................
  /// Runs git with [args] in [repoDir] and returns the trimmed stdout.
  /// Delegates to the shared [runGit] so `do push` and
  /// `do publish` use one git runner. See there for [allowFailure].
  Future<String> _runGit(
    List<String> args, {
    required Directory repoDir,
    bool allowFailure = false,
  }) => runGit(
    _processRunner,
    args,
    repoDir: repoDir,
    allowFailure: allowFailure,
  );

  // ...........................................................................
  /// Runs a git network command (fetch, pull, push, ls-remote) in [repoDir]
  /// and returns its result — the caller decides what a failure means. A
  /// connection the remote drops is retried.
  Future<ProcessResult> _runGitNetwork(
    List<String> args, {
    required Directory repoDir,
  }) => _gitRetry.run(
    () => _processRunner('git', args, workingDirectory: repoDir.path),
    ggLog: ggLog,
    description: 'git ${args.join(' ')}',
  );

  // ...........................................................................
  /// Integrates the remote feature branch and pushes every repo, collecting
  /// the repos that failed instead of stopping at the first one.
  Future<void> _pushingRepos({
    required List<Node> nodes,
    required GgLog ggLog,
    required bool verbose,
    required bool gitForce,
  }) async {
    // The reason is printed once, right under the repo it belongs to. The
    // summary and the exception only name the repos — repeating a multi-line
    // git error three times buries it.
    //
    // A push talks to the remote of its own repo only: several repos push
    // at the same time — a few, however many repos there are and however
    // large the machine is, because a host limits what one client may send
    // (see GgParallelism.pushes). Their output still follows the order of
    // the repos.
    final failures = await gg.runInParallel<String?>(
      count: nodes.length,
      maxParallel: gg.GgParallelism.pushes,
      ggLog: ggLog,
      task: (index, ggLog) async {
        final repoDir = nodes[index].directory;
        final repoName = path.basename(repoDir.path);
        // The details of a repo go where its other lines go — or nowhere.
        final GgLog taskLog = verbose ? ggLog : <String>[].add;

        ggLog('\n${cH1(repoName)}');

        try {
          // Integrate commits that already reached the remote feature
          // branch — e.g. pushed from another machine — so the push below
          // cannot be rejected as non-fast-forward.
          final branch = await _currentBranch(repoDir);
          if (branch != 'HEAD') {
            await _integrateRemoteBranch(
              repoDir: repoDir,
              repoName: repoName,
              branch: branch,
              ggLog: taskLog,
              errorLog: ggLog,
            );
          }

          await _ggDoPush.exec(
            directory: repoDir,
            ggLog: taskLog,
            force: gitForce,
          );
          ggLog(cDetail('✓ Pushed'));
          return null;
        } catch (e) {
          ggLog(
            [
              cDetail('✗ Failed to push'),
              cError(rmControls('${(e as dynamic).message}')),
            ].join('\n'),
          );
          return repoName;
        }
      },
    );
    final failedRepos = failures.nonNulls.toList();

    // Summarize the results ----------------------------------------------
    if (failedRepos.isEmpty) {
      ggLog('\nAll repos pushed\n');
      return;
    } else {
      ggLog(cAction('\nPlease fix the issues above.\n'));
    }

    throw Exception(cDetail('Failed to push.'));
  }

  // ...........................................................................
  /// Integrates commits that already exist on the remote feature branch into
  /// the local branch before pushing.
  ///
  /// A feature branch can advance on the remote (e.g. pushed from another
  /// machine) while the local branch advanced independently. Without this,
  /// the subsequent push fails with a non-fast-forward rejection. We
  /// integrate via `git pull --rebase` so the local commits are replayed on
  /// top of the remote state. On a genuine rebase conflict we abort and throw
  /// an actionable error — we never force-push.
  ///
  /// The one exception is an **obsolete** remote branch — see
  /// [_remoteBranchIsObsolete]: rebasing onto it would replay the whole
  /// default branch onto a tip that predates it and conflict on commits that
  /// are long merged. Such a branch is overwritten with `--force-with-lease`
  /// instead.
  Future<void> _integrateRemoteBranch({
    required Directory repoDir,
    required String repoName,
    required String branch,
    required GgLog ggLog,
    required GgLog errorLog,
  }) async {
    // Nothing to integrate if the branch does not exist on the remote yet —
    // the push will simply create it.
    final remoteBranch = await _runGitNetwork(<String>[
      'ls-remote',
      '--heads',
      'origin',
      branch,
    ], repoDir: repoDir);
    final remoteHasBranch =
        remoteBranch.exitCode == 0 &&
        (remoteBranch.stdout?.toString().trim().isNotEmpty ?? false);
    if (!remoteHasBranch) {
      return;
    }

    // The hash the remote branch points to right now. It is both the input of
    // the obsolete-branch analysis and the lease of the force push below, so
    // a branch somebody moved in between is never overwritten.
    final remoteHead = remoteBranch.stdout!
        .toString()
        .trim()
        .split(RegExp(r'\s'))
        .first;

    // Make the remote commits available locally — the analysis walks them.
    await _runGitNetwork(<String>['fetch', 'origin', branch], repoDir: repoDir);

    // Already contained in the local history — nothing to integrate. Checked
    // first because it is the cheap and by far most common case.
    if (await _isAncestor(remoteHead, 'HEAD', repoDir: repoDir)) {
      return;
    }

    // The obsolete-branch analysis compares against the repo's default
    // branch — `develop` in a repo that declares it, not a hard-wired `main`.
    // A repo without one cannot have an obsolete branch and rebases as usual.
    final mainBranch = await _mainBranchName(repoDir);
    if (mainBranch != null &&
        await _remoteBranchIsObsolete(
          repoDir: repoDir,
          remoteHead: remoteHead,
          mainBranch: mainBranch,
        )) {
      await _replaceObsoleteRemoteBranch(
        repoDir: repoDir,
        repoName: repoName,
        branch: branch,
        remoteHead: remoteHead,
        ggLog: ggLog,
        errorLog: errorLog,
      );
      return;
    }

    final pull = await _runGitNetwork(<String>[
      'pull',
      '--rebase',
      'origin',
      branch,
    ], repoDir: repoDir);
    if (pull.exitCode != 0) {
      // Leave the repository in a clean (non-rebasing) state for the user.
      await _processRunner('git', <String>[
        'rebase',
        '--abort',
      ], workingDirectory: repoDir.path);
      final stderrStr = pull.stderr?.toString() ?? '';
      errorLog(
        [
          cDetail('✗ Failed to integrate origin/$branch into $repoName'),
          cError(rmControls(stderrStr)),
        ].join('\n'),
      );
      errorLog(
        cAction(
          'Resolve the divergence manually, e.g. '
          '${cCmd('git pull --rebase origin $branch')}, then re-run.',
        ),
      );
      throw Exception(cDetail('Failed to integrate the remote branch.'));
    }
    ggLog(cDetail('✓ Integrated origin/$branch into $repoName before push'));
  }

  // ...........................................................................
  /// Whether `origin/<branch>` is a leftover of a ticket that was **already
  /// merged**, and therefore must not be rebased onto.
  ///
  /// A ticket branch that was squash-merged into the default branch keeps
  /// existing on the remote when the provider did not delete it. Re-using the
  /// ticket (a fresh `gg do add`/`do checkout`) recreates the branch locally
  /// *from the current default branch* — which now contains the squashed
  /// ticket plus everything merged after it. `git pull --rebase` then replays
  /// all of those commits onto a tip that predates them and dies in conflicts
  /// on foreign, long-merged work.
  ///
  /// [mainBranch] is the repo's default branch (`main`, `master`, `develop`,
  /// …). The branch counts as obsolete when every commit it holds on top of
  /// the local history is either
  ///
  /// * already contained in `origin/<mainBranch>` **by content** (`git
  ///   cherry` compares patch ids, so a squash merge is recognized), or
  /// * one of gg's own bookkeeping commits (`#gg: …`, or a legacy subject) —
  ///   the ref-flipping commits of an earlier gg version carry no work.
  ///
  /// Anything else — a real commit somebody pushed to the branch and that is
  /// not on the default branch — makes this return false, so the regular
  /// rebase runs and no work can be lost.
  Future<bool> _remoteBranchIsObsolete({
    required Directory repoDir,
    required String remoteHead,
    required String mainBranch,
  }) async {
    // The local branch must be up to date with the default branch —
    // otherwise this is an ordinary divergence and not the "branch rebuilt
    // from the default branch" situation. `origin/<mainBranch>` is current:
    // the push fetched and merged it in its merge step. A repository without
    // it fails this check and is never treated as obsolete.
    if (!await _isAncestor('origin/$mainBranch', 'HEAD', repoDir: repoDir)) {
      return false;
    }

    // Commits of the remote branch that are already on the default branch by
    // content.
    final cherry = await _runGit(
      <String>['cherry', 'origin/$mainBranch', remoteHead],
      repoDir: repoDir,
      allowFailure: true,
    );
    final onMainByContent = <String>{
      for (final line in cherry.split('\n'))
        if (line.trim().startsWith('- ')) line.trim().substring(2).trim(),
    };

    // Everything the remote branch adds to the local history.
    final extra = await _runGit(
      <String>['log', '--format=%H%x09%s', remoteHead, '--not', 'HEAD'],
      repoDir: repoDir,
      allowFailure: true,
    );
    if (extra.isEmpty) {
      return false; // Nothing to explain — the rebase is a no-op anyway.
    }

    for (final line in extra.split('\n')) {
      final entry = line.trim();
      if (entry.isEmpty) {
        continue;
      }
      final tab = entry.indexOf('\t');
      final hash = tab < 0 ? entry : entry.substring(0, tab);
      final subject = tab < 0 ? '' : entry.substring(tab + 1).trim();

      if (onMainByContent.contains(hash)) {
        continue;
      }
      if (gg.isGgGenerated(subject)) {
        continue;
      }
      return false;
    }

    return true;
  }

  // ...........................................................................
  /// Overwrites an obsolete `origin/<branch>` (see [_remoteBranchIsObsolete])
  /// with the local state, so the following push is a fast-forward.
  ///
  /// The lease pins [remoteHead] — the hash the obsolete-branch analysis was
  /// made from — so a branch that moved on the remote in the meantime is
  /// rejected instead of overwritten.
  Future<void> _replaceObsoleteRemoteBranch({
    required Directory repoDir,
    required String repoName,
    required String branch,
    required String remoteHead,
    required GgLog ggLog,
    required GgLog errorLog,
  }) async {
    final push = await _runGitNetwork(<String>[
      'push',
      '--force-with-lease=$branch:$remoteHead',
      '--set-upstream',
      'origin',
      'HEAD:refs/heads/$branch',
    ], repoDir: repoDir);

    if (push.exitCode != 0) {
      final stderrStr = push.stderr?.toString() ?? '';
      errorLog(
        [
          cDetail('✗ Failed to replace the obsolete branch origin/$branch'),
          cError(rmControls(stderrStr)),
        ].join('\n'),
      );
      errorLog(
        cAction(
          'origin/$branch is a leftover of an already merged ticket. Delete '
          'it with ${cCmd('git push origin --delete $branch')}, then re-run.',
        ),
      );
      throw Exception(cDetail('Failed to replace the obsolete branch.'));
    }

    ggLog(
      cWarn(
        'origin/$branch of $repoName was a leftover of an already merged '
        'ticket — replaced it with the current branch instead of rebasing '
        'onto it.',
      ),
    );
  }

  // ...........................................................................
  /// Whether [ancestor] is an ancestor of [descendant] in [repoDir].
  Future<bool> _isAncestor(
    String ancestor,
    String descendant, {
    required Directory repoDir,
  }) async {
    final result = await _processRunner('git', <String>[
      'merge-base',
      '--is-ancestor',
      ancestor,
      descendant,
    ], workingDirectory: repoDir.path);
    return result.exitCode == 0;
  }

  // Adds command line arguments
  void _addArgs() {
    argParser.addFlag(
      'force',
      abbr: 'f',
      negatable: false,
      help: 'Push again even if this state was pushed before.',
      defaultsTo: false,
    );
    argParser.addFlag(
      'git-force',
      help: 'Do a force push.',
      defaultsTo: false,
      negatable: true,
    );
    argParser.addFlag(
      'verbose',
      abbr: 'v',
      help: 'Show detailed log output.',
      defaultsTo: false,
      negatable: true,
    );
    argParser.addFlag(
      'major-versions',
      abbr: 'm',
      help:
          'Upgrade across major versions. Without the flag, '
          'do.upgrade.deps.majorVersions in .gg/gg_rc of each repo decides.',
      defaultsTo: true,
      negatable: true,
    );
    argParser.addFlag(
      'upgrade',
      help: 'Upgrade the dependencies before pushing.',
      defaultsTo: false,
      negatable: true,
    );
  }
}

/// Mock for [DoPushCommand]
class MockDoPushCommand extends MockDirCommand<void> implements DoPushCommand {}

/// What fetching the default branch of a repo gave: its name ([mainBranch],
/// null when the repo has none) and the [error] the fetch threw, if any.
class _MainBranchFetch {
  const _MainBranchFetch(this.mainBranch, {this.error});

  final String? mainBranch;
  final Object? error;
}
