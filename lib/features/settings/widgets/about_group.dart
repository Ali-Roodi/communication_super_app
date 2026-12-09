import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:communication_super_app/core/edition/app_edition.dart';
import 'package:communication_super_app/core/utils/persian_utils.dart';
import 'package:communication_super_app/core/widgets/google_list.dart';
import 'package:communication_super_app/features/edition/bloc/edition_bloc.dart';
import 'package:communication_super_app/features/settings/screens/privacy_policy_page.dart';

/// «درباره برنامه»: name, version, edition and the privacy policy.
///
/// The version is read off the installed package: a hardcoded string is wrong
/// the moment a release goes out, and the one place it matters is a bug report.
class AboutGroup extends StatefulWidget {
  const AboutGroup({super.key});

  @override
  State<AboutGroup> createState() => _AboutGroupState();
}

class _AboutGroupState extends State<AboutGroup> {
  String? _version;

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((info) {
      if (!mounted) return;
      // An LTR isolate (LRI … PDI): a version is left-to-right content, and in
      // this RTL row the bidi algorithm reordered its pieces — the
      // organization build's «1.0.0-org (2000000127)» came out as
      // «org (2000000127)-1.0.0».
      setState(
        () => _version =
            '\u2066${PersianUtils.toPersianNumber('${info.version} (${info.buildNumber})')}\u2069',
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final edition = context.select<EditionBloc, AppEdition>(
      (bloc) => bloc.state.edition,
    );
    return GroupedList(
      children: [
        const SettingsRow(
          icon: Icons.info_outline,
          title: 'نام برنامه',
          summary: 'هم‌رسان',
        ),
        SettingsRow(icon: Icons.tag, title: 'نسخه', summary: _version ?? '…'),
        // Every secure edition installs as the same package and looks the
        // same, so a support call has no other way to learn which one is on
        // the phone.
        if (edition != AppEdition.commercial)
          SettingsRow(
            icon: Icons.verified_outlined,
            title: 'نوع نسخه',
            summary: edition.label,
          ),
        SettingsRow(
          icon: Icons.privacy_tip_outlined,
          // The store-facing policy, kept inside the app so the text a
          // reviewer reads and the text a user reads are the same one.
          title: 'حریم خصوصی و دسترسی‌ها',
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const PrivacyPolicyPage())),
        ),
      ],
    );
  }
}
