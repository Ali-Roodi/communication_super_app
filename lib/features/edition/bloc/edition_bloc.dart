import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:communication_super_app/core/edition/app_edition.dart';
import '../repositories/activation_repository.dart';

// ── Events ──────────────────────────────────────────────────────────────────

abstract class EditionEvent extends Equatable {
  const EditionEvent();
  @override
  List<Object?> get props => [];
}

/// Reads the edition this app is in. Dispatched once at startup.
class LoadEdition extends EditionEvent {
  const LoadEdition();
}

/// Checks [code] against this device and the edition being activated.
class ActivateEdition extends EditionEvent {
  final String code;
  const ActivateEdition(this.code);
  @override
  List<Object?> get props => [code];
}

// ── State ───────────────────────────────────────────────────────────────────

/// Why the last activation attempt did not unlock the edition.
enum ActivationFailure {
  /// The code is not this device's code.
  wrongCode,

  /// The code was right but could not be saved (secure storage refused).
  /// Distinct from [wrongCode] on purpose: telling the user a correct code is
  /// wrong sends them back to the mentor for a code that will not change.
  saveFailed,
}

class EditionState extends Equatable {
  /// The edition fixed by the APK.
  final AppEdition edition;

  /// A stored activation code verified for this device and edition.
  final bool activated;

  /// The code the user reads to the mentor. Null until loaded, or on a device
  /// with no identity — [deviceCodeUnavailable] tells those apart.
  final String? deviceCode;

  final bool loaded;

  /// The device has no ANDROID_ID to derive a code from.
  final bool deviceCodeUnavailable;

  /// An activation check is running.
  final bool checking;

  /// Why the last attempt failed; null after a success or before any attempt.
  final ActivationFailure? lastFailure;

  /// Failed attempts so far. Part of the state so that a second identical
  /// failure in a row is a new state — a listener fires for it too.
  final int failedAttempts;

  const EditionState({
    required this.edition,
    this.activated = false,
    this.deviceCode,
    this.loaded = false,
    this.deviceCodeUnavailable = false,
    this.checking = false,
    this.lastFailure,
    this.failedAttempts = 0,
  });

  /// The editions that carry the secure features (lock icon, encrypted SMS,
  /// hidden phonebook) require a verified code on either direct edition.
  bool get hasSecureFeatures => edition != AppEdition.commercial && activated;

  EditionState copyWith({
    bool? activated,
    String? deviceCode,
    bool? loaded,
    bool? deviceCodeUnavailable,
    bool? checking,
    ActivationFailure? lastFailure,
    bool clearLastFailure = false,
    int? failedAttempts,
  }) => EditionState(
    edition: edition,
    activated: activated ?? this.activated,
    deviceCode: deviceCode ?? this.deviceCode,
    loaded: loaded ?? this.loaded,
    deviceCodeUnavailable: deviceCodeUnavailable ?? this.deviceCodeUnavailable,
    checking: checking ?? this.checking,
    lastFailure: clearLastFailure ? null : (lastFailure ?? this.lastFailure),
    failedAttempts: failedAttempts ?? this.failedAttempts,
  );

  @override
  List<Object?> get props => [
    edition,
    activated,
    deviceCode,
    loaded,
    deviceCodeUnavailable,
    checking,
    lastFailure,
    failedAttempts,
  ];
}

// ── Bloc ────────────────────────────────────────────────────────────────────

/// The edition the running app is in, and whether it is activated.
///
/// Commercial has no activation repository. Each direct APK receives only
/// its own target's repository and retains that edition throughout activation.
class EditionBloc extends Bloc<EditionEvent, EditionState> {
  EditionBloc(this._repository)
    : super(
        EditionState(
          edition: _repository?.target.edition ?? AppEdition.commercial,
        ),
      ) {
    on<LoadEdition>(_onLoad);
    on<ActivateEdition>(_onActivate);
  }

  final ActivationRepository? _repository;

  Future<void> _onLoad(LoadEdition event, Emitter<EditionState> emit) async {
    if (state.loaded) return;
    final repository = _repository;
    if (repository == null) {
      emit(state.copyWith(loaded: true));
      return;
    }
    final deviceCode = await repository.deviceCode();
    final activated = deviceCode != null && await repository.isActivated();
    if (state.loaded) return;
    emit(
      state.copyWith(
        activated: activated,
        deviceCode: deviceCode,
        deviceCodeUnavailable: deviceCode == null,
        loaded: true,
      ),
    );
  }

  Future<void> _onActivate(
    ActivateEdition event,
    Emitter<EditionState> emit,
  ) async {
    final repository = _repository;
    if (repository == null ||
        !state.loaded ||
        state.deviceCodeUnavailable ||
        state.checking ||
        state.activated) {
      return;
    }
    emit(state.copyWith(checking: true));
    ActivationFailure? failure;
    try {
      if (!await repository.activate(event.code)) {
        failure = ActivationFailure.wrongCode;
      }
    } catch (_) {
      failure = ActivationFailure.saveFailed;
    }
    emit(
      failure == null
          ? state.copyWith(
              activated: true,
              checking: false,
              clearLastFailure: true,
              failedAttempts: 0,
            )
          : state.copyWith(
              checking: false,
              lastFailure: failure,
              failedAttempts: state.failedAttempts + 1,
            ),
    );
  }
}
