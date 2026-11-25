import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:communication_super_app/features/messages/bloc/message_bloc.dart';
import 'package:communication_super_app/features/messages/bloc/scheduled_bloc.dart';
import 'package:communication_super_app/features/messages/bloc/scheduled_event.dart';
import 'package:communication_super_app/features/messages/models/message_model.dart';
import 'package:communication_super_app/features/messages/models/scheduled_message_model.dart';
import 'package:communication_super_app/features/messages/repositories/message_repository.dart';
import 'package:communication_super_app/features/messages/repositories/scheduled_message_repository.dart';
import 'package:communication_super_app/features/messages/services/native_scheduled_sms_service.dart';
import 'package:communication_super_app/features/messages/services/sms_service.dart';
import 'package:communication_super_app/features/messages/services/spam_prompt_store.dart';
import 'package:communication_super_app/features/messages/screens/conversation_screen.dart';
import 'package:communication_super_app/features/messages/screens/widgets/message_bubble.dart';
import 'package:communication_super_app/features/messages/screens/widgets/scheduled_bubble.dart';
import 'package:communication_super_app/features/contacts/repositories/contact_repository.dart';
import 'package:communication_super_app/features/settings/bloc/blocked_numbers_bloc.dart';
import 'package:communication_super_app/features/settings/bloc/settings_bloc.dart';
import 'package:communication_super_app/features/settings/repositories/blocked_numbers_repository.dart';

class _MockMessageRepository extends Mock implements MessageRepository {}

class _MockSmsService extends Mock implements SmsService {}

class _MockContactRepository extends Mock implements ContactRepository {}

class _MockBlockedNumbersRepository extends Mock
    implements BlockedNumbersRepository {}

class _MockScheduledRepository extends Mock
    implements ScheduledMessageRepository {}

class _NoopNative implements NativeScheduledSmsService {
  @override
  Future<void> Function()? onDeliverDueRequested;
  @override
  void startListening() {}
  @override
  Future<void> reschedule() async {}
  @override
  Future<void> cancel() async {}
}

MessageModel _msg(
  String id, {
  required DateTime at,
  MessageType type = MessageType.received,
  String body = 'سلام',
}) => MessageModel(
  id: id,
  threadId: '09120000000',
  phoneNumber: '09120000000',
  body: body,
  type: type,
  status: MessageStatus.delivered,
  timestamp: at,
);

ScheduledMessage _scheduled({String body = 'پیام زمان‌بندی‌شده'}) =>
    ScheduledMessage(
      id: 's1',
      phoneNumber: '09120000000',
      body: body,
      scheduledAt: DateTime.now().add(const Duration(hours: 3)),
      createdAt: DateTime.now(),
    );

void main() {
  late _MockMessageRepository repo;
  late _MockSmsService sms;
  late _MockContactRepository contacts;
  late _MockBlockedNumbersRepository blockedRepo;
  late _MockScheduledRepository scheduledRepo;

  setUp(() {
    repo = _MockMessageRepository();
    sms = _MockSmsService();
    contacts = _MockContactRepository();
    blockedRepo = _MockBlockedNumbersRepository();
    scheduledRepo = _MockScheduledRepository();

    when(() => repo.markThreadAsRead(any())).thenAnswer((_) async {});
    // LoadThreads (fired on dispose) needs these stubbed so it can't throw.
    when(
      // Every named argument the bloc actually passes has to be matched, or
      // mocktail falls through to an unstubbed call and hands the background
      // sync a null Future.
      () => sms.syncDeviceMessages(
        forceRefresh: any(named: 'forceRefresh'),
        throttle: any(named: 'throttle'),
        onProgress: any(named: 'onProgress'),
      ),
    ).thenAnswer((_) async {});
    when(() => sms.isListening).thenReturn(true);
    when(
      () => repo.getAllThreads(
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        archived: any(named: 'archived'),
      ),
    ).thenAnswer((_) async => const []);
    when(() => contacts.getAllContacts()).thenAnswer((_) async => const []);
    when(() => blockedRepo.getBlocked()).thenAnswer((_) async => const []);
    when(
      () => scheduledRepo.getAll(status: any(named: 'status')),
    ).thenAnswer((_) async => const <ScheduledMessage>[]);
  });

  Widget harness({
    Widget home = const ConversationScreen(
      threadId: '09120000000',
      phoneNumber: '09120000000',
      contactName: 'علی',
    ),
  }) {
    final messageBloc = MessageBloc(
      repository: repo,
      smsService: sms,
      contactRepository: contacts,
    );
    final scheduledBloc = ScheduledMessageBloc(
      repository: scheduledRepo,
      nativeScheduler: _NoopNative(),
      autoDeliver: false,
    )..add(const LoadScheduled());
    return MultiBlocProvider(
      providers: [
        BlocProvider.value(value: messageBloc),
        BlocProvider.value(value: scheduledBloc),
        BlocProvider(create: (_) => BlockedNumbersBloc(blockedRepo)),
        // The composer/bubbles read «پیش‌نمایش خودکار پیوند» from here.
        BlocProvider(create: (_) => SettingsBloc()),
      ],
      child: MaterialApp(home: home),
    );
  }

  testWidgets('offers spam reporting when delayed SMS loads on each entry', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    SpamPromptStore.resetForTest();
    ContactRepository().invalidateCache();
    addTearDown(ContactRepository().invalidateCache);
    addTearDown(SpamPromptStore.resetForTest);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (_) async => 1,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.example.communication_super_app/contact_extras'),
      (_) async => <Object>[],
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.example.communication_super_app/sim_contacts'),
      (_) async => <Object>[],
    );
    await tester.runAsync(() async {
      final contact = await ContactRepository().getContactByPhoneNumber(
        '09120000000',
      );
      expect(contact, isNull);
      expect(ContactRepository.hasNumberIndex, isTrue);
    });

    await tester.pumpWidget(harness(home: const Scaffold()));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final prompt = find.text('گزارش هرزنامه');
    for (final conversation in [
      const ConversationScreen(
        threadId: '09120000000',
        phoneNumber: '09120000000',
      ),
      ConversationScreen.forPhone('09120000000'),
    ]) {
      final messages = Completer<List<MessageModel>>();
      when(
        () => repo.getMessagesByThread(
          '09120000000',
          limit: any(named: 'limit'),
          offset: any(named: 'offset'),
          orderDesc: true,
        ),
      ).thenAnswer((_) => messages.future);

      unawaited(
        navigator.push<void>(MaterialPageRoute(builder: (_) => conversation)),
      );
      await tester.pump();
      expect(prompt, findsNothing);

      messages.complete([_msg('m1', at: DateTime(2026, 1, 1))]);
      await tester.pumpAndSettle();
      expect(find.byType(MessageBubble), findsOneWidget);
      expect(prompt, findsOneWidget);

      navigator.pop();
      await tester.pumpAndSettle();
    }

    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => ConversationScreen.forPhone('09120000000'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('نه'));
    await tester.pumpAndSettle();
    expect(prompt, findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();

    SpamPromptStore.resetForTest();
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => ConversationScreen.forPhone('09120000000'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MessageBubble), findsOneWidget);
    expect(prompt, findsNothing);
  });

  testWidgets('keeps a picked emoji when the keyboard adds a space', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: true,
      ),
    ).thenAnswer((_) async => const []);

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    final controller = tester.widget<TextField>(field).controller!;
    await tester.enterText(field, 'سلام ');
    await tester.tap(find.byTooltip('ایموجی'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('😀'));
    await tester.pumpAndSettle();

    const picked = 'سلام 😀';
    expect(controller.text, picked);
    expect(
      controller.selection,
      TextSelection.collapsed(offset: picked.length),
    );
    await tester.tap(find.byTooltip('صفحه‌کلید'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.editingState?['text'], picked);
    expect(
      tester.testTextInput.editingState?['selectionExtent'],
      picked.length,
    );

    const withSpace = '$picked ';
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: withSpace,
        selection: TextSelection.collapsed(offset: withSpace.length),
      ),
    );
    await tester.pump();
    expect(controller.text, withSpace);
  });

  testWidgets('renders one bubble per loaded message', (tester) async {
    // Repository returns DESC (newest first); the bloc reverses to chronological.
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: any(named: 'orderDesc'),
      ),
    ).thenAnswer(
      (_) async => [
        _msg('m2', at: DateTime(2026, 1, 1, 12, 1), body: 'دوم'),
        _msg('m1', at: DateTime(2026, 1, 1, 12, 0), body: 'اول'),
      ],
    );

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();

    expect(find.byType(MessageBubble), findsNWidgets(2));
    expect(find.text('اول'), findsOneWidget);
    expect(find.text('دوم'), findsOneWidget);
    expect(find.text('گزارش هرزنامه'), findsNothing);
  });

  testWidgets('shows the empty placeholder when there are no messages', (
    tester,
  ) async {
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: any(named: 'orderDesc'),
      ),
    ).thenAnswer((_) async => const []);

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();

    expect(find.byType(MessageBubble), findsNothing);
    expect(find.text('هنوز پیامی نیست'), findsOneWidget);
  });

  testWidgets('separates messages from different days with date chips', (
    tester,
  ) async {
    // Use now-relative timestamps so the day-separator labels are the
    // deterministic «امروز»/«دیروز» strings regardless of the locale date format.
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 9);
    final yesterday = today.subtract(const Duration(days: 1));
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: any(named: 'orderDesc'),
      ),
    ).thenAnswer(
      (_) async => [
        _msg('m2', at: today, body: 'پیام امروز'),
        _msg('m1', at: yesterday, body: 'پیام دیروز'),
      ],
    );

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();

    expect(find.byType(MessageBubble), findsNWidgets(2));
    // The separator reads «امروز • ۰۹:۰۰» (label + time), like Google Messages.
    // Anchored so a message body that happens to contain the word doesn't match.
    expect(find.textContaining(RegExp('^امروز • ')), findsOneWidget);
    expect(find.textContaining(RegExp('^دیروز • ')), findsOneWidget);
  });

  testWidgets('a pending schedule for this thread renders as a ghost bubble', (
    tester,
  ) async {
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: any(named: 'orderDesc'),
      ),
    ).thenAnswer((_) async => [_msg('m1', at: DateTime.now())]);
    when(
      () => scheduledRepo.getAll(status: any(named: 'status')),
    ).thenAnswer((_) async => [_scheduled()]);

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();

    expect(find.byType(MessageBubble), findsOneWidget);
    expect(find.byType(ScheduledBubble), findsOneWidget);
    expect(find.text('پیام زمان‌بندی‌شده'), findsOneWidget);
  });

  testWidgets('a schedule for another thread is not shown', (tester) async {
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: any(named: 'orderDesc'),
      ),
    ).thenAnswer((_) async => const []);
    when(() => scheduledRepo.getAll(status: any(named: 'status'))).thenAnswer(
      (_) async => [
        ScheduledMessage(
          id: 's2',
          phoneNumber: '09129999999',
          body: 'مال یک چت دیگر',
          scheduledAt: DateTime.now().add(const Duration(hours: 1)),
          createdAt: DateTime.now(),
        ),
      ],
    );

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();

    expect(find.byType(ScheduledBubble), findsNothing);
    expect(find.text('هنوز پیامی نیست'), findsOneWidget);
  });

  testWidgets('long-pressing a scheduled bubble opens the actions sheet', (
    tester,
  ) async {
    when(
      () => repo.getMessagesByThread(
        any(),
        limit: any(named: 'limit'),
        offset: any(named: 'offset'),
        orderDesc: any(named: 'orderDesc'),
      ),
    ).thenAnswer((_) async => const []);
    when(
      () => scheduledRepo.getAll(status: any(named: 'status')),
    ).thenAnswer((_) async => [_scheduled()]);

    await tester.pumpWidget(harness());
    await tester.pumpAndSettle();

    await tester.longPress(find.byType(ScheduledBubble));
    await tester.pumpAndSettle();

    expect(find.text('ارسال فوری'), findsOneWidget);
    expect(find.text('تغییر زمان'), findsOneWidget);
    expect(find.text('لغو زمان‌بندی'), findsOneWidget);
  });
}
