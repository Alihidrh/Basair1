import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:albaynat_true_rebuild/local_ai_page.dart';
import 'package:albaynat_true_rebuild/ai_runtime_identity.dart';
import 'package:albaynat_true_rebuild/database.dart';
import 'package:albaynat_true_rebuild/local_ai_chat.dart';
import 'package:albaynat_true_rebuild/local_ai_engine.dart';
import 'package:albaynat_true_rebuild/local_ai_service.dart';
import 'package:albaynat_true_rebuild/local_ai_store.dart';
import 'local_ai_test.dart' show FakeAi;

class ChatRuntimeFake extends FakeAi
    implements AiChatRuntimeBackend, AiStreamingBackend {
  String identity = 'basair-chat-runtime-v1:${'a' * 64}';
  bool active = false, changed = false;
  int preparations = 0, releases = 0;
  final roles = <List<bool>>[];
  Future<void> Function()? preparing, generating;
  String streamed = '';
  @override
  Future<String> prepareChatRuntime({
    bool includeRetrieval = true,
    bool includeReranker = false,
  }) async {
    if (active) throw StateError('another runtime owner');
    preparations++;
    roles.add([includeRetrieval, includeReranker]);
    await preparing?.call();
    active = true;
    return identity;
  }

  @override
  Future<void> validateChatRuntime() async {
    if (!active || changed) throw StateError('runtime changed');
  }

  @override
  void releaseChatRuntime() {
    active = false;
    releases++;
  }

  @override
  Future<String> completeStreaming(
    List<Map<String, String>> messages, {
    int maxTokens = 160,
    void Function(String)? onText,
  }) async {
    completions++;
    prompts.add(messages);
    if (streamed.isNotEmpty) onText?.call(streamed);
    await generating?.call();
    return output;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late LibraryDatabase library;
  late LocalAiStore store;
  setUpAll(() async {
    root = await Directory('.test-data').absolute.createTemp('chat_runtime_');
    library = await LibraryDatabase.open(supportDirectory: root);
    store = LocalAiStore(library);
    await store.initialize();
  });
  setUp(() async {
    await library.db.delete('ai_sessions');
  });
  tearDownAll(() async {
    store.closeSearch();
    await library.close();
    await root.delete(recursive: true);
  });
  LocalAiChat chat(FakeAi backend, {LocalAiStore? storage}) =>
      LocalAiChat(storage ?? store, LocalAiService(storage ?? store, backend));
  Future<List<Map<String, Object?>>> sessions() => store.sessions();
  Future<int> bound(ChatRuntimeFake fake) async {
    int? id;
    await chat(
      fake,
    ).send('مرحبا', mode: 'free', onAccepted: (value) => id = value);
    return id!;
  }

  test('renaming a session preserves its messages and runtime identity', () async {
    final fake=ChatRuntimeFake();
    final id=await bound(fake);
    final messages=await store.messages(id);
    final context=await store.sessionContext(id);
    expect(await store.renameSession(id,'  عنوان جديد  '),isTrue);
    expect((await store.sessions()).single['title'],'عنوان جديد');
    expect(await store.messages(id),messages);
    expect(await store.sessionContext(id),context);
    await expectLater(store.renameSession(id,' '),throwsFormatException);
  });

  test('chat identity is separately domain-versioned and strictly parsed', () {
    final research = 'basair-research-runtime-v1:${'a' * 64}';
    final id = chatRuntimeId(research);
    expect(parseChatRuntimeIdentity(id), id);
    expect(id.split(':').last, isNot(research.split(':').last));
    expect(() => parseChatRuntimeIdentity(research), throwsFormatException);
    expect(() => parseChatRuntimeIdentity(17), throwsFormatException);
    expect(() => chatRuntimeId('display name'), throwsFormatException);
  });
  test(
    'new session binds atomically and same identity continues from stored history',
    () async {
      final fake = ChatRuntimeFake();
      final id = await bound(fake);
      expect(
        (await store.sessionContext(id))[chatRuntimeContextKey],
        fake.identity,
      );
      final reopened = LocalAiStore(library);
      await reopened.initialize();
      await chat(
        fake,
        storage: reopened,
      ).send('ثان', session: id, mode: 'free');
      expect(await store.messages(id), hasLength(4));
      expect(fake.prompts.last.any((m) => m['content'] == 'مرحبا'), isTrue);
      expect(fake.roles, [
        [false, false],
        [false, false],
      ]);
      expect(fake.preparations, 2);
      expect(fake.releases, 2);
      reopened.closeSearch();
    },
  );
  test(
    'changed runtime rejects before adding user or sending history',
    () async {
      final fake = ChatRuntimeFake();
      final id = await bound(fake);
      final before = await store.messages(id),
          context = await store.sessionContext(id);
      fake.identity = 'basair-chat-runtime-v1:${'b' * 64}';
      await expectLater(
        chat(fake).send('لا تضف', session: id, mode: 'free'),
        throwsStateError,
      );
      expect(await store.messages(id), before);
      expect(await store.sessionContext(id), context);
      expect(fake.completions, 1);
      expect(fake.releases, 2);
    },
  );
  test(
    'legacy messages remain readable and are never retroactively stamped',
    () async {
      final id = await store.createSession('قديم');
      await store.addMessage(id, 'assistant', 'محفوظ');
      final fake = ChatRuntimeFake();
      await expectLater(
        chat(fake).send('متابعة', session: id),
        throwsStateError,
      );
      expect(fake.preparations, 0);
      expect(fake.completions, 0);
      expect((await store.messages(id)).single['content'], 'محفوظ');
      expect(
        (await store.sessionContext(id)).containsKey(chatRuntimeContextKey),
        isFalse,
      );
    },
  );
  test(
    'a bound session cannot continue with an unverifiable backend',
    () async {
      final id = await bound(ChatRuntimeFake());
      final fake = FakeAi();
      final before = await store.messages(id);
      await expectLater(
        chat(fake).send('متابعة', session: id),
        throwsStateError,
      );
      expect(fake.completions, 0);
      expect(await store.messages(id), before);
    },
  );
  test(
    'malformed saved context or identity is rejected without being overwritten',
    () async {
      final id = await store.createSession('تالف');
      for (final raw in ['[]', '{', '{"chatRuntimeIdentity":"renamed"}']) {
        await library.db.update(
          'ai_sessions',
          {'context': raw},
          where: 'id=?',
          whereArgs: [id],
        );
        await expectLater(
          chat(ChatRuntimeFake()).send('سؤال', session: id),
          throwsFormatException,
        );
        await expectLater(
          store.saveContext(id, {'mode': 'free'}),
          throwsFormatException,
        );
        expect((await sessions()).single['context'], raw);
        expect(await store.messages(id), isEmpty);
      }
    },
  );
  test(
    'first question failure rolls back session and binding together',
    () async {
      final fake = ChatRuntimeFake();
      await library.db.execute(
        "CREATE TEMP TRIGGER fail_chat BEFORE INSERT ON ai_messages WHEN NEW.role='user' BEGIN SELECT RAISE(ABORT,'synthetic'); END",
      );
      try {
        await expectLater(
          chat(fake).send('سؤال', mode: 'free'),
          throwsA(isA<Exception>()),
        );
      } finally {
        await library.db.execute('DROP TRIGGER fail_chat');
      }
      expect(await sessions(), isEmpty);
      expect(fake.releases, 1);
      expect(fake.completions, 0);
    },
  );
  test('general context saves preserve binding and unknown fields', () async {
    final id = await bound(ChatRuntimeFake());
    await store.saveContext(id, {'future': 7, 'mode': 'free'});
    await store.saveContext(id, {'mode': 'chat', chatRuntimeContextKey: null});
    final saved = await store.sessionContext(id);
    expect(saved['future'], 7);
    expect(saved['mode'], 'chat');
    expect(saved[chatRuntimeContextKey], startsWith('basair-chat-runtime-v1:'));
  });
  test(
    'context changes during preparation reject stale atomic binding',
    () async {
      final id = await store.createSession('فارغ');
      final fake = ChatRuntimeFake()
        ..preparing = () => store.saveContext(id, {'future': 'changed'});
      await expectLater(
        chat(fake).send('سؤال', session: id, mode: 'free'),
        throwsStateError,
      );
      expect(await store.messages(id), isEmpty);
      expect(fake.completions, 0);
      expect(fake.releases, 1);
      expect(await store.sessionContext(id), {'future': 'changed'});
    },
  );
  test(
    'changed runtime after generation never commits a complete answer',
    () async {
      final fake = ChatRuntimeFake();
      fake.generating = () async {
        fake.changed = true;
      };
      await expectLater(
        chat(fake).send('سؤال', mode: 'free'),
        throwsStateError,
      );
      final id = (await sessions()).single['id'] as int;
      expect((await store.messages(id)).map((r) => r['role']), ['user']);
      expect(fake.active, isFalse);
    },
  );
  test(
    'cancelled streaming partial stays unverified and is excluded from later prompts',
    () async {
      final fake = ChatRuntimeFake()..streamed = 'UNVERIFIED_PARTIAL';
      final operation = chat(fake);
      int? id;
      fake.generating = () async {
        operation.cancel();
      };
      await expectLater(
        operation.send('سؤال', mode: 'free', onAccepted: (value) => id = value),
        throwsA(isA<AiCancelled>()),
      );
      final rows = await store.messages(id!);
      expect(rows.map((r) => r['role']), ['user', 'assistant_partial']);
      expect(rows.last['content'], contains('غير معتمدة'));
      fake.generating = null;
      fake.streamed = '';
      await operation.send('أعد المحاولة', session: id, mode: 'free');
      expect(
        fake.prompts.last.any(
          (m) => m['content']!.contains('UNVERIFIED_PARTIAL'),
        ),
        isFalse,
      );
      expect(fake.releases, 2);
    },
  );
  test(
    'second operation never releases the active request runtime lease',
    () async {
      final entered = Completer<void>(), finish = Completer<void>();
      final fake = ChatRuntimeFake()
        ..generating = () {
          entered.complete();
          return finish.future;
        };
      final first = chat(fake), second = chat(fake);
      final running = first.send('أول', mode: 'free');
      await entered.future;
      await expectLater(first.send('مكرر', mode: 'free'), throwsStateError);
      await expectLater(second.send('ثان', mode: 'free'), throwsStateError);
      expect(fake.active, isTrue);
      expect(fake.releases, 0);
      finish.complete();
      await running;
      expect(fake.releases, 1);
    },
  );
  test('deletion during generation cannot recreate a conversation', () async {
    final fake = ChatRuntimeFake();
    int? id;
    fake.generating = () => store.deleteSession(id!);
    await expectLater(
      chat(fake).send('سؤال', mode: 'free', onAccepted: (value) => id = value),
      throwsStateError,
    );
    expect(await sessions(), isEmpty);
    expect(await store.messages(id!), isEmpty);
  });
  test(
    'concurrent context mutation cannot attach generated output to a different snapshot',
    () async {
      final fake = ChatRuntimeFake();
      int? id;
      fake.generating = () => store.saveContext(id!, {'mode': 'changed'});
      await expectLater(
        chat(
          fake,
        ).send('سؤال', mode: 'free', onAccepted: (value) => id = value),
        throwsStateError,
      );
      expect((await store.messages(id!)).map((r) => r['role']), ['user']);
    },
  );
  test(
    'cancellation during preparation creates no empty session and releases acquired guard',
    () async {
      final fake = ChatRuntimeFake();
      final operation = chat(fake);
      fake.preparing = () async {
        operation.cancel();
      };
      await expectLater(
        operation.send('سؤال', mode: 'free'),
        throwsA(isA<AiCancelled>()),
      );
      expect(await sessions(), isEmpty);
      expect(fake.releases, 1);
    },
  );
  testWidgets(
    'chat UI discloses binding and retains a rejected question without altering messages',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> tick() async {
        await tester.runAsync(() async {
          for (var i = 0; i < 30; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            await tester.pump();
          }
        });
        await tester.pumpAndSettle();
      }

      final fake = ChatRuntimeFake();
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: LocalAiPage(
              library: library,
              backend: fake,
              onOpenSource: (_) async {},
            ),
          ),
        ),
      );
      await tick();
      final sidebarBefore=tester.getSize(find.byKey(const Key('ai-conversation-sidebar'))).width;
      await tester.drag(find.byKey(const Key('ai-sidebar-resize')),const Offset(-60,0));
      await tester.pump();
      expect(tester.getSize(find.byKey(const Key('ai-conversation-sidebar'))).width,greaterThan(sidebarBefore));
      tester
          .widget<DropdownButton<String>>(find.byKey(const Key('ai-mode')))
          .onChanged!('free');
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('ai-question')), 'أول');
      await tester.tap(find.byKey(const Key('ai-send')));
      await tick();
      expect(find.byKey(const Key('ai-chat-runtime')), findsOneWidget);
      expect(
        tester.widget<TextButton>(find.byKey(const Key('ai-chat-runtime')))
            .style!.foregroundColor!.resolve({}),
        const Color(0xFF83DFC0),
      );
      await tester.tap(find.byKey(const Key('ai-chat-runtime')));
      await tester.pumpAndSettle();
      expect(find.textContaining(fake.identity), findsOneWidget);
      Navigator.of(tester.element(find.text('بيئة المحادثة'))).pop();
      await tester.pumpAndSettle();
      final id = (await tester.runAsync(sessions))!.single['id'] as int;
      expect(find.byKey(const Key('ai-add-text-files')),findsOneWidget);
      expect(find.byKey(const Key('ai-execution-resume')),findsOneWidget);
      await tester.tap(find.byKey(ValueKey('ai-session-menu-$id')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('تغيير الاسم'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('ai-rename-field')),'محادثة مرتبة');
      await tester.tap(find.byKey(const Key('ai-rename-save')));
      await tick();
      expect((await tester.runAsync(sessions))!.single['title'],'محادثة مرتبة');
      final before = await tester.runAsync(() => store.messages(id));
      fake.identity = 'basair-chat-runtime-v1:${'b' * 64}';
      await tester.enterText(
        find.byKey(const Key('ai-question')),
        'احتفظ بسؤالي',
      );
      await tester.tap(find.byKey(const Key('ai-send')));
      await tick();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('ai-question')))
            .controller!
            .text,
        'احتفظ بسؤالي',
      );
      expect(await tester.runAsync(() => store.messages(id)), before);
      expect(find.textContaining('لم تُضف الرسالة'), findsOneWidget);
      await tester.tap(find.byKey(const Key('ai-edit-as-new')).first);
      await tick();
      expect(tester.widget<TextField>(find.byKey(const Key('ai-question'))).controller!.text,'أول');
      expect(await tester.runAsync(() => store.messages(id)),before);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  test(
    'invalid runtime return and long input never create or stamp a session',
    () async {
      final fake = ChatRuntimeFake()..identity = 'bad';
      await expectLater(
        chat(fake).send('سؤال', mode: 'free'),
        throwsFormatException,
      );
      expect(fake.releases, 1);
      expect(await sessions(), isEmpty);
      await expectLater(
        chat(fake).send('س' * 1700, mode: 'free'),
        throwsFormatException,
      );
      expect(fake.preparations, 2);
      expect(fake.releases, 2);
      expect(jsonDecode(jsonEncode(await sessions())), isEmpty);
    },
  );
}
