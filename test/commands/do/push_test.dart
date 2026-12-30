// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_git/gg_git.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_multi_commit/src/commands/can/commit.dart';
import 'package:gg_multi_commit/src/commands/do/push.dart';
import 'package:gg_multi_core/gg_multi_core.dart'
    show
        AddReposBetween,
        MockTicketState,
        TicketLocalizer,
        addingBetweenMessage;
import 'package:gg_multi_commit/src/commands/do/upgrade/deps.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_publish/gg_publish.dart' as gg_publish;
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:test/test.dart';

import '../../test_helpers.dart';

class MockGgDoPush extends Mock implements gg.DoPush {}

class MockGgSystemCommit extends Mock implements gg.GgSystemCommit {}

class MockGgCanCommit extends Mock implements gg.CanCommit {}

class MockGgDidCommit extends Mock implements gg.DidCommit {}

class MockMainBranch extends Mock implements gg_publish.MainBranch {}

class MockSortedProcessingList extends Mock implements SortedProcessingList {}

class FakeDirectory extends Fake implements Directory {}

class MockProcessRunner extends Mock {
  Future<ProcessResult> call(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool? runInShell,
  });
}

/// A [MockTicketState] that reports [wasPushed] and accepts every write —
/// the state is what the short-circuit reads, so only the tests about it
/// answer `true`.
MockTicketState _stubbedTicketState({bool wasPushed = false}) {
  final mock = MockTicketState();
  when(
    () => mock.readSuccess(
      ticketDir: any(named: 'ticketDir'),
      subs: any(named: 'subs'),
      key: any(named: 'key'),
    ),
  ).thenAnswer((_) async => wasPushed);
  when(
    () => mock.writeSuccess(
      ticketDir: any(named: 'ticketDir'),
      subs: any(named: 'subs'),
      key: any(named: 'key'),
    ),
  ).thenAnswer((_) async {});
  return mock;
}

/// All collaborators of a [DoPushCommand], each pre-stubbed to succeed so a
/// test only has to override the one it is about.
typedef PushTestBed = ({
  DoPushCommand command,
  MockProcessRunner git,
  MockGgDoPush ggDoPush,
  MockGgSystemCommit systemCommit,
  MockIsCommitted isCommitted,
  MockUpgradeDepsCommand upgradeDeps,
  MockCanCommitCommand canCommitCmd,
  MockMainBranch mainBranch,
  MockTicketState ticketState,
  gg.MockGgState ggState,
});

void main() {
  late Directory tempDir;
  late Directory ticketsDir;
  late Directory ticketDir;
  final messages = <String>[];

  setUpAll(() {
    registerFallbackValue(FakeDirectory());
  });

  void ggLog(String msg) => messages.add(rmControls(msg));

  setUp(() {
    messages.clear();
    tempDir = Directory.systemTemp.createTempSync('do_push_ticket_test_');
    ticketsDir = Directory(path.join(tempDir.path, 'tickets'))..createSync();
    ticketDir = Directory(path.join(ticketsDir.path, 'TICKP'))..createSync();
    // Create repositories with pubspec.yaml so SortedProcessingList finds
    // them
    final aDir = Directory(path.join(ticketDir.path, 'A'))..createSync();
    File(path.join(aDir.path, 'pubspec.yaml')).writeAsStringSync('name: A');
    final bDir = Directory(path.join(ticketDir.path, 'B'))..createSync();
    File(path.join(bDir.path, 'pubspec.yaml')).writeAsStringSync('name: B');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  /// Stubs the git calls of a clean, already merged repo on branch [branch]:
  /// nothing uncommitted, merging main is a no-op and the feature branch does
  /// not exist on the remote yet.
  void stubBaseGit(MockProcessRunner m, {String branch = 'TICKP'}) {
    when(
      () => m('git', [
        'fetch',
        'origin',
        'main',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
    when(
      () => m('git', [
        'merge',
        '-m',
        '${gg.ggCommitPrefix}merge origin/main into the feature branch',
        'origin/main',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, 'Already up to date.', ''));
    when(
      () => m('git', [
        'diff',
        '--name-only',
        '--diff-filter=U',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
    when(
      () => m('git', [
        'rev-parse',
        '--abbrev-ref',
        'HEAD',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, branch, ''));
    when(
      () => m('git', [
        'ls-remote',
        '--heads',
        'origin',
        branch,
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

    // The merge is followed by a dependency resolution in every repo.
    when(
      () => m('dart', [
        'pub',
        'get',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
  }

  /// Stubs the probes `_integrateRemoteBranch` runs before it decides how to
  /// integrate the remote feature branch: the remote branch exists at
  /// [remoteHead], its fetch, and the two ancestry checks. By default the
  /// remote branch is neither already contained in the local history nor
  /// obsolete, so the regular `pull --rebase` runs.
  void stubIntegrateProbes(
    MockProcessRunner m, {
    String branch = 'TICKP',
    String remoteHead = 'abc123',
    bool remoteContainedInHead = false,
    bool mainContainedInHead = false,
  }) {
    when(
      () => m('git', [
        'ls-remote',
        '--heads',
        'origin',
        branch,
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer(
      (_) async => ProcessResult(0, 0, '$remoteHead\trefs/heads/$branch', ''),
    );
    when(
      () => m('git', [
        'fetch',
        'origin',
        branch,
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
    when(
      () => m('git', [
        'merge-base',
        '--is-ancestor',
        remoteHead,
        'HEAD',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer(
      (_) async => ProcessResult(0, remoteContainedInHead ? 0 : 1, '', ''),
    );
    when(
      () => m('git', [
        'merge-base',
        '--is-ancestor',
        'origin/main',
        'HEAD',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer(
      (_) async => ProcessResult(0, mainContainedInHead ? 0 : 1, '', ''),
    );
  }

  /// Stubs the history inspection of `_remoteBranchIsObsolete`: [cherry] is
  /// the `git cherry` output and [extraCommits] the `<hash>\t<subject>` lines
  /// the remote branch holds on top of `HEAD`.
  void stubObsoleteAnalysis(
    MockProcessRunner m, {
    String remoteHead = 'abc123',
    String cherry = '',
    String extraCommits = '',
  }) {
    when(
      () => m('git', [
        'cherry',
        'origin/main',
        remoteHead,
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, cherry, ''));
    when(
      () => m('git', [
        'log',
        '--format=%H%x09%s',
        remoteHead,
        '--not',
        'HEAD',
      ], workingDirectory: any(named: 'workingDirectory')),
    ).thenAnswer((_) async => ProcessResult(0, 0, extraCommits, ''));
  }

  /// Builds a [DoPushCommand] whose collaborators all succeed for the
  /// [repos]: the ticket was reviewed, the trees are clean, merging main is a
  /// no-op and pushing works.
  PushTestBed makeCommand({
    List<String> repos = const ['A', 'B'],
    bool wasPushed = false,
    TicketLocalizer? ticketLocalizer,
    CanCommitCommand? canCommit,
    AddReposBetween? addReposBetween,
    SortedProcessingList? sortedProcessingList,
  }) {
    final git = MockProcessRunner();
    stubBaseGit(git);

    final ggDoPush = MockGgDoPush();
    when(
      () => ggDoPush.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
        force: any(named: 'force'),
      ),
    ).thenAnswer((_) async {});

    final systemCommit = MockGgSystemCommit();
    when(
      () => systemCommit.commit(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
        message: any(named: 'message'),
        paths: any(named: 'paths'),
        includeUntracked: any(named: 'includeUntracked'),
        ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
        userCommitMessage: any(named: 'userCommitMessage'),
        stateKey: any(named: 'stateKey'),
      ),
    ).thenAnswer(
      (_) async => const gg.GgSystemCommitResult(
        userCommitCreated: false,
        systemCommitCreated: true,
        ggOwnedPaths: ['pubspec.lock'],
        foreignPaths: [],
      ),
    );

    final isCommitted = MockIsCommitted();
    when(
      () => isCommitted.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async => true);

    final upgradeDeps = MockUpgradeDepsCommand();
    when(
      () => upgradeDeps.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
        majorVersions: any(named: 'majorVersions'),
      ),
    ).thenAnswer((_) async {});

    final canCommitCmd = MockCanCommitCommand();
    when(
      () => canCommitCmd.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async {});

    final mainBranch = MockMainBranch();
    when(
      () => mainBranch.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async => 'main');

    final mockList = MockSortedProcessingList();
    when(
      () => mockList.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer(
      (_) async => [
        for (final repo in repos)
          Node(
            name: repo,
            directory: Directory(path.join(ticketDir.path, repo)),
            manifest: DartPackageManifest(pubspec: Pubspec(repo)),
          ),
      ],
    );

    final ticketState = _stubbedTicketState(wasPushed: wasPushed);

    final ggState = gg.MockGgState();
    when(
      () => ggState.writeSuccess(
        directory: any(named: 'directory'),
        key: any(named: 'key'),
        ignoreUnstaged: any(named: 'ignoreUnstaged'),
      ),
    ).thenAnswer((_) async {});

    final command = DoPushCommand(
      ggLog: ggLog,
      ggDoPush: ggDoPush,
      systemCommit: systemCommit,
      isCommitted: isCommitted,
      upgradeDependencies: upgradeDeps,
      canCommit: canCommit ?? canCommitCmd,
      sortedProcessingList: sortedProcessingList ?? mockList,
      processRunner: git.call,
      mainBranch: mainBranch,
      ticketState: ticketState,
      ggState: ggState,
      ticketLocalizer: ticketLocalizer ?? inSyncTicketLocalizer(),
      addReposBetween: addReposBetween,
      gitRetry: GitRetry.example,
    );

    return (
      command: command,
      git: git,
      ggDoPush: ggDoPush,
      systemCommit: systemCommit,
      isCommitted: isCommitted,
      upgradeDeps: upgradeDeps,
      canCommitCmd: canCommitCmd,
      mainBranch: mainBranch,
      ticketState: ticketState,
      ggState: ggState,
    );
  }

  CommandRunner<void> runner(DoPushCommand command) =>
      CommandRunner<void>('test', 'do push ticket')..addCommand(command);

  group('DoPushCommand (ticket-wide)', () {
    test('fails outside any ticket folder', () async {
      await expectLater(
        () async =>
            await runner(DoPushCommand(ggLog: ggLog))
                .run(['push', '--input', tempDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            'Exception: Not inside a ticket folder',
          ),
        ),
      );
      expect(
        messages,
        contains('Please run this command inside a ticket folder.'),
      );
    });

    test('logs when there are no repositories', () async {
      final emptyTicket = Directory(path.join(ticketsDir.path, 'EMPTY'))
        ..createSync();
      await runner(DoPushCommand(ggLog: ggLog))
          .run(['push', '--input', emptyTicket.path]);
      expect(messages, contains('⚠️ No repos in this ticket'));
    });

    test('pushes all repos successfully (verbose)', () async {
      final bed = makeCommand();

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      expect(
        messages.where((m) => m.contains('Uncommitted changes?')),
        isNotEmpty,
      );
      expect(
        messages.where(
          (m) => m.contains(
            'Merging the default branch into the feature branches',
          ),
        ),
        isNotEmpty,
      );
      expect(
        messages,
        containsAllInOrder(<Matcher>[
          equals('\nPushing ...'),
          equals(' - A'),
          equals(' - B'),
          equals('\nA'),
          equals('✓ Pushed'),
          equals('\nB'),
          equals('✓ Pushed'),
          equals('\nAll repos pushed\n'),
        ]),
      );
    });

    test('reports the repos that failed', () async {
      final bed = makeCommand();

      when(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((invocation) async {
        final repoDir = invocation.namedArguments[#directory] as Directory;
        if (path.basename(repoDir.path) == 'B') {
          throw Exception('Failed to push B');
        }
      });

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['push', '--input', ticketDir.path, '--verbose']),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            'Exception: Failed to push.',
          ),
        ),
      );
      expect(
        messages,
        containsAllInOrder(<Matcher>[
          equals('\nA'),
          equals('✓ Pushed'),
          equals('\nB'),
          // The reason belongs under the repo it happened in — once.
          equals('✗ Failed to push\nFailed to push B'),
          equals('\nPlease fix the issues above.\n'),
        ]),
      );
    });

    test('uses quiet taskLog when verbose is false — but keeps the upgrade '
        'and can-commit output visible', () async {
      final localMessages = <String>[];
      void localLog(String msg) => localMessages.add(rmControls(msg));

      final bed = makeCommand();

      // The upgrade and can-commit phases log through the ggLog they
      // receive — what they say must reach the user without --verbose.
      when(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
      ).thenAnswer((invocation) async {
        (invocation.namedArguments[#ggLog] as GgLog)('upgrade-visible');
      });
      when(
        () => bed.canCommitCmd.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        (invocation.namedArguments[#ggLog] as GgLog)('cancommit-visible');
      });

      // Rebuild with the local log so the assertion sees every message.
      final command = DoPushCommand(
        ggLog: localLog,
        ggDoPush: bed.ggDoPush,
        systemCommit: bed.systemCommit,
        ggState: bed.ggState,
        isCommitted: bed.isCommitted,
        upgradeDependencies: bed.upgradeDeps,
        canCommit: bed.canCommitCmd,
        sortedProcessingList: _sortedList(ticketDir, const ['A', 'B']),
        processRunner: bed.git.call,
        mainBranch: bed.mainBranch,
        ticketState: bed.ticketState,
        ticketLocalizer: inSyncTicketLocalizer(),
      );

      await command.get(
        directory: ticketDir,
        ggLog: localLog,
        gitForce: false,
        verbose: false,
        upgrade: true,
      );

      // Without --verbose the per-repo output of `gg do push` is dropped,
      // but the headers and the summary stay.
      expect(
        localMessages,
        containsAllInOrder(<Matcher>[
          equals('\nPushing ...'),
          equals(' - A'),
          equals(' - B'),
          equals('upgrade-visible'),
          equals('cancommit-visible'),
          equals('\nA'),
          equals('✓ Pushed'),
          equals('\nB'),
          equals('✓ Pushed'),
          equals('\nAll repos pushed\n'),
        ]),
      );
      // The merge details are verbose-only.
      expect(localMessages.where((m) => m == '✓ Merged main into A'), isEmpty);
    });

    test('forwards --git-force to gg do push', () async {
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--git-force']);

      verify(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: true,
        ),
      ).called(1);
    });

    test('--force does not force-push', () async {
      // The two flags mean two different things: `--force` bypasses the
      // recorded state, `--git-force` force-pushes.
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--force']);

      verify(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: false,
        ),
      ).called(1);
    });

    test('skips the push when this state was pushed already', () async {
      final bed = makeCommand(repos: ['A'], wasPushed: true);

      await inFolder(
        ticketDir,
        () => runner(bed.command).run(['push', '--input', ticketDir.path]),
      );

      expect(messages, [
        '\n✓ Already pushed. Push again with "gg do push --force".\n',
      ]);

      // Outside of the ticket folder the command names the ticket.
      messages.clear();
      await inFolder(
        ticketDir.parent,
        () => runner(bed.command).run(['push', '--input', ticketDir.path]),
      );
      final name = path.basename(ticketDir.path);
      expect(messages, [
        '\n✓ Already pushed. Push again with '
            '"gg do push --force -i $name".\n',
      ]);

      // Nothing below the check ran — no merge, no upgrade, no push.
      verifyNever(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
      );
      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
      verifyNever(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: any(named: 'key'),
        ),
      );
    });

    test('--force pushes a state that was pushed already', () async {
      final bed = makeCommand(repos: ['A'], wasPushed: true);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--force']);

      verify(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).called(1);
    });

    test('records the push so the next run can short-circuit', () async {
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(
            named: 'ticketDir',
            that: isA<Directory>().having(
              (d) => d.path,
              'path',
              ticketDir.path,
            ),
          ),
          subs: any(named: 'subs'),
          key: DoPushCommand.stateKey,
        ),
      ).called(1);
    });

    test('aborts before merging when a repo has uncommitted changes', () async {
      final bed = makeCommand();

      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        final directory = invocation.namedArguments[#directory] as Directory;
        return path.basename(directory.path) != 'A';
      });

      final name = path.basename(ticketDir.path);
      await expectLater(
        () => inFolder(
          ticketDir.parent,
          () =>
              runner(bed.command)
                  .run(['push', '--input', ticketDir.path, '--verbose']),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains('Uncommitted changes in A'),
              contains('Please run gg do commit -i $name first.'),
            ),
          ),
        ),
      );

      expect(messages, contains('Uncommitted changes in'));
      expect(messages, contains(' - A'));
      verifyNever(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      verifyNever(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
      );
      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
    });
  });

  group('DoPushCommand localization', () {
    test('localizes an edge the merged default branch brought in, before '
        'the dependencies are resolved', () async {
      ticketDir = await createSampleTicket(tempDir);
      final a = sampleRepo(ticketDir, 'a');
      final overrides = File(path.join(a.path, 'pubspec_overrides.yaml'));
      final bed = makeCommand(
        repos: ['b', 'a'],
        ticketLocalizer: TicketLocalizer(ggLog: ggLog),
      );

      // The default branch of a gained a dependency on b.
      when(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: a.path),
      ).thenAnswer((_) async {
        expect(overrides.existsSync(), isFalse);
        await addDependency(a, 'b', commit: true);
        return ProcessResult(0, 0, '', '');
      });

      // The resolution after the merge already sees the localized refs.
      final localizedAtPubGet = <bool>[];
      when(() => bed.git('dart', ['pub', 'get'], workingDirectory: a.path))
          .thenAnswer((_) async {
            localizedAtPubGet.add(overrides.existsSync());
            return ProcessResult(0, 0, '', '');
          });

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      expect(localizedAtPubGet, [true]);
      expect(await commitSubjects(a), [
        '#gg: changed references to path',
        'Add b',
      ]);
      expect(await dirtyFiles(a), isEmpty);
      expect(await commitSubjects(sampleRepo(ticketDir, 'b')), isEmpty);
    });
  });

  group('DoPushCommand missing repos', () {
    test('warns once and pushes when the merge put a repo between two '
        'ticket repos', () async {
      ticketDir = await createSampleTicket(tempDir);
      final a = sampleRepo(ticketDir, 'a');
      addOceanRepo(tempDir, 'c', 'b');
      // The recorded major release of b breaks c.
      await recordBreakingRelease(sampleRepo(ticketDir, 'b'));
      final ggCanCommit = MockGgCanCommit();
      when(
        () => ggCanCommit.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenAnswer((_) async {});
      final ggDidCommit = MockGgDidCommit();
      when(
        () => ggDidCommit.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => true);
      final bed = makeCommand(
        repos: ['b', 'a'],
        ticketLocalizer: TicketLocalizer(ggLog: ggLog),
        // The real ticket-level check, as push wires it.
        canCommit: CanCommitCommand(
          ggLog: ggLog,
          ggCanCommit: ggCanCommit,
          ggDidCommit: ggDidCommit,
        ),
      );

      // The default branch of a gained a dependency on the ocean's c.
      when(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: a.path),
      ).thenAnswer((_) async {
        await addDependency(a, 'c', commit: true);
        return ProcessResult(0, 0, '', '');
      });

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      expect(
        messages.where((m) => m.contains('Repos between the ticket repos')),
        hasLength(1),
      );
      expect(
        messages,
        contains(
          'gg do commit, push, localize, review and publish add them to the '
          'ticket by themselves; gg do add transitive for b adds them right '
          'away.\n',
        ),
      );
      verify(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).called(2);
    });

    test('adds the repo the merge put between a breaking release and a '
        'ticket repo, and pushes it along', () async {
      ticketDir = await createSampleTicket(tempDir);
      final a = sampleRepo(ticketDir, 'a');
      addOceanRepo(tempDir, 'c', 'b');
      // The recorded major release of b breaks c.
      await recordBreakingRelease(sampleRepo(ticketDir, 'b'));
      final repos = ['b', 'a'];
      final calls = <Set<String>>[];
      final addC = addTicketRepo('c', 'b', calls);
      final bed = makeCommand(
        repos: repos,
        ticketLocalizer: freshOceanTicketLocalizer(ggLog),
        addReposBetween:
            ({required ticketDir, required releases, required ggLog}) async {
              final added = await addC(
                ticketDir: ticketDir,
                releases: releases,
                ggLog: ggLog,
              );
              repos.insert(1, 'c');
              return added;
            },
      );

      // The default branch of a gained a dependency on the ocean's c.
      when(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: a.path),
      ).thenAnswer((_) async {
        await addDependency(a, 'c', commit: true);
        return ProcessResult(0, 0, '', '');
      });

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      expect(calls, [
        {'b'},
      ]);
      expect(messages, contains(rmControls(addingBetweenMessage(['b']))));
      final pushed = verify(
        () => bed.ggDoPush.exec(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).captured.map((d) => path.basename((d as Directory).path));
      expect(pushed, ['b', 'c', 'a']);
      // The recorded push covers c.
      final subs =
          verify(
                () => bed.ticketState.writeSuccess(
                  ticketDir: any(named: 'ticketDir'),
                  subs: captureAny(named: 'subs'),
                  key: any(named: 'key'),
                ),
              ).captured.single
              as List<Node>;
      expect(subs.map((n) => n.name), ['b', 'c', 'a']);
    });
  });

  group('DoPushCommand dependency resolution', () {
    test('runs "dart pub get" in every repo after the merge', () async {
      final bed = makeCommand();

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      verifyInOrder([
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
        () => bed.git('dart', [
          'pub',
          'get',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
        () => bed.git('dart', [
          'pub',
          'get',
        ], workingDirectory: path.join(ticketDir.path, 'B')),
      ]);

      expect(messages, contains('✓ Resolved dependencies of A'));
    });

    test('runs "flutter pub get" in a Flutter repo', () async {
      File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
          .writeAsStringSync('name: A\nflutter:\n  uses-material-design: true');
      final bed = makeCommand(repos: ['A']);
      when(
        () => bed.git('flutter', [
          'pub',
          'get',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      verify(
        () => bed.git('flutter', [
          'pub',
          'get',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
    });

    test('skips a repo without a pubspec.yaml', () async {
      final bed = makeCommand(repos: ['A']);
      File(path.join(ticketDir.path, 'A', 'pubspec.yaml')).deleteSync();

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      verifyNever(
        () => bed.git('dart', [
          'pub',
          'get',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
    });

    test('fails the push when "dart pub get" fails', () async {
      final bed = makeCommand(repos: ['A']);
      when(
        () => bed.git('dart', [
          'pub',
          'get',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(0, 1, '', 'version solving failed'),
      );

      await expectLater(
        () async =>
            await runner(bed.command).run(['push', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('"dart pub get" failed in A: version solving failed'),
          ),
        ),
      );
    });

    test('reports stdout when the failing "dart pub get" stays silent on '
        'stderr', () async {
      final bed = makeCommand(repos: ['A']);
      when(
        () => bed.git('dart', [
          'pub',
          'get',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 1, 'no pubspec', ''));

      await expectLater(
        () async =>
            await runner(bed.command).run(['push', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('"dart pub get" failed in A: no pubspec'),
          ),
        ),
      );
    });
  });

  group('DoPushCommand merge phase', () {
    test('fetches and merges main into every repo before pushing', () async {
      final bed = makeCommand();

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      // The repos fetch at the same time; the merges follow one by one.
      verifyInOrder([
        () => bed.git('git', [
          'fetch',
          'origin',
          'main',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
        () => bed.git('git', [
          'fetch',
          'origin',
          'main',
        ], workingDirectory: path.join(ticketDir.path, 'B')),
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: path.join(ticketDir.path, 'B')),
        // The pushes only start after every repo merged cleanly.
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ]);

      expect(messages, contains('✓ Merged main into A'));
      expect(messages, contains('✓ Merged main into B'));
    });

    test('merges origin/master when the repo has no main branch', () async {
      final bed = makeCommand(repos: ['A']);

      when(
        () => bed.mainBranch.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => 'master');
      when(
        () => bed.git('git', [
          'fetch',
          'origin',
          'master',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));
      when(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/master into the feature branch',
          'origin/master',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      verify(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/master into the feature branch',
          'origin/master',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
      expect(messages, contains('✓ Merged master into A'));
    });

    test('skips the merge for a repo without main or master', () async {
      final bed = makeCommand(repos: ['A']);

      when(
        () => bed.mainBranch.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(ArgumentError('Could not determine the main branch.'));

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      verifyNever(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      expect(
        messages,
        contains('✓ A has no default branch — nothing to merge'),
      );
      expect(messages, contains('\nAll repos pushed\n'));
    });

    test(
      'asks the user to resolve merge conflicts and keeps the merge',
      () async {
        final bed = makeCommand(repos: ['A']);

        when(
          () => bed.git('git', [
            'merge',
            '-m',
            '${gg.ggCommitPrefix}merge origin/main into the feature branch',
            'origin/main',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(
            1,
            1,
            'CONFLICT (content): Merge conflict in CHANGELOG.md',
            '',
          ),
        );
        when(
          () => bed.git('git', [
            'diff',
            '--name-only',
            '--diff-filter=U',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(0, 0, 'CHANGELOG.md\npubspec.yaml\n', ''),
        );

        final name = path.basename(ticketDir.path);
        await expectLater(
          () => inFolder(
            ticketDir.parent,
            () =>
                runner(bed.command)
                    .run(['push', '--input', ticketDir.path, '--verbose']),
          ),
          throwsA(
            isA<MergeConflictException>().having(
              (e) => rmControls(e.toString()),
              'message',
              allOf(
                contains('Merging origin/main into A produced conflicts:'),
                contains(' - A/CHANGELOG.md'),
                contains(' - A/pubspec.yaml'),
                contains(
                  'Please resolve the conflicts. Then execute: '
                  "gg do commit -m 'Merge main' --no-log -i $name",
                ),
              ),
            ),
          ),
        );

        // The merge conflict must survive in the working tree: no abort, no
        // reset, no push.
        verifyNever(
          () => bed.git('git', [
            'merge',
            '--abort',
          ], workingDirectory: any(named: 'workingDirectory')),
        );
        verifyNever(
          () => bed.ggDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        );
      },
    );

    test(
      'fails and cleans up when the merge fails without conflicts',
      () async {
        final bed = makeCommand(repos: ['A']);

        when(
          () => bed.git('git', [
            'merge',
            '-m',
            '${gg.ggCommitPrefix}merge origin/main into the feature branch',
            'origin/main',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer(
          (_) async => ProcessResult(1, 1, '', 'fatal: not something to merge'),
        );
        when(
          () => bed.git('git', [
            'merge',
            '--abort',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 1, '', ''));

        await expectLater(
          () async =>
              await runner(bed.command)
                  .run(['push', '--input', ticketDir.path]),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains('Failed to merge the default branch.'),
            ),
          ),
        );

        expect(
          messages.any((m) => m.contains('✗ Failed to merge main into A')),
          isTrue,
        );
        expect(
          messages.any((m) => m.contains('fatal: not something to merge')),
          isTrue,
        );
        verify(
          () => bed.git('git', [
            'merge',
            '--abort',
          ], workingDirectory: path.join(ticketDir.path, 'A')),
        ).called(1);
        verifyNever(
          () => bed.ggDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        );
      },
    );

    test('reports a fetch that could not be started under its repo and '
        'merges nothing after it', () async {
      final bed = makeCommand();

      // git cannot be started for the fetch of B; A fetches fine.
      when(
        () => bed.git('git', [
          'fetch',
          'origin',
          'main',
        ], workingDirectory: path.join(ticketDir.path, 'B')),
      ).thenThrow(const ProcessException('git', ['fetch'], 'no git'));

      await expectLater(
        () async =>
            await runner(bed.command).run(['push', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to merge the default branch.'),
          ),
        ),
      );

      // The repos fetch at the same time, so A was merged before B failed.
      verify(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
      verifyNever(
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: path.join(ticketDir.path, 'B')),
      );
      expect(
        messages.any((m) => m.contains('✗ Failed to merge main into B')),
        isTrue,
      );
      expect(messages.any((m) => m.contains('no git')), isTrue);
      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
    });
  });

  group('DoPushCommand upgrade, can-commit and commit phases', () {
    test('runs the phases in order: committed-check, merge, upgrade, '
        'can commit, push', () async {
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--upgrade']);

      verifyInOrder([
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
        () => bed.git('git', [
          'merge',
          '-m',
          '${gg.ggCommitPrefix}merge origin/main into the feature branch',
          'origin/main',
        ], workingDirectory: any(named: 'workingDirectory')),
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
        () => bed.canCommitCmd.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ]);

      expect(
        messages.where((m) => m.contains('Committing upgrade changes')),
        isNotEmpty,
      );
    });

    test('leaves majorVersions to each repository by default', () async {
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--upgrade']);

      verify(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: null,
        ),
      ).called(1);
    });

    test('forwards --no-major-versions to the upgrade', () async {
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command).run([
        'push',
        '--input',
        ticketDir.path,
        '--upgrade',
        '--no-major-versions',
      ]);

      verify(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: false,
        ),
      ).called(1);
    });

    test('forwards majorVersions passed programmatically', () async {
      final bed = makeCommand(repos: ['A']);

      await bed.command.get(
        directory: ticketDir,
        ggLog: ggLog,
        force: false,
        verbose: false,
        majorVersions: false,
        upgrade: true,
      );

      verify(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: false,
        ),
      ).called(1);
    });

    test(
      'upgrades nothing by default, but runs can commit and the push',
      () async {
        final bed = makeCommand(repos: ['A']);

        await runner(bed.command).run(['push', '--input', ticketDir.path]);

        verifyNever(
          () => bed.upgradeDeps.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            majorVersions: any(named: 'majorVersions'),
          ),
        );
        verify(
          () => bed.canCommitCmd.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
          ),
        ).called(1);
        verify(
          () => bed.ggDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        ).called(1);

        // Without an upgrade the status line does not speak of one.
        expect(
          messages.where((m) => m.contains('Committing the resolved')),
          isNotEmpty,
        );
        expect(
          messages.where((m) => m.contains('Committing upgrade changes')),
          isEmpty,
        );
      },
    );

    test('--no-upgrade skips the upgrade phase but keeps can commit and '
        'the push', () async {
      final bed = makeCommand(repos: ['A']);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--no-upgrade']);

      verifyNever(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
      );
      verify(
        () => bed.canCommitCmd.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).called(1);
      verify(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).called(1);
    });

    test(
      'skips the upgrade when upgrade: false is passed programmatically',
      () async {
        final bed = makeCommand(repos: ['A']);

        await bed.command.get(
          directory: ticketDir,
          ggLog: ggLog,
          force: false,
          verbose: false,
          upgrade: false,
        );

        verifyNever(
          () => bed.upgradeDeps.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            majorVersions: any(named: 'majorVersions'),
          ),
        );
      },
    );

    test('names the system commit after »dart pub get« when the upgrade '
        'phase was skipped', () async {
      final bed = makeCommand(repos: ['A']);

      var callCount = 0;
      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => callCount++ == 0);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--no-upgrade']);

      verify(
        () => bed.systemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: '#gg: dart pub get',
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).called(1);
    });

    test('pushes a git repo without a manifest next to the packages', () async {
      // A Helm chart: a git repo, but no pubspec.yaml and no package.json.
      final helm = Directory(path.join(ticketDir.path, 'helm'))..createSync();
      Directory(path.join(helm.path, '.git')).createSync();
      final bed = makeCommand(
        sortedProcessingList: SortedProcessingList(ggLog: ggLog),
        ticketLocalizer: TicketLocalizer(ggLog: ggLog),
      );

      // Phase 1 sees clean repos; in the commit phase the check state gg
      // wrote leaves helm uncommitted.
      final calls = <String, int>{};
      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        final directory = invocation.namedArguments[#directory] as Directory;
        final name = path.basename(directory.path);
        final n = calls[name] = (calls[name] ?? 0) + 1;
        return !(name == 'helm' && n > 1);
      });

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--no-upgrade']);

      // No dependency resolution in helm ...
      final resolved = verify(
        () => bed.git('dart', [
          'pub',
          'get',
        ], workingDirectory: captureAny(named: 'workingDirectory')),
      ).captured;
      expect(resolved.map((dir) => path.basename(dir as String)), ['A', 'B']);

      // ... and no commit named after one.
      verify(
        () => bed.systemCommit.commit(
          directory: any(
            named: 'directory',
            that: predicate<Directory>((d) => d.path == helm.path),
          ),
          ggLog: any(named: 'ggLog'),
          message: '#gg: updated gg files',
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: gg.GgState.doCommitKey,
        ),
      ).called(1);

      // helm is pushed like every other repo.
      final pushed = verify(
        () => bed.ggDoPush.exec(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).captured;
      expect(
        pushed.map((dir) => path.basename((dir as Directory).path)),
        containsAll(['A', 'B', 'helm']),
      );
    });

    test('commits upgrade changes as a »#gg:« system commit — only in repos '
        'the upgrade left dirty', () async {
      final bed = makeCommand();

      // Phase 1 sees clean repos; in the commit phase (second call per
      // repo) B reports uncommitted upgrade changes.
      final calls = <String, int>{};
      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((invocation) async {
        final directory = invocation.namedArguments[#directory] as Directory;
        final name = path.basename(directory.path);
        final n = calls[name] = (calls[name] ?? 0) + 1;
        return !(name == 'B' && n > 1);
      });

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--upgrade']);

      final captured = verify(
        () => bed.systemCommit.commit(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: '#gg: dart pub upgrade --tighten',
          userCommitMessage: any(named: 'userCommitMessage'),
          // The upgrade rewrote pubspec.yaml, so the recorded »everything is
          // committed« hash is stale — `can merge` reads it through
          // `did commit` right after this push and would refuse the repo.
          stateKey: gg.GgState.doCommitKey,
        ),
      ).captured;

      expect(captured, hasLength(1));
      expect(path.basename((captured.single as Directory).path), 'B');
    });

    // Regression: origin/main had moved on while the ticket was open. The
    // merge left every tree clean, so no system commit was made — and the
    // recorded »everything is committed« hash stayed the one of the tree
    // before the merge. The publish right after the push then failed with
    // »Not committed yet. Please run gg do commit.«
    test(
      'records the commit state anew in repos the merge left clean',
      () async {
        final bed = makeCommand(repos: ['A', 'B']);

        await runner(bed.command).run(['push', '--input', ticketDir.path]);

        final captured = verify(
          () => bed.ggState.writeSuccess(
            directory: captureAny(named: 'directory'),
            key: gg.GgState.doCommitKey,
          ),
        ).captured;
        expect(captured.map((d) => path.basename((d as Directory).path)), [
          'A',
          'B',
        ]);
        verifyNever(
          () => bed.systemCommit.commit(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            userCommitMessage: any(named: 'userCommitMessage'),
            stateKey: any(named: 'stateKey'),
          ),
        );
      },
    );

    test('the system commit message reflects --no-major-versions', () async {
      final bed = makeCommand(repos: ['A']);

      var callCount = 0;
      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => callCount++ == 0);

      await runner(bed.command).run([
        'push',
        '--input',
        ticketDir.path,
        '--upgrade',
        '--no-major-versions',
      ]);

      verify(
        () => bed.systemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: '#gg: dart pub upgrade --tighten',
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).called(1);
    });

    test('the system commit message follows the .gg/gg_rc of the repo '
        'when no flag is given', () async {
      final bed = makeCommand(repos: ['A']);
      gg.GgRc.repoFileOf(Directory(path.join(ticketDir.path, 'A')))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '{"do": {"upgrade": {"deps": {"majorVersions": true}}}}',
        );

      var callCount = 0;
      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => callCount++ == 0);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--upgrade']);

      verify(
        () => bed.systemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: '#gg: dart pub upgrade --major-versions --tighten',
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).called(1);
    });

    test('aborts before pushing when the upgrade fails', () async {
      final bed = makeCommand(repos: ['A']);

      when(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
      ).thenThrow(Exception('Failed to upgrade.'));

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['push', '--input', ticketDir.path, '--upgrade']),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to upgrade.'),
          ),
        ),
      );

      verifyNever(
        () => bed.canCommitCmd.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      );
      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
    });

    test('aborts before pushing when the localization fails', () async {
      final bed = makeCommand(
        repos: ['A'],
        ticketLocalizer: failingTicketLocalizer('Cannot localize A.'),
      );

      await expectLater(
        () async =>
            await runner(bed.command).run(['push', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            'Exception: Cannot localize A.',
          ),
        ),
      );

      verifyNever(
        () => bed.upgradeDeps.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          majorVersions: any(named: 'majorVersions'),
        ),
      );
      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
      verifyNever(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: any(named: 'key'),
        ),
      );
    });

    test('aborts before pushing when can commit fails', () async {
      final bed = makeCommand(repos: ['A']);

      when(
        () => bed.canCommitCmd.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(Exception('Cannot commit.'));

      await expectLater(
        () async =>
            await runner(bed.command).run(['push', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Cannot commit.'),
          ),
        ),
      );

      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
    });

    test('aborts before pushing when the system commit fails', () async {
      final bed = makeCommand(repos: ['A']);

      var callCount = 0;
      when(
        () => bed.isCommitted.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => callCount++ == 0);

      when(
        () => bed.systemCommit.commit(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          paths: any(named: 'paths'),
          includeUntracked: any(named: 'includeUntracked'),
          ammendWhenNotPushed: any(named: 'ammendWhenNotPushed'),
          userCommitMessage: any(named: 'userCommitMessage'),
          stateKey: any(named: 'stateKey'),
        ),
      ).thenThrow(Exception('Cannot commit on branch »main«.'));

      await expectLater(
        () async =>
            await runner(bed.command).run(['push', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Cannot commit on branch »main«.'),
          ),
        ),
      );

      verifyNever(
        () => bed.ggDoPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      );
    });
  });

  group('DoPushCommand remote-branch integration', () {
    test(
      'integrates the remote feature branch before pushing when it exists',
      () async {
        final bed = makeCommand(repos: ['A']);
        stubIntegrateProbes(bed.git);
        when(
          () => bed.git('git', [
            'pull',
            '--rebase',
            'origin',
            'TICKP',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, 'ok', ''));

        await runner(bed.command)
            .run(['push', '--input', ticketDir.path, '--verbose']);

        verifyInOrder([
          () => bed.git('git', [
            'pull',
            '--rebase',
            'origin',
            'TICKP',
          ], workingDirectory: path.join(ticketDir.path, 'A')),
          () => bed.ggDoPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        ]);
        expect(
          messages,
          contains('✓ Integrated origin/TICKP into A before push'),
        );
      },
    );

    test('retries a pull the remote dropped', () async {
      final bed = makeCommand(repos: ['A']);
      stubIntegrateProbes(bed.git);
      var pulls = 0;
      when(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ++pulls == 1
            ? ProcessResult(
                0,
                128,
                '',
                'Connection to github.com closed by remote host.',
              )
            : ProcessResult(0, 0, 'ok', ''),
      );

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      expect(pulls, 2);
      expect(
        messages,
        contains('✓ Integrated origin/TICKP into A before push'),
      );
      expect(
        messages.join('\n'),
        contains('git pull --rebase origin TICKP failed with a transient'),
      );
    });

    test('skips the integration when the remote branch is already contained '
        'in the local history', () async {
      final bed = makeCommand(repos: ['A']);
      stubIntegrateProbes(bed.git, remoteContainedInHead: true);

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      verifyNever(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      expect(messages, contains('\nAll repos pushed\n'));
    });

    test(
      'skips the integration when the branch is not on the remote yet',
      () async {
        final bed = makeCommand(repos: ['A']);
        // Base stub: ls-remote returns nothing.

        await runner(bed.command).run(['push', '--input', ticketDir.path]);

        verifyNever(
          () => bed.git('git', [
            'fetch',
            'origin',
            'TICKP',
          ], workingDirectory: any(named: 'workingDirectory')),
        );
        verifyNever(
          () => bed.git('git', [
            'pull',
            '--rebase',
            'origin',
            'TICKP',
          ], workingDirectory: any(named: 'workingDirectory')),
        );
        expect(messages, contains('\nAll repos pushed\n'));
      },
    );

    test('skips the integration in detached HEAD state', () async {
      final bed = makeCommand(repos: ['A']);
      when(
        () => bed.git('git', [
          'rev-parse',
          '--abbrev-ref',
          'HEAD',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'HEAD', ''));

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      verifyNever(
        () => bed.git('git', [
          'ls-remote',
          '--heads',
          'origin',
          'HEAD',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      expect(messages, contains('\nAll repos pushed\n'));
    });

    test('replaces an obsolete remote branch — one whose commits are on main '
        'or gg bookkeeping — instead of rebasing onto it', () async {
      final bed = makeCommand(repos: ['A']);
      stubIntegrateProbes(bed.git, mainContainedInHead: true);
      stubObsoleteAnalysis(
        bed.git,
        cherry: '- onmain',
        extraCommits:
            'onmain\tFix the rm bug\n'
            'keeper\t#gg: changed references to git',
      );
      when(
        () => bed.git('git', [
          'push',
          '--force-with-lease=TICKP:abc123',
          '--set-upstream',
          'origin',
          'HEAD:refs/heads/TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      verify(
        () => bed.git('git', [
          'push',
          '--force-with-lease=TICKP:abc123',
          '--set-upstream',
          'origin',
          'HEAD:refs/heads/TICKP',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
      verifyNever(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      );
      expect(
        messages.any(
          (m) => m.contains(
            'origin/TICKP of A was a leftover of an already merged ticket',
          ),
        ),
        isTrue,
      );
    });

    test('rebases when the remote branch still holds a commit that is '
        'neither on main nor gg bookkeeping', () async {
      final bed = makeCommand(repos: ['A']);
      stubIntegrateProbes(bed.git, mainContainedInHead: true);
      stubObsoleteAnalysis(
        bed.git,
        cherry: '+ work',
        extraCommits: 'work\tSomebody else pushed this',
      );
      when(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'ok', ''));

      await runner(bed.command)
          .run(['push', '--input', ticketDir.path, '--verbose']);

      verify(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
    });

    test(
      'rebases when the remote branch adds no commit to the local history',
      () async {
        final bed = makeCommand(repos: ['A']);
        stubIntegrateProbes(bed.git, mainContainedInHead: true);
        stubObsoleteAnalysis(bed.git, extraCommits: '');
        when(
          () => bed.git('git', [
            'pull',
            '--rebase',
            'origin',
            'TICKP',
          ], workingDirectory: any(named: 'workingDirectory')),
        ).thenAnswer((_) async => ProcessResult(0, 0, 'ok', ''));

        await runner(bed.command).run(['push', '--input', ticketDir.path]);

        verify(
          () => bed.git('git', [
            'pull',
            '--rebase',
            'origin',
            'TICKP',
          ], workingDirectory: path.join(ticketDir.path, 'A')),
        ).called(1);
      },
    );

    test('fails with a manual-deletion hint when replacing the obsolete '
        'remote branch is rejected', () async {
      final bed = makeCommand(repos: ['A']);
      stubIntegrateProbes(bed.git, mainContainedInHead: true);
      stubObsoleteAnalysis(
        bed.git,
        cherry: '- work',
        extraCommits: 'work\tFix the rm bug',
      );
      when(
        () => bed.git('git', [
          'push',
          '--force-with-lease=TICKP:abc123',
          '--set-upstream',
          'origin',
          'HEAD:refs/heads/TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(1, 1, '', 'stale info'));

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['push', '--input', ticketDir.path, '--verbose']),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to push.'),
          ),
        ),
      );

      expect(
        messages.any(
          (m) => m.contains(
            '✗ Failed to replace the obsolete branch origin/TICKP',
          ),
        ),
        isTrue,
      );
      expect(
        messages.any((m) => m.contains('git push origin --delete TICKP')),
        isTrue,
      );
    });

    test('aborts the rebase and fails clearly when integrating the remote '
        'feature branch conflicts (no force push)', () async {
      final bed = makeCommand(repos: ['A']);
      stubIntegrateProbes(bed.git);
      when(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer(
        (_) async => ProcessResult(1, 1, '', 'CONFLICT: could not apply'),
      );
      when(
        () => bed.git('git', [
          'rebase',
          '--abort',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, '', ''));

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['push', '--input', ticketDir.path, '--verbose']),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to push.'),
          ),
        ),
      );

      verify(
        () => bed.git('git', [
          'rebase',
          '--abort',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
      expect(
        messages.any(
          (m) => m.contains('✗ Failed to integrate origin/TICKP into A'),
        ),
        isTrue,
      );
      expect(
        messages.any((m) => m.contains('git pull --rebase origin TICKP')),
        isTrue,
      );
      // Never force-push over a real divergence.
      verifyNever(
        () => bed.git(
          'git',
          any(
            that: contains(
              predicate<String>((a) => a.startsWith('--force-with-lease')),
            ),
          ),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
    });

    test('rebases when the repo has no default branch — nothing to compare '
        'the remote branch against', () async {
      final bed = makeCommand(repos: ['A']);
      when(
        () => bed.mainBranch.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(ArgumentError('Could not determine the main branch.'));
      stubIntegrateProbes(bed.git);
      when(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: any(named: 'workingDirectory')),
      ).thenAnswer((_) async => ProcessResult(0, 0, 'ok', ''));

      await runner(bed.command).run(['push', '--input', ticketDir.path]);

      verify(
        () => bed.git('git', [
          'pull',
          '--rebase',
          'origin',
          'TICKP',
        ], workingDirectory: path.join(ticketDir.path, 'A')),
      ).called(1);
      verifyNever(
        () => bed.git(
          'git',
          any(that: contains('cherry')),
          workingDirectory: any(named: 'workingDirectory'),
        ),
      );
    });
  });

  group(
    'DoPushCommand against a real origin whose default branch is develop',
    () {
      /// Runs git [args] in [dir] and returns the trimmed stdout.
      Future<String> git(List<String> args, Directory dir) async {
        final result = await defaultProcessRunner(
          'git',
          args,
          workingDirectory: dir.path,
        );
        if (result.exitCode != 0) {
          fail('git ${args.join(' ')} failed in ${dir.path}: ${result.stderr}');
        }
        return result.stdout.toString().trim();
      }

      /// Real git; everything else (`dart pub get`) succeeds without running.
      Future<ProcessResult> gitOnly(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        Map<String, String>? environment,
        bool runInShell = true,
      }) {
        if (executable != 'git') {
          return Future.value(ProcessResult(0, 0, '', ''));
        }
        return defaultProcessRunner(
          executable,
          arguments,
          workingDirectory: workingDirectory,
          environment: environment,
          runInShell: runInShell,
        );
      }

      test('detects the obsolete remote branch against origin/develop and '
          'replaces it — no main exists anywhere', () async {
        // A bare origin that declares develop as its default branch.
        final remote = Directory(path.join(tempDir.path, 'origin.git'))
          ..createSync();
        await git(['init', '--bare', '--initial-branch=develop'], remote);

        // Seed it the way a finished ticket leaves a remote behind: develop
        // with an initial commit, a ticket branch TICKP with one real commit,
        // and that commit squash-merged into develop while TICKP survives.
        final seed = Directory(path.join(tempDir.path, 'seed'))..createSync();
        await git(['init', '--initial-branch=develop'], seed);
        await git(['config', 'user.email', 'test@example.com'], seed);
        await git(['config', 'user.name', 'Test'], seed);
        await git(['remote', 'add', 'origin', remote.path], seed);
        File(path.join(seed.path, 'pubspec.yaml'))
            .writeAsStringSync('name: C\n');
        await git(['add', '.'], seed);
        await git(['commit', '-m', 'Initial commit'], seed);
        await git(['push', '-u', 'origin', 'develop'], seed);

        await git(['checkout', '-b', 'TICKP'], seed);
        File(path.join(seed.path, 'fix.txt')).writeAsStringSync('fixed\n');
        await git(['add', '.'], seed);
        await git(['commit', '-m', 'Fix the rm bug'], seed);
        await git(['push', '-u', 'origin', 'TICKP'], seed);
        final obsoleteHead = await git(['rev-parse', 'HEAD'], seed);

        await git(['checkout', 'develop'], seed);
        await git(['merge', '--squash', 'TICKP'], seed);
        await git(['commit', '-m', 'Fix the rm bug (#1)'], seed);
        await git(['push', 'origin', 'develop'], seed);

        // The ticket repo: a fresh clone (origin/HEAD → develop) whose ticket
        // branch is rebuilt from the current develop. The remote TICKP is now
        // a leftover whose only commit is on develop by content.
        final repoDir = Directory(path.join(ticketDir.path, 'C'));
        await git(['clone', remote.path, repoDir.path], tempDir);
        await git(['config', 'user.email', 'test@example.com'], repoDir);
        await git(['config', 'user.name', 'Test'], repoDir);
        await git(['checkout', '-b', 'TICKP'], repoDir);
        expect(
          await git([
            'symbolic-ref',
            '--short',
            'refs/remotes/origin/HEAD',
          ], repoDir),
          'origin/develop',
        );
        expect(await git(['branch', '-a'], repoDir), isNot(contains('main')));
        final localHead = await git(['rev-parse', 'HEAD'], repoDir);
        expect(localHead, isNot(obsoleteHead));

        final bed = makeCommand(repos: ['C']);
        final command = DoPushCommand(
          ggLog: ggLog,
          ggDoPush: bed.ggDoPush,
          systemCommit: bed.systemCommit,
          ggState: bed.ggState,
          isCommitted: bed.isCommitted,
          upgradeDependencies: bed.upgradeDeps,
          canCommit: bed.canCommitCmd,
          sortedProcessingList: _sortedList(ticketDir, ['C']),
          processRunner: gitOnly,
          mainBranch: gg_publish.MainBranch(ggLog: ggLog),
          ticketState: bed.ticketState,
          ticketLocalizer: inSyncTicketLocalizer(),
        );

        await runner(command)
            .run(['push', '--input', ticketDir.path, '--verbose']);

        // The leftover was recognized against develop and overwritten with the
        // local state, so the following push is a fast-forward.
        expect(
          messages.any(
            (m) => m.contains(
              'origin/TICKP of C was a leftover of an already merged ticket',
            ),
          ),
          isTrue,
        );
        final remoteTickp = await git([
          'ls-remote',
          '--heads',
          'origin',
          'TICKP',
        ], repoDir);
        expect(remoteTickp, startsWith(localHead));
        verify(
          () => bed.ggDoPush.exec(
            directory: any(
              named: 'directory',
              that: predicate<Directory>((d) => d.path == repoDir.path),
            ),
            ggLog: any(named: 'ggLog'),
            force: false,
          ),
        ).called(1);
        expect(messages, contains('\nAll repos pushed\n'));
      });
    },
  );
}

/// Returns a [MockSortedProcessingList] resolving [repos] inside [ticketDir].
MockSortedProcessingList _sortedList(Directory ticketDir, List<String> repos) {
  final sorted = MockSortedProcessingList();
  when(
    () => sorted.get(
      directory: any(named: 'directory'),
      ggLog: any(named: 'ggLog'),
    ),
  ).thenAnswer(
    (_) async => [
      for (final repo in repos)
        Node(
          name: repo,
          directory: Directory(path.join(ticketDir.path, repo)),
          manifest: DartPackageManifest(pubspec: Pubspec(repo)),
        ),
    ],
  );
  return sorted;
}
