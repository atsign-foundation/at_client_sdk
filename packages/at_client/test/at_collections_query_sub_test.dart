// Tests for [Query<T>.watchWithSub<U>] — the live parent+children
// stream terminal. Exercises initial emission, child-arrival,
// parent-removal, and cross-parent independence.
//
// Uses a mocked [AtClient] with an injected notification stream so
// tests drive both parent and child changes without real I/O. The
// helpers here shape a store where each AtKey resolves to a JSON
// envelope we construct from seed data.
//
// Event-source coverage: exercises the [EventSource.notifs] path. The
// data-events path equivalent is `at_collections_data_events_test.dart`;
// dual-emission semantics under [EventSource.both] are covered by
// `at_collections_events_both_test.dart`.

import 'dart:async';
import 'dart:convert';

import 'package:at_client/at_client.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import 'test_utils/mocks.dart';
import 'test_utils/recorded_logs.dart';

class Post {
  final String title;
  Post(this.title);
  Map<String, dynamic> toJson() => {'title': title};
  factory Post.fromJson(Map<String, dynamic> j) => Post(j['title'] as String);
}

class Comment {
  final String body;
  Comment(this.body);
  Map<String, dynamic> toJson() => {'body': body};
  factory Comment.fromJson(Map<String, dynamic> j) =>
      Comment(j['body'] as String);
}

class Reply {
  final String body;
  Reply(this.body);
  Map<String, dynamic> toJson() => {'body': body};
  factory Reply.fromJson(Map<String, dynamic> j) => Reply(j['body'] as String);
}

void main() {
  final logs = RecordedLogs();

  setUpAll(() {
    logs.installOn();
    registerFallbackValue(FakeAtKey());
    AtCollection.registerFactory<Post>(Post.fromJson, typeTag: 'Post');
    AtCollection.registerFactory<Comment>(
      Comment.fromJson,
      typeTag: 'Comment',
    );
    AtCollection.registerFactory<Reply>(Reply.fromJson, typeTag: 'Reply');
  });

  late MockAtClient atClient;
  late StreamController<AtNotification> notifStream;
  const selfAtSignStr = '@alice';
  final selfAtSign = selfAtSignStr.toAtsign();
  const namespace = 'posts.app_1.my_apps';

  // Seed: maps from the AtKey's `key` field to its JSON envelope.
  late Map<String, Map<String, dynamic>> seed;

  setUp(() {
    logs.records.clear();
    atClient = MockAtClient();
    notifStream = StreamController<AtNotification>.broadcast();
    seed = {};
    when(() => atClient.atSign).thenReturn(selfAtSign);
    // The seed map is keyed by the AtKey's full form (e.g.
    // 'p1.posts.app_1.my_apps@alice') — [AtKey.fromString] splits the
    // last dotted segment off as `namespace` and trims `key` to the
    // rest, so we can't rely on `k.key` for lookups.
    when(() => atClient.getAtKeys(regex: any(named: 'regex'))).thenAnswer((
      inv,
    ) async {
      final regex = RegExp(inv.namedArguments[#regex] as String);
      return seed.keys
          .map(AtKey.fromString)
          .where((k) => regex.hasMatch(k.toString()))
          .toList();
    });
    when(() => atClient.get(any())).thenAnswer((inv) async {
      final k = inv.positionalArguments.first as AtKey;
      final body = seed[k.toString()];
      if (body == null) throw Exception('no such key ${k.toString()}');
      final v = AtValue();
      v.value = jsonEncode(body);
      v.metadata = Metadata()
        ..createdAt = DateTime.now().toUtc()
        ..expiresAt = DateTime.now().add(const Duration(days: 7));
      return v;
    });
  });

  tearDown(() async {
    await notifStream.close();
  });

  AtCollection<Post> buildPosts() {
    return collectionWithInjectedNotifications<Post>(
      atClient,
      namespace,
      const Duration(days: 7),
      notifications: notifStream.stream,
      fromJson: Post.fromJson,
      typeTag: 'Post',
    );
  }

  void seedPost(String id, String title) {
    seed['$id.$namespace$selfAtSignStr'] = {
      'type': 'Post',
      'obj': {'title': title},
    };
  }

  void seedComment(String postId, String id, String body) {
    seed['$id.comments.$postId.$namespace$selfAtSignStr'] = {
      'type': 'Comment',
      'obj': {'body': body},
      // parent-chain envelope so child ancestry-filter passes.
      'parents': [
        {'owner': selfAtSignStr},
      ],
    };
  }

  void seedReply(String postId, String commentId, String id, String body) {
    seed['$id.replies.$commentId.comments.$postId.$namespace$selfAtSignStr'] = {
      'type': 'Reply',
      'obj': {'body': body},
      // Two-level ancestry for the depth-2 sub-collection.
      'parents': [
        {'owner': selfAtSignStr},
        {'owner': selfAtSignStr},
      ],
    };
  }

  /// Spin the event loop a few times so onListen + nested async
  /// subscribes have settled. Most tests need ~3 iterations.
  Future<void> pump({int n = 5}) async {
    for (int i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  // ---------------------------------------------------------------------------
  group('watchWithSub', () {
    test('initial snapshot lists parents with their current children',
        () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedPost('p2', 'second');
      seedComment('p1', 'c1', 'hello');
      seedComment('p1', 'c2', 'world');

      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = posts
          .query()
          .watchWithSub<Comment>(
            subName: 'comments',
            subDefaultExpiration: const Duration(days: 7),
            subFromJson: Comment.fromJson,
            subTypeTag: 'Comment',
          )
          .listen(snapshots.add);
      await pump();
      // Last snapshot contains both posts; p1 has 2 comments, p2 has 0.
      final last = snapshots.last;
      expect(last.map((r) => r.parent.id).toSet(), {'p1', 'p2'});
      final p1Row = last.firstWhere((r) => r.parent.id == 'p1');
      final p2Row = last.firstWhere((r) => r.parent.id == 'p2');
      expect(p1Row.children.map((c) => c.id).toSet(), {'c1', 'c2'});
      expect(p2Row.children, isEmpty);
      await sub.cancel();
    });

    test('child arrival re-emits with the added child', () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = posts
          .query()
          .watchWithSub<Comment>(
            subName: 'comments',
            subDefaultExpiration: const Duration(days: 7),
            subFromJson: Comment.fromJson,
            subTypeTag: 'Comment',
          )
          .listen(snapshots.add);
      await pump();
      expect(snapshots.last.single.children, isEmpty);

      // A new comment arrives: add to seed and pump a sub-update
      // notification.
      seedComment('p1', 'cnew', 'yo');
      notifStream.add(AtNotification(
        'nid-1',
        '$selfAtSignStr:cnew.comments.p1.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'update',
      ));
      await pump();
      expect(snapshots.last.single.children.map((c) => c.id), contains('cnew'));
      await sub.cancel();
    });

    test('parent removal cancels its child subscription', () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedPost('p2', 'second');
      seedComment('p1', 'c1', 'hello');
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = posts
          .query()
          .watchWithSub<Comment>(
            subName: 'comments',
            subDefaultExpiration: const Duration(days: 7),
            subFromJson: Comment.fromJson,
            subTypeTag: 'Comment',
          )
          .listen(snapshots.add);
      await pump();
      expect(snapshots.last.map((r) => r.parent.id).toSet(), {'p1', 'p2'});

      // Delete p1 from the seed and notify.
      seed.remove('p1.$namespace$selfAtSignStr');
      seed.remove('c1.comments.p1.$namespace$selfAtSignStr');
      notifStream.add(AtNotification(
        'nid-2',
        '$selfAtSignStr:p1.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'delete',
      ));
      await pump();
      // Snapshot should no longer include p1.
      expect(snapshots.last.map((r) => r.parent.id), ['p2']);
      await sub.cancel();
    });

    test(
        'independent children — child event on one parent does not affect another',
        () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedPost('p2', 'second');
      seedComment('p1', 'c1', 'hello');
      seedComment('p2', 'c9', 'other');
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = posts
          .query()
          .watchWithSub<Comment>(
            subName: 'comments',
            subDefaultExpiration: const Duration(days: 7),
            subFromJson: Comment.fromJson,
            subTypeTag: 'Comment',
          )
          .listen(snapshots.add);
      await pump();
      final before = snapshots.last;
      final p2Before = before
          .firstWhere((r) => r.parent.id == 'p2')
          .children
          .map((c) => c.id)
          .toSet();

      // Add a comment to p1 only.
      seedComment('p1', 'c2', 'world');
      notifStream.add(AtNotification(
        'nid-3',
        '$selfAtSignStr:c2.comments.p1.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'update',
      ));
      await pump();
      final after = snapshots.last;
      final p1After = after
          .firstWhere((r) => r.parent.id == 'p1')
          .children
          .map((c) => c.id)
          .toSet();
      final p2After = after
          .firstWhere((r) => r.parent.id == 'p2')
          .children
          .map((c) => c.id)
          .toSet();
      expect(p1After, {'c1', 'c2'});
      expect(p2After, p2Before);
      await sub.cancel();
    });

    test('cancel tears down all child subscriptions', () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedPost('p2', 'second');
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = posts
          .query()
          .watchWithSub<Comment>(
            subName: 'comments',
            subDefaultExpiration: const Duration(days: 7),
            subFromJson: Comment.fromJson,
            subTypeTag: 'Comment',
          )
          .listen(snapshots.add);
      await pump();
      final countAfterInitial = snapshots.length;

      await sub.cancel();

      // After cancel, further notifications must NOT produce snapshots.
      seedComment('p1', 'cnew', 'yo');
      notifStream.add(AtNotification(
        'nid-4',
        '$selfAtSignStr:cnew.comments.p1.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'update',
      ));
      await pump();
      expect(snapshots.length, countAfterInitial);
    });
  });

  // ---------------------------------------------------------------------------
  group('watchWithTree', () {
    test(
        'initial snapshot lists parents → comments → replies as nested '
        'tree nodes', () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedComment('p1', 'c1', 'hello');
      seedReply('p1', 'c1', 'r1', 'thanks');
      seedReply('p1', 'c1', 'r2', 'agree');

      final snapshots = <List<TreeNode<Post>>>[];
      final sub = posts.query().watchWithTree([
        SubSpec<Comment>(
          subName: 'comments',
          subDefaultExpiration: const Duration(days: 7),
          subFromJson: Comment.fromJson,
          subTypeTag: 'Comment',
          children: [
            SubSpec<Reply>(
              subName: 'replies',
              subDefaultExpiration: const Duration(days: 7),
              subFromJson: Reply.fromJson,
              subTypeTag: 'Reply',
            ),
          ],
        ),
      ]).listen(snapshots.add);
      await pump();
      // Last snapshot has p1 with one comment c1 with two replies.
      final last = snapshots.last;
      expect(last, hasLength(1));
      expect(last.single.parent.id, 'p1');
      final comments = last.single.branches['comments']!;
      expect(comments, hasLength(1));
      expect(comments.single.parent.id, 'c1');
      final replies = comments.single.branches['replies']!;
      expect(replies.map((n) => n.parent.id).toSet(), {'r1', 'r2'});
      // Replies have empty branches (leaf level).
      for (final r in replies) {
        expect(r.branches, isEmpty);
      }
      await sub.cancel();
    });

    test('grandchild arrival re-emits with the new reply included', () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedComment('p1', 'c1', 'hello');
      final snapshots = <List<TreeNode<Post>>>[];
      final sub = posts.query().watchWithTree([
        SubSpec<Comment>(
          subName: 'comments',
          subDefaultExpiration: const Duration(days: 7),
          subFromJson: Comment.fromJson,
          subTypeTag: 'Comment',
          children: [
            SubSpec<Reply>(
              subName: 'replies',
              subDefaultExpiration: const Duration(days: 7),
              subFromJson: Reply.fromJson,
              subTypeTag: 'Reply',
            ),
          ],
        ),
      ]).listen(snapshots.add);
      await pump();
      // No replies initially.
      expect(
        snapshots.last.single.branches['comments']!.single.branches['replies'],
        isEmpty,
      );

      // Grandchild reply arrives.
      seedReply('p1', 'c1', 'rnew', 'first reply');
      notifStream.add(AtNotification(
        'nid-tree-1',
        '$selfAtSignStr:rnew.replies.c1.comments.p1.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'update',
      ));
      await pump();
      final replies = snapshots
          .last.single.branches['comments']!.single.branches['replies']!;
      expect(replies.map((n) => n.parent.id), contains('rnew'));
      await sub.cancel();
    });

    test('parent-leaving cascade-cancels the entire subtree', () async {
      final posts = buildPosts();
      seedPost('p1', 'first');
      seedComment('p1', 'c1', 'hello');
      seedReply('p1', 'c1', 'r1', 'thanks');
      final snapshots = <List<TreeNode<Post>>>[];
      final sub = posts.query().watchWithTree([
        SubSpec<Comment>(
          subName: 'comments',
          subDefaultExpiration: const Duration(days: 7),
          subFromJson: Comment.fromJson,
          subTypeTag: 'Comment',
          children: [
            SubSpec<Reply>(
              subName: 'replies',
              subDefaultExpiration: const Duration(days: 7),
              subFromJson: Reply.fromJson,
              subTypeTag: 'Reply',
            ),
          ],
        ),
      ]).listen(snapshots.add);
      await pump();
      expect(snapshots.last, hasLength(1));

      // Delete p1: tree should collapse to empty.
      seed.remove('p1.$namespace$selfAtSignStr');
      seed.remove('c1.comments.p1.$namespace$selfAtSignStr');
      seed.remove('r1.replies.c1.comments.p1.$namespace$selfAtSignStr');
      notifStream.add(AtNotification(
        'nid-tree-2',
        '$selfAtSignStr:p1.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: 'delete',
      ));
      await pump();
      expect(snapshots.last, isEmpty);
      await sub.cancel();
    });
  });

  // ---------------------------------------------------------------------------
  /// Catalogue:
  /// features/at_client/collection_watch_sub_unopenable_parent.feature
  group('a parent whose sub-collection cannot be opened', () {
    // Long enough that `comments.<id>.posts.app_1.my_apps` passes 128
    // characters, and holding a character that reorders a log line.
    final longId = 'b\u202e${'b' * 110}';

    /// Parents `a`, [longId] (shared by @bob) and `c`, which list in that
    /// order; `a` and `c` have one comment each.
    void seedParents() {
      seedPost('a', 'first');
      seed['cached:$selfAtSignStr:$longId.$namespace@bob'] = {
        'type': 'Post',
        'obj': {'title': 'second'},
      };
      seedPost('c', 'third');
      seedComment('a', 'ca', 'on a');
      seedComment('c', 'cc', 'on c');
    }

    /// Listens to [watch] in a guarded zone, so that an error nothing catches
    /// lands in [uncaught].
    StreamSubscription<R> listenGuarded<R>(
      Stream<R> Function() watch, {
      required List<R> snapshots,
      required List<Object> streamErrors,
      required List<Object> uncaught,
    }) {
      late StreamSubscription<R> sub;
      runZonedGuarded(() {
        sub = watch().listen(snapshots.add, onError: streamErrors.add);
      }, (e, _) => uncaught.add(e));
      return sub;
    }

    Stream<List<WithChildren<Post, Comment>>> withSub() =>
        buildPosts().query().watchWithSub<Comment>(
              subName: 'comments',
              subDefaultExpiration: const Duration(days: 7),
              subFromJson: Comment.fromJson,
              subTypeTag: 'Comment',
            );

    void notifyPost(String id, String operation) {
      notifStream.add(AtNotification(
        'nid-$operation-$id',
        '$selfAtSignStr:$id.$namespace$selfAtSignStr',
        selfAtSignStr,
        selfAtSignStr,
        DateTime.now().millisecondsSinceEpoch,
        'key',
        false,
        operation: operation,
      ));
    }

    test(
        'watchWithSub lists a parent whose sub-collection cannot be opened, '
        'with no children', () async {
      seedParents();
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final streamErrors = <Object>[];
      final uncaught = <Object>[];
      final sub = listenGuarded(withSub,
          snapshots: snapshots, streamErrors: streamErrors, uncaught: uncaught);
      await pump();

      expect([
        for (final r in snapshots.last)
          [
            r.parent.id,
            [for (final c in r.children) c.id],
          ],
      ], [
        [
          'a',
          ['ca'],
        ],
        [longId, <String>[]],
        [
          'c',
          ['cc'],
        ],
      ]);
      expect(streamErrors, isEmpty);
      expect(uncaught, isEmpty);
      await sub.cancel();
    });

    test(
        'watchWithTree lists a parent whose sub-collection cannot be opened, '
        'with no children', () async {
      seedParents();
      final snapshots = <List<TreeNode<Post>>>[];
      final streamErrors = <Object>[];
      final uncaught = <Object>[];
      final sub = listenGuarded(
          () => buildPosts().query().watchWithTree([
                SubSpec<Comment>(
                  subName: 'comments',
                  subDefaultExpiration: const Duration(days: 7),
                  subFromJson: Comment.fromJson,
                  subTypeTag: 'Comment',
                ),
              ]),
          snapshots: snapshots,
          streamErrors: streamErrors,
          uncaught: uncaught);
      await pump();

      expect([
        for (final n in snapshots.last)
          [
            n.parent.id,
            n.branches['comments']?.map((c) => c.parent.id).toList(),
          ],
      ], [
        [
          'a',
          ['ca'],
        ],
        [longId, <String>[]],
        [
          'c',
          ['cc'],
        ],
      ]);
      expect(streamErrors, isEmpty);
      expect(uncaught, isEmpty);
      await sub.cancel();
    });

    test(
        'A parent whose sub-collection cannot be opened is named in one warning',
        () async {
      seedParents();
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = listenGuarded(withSub,
          snapshots: snapshots, streamErrors: [], uncaught: []);
      await pump();
      final parentSets = <List<String>>[];
      void recordParents() =>
          parentSets.add([for (final r in snapshots.last) r.parent.id]);
      recordParents();

      seedPost('d', 'fourth');
      notifyPost('d', 'update');
      await pump();
      recordParents();
      seed.remove('d.$namespace$selfAtSignStr');
      notifyPost('d', 'delete');
      await pump();
      recordParents();

      expect(
        logs.at('WARNING'),
        [
          allOf(
            contains('"@bob"'),
            contains(r'"b\u202e' 'bbbbbbbbbb'),
            isNot(contains('\u202e')),
          ),
        ],
      );
      expect(parentSets, [
        ['a', longId, 'c'],
        ['a', longId, 'c', 'd'],
        ['a', longId, 'c'],
      ]);
      await sub.cancel();
    });

    /// The parents of [rows], each with the ids of its children.
    List<List<Object>> rowsOf(List<WithChildren<Post, Comment>> rows) => [
          for (final r in rows)
            [
              r.parent.id,
              [for (final c in r.children) c.id],
            ],
        ];

    test('A parent that leaves and returns is opened again', () async {
      final ownLongId = 'b' * 112;
      seedPost('a', 'first');
      seedComment('a', 'ca', 'on a');
      seedPost(ownLongId, 'second');
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final sub = listenGuarded(withSub,
          snapshots: snapshots, streamErrors: [], uncaught: []);
      await pump();
      expect(logs.at('WARNING'), hasLength(1));

      seed.remove('$ownLongId.$namespace$selfAtSignStr');
      notifyPost(ownLongId, 'delete');
      await pump();
      expect(rowsOf(snapshots.last), [
        [
          'a',
          ['ca'],
        ],
      ]);

      seedPost(ownLongId, 'second');
      notifyPost(ownLongId, 'update');
      await pump();

      expect(rowsOf(snapshots.last), [
        [
          'a',
          ['ca'],
        ],
        [ownLongId, <String>[]],
      ]);
      expect(logs.at('WARNING'), hasLength(2));
      expect(logs.at('WARNING').last, contains('"bbbbbbbbbb'));
      await sub.cancel();
    });

    test(
        'a sub-collection namespace of 128 characters is opened, and one of 129 '
        'is not', () async {
      // `comments.<id>.posts.app_1.my_apps` is 29 characters longer than <id>.
      final at128 = 'a' * 99;
      final at129 = 'b' * 100;
      expect('comments.$at128.$namespace', hasLength(128));
      seedPost(at128, 'first');
      seedComment(at128, 'ca', 'on a');
      seedPost(at129, 'second');
      final snapshots = <List<WithChildren<Post, Comment>>>[];
      final uncaught = <Object>[];
      final sub = listenGuarded(withSub,
          snapshots: snapshots, streamErrors: [], uncaught: uncaught);
      await pump();

      expect(rowsOf(snapshots.last), [
        [
          at128,
          ['ca'],
        ],
        [at129, <String>[]],
      ]);
      expect(uncaught, isEmpty);
      expect(logs.at('WARNING'), [contains('"bbbbbbbbbb')]);
      await sub.cancel();
    });

    test(
        'watchWithTree lists a parent with the sub-collections that can be '
        'opened, and one warning names the others', () async {
      // `c.<id>.posts.app_1.my_apps` is 125 characters, and the same under
      // `likes` is 129.
      final id = 'p' * 103;
      seedPost(id, 'first');
      seed['x.c.$id.$namespace$selfAtSignStr'] = {
        'type': 'Comment',
        'obj': {'body': 'on p'},
        'parents': [
          {'owner': selfAtSignStr},
        ],
      };
      SubSpec<Comment> spec(String subName) => SubSpec<Comment>(
            subName: subName,
            subDefaultExpiration: const Duration(days: 7),
            subFromJson: Comment.fromJson,
            subTypeTag: 'Comment',
          );
      final snapshots = <List<TreeNode<Post>>>[];
      final uncaught = <Object>[];
      final sub = listenGuarded(
          () => buildPosts()
              .query()
              .watchWithTree([spec('comments'), spec('c'), spec('likes')]),
          snapshots: snapshots,
          streamErrors: [],
          uncaught: uncaught);
      await pump();

      final node = snapshots.last.single;
      expect({
        for (final b in node.branches.entries)
          b.key: [for (final c in b.value) c.parent.id],
      }, {
        'comments': <String>[],
        'c': ['x'],
        'likes': <String>[],
      });
      expect(uncaught, isEmpty);
      expect(logs.at('WARNING'), [
        allOf(contains('sub-collections "comments", "likes"'),
            isNot(contains('"c"'))),
      ]);
      await sub.cancel();
    });

    test(
        'A mistake in declaring a sub-collection is not reported as a parent '
        'that cannot be opened', () async {
      Future<void> expectUncaught(
          String parentId, String subName, String why, String reason,
          {String? subTypeTag = 'Comment'}) async {
        seed.clear();
        seedPost(parentId, 'only');
        logs.records.clear();
        final posts = buildPosts().query();
        final watches = <String, Stream<Object> Function()>{
          'watchWithSub': () => posts.watchWithSub<Comment>(
                subName: subName,
                subDefaultExpiration: const Duration(days: 7),
                subFromJson: Comment.fromJson,
                subTypeTag: subTypeTag,
              ),
          'watchWithTree': () => posts.watchWithTree([
                SubSpec<Comment>(
                  subName: subName,
                  subDefaultExpiration: const Duration(days: 7),
                  subFromJson: Comment.fromJson,
                  subTypeTag: subTypeTag,
                ),
              ]),
        };
        for (final watch in watches.entries) {
          final streamErrors = <Object>[];
          final uncaught = <Object>[];
          final sub = listenGuarded(watch.value,
              snapshots: [], streamErrors: streamErrors, uncaught: uncaught);
          await pump();
          expect(
              uncaught,
              [
                isA<ArgumentError>()
                    .having((e) => '${e.message}', 'message', contains(why)),
              ],
              reason: '${watch.key}: $reason');
          expect(streamErrors, isEmpty, reason: '${watch.key}: $reason');
          expect(logs.at('WARNING'), isEmpty, reason: '${watch.key}: $reason');
          await sub.cancel();
        }
      }

      // A parent too long for any sub-collection still reports the name.
      final tooLong = 'b' * 112;
      await expectUncaught(tooLong, 'my.comments',
          'whitespace or a control character', 'a name with a dot');
      await expectUncaught(tooLong, '__rr', 'is reserved', 'the reserved name');
      await expectUncaught(
          'a', 'comments', 'typeTag', 'a subFromJson with no subTypeTag',
          subTypeTag: null);
    });
  });
}
