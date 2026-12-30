// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:gg_local_package_dependencies/gg_local_package_dependencies.dart';
import 'package:gg_multi_core/gg_multi_core.dart';
import 'package:gg_multi_commit/src/commands/did/push.dart';
import 'package:gg_multi_commit/src/commands/did/review.dart';
import 'package:gg_status_printer/gg_status_printer.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as path;
import 'package:pubspec_parse/pubspec_parse.dart';
import 'package:test/test.dart';

import '../../test_helpers.dart';

class MockSortedProcessingList extends Mock implements SortedProcessingList {}

class FakeDirectory extends Fake implements Directory {}

void main() {
  late Directory tempDir;
  late Directory ticketsDir;
  late Directory ticketDir;
  late MockSortedProcessingList sortedProcessingList;
  late MockTicketState ticketState;
  late MockDidPushCommand didPushCommand;
  final messages = <String>[];

  setUpAll(() {
    registerFallbackValue(FakeDirectory());
    registerFallbackValue(<Node>[]);
  });

  void ggLog(String msg) => messages.add(rmControls(msg));

  DidReviewCommand command() => DidReviewCommand(
    ggLog: ggLog,
    sortedProcessingList: sortedProcessingList,
    ticketState: ticketState,
    didPushCommand: didPushCommand,
  );

  CommandRunner<void> runner() =>
      CommandRunner<void>('test', 'did review ticket')..addCommand(command());

  setUp(() {
    messages.clear();
    tempDir = Directory.systemTemp.createTempSync('did_review_ticket_test_');
    ticketsDir = Directory(path.join(tempDir.path, 'tickets'))..createSync();
    ticketDir = Directory(path.join(ticketsDir.path, 'TICKDR'))..createSync();
    Directory(path.join(ticketDir.path, 'A')).createSync();

    sortedProcessingList = MockSortedProcessingList();
    when(
      () => sortedProcessingList.get(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer(
      (_) async => [
        Node(
          name: 'A',
          directory: Directory(path.join(ticketDir.path, 'A')),
          manifest: DartPackageManifest(pubspec: Pubspec('A')),
        ),
      ],
    );

    ticketState = MockTicketState();

    // The chained »did push« (which itself chains »did commit«) passes by
    // default; tests about the chain override it.
    didPushCommand = MockDidPushCommand();
    when(
      () => didPushCommand.exec(
        directory: any(named: 'directory'),
        ggLog: any(named: 'ggLog'),
      ),
    ).thenAnswer((_) async {});
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('DidReviewCommand', () {
    test('has the state key the other commands share', () {
      expect(DidReviewCommand.stateKey, 'didReview');
    });

    test('constructs its default collaborators', () {
      expect(() => DidReviewCommand(ggLog: ggLog), returnsNormally);
    });

    test('fails outside any ticket folder', () async {
      await expectLater(
        () async => await runner().run(['review', '--input', tempDir.path]),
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
      when(
        () => sortedProcessingList.get(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenAnswer((_) async => <Node>[]);

      await runner().run(['review', '--input', ticketDir.path]);

      expect(messages, contains('⚠️ No repos in this ticket'));
    });

    test('reports a missing push first and skips the review check', () async {
      // A review presupposes pushed commits: the chain surfaces the push
      // (or commit) error with its own suggestion first.
      when(
        () => didPushCommand.exec(
          directory: any(named: 'directory'),
          ggLog: any(named: 'ggLog'),
        ),
      ).thenThrow(Exception('Please run gg do push.'));

      await expectLater(
        () async => await runner().run(['review', '--input', ticketDir.path]),
        throwsA(
          isA<Exception>().having(
            (e) => rmControls(e.toString()),
            'message',
            contains('Please run gg do push.'),
          ),
        ),
      );

      verifyNever(
        () => ticketState.readSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: any(named: 'key'),
        ),
      );
    });

    test('succeeds when the current state was reviewed', () async {
      when(
        () => ticketState.readSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).thenAnswer((_) async => true);

      await runner().run(['review', '--input', ticketDir.path]);

      expect(messages, contains('✓ The current state was reviewed'));
    });

    test('fails with a suggestion when the state was not reviewed', () async {
      when(
        () => ticketState.readSuccess(
          ticketDir: any(named: 'ticketDir'),
          subs: any(named: 'subs'),
          key: DidReviewCommand.stateKey,
        ),
      ).thenAnswer((_) async => false);

      // Outside of the ticket folder the suggestion names the ticket, so
      // the user can run it right there.
      for (final (folder, suggestion) in [
        (ticketDir, 'Please run gg do review.'),
        (ticketsDir, 'Please run gg do review -i TICKDR.'),
      ]) {
        await expectLater(
          () => inFolder(
            folder,
            () => runner().run(['review', '--input', ticketDir.path]),
          ),
          throwsA(
            isA<Exception>().having(
              (e) => rmControls(e.toString()),
              'message',
              contains(suggestion),
            ),
          ),
        );
      }

      expect(messages, contains('✗ The current state was reviewed'));
    });

    test('covers a git repo without a manifest', () async {
      // helm: a git repo without a manifest, the only repo of the ticket.
      final helm = Directory(path.join(ticketDir.path, 'helm'))..createSync();
      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: helm.path,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }

      File(path.join(helm.path, 'Chart.yaml')).writeAsStringSync('name: h');
      // As gg do add writes it into every ticket repo.
      File(path.join(helm.path, '.gitattributes'))
          .writeAsStringSync('* text=auto eol=lf');
      await git(['init', '-q', '-b', 'main']);
      await git(['config', 'user.email', 'test@example.com']);
      await git(['config', 'user.name', 'Test']);
      await git(['add', '.']);
      await git(['commit', '-q', '-m', 'Initial commit']);

      final list = SortedProcessingList(ggLog: ggLog);
      final state = TicketState(ggLog: ggLog);
      final didReview = DidReviewCommand(
        ggLog: ggLog,
        sortedProcessingList: list,
        ticketState: state,
        didPushCommand: didPushCommand,
      );
      await state.writeSuccess(
        ticketDir: ticketDir,
        subs: await list.get(directory: ticketDir),
        key: DidReviewCommand.stateKey,
      );

      await didReview.get(directory: ticketDir, ggLog: ggLog);
      expect(messages, contains('✓ The current state was reviewed'));

      // A commit in helm after the review needs a new one.
      File(path.join(helm.path, 'values.yaml')).writeAsStringSync('a: 1');
      await git(['add', '.']);
      await git(['commit', '-q', '-m', 'Change values']);
      await expectLater(
        didReview.get(directory: ticketDir, ggLog: ggLog),
        throwsA(isA<Exception>()),
      );
    });
  });
}
