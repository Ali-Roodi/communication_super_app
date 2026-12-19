import 'dart:convert';

import 'package:communication_super_app/core/services/crash_reporting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry/sentry.dart';

void main() {
  test('diagnostics retain code locations and exclude arbitrary user data', () {
    const privateText = 'private-test-message';
    final event = CrashReporting.diagnosticEvent(
      SentryEvent(
        message: SentryMessage(privateText),
        breadcrumbs: [Breadcrumb(message: privateText)],
        user: SentryUser(username: privateText),
        exceptions: [
          SentryException(
            type: 'StateError',
            value: privateText,
            stackTrace: SentryStackTrace(
              frames: [
                SentryStackFrame(
                  fileName: 'message_repository.dart',
                  lineNo: 32,
                  contextLine: privateText,
                  vars: const {'body': privateText},
                ),
              ],
            ),
          ),
        ],
      ),
    );

    expect(event, isNotNull);
    final json = jsonEncode(event!.toJson());
    expect(json, contains('StateError'));
    expect(json, contains('message_repository.dart'));
    expect(json, isNot(contains(privateText)));
  });
}
