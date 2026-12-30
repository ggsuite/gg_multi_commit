// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_commit/src/commands/can/review.dart';
import 'package:gg_multi_commit/src/commands/did/review.dart';
import 'package:gg_multi_commit/src/commands/do/push.dart';
import 'package:gg_multi_commit/src/commands/do/review.dart';
import 'package:gg_multi_commit/src/tools/open_in_browser.dart';
import 'package:gg_one/gg_one.dart' as gg;
import 'package:gg_publish/gg_publish.dart'
    show PublishedVersion, VersionIncrement;
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:pub_semver/pub_semver.dart';
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:test/test.dart';

import '../../test_helpers.dart';

class MockSortedProcessingList extends Mock implements SortedProcessingList {}

class MockCanReviewCommand extends Mock implements CanReviewCommand {}

class MockDoPushCommand extends Mock implements DoPushCommand {}

class MockCreatePullRequest extends Mock implements gg.CreatePullRequest {}

class MockEnsurePublishConfigIgnored extends Mock
    implements gg.EnsurePublishConfigIgnored {}

class MockPublishedVersion extends Mock implements PublishedVersion {}

class FakeDirectory extends Fake implements Directory {}

/// Answers every select with [answer] and records the questions asked.
class _FakePrompts extends gg.GgPrompts {
  _FakePrompts(this.answer);

  final int answer;
  final asked = <({String prompt, List<String> options})>[];

  /// Called on every select, before it answers.
  void Function()? onSelect;

  /// Whether select throws instead of answering.
  bool fails = false;

  @override
  Future<int> select({
    required String prompt,
    required List<String> options,
    int initialIndex = 0,
  }) async {
    asked.add((prompt: prompt, options: options));
    onSelect?.call();
    if (fails) {
      throw Exception('no terminal');
    }
    return answer;
  }

  @override
  Future<String> input({
    required String prompt,
    String? defaultValue,
    String? initialText,
    bool asMessageEditor = false,
  }) => throw UnimplementedError();
}

class FakeNode extends Fake implements Node {}

/// A deterministic [gg.InteractAdapter] that always picks [index].
class _StubAdapter implements gg.InteractAdapter {
  _StubAdapter(this.index);

  final int index;

  @override
  Future<int> choose({
    required String message,
    required List<String> options,
    int initialIndex = 0,
  }) async => index;
}

/// A [MockCreatePullRequest] that answers every repo with [url] — null when
/// the repo has no provider gg can open a pull request on.
MockCreatePullRequest stubCreatePullRequest({
  String? url = 'https://github.com/ggsuite/A/pull/1',
}) {
  final mock = MockCreatePullRequest();
  when(
    () => mock.get(
      directory: any(named: 'directory'),
      ggLog: any(named: 'ggLog'),
      message: any(named: 'message'),
    ),
  ).thenAnswer((_) async => url);
  return mock;
}

/// All collaborators of a [DoReviewCommand], each pre-stubbed to succeed so a
/// test only has to override the one it is about.
typedef ReviewTestBed = ({
  DoReviewCommand command,
  MockCanReviewCommand canReview,
  MockDoPushCommand doPush,
  MockCreatePullRequest createPullRequest,
  MockTicketState ticketState,
  MockPublishSkipCheck skipCheck,
  MockEnsurePublishConfigIgnored ensureIgnored,
});

void main() {
  late Directory tempDir;
  late Directory ticketsDir;
  late Directory ticketDir;
  final messages = <String>[];

  /// The `strict` of every `addMissingBetween` call.
  final strictFlags = <bool?>[];

  setUpAll(() {
    registerFallbackValue(FakeDirectory());
    registerFallbackValue(FakeNode());
    registerFallbackValue(<Node>[]);
    registerFallbackValue(<String, String>{});
  });

  void ggLog(String msg) => messages.add(rmControls(msg));

  setUp(() {
    messages.clear();
    strictFlags.clear();
    tempDir = Directory.systemTemp.createTempSync('do_review_ticket_test_');
    ticketsDir = Directory(path.join(tempDir.path, 'tickets'))..createSync();
    ticketDir = Directory(path.join(ticketsDir.path, 'TICKDR'))..createSync();
    Directory(path.join(ticketDir.path, 'A')).createSync();
    Directory(path.join(ticketDir.path, 'B')).createSync();
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  /// Builds a [DoReviewCommand] whose collaborators all succeed for the
  /// ticket repos [repos] — every one of which the ticket releases, unless
  /// it is named in [skipped].
  ReviewTestBed makeCommand({
    MockCreatePullRequest? createPullRequest,
    List<String> repos = const ['A'],
    Set<String> skipped = const <String>{},
    EditMessage? editMessage,
    bool hasTerminal = true,
    gg.EditText? editText,
    bool wasReviewed = false,
    bool ensureIgnoredThrows = false,
    AddReposBetween? addReposBetween,
    int increment = 0,
    bool canOfferToOpen = false,
    OpenInBrowser? openInBrowser,
    Set<String> gitOnly = const <String>{},
  }) {
    final canReview = MockCanReviewCommand();
    when(
      () => canReview.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
        force: any(named: 'force'),
      ),
    ).thenAnswer((_) async {});

    final doPush = MockDoPushCommand();
    when(
      () => doPush.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
        verbose: any(named: 'verbose'),
      ),
    ).thenAnswer((_) async {});

    final ticketState = MockTicketState();
    when(
      () => ticketState.writeSuccess(
        ticketDir: any(named: 'ticketDir'),
        subs: any(named: 'subs'),
        key: any(named: 'key'),
      ),
    ).thenAnswer((_) async {});
    // Not reviewed yet — the tests that are about the short-circuit say so
    // themselves.
    when(
      () => ticketState.readSuccess(
        ticketDir: any(named: 'ticketDir'),
        subs: any(named: 'subs'),
        key: any(named: 'key'),
      ),
    ).thenAnswer((_) async => wasReviewed);

    final sortedProcessingList = MockSortedProcessingList();
    when(
      () => sortedProcessingList.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer(
      (_) async => [
        for (final name in repos)
          Node(
            name: name,
            directory: Directory(path.join(ticketDir.path, name)),
            manifest: gitOnly.contains(name)
                ? GitOnlyPackageManifest.example(name: name)
                : DartPackageManifest(pubspec: Pubspec(name)),
          ),
      ],
    );

    final skipCheck = MockPublishSkipCheck();
    when(
      () => skipCheck.get(
        repo: any(named: 'repo'),
        refVersions: any(named: 'refVersions'),
      ),
    ).thenAnswer((invocation) async {
      final repo = invocation.namedArguments[#repo] as Node;
      return skipped.contains(repo.name)
          ? const PublishSkipDecision(
              skip: true,
              reason: 'Nothing changed. Skip publishing.',
            )
          : const PublishSkipDecision(
              skip: false,
              reason: 'the repo contains the manual commit »Fix bug«',
            );
    });

    final publishedVersion = MockPublishedVersion();
    when(
      () => publishedVersion.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async => Version(1, 0, 0));

    final pullRequest = createPullRequest ?? stubCreatePullRequest();

    final ensureIgnored = MockEnsurePublishConfigIgnored();
    when(
      () => ensureIgnored.ensure(
        directory: any(named: 'directory'),
        commit: any(named: 'commit'),
      ),
    ).thenAnswer(
      (_) async => ensureIgnoredThrows ? throw Exception('boom') : true,
    );

    // Adds what the hook adds, as the real localizer does once the ocean
    // graph finds repos between.
    final ticketLocalizer = MockTicketLocalizer();
    when(
      () => ticketLocalizer.addMissingBetween(
        ticketDir: any(named: 'ticketDir'),
        addReposBetween: any(named: 'addReposBetween'),
        ggLog: any(named: 'ggLog'),
        breaking: any(named: 'breaking'),
        strict: any(named: 'strict'),
      ),
    ).thenAnswer((invocation) async {
      final add =
          invocation.namedArguments[#addReposBetween] as AddReposBetween?;
      if (add == null) {
        return const <String>[];
      }
      strictFlags.add(invocation.namedArguments[#strict] as bool?);
      final releases = invocation.namedArguments[#breaking] as Set<String>;
      final log = invocation.namedArguments[#ggLog] as GgLog;
      log(addingBetweenMessage(releases));
      return add(
        ticketDir: invocation.namedArguments[#ticketDir] as Directory,
        releases: releases,
        ggLog: log,
      );
    });

    final command = DoReviewCommand(
      ggLog: ggLog,
      ticketLocalizer: ticketLocalizer,
      canReviewCommand: canReview,
      sortedProcessingList: sortedProcessingList,
      doPushCommand: doPush,
      createPullRequest: pullRequest,
      ticketState: ticketState,
      publishPlanner: PublishPlanner(
        ggLog: ggLog,
        publishSkipCheck: skipCheck,
        publishedVersion: publishedVersion,
        readManifestVersion: (_) async => '1.0.0',
        versionSelector: gg.VersionSelector(adapter: _StubAdapter(increment)),
        editMessage: editMessage ?? (initial) async => initial,
        editText:
            editText ??
            ({required prompt, required text, required fileName}) async => null,
        hasTerminal: () => hasTerminal,
      ),
      ensureIgnored: ensureIgnored,
      addReposBetween: addReposBetween,
      hasTerminal: () => canOfferToOpen,
      openInBrowser: openInBrowser,
    );

    return (
      command: command,
      canReview: canReview,
      doPush: doPush,
      createPullRequest: pullRequest,
      ticketState: ticketState,
      skipCheck: skipCheck,
      ensureIgnored: ensureIgnored,
    );
  }

  CommandRunner<void> runner(DoReviewCommand command) =>
      CommandRunner<void>('test', 'do review ticket')..addCommand(command);

  group('DoReviewCommand (ticket-wide)', () {
    test('fails outside any ticket folder', () async {
      await expectLater(
        runner(DoReviewCommand(ggLog: ggLog))
            .run(['review', '--input', tempDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            'Exception: Not inside a ticket folder',
          ),
        ),
      );
      expect(messages, [
        '\n'
            'Prepare review',
        'Please run this command inside a ticket folder.',
        'Or name the ticket with -i <ticket>',
      ]);
    });

    test('logs when there are no repositories', () async {
      final emptyTicket = Directory(path.join(ticketsDir.path, 'EMPTY'))
        ..createSync();
      await runner(DoReviewCommand(ggLog: ggLog))
          .run(['review', '--input', emptyTicket.path]);
      expect(messages, contains('⚠️ No repos in this ticket'));
    });

    test('runs can review, pushes, opens the pull requests and records the '
        'review', () async {
      final bed = makeCommand(
        createPullRequest: stubCreatePullRequest(
          url: 'https://github.com/ggsuite/A/pull/7',
        ),
      );

      await runner(bed.command)
          .run(['review', '--verbose', '--input', ticketDir.path]);

      verifyInOrder([
        () => bed.canReview.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
        () => bed.doPush.exec(
          directory: any(
            named: 'directory',
            that: isA<Directory>().having(
              (d) => d.path,
              'path',
              ticketDir.path,
            ),
          ),
          ggLog: any(named: 'ggLog'),
          verbose: true,
        ),
        () => bed.createPullRequest.get(
          directory: any(
            named: 'directory',
            that: isA<Directory>().having(
              (d) => d.path,
              'path',
              path.join(ticketDir.path, 'A'),
            ),
          ),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
        ),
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
          key: DidReviewCommand.stateKey,
        ),
      ]);

      expect(messages, [
        '\nPrepare review',
        '⌛️ Can review?',
        '✓ Can review?',
        // The planning pass announces the repo it asks the publish
        // questions for.
        '\nA',
        '⌛️ Creating pull requests',
        '✓ Creating pull requests',
        '\n✓ Please open and review:',
        // The printed url leads directly to the changes of the pull request.
        '  https://github.com/ggsuite/A/pull/7/changes',
        '\n',
      ]);
    });

    test(
      'skips the review when the current state was reviewed already',
      () async {
        final bed = makeCommand(wasReviewed: true);

        await inFolder(
          ticketDir,
          () => runner(bed.command).run(['review', '--input', ticketDir.path]),
        );

        expect(messages, [
          '\nPrepare review',
          '\n✓ Already reviewed. Review again with '
              '"gg do review --force".\n',
        ]);

        // Outside of the ticket folder the command names the ticket.
        messages.clear();
        await inFolder(
          ticketDir.parent,
          () => runner(bed.command).run(['review', '--input', ticketDir.path]),
        );
        expect(
          messages.last,
          '\n✓ Already reviewed. Review again with '
          '"gg do review --force -i ${path.basename(ticketDir.path)}".\n',
        );

        // Nothing below the check ran — and the flag was not rewritten either.
        verifyNever(
          () => bed.canReview.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            force: any(named: 'force'),
          ),
        );
        verifyNever(
          () => bed.doPush.exec(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            verbose: any(named: 'verbose'),
          ),
        );
        verifyNever(
          () => bed.createPullRequest.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: any(named: 'message'),
            body: any(named: 'body'),
          ),
        );
        verifyNever(
          () => bed.ticketState.writeSuccess(
            ticketDir: any(named: 'ticketDir'),
            subs: any(named: 'subs'),
            key: any(named: 'key'),
          ),
        );
      },
    );

    test('--force reviews a state that was reviewed already', () async {
      final bed = makeCommand(wasReviewed: true);

      await runner(bed.command)
          .run(['review', '--force', '--input', ticketDir.path]);

      // The whole run happened — and `can review` was forced along with it,
      // so its own cached success is bypassed too.
      verify(
        () => bed.canReview.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: true,
        ),
      ).called(1);
      verify(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        ),
      ).called(1);
      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      ).called(1);
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });

    test('does not force can review without --force', () async {
      final bed = makeCommand();

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.canReview.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: false,
        ),
      ).called(1);
    });

    test('fails and stops when can review fails', () async {
      final bed = makeCommand();
      when(
        () => bed.canReview.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: any(named: 'force'),
        ),
      ).thenThrow(Exception('Uncommitted changes in A'));

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['review', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Uncommitted changes in A'),
          ),
        ),
      );

      // The reason is logged even without --verbose.
      expect(
        messages.any((m) => m.contains('Uncommitted changes in A')),
        isTrue,
      );
      verifyNever(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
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

    test('fails when the push fails and does not record the review', () async {
      final bed = makeCommand();
      when(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        ),
      ).thenThrow(Exception('Failed to push.'));

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['review', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Failed to push.'),
          ),
        ),
      );

      verifyNever(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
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

    test('passes a merge conflict of the push through unwrapped', () async {
      final bed = makeCommand();
      when(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        ),
      ).thenThrow(
        MergeConflictException(
          'Merging origin/main into A produced conflicts:\n'
          ' - A/CHANGELOG.md\n'
          'Please resolve the conflicts. Then execute: '
          "gg do commit -m 'Merge main' --no-log",
        ),
      );

      await expectLater(
        () async =>
            await runner(bed.command)
                .run(['review', '--input', ticketDir.path]),
        throwsA(
          isA<MergeConflictException>().having(
            (e) => rmControls(e.toString()),
            'message',
            allOf(
              contains(' - A/CHANGELOG.md'),
              contains("gg do commit -m 'Merge main' --no-log"),
            ),
          ),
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

    test('does not touch the dependency references of any repo', () async {
      // The review must not rewrite manifests anymore: the feature branches
      // keep their local path references, and whoever checks them out
      // recreates the setup from ticket.json.
      final bed = makeCommand();
      final pubspec = File(path.join(ticketDir.path, 'A', 'pubspec.yaml'))
        ..writeAsStringSync('name: A\ndependencies:\n  b:\n    path: ../B\n');
      final overrides = File(
        path.join(ticketDir.path, 'A', 'pubspec_overrides.yaml'),
      )..writeAsStringSync('dependency_overrides:\n  b:\n    path: ../B\n');

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        pubspec.readAsStringSync(),
        'name: A\ndependencies:\n  b:\n    path: ../B\n',
      );
      expect(
        overrides.readAsStringSync(),
        'dependency_overrides:\n  b:\n    path: ../B\n',
      );
    });
  });

  group('DoReviewCommand publish config visibility', () {
    test('hides the publish files of every repo', () async {
      // The plan writes a publish_config.json into each repo. Unless the
      // .gitignore names it, it stays behind as an untracked change.
      final bed = makeCommand(repos: ['A', 'B']);

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      final directories = verify(
        () => bed.ensureIgnored.ensure(
          directory: captureAny(named: 'directory'),
          commit: any(named: 'commit'),
        ),
      ).captured.cast<Directory>().map((d) => path.basename(d.path)).toList();

      expect(directories, ['A', 'B']);
    });

    test('hides them before the push, not after', () async {
      // The .gitignore commit has to ride along on the push. Written
      // afterwards it would stay behind unpushed - trading one leftover
      // change for another.
      final order = <String>[];
      final bed = makeCommand();
      when(
        () => bed.ensureIgnored.ensure(
          directory: any(named: 'directory'),
          commit: any(named: 'commit'),
        ),
      ).thenAnswer((_) async {
        order.add('ensure');
        return true;
      });
      when(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        ),
      ).thenAnswer((_) async => order.add('push'));

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(order, ['ensure', 'push']);
    });

    test('warns but reviews on when a repo cannot be healed', () async {
      // A .gitignore entry is not worth losing a reviewable push over - and
      // the publish repeats the same call before it writes.
      final bed = makeCommand(ensureIgnoredThrows: true);

      await runner(bed.command)
          .run(['review', '--input', ticketDir.path, '--verbose']);

      expect(messages.join('\n'), contains('Could not update .gitignore of A'));
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: any(named: 'key'),
        ),
      ).called(1);
    });

    test('hides nothing when the review is short-circuited', () async {
      // A state that was reviewed already returns before the push - and
      // touching a .gitignore there would be work nobody asked for.
      final bed = makeCommand(wasReviewed: true);

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verifyNever(
        () => bed.ensureIgnored.ensure(
          directory: any(named: 'directory'),
          commit: any(named: 'commit'),
        ),
      );
    });
  });

  group('DoReviewCommand pull requests', () {
    test('use the ticket description as message', () async {
      File(path.join(ticketDir.path, ticketJsonFileName)).writeAsStringSync(
        jsonEncode(<String, String>{
          'issue_id': 'TICKDR',
          'description': 'Create pull requests while reviewing',
        }),
      );
      final bed = makeCommand();

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Create pull requests while reviewing',
        ),
      ).called(1);
    });

    test('use the generic merge message when the ticket has no '
        'description', () async {
      // Nothing seeds the merge message, so the plan falls back to the
      // generic »Publish <repo>« — and that is the pull request's title.
      final bed = makeCommand();

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Publish A',
        ),
      ).called(1);
    });

    test('fall back to the ticket name when the plan has no message', () async {
      // A headless review asks nothing, so no merge message exists yet — the
      // ticket description, else the ticket name, titles the pull request.
      final bed = makeCommand(hasTerminal: false);

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'TICKDR',
        ),
      ).called(1);
    });

    test('link directly to the changes of a GitHub pull request', () async {
      final bed = makeCommand(
        createPullRequest: stubCreatePullRequest(
          url: 'https://github.com/ggsuite/gg_multi/pull/59',
        ),
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        messages,
        contains('  https://github.com/ggsuite/gg_multi/pull/59/changes'),
      );
    });

    test(
      'link directly to the files of an Azure DevOps pull request',
      () async {
        final bed = makeCommand(
          createPullRequest: stubCreatePullRequest(
            url: 'https://dev.azure.com/org/p/_git/repo/pullrequest/42',
          ),
        );

        await runner(bed.command).run(['review', '--input', ticketDir.path]);

        expect(
          messages,
          contains(
            '  https://dev.azure.com/org/p/_git/repo/pullrequest/42?_a=files',
          ),
        );
      },
    );

    test('print the url of an unknown provider untouched', () async {
      final bed = makeCommand(
        createPullRequest: stubCreatePullRequest(
          url: 'https://gitlab.example.com/repo/-/merge_requests/7',
        ),
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        messages,
        contains('  https://gitlab.example.com/repo/-/merge_requests/7'),
      );
    });

    test('print nothing when the provider supports none', () async {
      final bed = makeCommand(
        createPullRequest: stubCreatePullRequest(url: null),
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        messages.any((m) => m.contains('Please open and review:')),
        isFalse,
      );
    });

    test('report a failure without failing the review', () async {
      final createPullRequest = MockCreatePullRequest();
      when(
        () => createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
        ),
      ).thenThrow(Exception('gh not installed'));
      final bed = makeCommand(createPullRequest: createPullRequest);

      await inFolder(
        ticketDir.parent,
        () => runner(bed.command).run(['review', '--input', ticketDir.path]),
      );

      final name = path.basename(ticketDir.path);
      expect(
        messages.any(
          (m) =>
              m.contains('No pull request for A') &&
              m.contains('or run "gg do review -i $name" again.') &&
              m.contains('gh not installed'),
        ),
        isTrue,
      );
      // The review itself succeeded — the branch is on the remote — so the
      // review is still recorded.
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });
  });

  group('DoReviewCommand open pull requests in the browser', () {
    late List<List<String>> started;
    late OpenInBrowser openInBrowser;

    setUp(() {
      started = [];
      openInBrowser = OpenInBrowser(
        operatingSystem: 'linux',
        startDetached: (executable, arguments) async =>
            started.add([executable, ...arguments]),
      );
    });

    tearDown(() => gg.GgPrompts.current = null);

    ReviewTestBed bedWithTwoRepos({bool canOfferToOpen = true}) {
      Directory(path.join(ticketDir.path, 'B')).createSync(recursive: true);
      final createPullRequest = MockCreatePullRequest();
      when(
        () => createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      ).thenAnswer((invocation) async {
        final dir = invocation.namedArguments[#directory] as Directory;
        return 'https://github.com/ggsuite/${path.basename(dir.path)}/pull/1';
      });
      return makeCommand(
        repos: ['A', 'B'],
        createPullRequest: createPullRequest,
        canOfferToOpen: canOfferToOpen,
        openInBrowser: openInBrowser,
      );
    }

    test('opens every pull request in a tab of its own on request', () async {
      final prompts = _FakePrompts(0);
      gg.GgPrompts.current = prompts;
      final bed = bedWithTwoRepos();

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(prompts.asked.single.options, ['Open 2 PRs in Browser', 'Skip']);
      expect(started, [
        ['xdg-open', 'https://github.com/ggsuite/A/pull/1/changes'],
        ['xdg-open', 'https://github.com/ggsuite/B/pull/1/changes'],
      ]);
    });

    test('opens nothing when the user skips', () async {
      final prompts = _FakePrompts(1);
      gg.GgPrompts.current = prompts;
      final bed = makeCommand(
        canOfferToOpen: true,
        openInBrowser: openInBrowser,
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      // A single pull request is named in the singular.
      expect(prompts.asked.single.options.first, 'Open 1 PR in Browser');
      expect(started, isEmpty);
    });

    for (final (name, terminal, review)
        in <(String, bool, Future<void> Function(DoReviewCommand))>[
          (
            'without a terminal',
            false,
            (command) =>
                runner(command).run(['review', '--input', ticketDir.path]),
          ),
          (
            'with --no-interactive',
            true,
            (command) => runner(command)
                .run(['review', '--input', ticketDir.path, '--no-interactive']),
          ),
          (
            'when another command runs the review',
            true,
            (command) => command.get(directory: ticketDir, ggLog: ggLog),
          ),
        ]) {
      test('asks nothing $name', () async {
        final prompts = _FakePrompts(0);
        gg.GgPrompts.current = prompts;

        await review(bedWithTwoRepos(canOfferToOpen: terminal).command);

        expect(prompts.asked, isEmpty);
        expect(started, isEmpty);
      });
    }

    test('asks after the review is recorded and the failures are '
        'reported', () async {
      final prompts = _FakePrompts(1);
      gg.GgPrompts.current = prompts;
      final bed = bedWithTwoRepos();
      when(
        () => bed.createPullRequest.get(
          directory: any(
            named: 'directory',
            that: predicate<Directory>((d) => path.basename(d.path) == 'B'),
          ),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      ).thenThrow(Exception('gh failed'));
      var reportedBeforeAsking = false;
      var recordedBeforeAsking = false;
      prompts.onSelect = () {
        reportedBeforeAsking = messages.any(
          (m) => m.contains('No pull request for B'),
        );
        recordedBeforeAsking =
            verify(
              () => bed.ticketState.writeSuccess(
                ticketDir: any(named: 'ticketDir'),
                subs: any(named: 'subs'),
                key: DidReviewCommand.stateKey,
              ),
            ).callCount ==
            1;
      };

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(prompts.asked.single.options.first, 'Open 1 PR in Browser');
      expect(reportedBeforeAsking, isTrue);
      expect(recordedBeforeAsking, isTrue);
    });

    test('warns without failing when the prompt breaks', () async {
      gg.GgPrompts.current = _FakePrompts(0)..fails = true;
      final bed = bedWithTwoRepos();

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        messages.any((m) => m.contains('Could not open the pull requests')),
        isTrue,
      );
      expect(started, isEmpty);
    });

    test('warns without failing when the browser cannot start', () async {
      gg.GgPrompts.current = _FakePrompts(0);
      openInBrowser = OpenInBrowser(
        operatingSystem: 'linux',
        startDetached: (_, _) async =>
            throw const ProcessException('xdg-open', [], 'not found'),
      );
      final bed = bedWithTwoRepos();

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        messages.any((m) => m.contains('Could not open the pull requests')),
        isTrue,
      );
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });
  });

  group('DoReviewCommand breaking releases', () {
    /// Records a major release of A, as an earlier review answered it.
    Future<void> recordMajorA() =>
        gg.RepoPublishConfig(
          versionIncrement: VersionIncrement.major,
          mergeMessage: 'Break A',
        ).save(
          file: gg.repoPublishConfigFile(
            Directory(path.join(ticketDir.path, 'A')),
          ),
        );

    test('adds the repos between a breaking release and reviews again with '
        'them', () async {
      await recordMajorA();
      // The ticket list grows with what the hook adds.
      final repos = ['A'];
      final calls = <Set<String>>[];
      final bed = makeCommand(
        repos: repos,
        skipped: {'M', 'N'},
        addReposBetween:
            ({required ticketDir, required releases, required ggLog}) async {
              calls.add(releases);
              for (final name in ['M', 'N']) {
                Directory(path.join(ticketDir.path, name)).createSync();
                repos.add(name);
              }
              return ['M', 'N'];
            },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      // Asked once for A; the second round finds A handled and M, N skipped.
      expect(calls, [
        {'A'},
      ]);
      // A repo left out would stop the publish, so the review stops too.
      expect(strictFlags, [true]);
      verify(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        ),
      ).called(2);
      expect(
        messages,
        containsAllInOrder([
          '\n✓ The release of A breaks its dependents — adding the repos '
              'between it and the ticket repos depending on it',
          '⚠️ Added M, N to the ticket — reviewing again with them.',
        ]),
      );
      // The review state covers the repos added.
      final subs =
          verify(
                () => bed.ticketState.writeSuccess(
                  ticketDir: any(named: 'ticketDir'),
                  subs: captureAny(named: 'subs'),
                  key: any(named: 'key'),
                ),
              ).captured.single
              as List<Node>;
      expect(subs.map((n) => n.name), ['A', 'M', 'N']);
    });

    test('--reask-version asks again in the first round only', () async {
      await recordMajorA();
      final repos = ['A'];
      final seeds = <String>[];
      final bed = makeCommand(
        repos: repos,
        skipped: {'M'},
        // The stub picks major, so A stays breaking.
        increment: 2,
        editMessage: (initial) async {
          seeds.add(initial);
          return initial;
        },
        addReposBetween:
            ({required ticketDir, required releases, required ggLog}) async {
              Directory(path.join(ticketDir.path, 'M')).createSync();
              repos.add('M');
              return ['M'];
            },
      );

      await runner(bed.command)
          .run(['review', '--reask-version', '--input', ticketDir.path]);

      // M was added — A stayed breaking —, and A was asked once.
      expect(repos, ['A', 'M']);
      expect(seeds, ['Break A']);
    });

    test('reviews a git repo without a manifest: its major release breaks '
        'nothing', () async {
      final helm = Directory(path.join(ticketDir.path, 'helm'))..createSync();
      Directory(path.join(helm.path, '.git')).createSync();
      final allReleases = <Set<String>>[];
      final bed = makeCommand(
        repos: ['A', 'helm'],
        gitOnly: {'helm'},
        // The stub picks major for both.
        increment: 2,
        addReposBetween:
            ({required ticketDir, required releases, required ggLog}) async {
              allReleases.add(releases);
              return const <String>[];
            },
      );
      when(
        () => bed.skipCheck.get(
          repo: any(named: 'repo'),
          refVersions: any(named: 'refVersions'),
        ),
      ).thenAnswer((invocation) async {
        final refs =
            invocation.namedArguments[#refVersions] as Map<String, String>;
        // Nothing passes helm's version on to the repos after it.
        expect(refs.keys, isNot(contains('helm')));
        return const PublishSkipDecision(skip: false, reason: 'changed');
      });
      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      final prs = verify(
        () => bed.createPullRequest.get(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      ).captured;
      expect(
        prs.map((dir) => path.basename((dir as Directory).path)),
        unorderedEquals(['A', 'helm']),
      );
      expect(allReleases, isNotEmpty);
      expect(allReleases.every((r) => !r.contains('helm')), isTrue);
    });

    test('reviews once when nothing is missing between', () async {
      await recordMajorA();
      var calls = 0;
      final bed = makeCommand(
        addReposBetween:
            ({required ticketDir, required releases, required ggLog}) async {
              calls++;
              return const <String>[];
            },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(calls, 1);
      verify(
        () => bed.doPush.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          verbose: any(named: 'verbose'),
        ),
      ).called(1);
      expect(messages, isNot(contains(startsWith('⚠️ Added'))));
    });

    test('adds nothing for a release that does not break', () async {
      var calls = 0;
      final bed = makeCommand(
        addReposBetween:
            ({required ticketDir, required releases, required ggLog}) async {
              calls++;
              return const <String>[];
            },
      );

      // The stub answers patch for A.
      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(calls, 0);
    });
  });

  group('DoReviewCommand release plan', () {
    /// The publish configuration `do review` writes for one repository.
    File configFile(String repo) =>
        gg.repoPublishConfigFile(Directory(path.join(ticketDir.path, repo)));

    /// The answers `do review` recorded for [repo].
    gg.RepoPublishConfig configOf(String repo) => gg.RepoPublishConfig.tryLoad(
      Directory(path.join(ticketDir.path, repo)),
    )!;

    test('opens no pull request for a repo that is not released', () async {
      // B only sits between two changed packages: it carries no change of
      // its own, so it is neither released nor worth a reviewer's time.
      Directory(path.join(ticketDir.path, 'B')).createSync(recursive: true);
      final bed = makeCommand(repos: ['A', 'B'], skipped: {'B'});

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      final opened = verify(
        () => bed.createPullRequest.get(
          directory: captureAny(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      ).captured.map((d) => path.basename((d as Directory).path)).toList();
      expect(opened, ['A']);

      // And the user is told why B was left out.
      expect(
        messages.any(
          (m) =>
              m.contains('Not published — no pull request.') &&
              m.contains('Nothing changed.'),
        ),
        isTrue,
      );
    });

    test('asks the publish questions only for the released repos', () async {
      final seeds = <String>[];
      final bed = makeCommand(
        repos: ['A', 'B'],
        skipped: {'B'},
        editMessage: (initial) async {
          seeds.add(initial);
          return 'answered';
        },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      // Exactly one question round — for A.
      expect(seeds, hasLength(1));

      expect(configOf('A').versionIncrement, VersionIncrement.patch);
      expect(configOf('A').mergeMessage, 'answered');
      // B gets a file too — it is where the AI records B's commits — but the
      // questions were never asked for it, so it holds no answers.
      expect(configOf('B').mergeMessage, isNull);
      expect(configOf('B').versionIncrement, isNull);
    });

    test('the merge message becomes the pull request title', () async {
      final bed = makeCommand(editMessage: (_) async => 'Fix the login flow');

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Fix the login flow',
          body: any(named: 'body'),
        ),
      ).called(1);
    });

    test('asks nothing again that an earlier review recorded', () async {
      Directory(path.join(ticketDir.path, 'B')).createSync(recursive: true);
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.major,
        mergeMessage: 'kept',
      ).save(file: configFile('A'));

      final seeds = <String>[];
      final bed = makeCommand(
        repos: ['A', 'B'],
        editMessage: (initial) async {
          seeds.add(initial);
          return initial.isEmpty ? 'fresh' : initial;
        },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      // Only B is asked: A's version increment and merge message are on
      // record, and a recorded answer is not asked for a second time.
      expect(seeds, ['']);
      expect(configOf('A').versionIncrement, VersionIncrement.major);
      expect(configOf('A').mergeMessage, 'kept');
      expect(configOf('B').mergeMessage, 'fresh');

      // A is not even announced — nothing was asked for it.
      expect(messages, isNot(contains('\nA')));
    });

    test('--reask-version asks again, pre-filled with what an earlier review '
        'recorded', () async {
      Directory(path.join(ticketDir.path, 'B')).createSync(recursive: true);
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.major,
        mergeMessage: 'kept',
      ).save(file: configFile('A'));

      final seeds = <String>[];
      final bed = makeCommand(
        repos: ['A', 'B'],
        editMessage: (initial) async {
          seeds.add(initial);
          return initial.isEmpty ? 'fresh' : initial;
        },
      );

      await runner(bed.command)
          .run(['review', '--reask-version', '--input', ticketDir.path]);

      // Both repos are asked — A's editor pre-filled with its recorded
      // answer, B's with nothing. That is how a choice stays correctable.
      expect(seeds, ['kept', '']);
      expect(configOf('A').mergeMessage, 'kept');
      expect(configOf('B').mergeMessage, 'fresh');
    });

    test('asks every repo on one sheet in the editor', () async {
      Directory(path.join(ticketDir.path, 'B')).createSync(recursive: true);
      final sheets = <String>[];
      final seeds = <String>[];
      final bed = makeCommand(
        repos: ['A', 'B'],
        editMessage: (initial) async {
          seeds.add(initial);
          return initial;
        },
        editText: ({required prompt, required text, required fileName}) async {
          sheets.add(text);
          return '{"A": {"versionIncrement": "minor", "mergeMessage": ["MA"]},'
              ' "B": {"mergeMessage": ["MB"]}}';
        },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(seeds, isEmpty);
      expect(sheets, hasLength(1));
      expect(configOf('A').mergeMessage, 'MA');
      expect(configOf('A').versionIncrement, VersionIncrement.minor);
      expect(configOf('B').mergeMessage, 'MB');
      expect(configOf('B').versionIncrement, VersionIncrement.patch);
    });

    test(
      '--no-interactive asks nothing and takes the ticket description',
      () async {
        File(path.join(ticketDir.path, ticketJsonFileName)).writeAsStringSync(
          jsonEncode(<String, String>{'description': 'Ticket desc'}),
        );
        final seeds = <String>[];
        final bed = makeCommand(
          editMessage: (initial) async {
            seeds.add(initial);
            return initial;
          },
          editText: ({required prompt, required text, required fileName}) =>
              fail('No sheet with --no-interactive.'),
        );

        await runner(bed.command)
            .run(['review', '--no-interactive', '--input', ticketDir.path]);

        expect(seeds, isEmpty);
        verify(
          () => bed.createPullRequest.get(
            directory: any(named: 'directory'),
            ggLog: any(named: 'ggLog'),
            message: 'Ticket desc',
            body: any(named: 'body'),
          ),
        ).called(1);
        // The default is no answer: `do publish` derives it itself, and its
        // `-m` must still win. The increment stays open as well — `do
        // publish` asks or fails for it.
        expect(configOf('A').mergeMessage, isNull);
        expect(configOf('A').versionIncrement, isNull);
      },
    );

    test('opens the pull requests when the editor fails', () async {
      // An editor that exits with an error: the questions are asked one by
      // one instead.
      final seeds = <String>[];
      final bed = makeCommand(
        editMessage: (initial) async {
          seeds.add(initial);
          return 'Asked';
        },
        editText: ({required prompt, required text, required fileName}) =>
            throw Exception('code exited with 1'),
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(seeds, hasLength(1));
      expect(configOf('A').mergeMessage, 'Asked');
      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Asked',
          body: any(named: 'body'),
        ),
      ).called(1);
    });

    test('opens the pull requests when the sheet is left invalid', () async {
      var opened = 0;
      final bed = makeCommand(
        editMessage: (_) async => 'Asked',
        editText: ({required prompt, required text, required fileName}) async {
          if (++opened > 5) fail('The sheet is opened again and again.');
          // Broken once, then closed unchanged with the error on top.
          return text.startsWith(gg.MessageSheet.errorPrefix)
              ? text
              : '{ broken';
        },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(configOf('A').mergeMessage, 'Asked');
      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Asked',
          body: any(named: 'body'),
        ),
      ).called(1);
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });

    test('opens the pull requests when asking fails altogether', () async {
      // Even the prompt breaks: the plan is made without questions, and the
      // answers are left to `do publish`.
      File(path.join(ticketDir.path, ticketJsonFileName)).writeAsStringSync(
        jsonEncode(<String, String>{'description': 'Ticket desc'}),
      );
      final bed = makeCommand(
        editMessage: (_) async => throw Exception('no prompt'),
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(
        messages.any((m) => m.contains('Could not ask the publish questions')),
        isTrue,
      );
      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Ticket desc',
          body: any(named: 'body'),
        ),
      ).called(1);
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
      // Nothing was answered, so nothing is recorded.
      expect(configFile('A').existsSync(), isFalse);
    });

    test('--force alone asks nothing again', () async {
      // Forcing is about the hash, not about the questions: it re-runs a
      // review the hash would skip, and still reuses every recorded answer.
      Directory(path.join(ticketDir.path, 'B')).createSync(recursive: true);
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.major,
        mergeMessage: 'kept',
      ).save(file: configFile('A'));

      final seeds = <String>[];
      final bed = makeCommand(
        repos: ['A', 'B'],
        wasReviewed: true,
        editMessage: (initial) async {
          seeds.add(initial);
          return initial.isEmpty ? 'fresh' : initial;
        },
      );

      await runner(bed.command)
          .run(['review', '--force', '--input', ticketDir.path]);

      expect(seeds, ['']);
      expect(configOf('A').mergeMessage, 'kept');
    });

    test('--reask-version reviews a state that was reviewed already', () async {
      // Without this, the flag would ask nothing at all in the very case it
      // is meant for: the version was answered, nothing else changed, and
      // the answer turns out to be wrong.
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.major,
        mergeMessage: 'kept',
      ).save(file: configFile('A'));

      final seeds = <String>[];
      final bed = makeCommand(
        wasReviewed: true,
        editMessage: (initial) async {
          seeds.add(initial);
          return initial;
        },
      );

      await runner(bed.command)
          .run(['review', '--reask-version', '--input', ticketDir.path]);

      expect(seeds, ['kept']);
      // `can review` is not forced by it — only the questions are.
      verify(
        () => bed.canReview.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          force: false,
        ),
      ).called(1);
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });

    test('carries the recorded commits into the pull request body', () async {
      await gg.RepoPublishConfig(
        commits: [gg.CommitMessage(firstLine: 'Add tracking')],
      ).save(file: configFile('A'));

      final bed = makeCommand(editMessage: (_) async => 'Title');

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: 'Title',
          body: '- Add tracking',
        ),
      ).called(1);
    });

    test('writes no configuration when nothing is released', () async {
      final bed = makeCommand(skipped: {'A'});

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      expect(configFile('A').existsSync(), isFalse);
      verifyNever(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      );
      expect(
        messages.any((m) => m.contains('the ticket releases nothing')),
        isTrue,
      );
      // The review is still recorded — the state was pushed and looked at.
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });

    test('leaves the config of an unfinished publish untouched', () async {
      // A `--continue` is waiting to finish that run; rewriting its answers
      // would strand it.
      await gg.RepoPublishConfig(
        versionIncrement: VersionIncrement.patch,
        mergeMessage: 'from the publish',
      ).save(file: configFile('A'));
      final before = configFile('A').readAsStringSync();
      await gg.PublishState(status: 'published').save(
        file: gg.publishStateFile(Directory(path.join(ticketDir.path, 'A'))),
      );

      final asked = <String>[];
      final bed = makeCommand(
        editMessage: (initial) async {
          asked.add(initial);
          return initial;
        },
      );

      await inFolder(
        ticketDir.parent,
        () => runner(bed.command).run(['review', '--input', ticketDir.path]),
      );

      expect(asked, isEmpty);
      expect(configFile('A').readAsStringSync(), before);
      final name = path.basename(ticketDir.path);
      expect(
        messages.any(
          (m) =>
              m.contains('An unfinished publish is in progress') &&
              m.contains('Finish it with "gg do publish --continue -i $name".'),
        ),
        isTrue,
      );
    });

    test('reads the answers of a legacy ticket-level config', () async {
      legacyTicketPublishConfigFile(ticketDir)
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'repos': {
              'A': {'version_increment': 'major', 'merge_message': 'legacy'},
            },
          }),
        );

      final seeds = <String>[];
      final bed = makeCommand(
        editMessage: (initial) async {
          seeds.add(initial);
          return initial;
        },
      );

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      // The legacy answers count as answered, so nothing is asked again …
      expect(seeds, isEmpty);
      // … and they are carried over: only the new per-repo file is written
      // from now on.
      expect(configOf('A').mergeMessage, 'legacy');
      expect(configOf('A').versionIncrement, VersionIncrement.major);
    });

    test('never fails the review when no question can be answered', () async {
      // No terminal to ask on: `gg do publish` will ask instead — the review
      // still filters the pull requests and records itself.
      final bed = makeCommand(hasTerminal: false);

      await runner(bed.command).run(['review', '--input', ticketDir.path]);

      verify(
        () => bed.createPullRequest.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
          message: any(named: 'message'),
          body: any(named: 'body'),
        ),
      ).called(1);
      verify(
        () => bed.ticketState.writeSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).called(1);
    });
  });
}
