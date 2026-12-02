import 'dart:convert';
import 'dart:typed_data';

import 'package:dartage/dartage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libreomi/services/age_encryptor.dart';

/// The home route's encryption, verified as far as this machine
/// can: the production encryptor produces age-format ciphertext
/// that the matching identity decrypts. The remaining interop leg —
/// the reference `age` tool on the rig decrypting what dartage
/// sealed — is a first-live-check item (no age binary exists here);
/// the age format is the contract both sides implement.
void main() {
  test('encrypts to a recipient the identity can open', () async {
    final identity = X25519Identity.generate();
    final recipient = (await identity.recipient()).encoded;
    final plain = Uint8List.fromList(utf8.encode('framed opus bytes'));

    final encrypted = await encryptForHomeRecipient(plain, recipient);

    // age v1 files open with the file-key stanza marker; the stored
    // bytes are never the plaintext.
    expect(utf8.decode(encrypted.take(9).toList()), 'age-encry');
    expect(encrypted, isNot(plain));
    final decrypted = await AgeDecrypter(
      identities: [identity],
    ).decrypt(encrypted);
    expect(decrypted, plain);
  });

  test('a malformed recipient throws instead of sending plaintext',
      () async {
    await expectLater(
      encryptForHomeRecipient(Uint8List(3), 'not-a-key'),
      throwsA(anything),
    );
  });
}
