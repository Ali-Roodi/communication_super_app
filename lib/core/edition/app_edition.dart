import 'package:flutter/services.dart' show appFlavor;

/// The three editions of هم‌رسان.
///
/// Each edition ships as its own APK. The applicationId and release signing
/// key are shared to preserve data across an in-place install.
enum AppEdition {
  commercial(flavor: 'commercial', label: 'تجاری'),
  interOrganization(flavor: 'interOrganization', label: 'بین‌سازمانی'),
  organization(flavor: 'organization', label: 'سازمانی');

  const AppEdition({required this.flavor, required this.label});

  /// The Gradle product-flavor name in `android/app/build.gradle.kts`.
  final String flavor;

  /// What the user sees in «درباره برنامه».
  final String label;

  /// The edition built into this binary. AOT can drop branches for other APKs.
  static const AppEdition current = kOrganizationBuild
      ? AppEdition.organization
      : kInterOrganizationBuild
      ? AppEdition.interOrganization
      : AppEdition.commercial;

  /// Maps a flavor name to the edition it builds.
  ///
  /// `null` is the commercial edition: that is what a flavor-less run is
  /// (`flutter test`, which is not an Android build at all). An unknown name
  /// is a build misconfiguration — a Gradle flavor added without a Dart
  /// counterpart — and throws instead of guessing, because guessing
  /// "commercial" for a security edition is the one wrong answer that stays
  /// silent.
  static AppEdition fromFlavor(String? flavor) {
    if (flavor == null) return AppEdition.commercial;
    for (final edition in values) {
      if (edition.flavor == flavor) return edition;
    }
    throw StateError(
      'Unknown build flavor "$flavor". Every Gradle product flavor must have '
      'a matching AppEdition — see docs/architecture/editions.md.',
    );
  }

  /// Fails the launch of a binary whose flavor this code does not know.
  ///
  static void verifyBuildFlavor() {
    final edition = fromFlavor(appFlavor);
    if (edition != current) {
      throw StateError('Edition mismatch: $edition vs $current.');
    }
  }
}

/// True only in the organization APK. Compile-time, see [AppEdition.current].
const bool kOrganizationBuild = appFlavor == 'organization';
const bool kInterOrganizationBuild = appFlavor == 'interOrganization';
