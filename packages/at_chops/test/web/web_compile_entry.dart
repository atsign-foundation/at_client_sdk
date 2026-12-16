import 'package:at_chops/at_chops.dart';

void main() {
  AtChopsUtil.generateEd25519KeyPair();
  Ed25519SigningAlgo();
  AESEncryptionAlgo(AESKey.generate(32));
}
