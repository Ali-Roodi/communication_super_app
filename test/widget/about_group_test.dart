import 'package:communication_super_app/core/edition/activation_code.dart';
import 'package:communication_super_app/core/widgets/google_list.dart';
import 'package:communication_super_app/features/edition/bloc/edition_bloc.dart';
import 'package:communication_super_app/features/edition/repositories/activation_repository.dart';
import 'package:communication_super_app/features/settings/widgets/about_group.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

Future<void> _pump(WidgetTester tester, [ActivationTarget? target]) async {
  final bloc = EditionBloc(
    target == null ? null : ActivationRepository(target: target),
  );
  addTearDown(bloc.close);
  await tester.pumpWidget(
    BlocProvider.value(
      value: bloc,
      child: const MaterialApp(home: Scaffold(body: AboutGroup())),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'هم‌رسان',
      packageName: 'ir.hamrasan.app',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  testWidgets('commercial has no edition label or activation shortcut', (
    tester,
  ) async {
    await _pump(tester);
    final version = find.widgetWithText(SettingsRow, 'نسخه');
    expect(tester.widget<SettingsRow>(version).onTap, isNull);
    for (var i = 0; i < 6; i++) {
      await tester.tap(version);
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('نسخه'), findsOneWidget);
    expect(find.text('نوع نسخه'), findsNothing);
    expect(find.textContaining('فعال‌سازی'), findsNothing);
  });

  testWidgets('direct editions display a read-only edition label', (
    tester,
  ) async {
    for (final target in ActivationTarget.values) {
      await _pump(tester, target);
      final row = find.widgetWithText(SettingsRow, 'نوع نسخه');
      expect(tester.widget<SettingsRow>(row).onTap, isNull);
      expect(find.text(target.edition.label), findsOneWidget);
    }
  });
}
