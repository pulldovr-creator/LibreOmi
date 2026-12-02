/// Encryption for the home route (Phase 3): age, to the home rig's
/// public key.
///
/// The scheme, in one paragraph (SPEC §3 names it): the phone holds
/// only the rig's age *recipient* — an `age1…` public key, not a
/// secret — and encrypts each home-bound recording to it with
/// `dartage` (pure Dart, pinned in pubspec) before anything is
/// uploaded. The matching *identity* (`AGE-SECRET-KEY-1…`) exists
/// only on the rig, which decrypts with the reference `age` tool.
/// Drive therefore only ever holds ciphertext, and a leaked recipient
/// string lets an attacker encrypt *to* the rig, never read anything.
///
/// The home coordinator depends on the [HomeAudioEncryptor] shape,
/// not on this function, so its tests run with a fake and no
/// cryptography at all.
library;

import 'dart:typed_data';

import 'package:dartage/dartage.dart';

/// Encrypts [plaintext] to the age recipient [recipientPublicKey]
/// and returns the age-format bytes. Throws (an `AgeException` from
/// dartage) on a malformed recipient — the coordinator turns that
/// into the recording's failure reason, and no upload happens.
typedef HomeAudioEncryptor = Future<Uint8List> Function(
  Uint8List plaintext,
  String recipientPublicKey,
);

/// The production [HomeAudioEncryptor], on dartage. Declared async
/// so a malformed recipient surfaces as a future error like every
/// other failure, never as a synchronous throw at the call site.
Future<Uint8List> encryptForHomeRecipient(
  Uint8List plaintext,
  String recipientPublicKey,
) async {
  final encrypter = AgeEncrypter(
    recipients: [X25519Recipient.parse(recipientPublicKey)],
  );
  return encrypter.encrypt(plaintext);
}
