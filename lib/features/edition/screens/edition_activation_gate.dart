import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:communication_super_app/core/edition/app_edition.dart';
import 'package:communication_super_app/core/theme/app_dimensions.dart';
import '../bloc/edition_bloc.dart';
import '../widgets/activation_code_form.dart';

/// Keeps either direct-distribution APK closed until this device is activated.
///
/// It sits below the call coordinator and above the PIN, so nothing of the
/// app — PIN setup, the permission requests, the default-app roles — is
/// reached before the code is in; the roles in particular, so an inactive
/// install never becomes the phone's SMS app or dialer. Commercial goes
/// directly to the child.
class EditionActivationGate extends StatelessWidget {
  const EditionActivationGate({
    super.key,
    required this.child,
    @visibleForTesting
    this.enabled = kInterOrganizationBuild || kOrganizationBuild,
  });

  final Widget child;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return BlocBuilder<EditionBloc, EditionState>(
      buildWhen: (a, b) => a.loaded != b.loaded || a.activated != b.activated,
      builder: (context, state) {
        // One secure-storage read and one channel call: blank, not a spinner
        // (nothing on the way in draws one).
        if (!state.loaded) return const Scaffold();
        if (!state.activated) return _EditionActivationScreen(state.edition);
        return child;
      },
    );
  }
}

class _EditionActivationScreen extends StatelessWidget {
  const _EditionActivationScreen(this.edition);

  final AppEdition edition;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(AppDimensions.paddingLg),
            children: [
              const SizedBox(height: AppDimensions.paddingXl),
              Icon(
                Icons.verified_user_outlined,
                size: 56,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(height: AppDimensions.paddingMd),
              Text(
                'فعال‌سازی هم‌رسان ${edition.label}',
                style: theme.textTheme.headlineSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppDimensions.paddingXl),
              ActivationCodeForm(
                groupByFive: edition == AppEdition.interOrganization,
                intro:
                    'این نسخه پیش از استفاده باید روی این گوشی فعال شود. کد '
                    'دستگاه زیر را به مسئول سازمان بدهید و کد فعال‌سازی‌ای را '
                    'که می‌گیرید، این‌جا وارد کنید.',
                unavailableText:
                    'شناسه این دستگاه خوانده نشد؛ هم‌رسان ${edition.label} روی این '
                    'دستگاه فعال نمی‌شود.',
              ),
            ],
          ),
        ),
      ),
    );
  }
}
