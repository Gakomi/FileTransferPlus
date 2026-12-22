import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart' as pki;
import 'package:crypto/crypto.dart';

// Every connection is TLS with a throwaway self-signed certificate. Nobody
// vouches for that certificate; instead both ends prove knowledge of the
// pairing code over its fingerprint, which exposes a man in the middle.

const _iterations = 100000;

/// PBKDF2-HMAC-SHA256 (one block) of the pairing code. The stretching keeps
/// an active attacker from recovering the short code offline. The salt is
/// fixed because both ends must derive the key before they talk.
Uint8List derivePairingKeySync(String code) {
  final hmac = Hmac(sha256, utf8.encode(code.trim().toUpperCase()));
  var block = hmac.convert([
    ...utf8.encode('FileTransferPlus pairing v2'),
    0, 0, 0, 1, //
  ]).bytes;
  final key = Uint8List.fromList(block);
  for (var i = 1; i < _iterations; i++) {
    block = hmac.convert(block).bytes;
    for (var j = 0; j < key.length; j++) {
      key[j] ^= block[j];
    }
  }
  return key;
}

Future<Uint8List> derivePairingKey(String code) =>
    Isolate.run(() => derivePairingKeySync(code));

String fingerprint(Uint8List der) => sha256.convert(der).toString();

/// A fresh certificate for one run of the file server.
class ServerCertificate {
  ServerCertificate._(this.context, this.fingerprint);

  final SecurityContext context;
  final String fingerprint;

  factory ServerCertificate.generate() {
    for (var attempt = 1; ; attempt++) {
      try {
        return ServerCertificate._generate();
      } on TlsException {
        // The encoder omits leading zeros, so about one key in 256 is
        // rejected by the TLS library.
        if (attempt == 5) rethrow;
      }
    }
  }

  factory ServerCertificate._generate() {
    final pair = pki.CryptoUtils.generateEcKeyPair();
    final privateKey = pair.privateKey as pki.ECPrivateKey;
    final csr = pki.X509Utils.generateEccCsrPem(
      {'CN': 'FileTransferPlus'},
      privateKey,
      pair.publicKey as pki.ECPublicKey,
    );
    final certificate = pki.X509Utils.generateSelfSignedCertificate(
      privateKey,
      csr,
      3650,
    );
    final keyPem = pki.CryptoUtils.encodeEcPrivateKeyToPem(privateKey);
    return ServerCertificate._(
      SecurityContext()
        ..useCertificateChainBytes(ascii.encode(certificate))
        ..usePrivateKeyBytes(ascii.encode(keyPem)),
      sha256
          .convert(pki.CryptoUtils.getBytesFromPEMString(certificate))
          .toString(),
    );
  }
}
