import 'dart:async';
import 'dart:io';

import 'package:at_client/at_client.dart';

import 'package:at_client_examples/init_example_context.dart';

const String subNamespace = 'fire.and.forget';

/// Example of simple messaging between atSigns using notifications.
///
/// Sender will send a notification on some namespace (like a 'topic' in
/// pub-sub systems)
///
/// Receiver will listen for notifications on that topic
///
/// `--replay` chooses what a receiver delivers from before it started. Run the
/// receiver once with the default and stop it, run the sender, then start the
/// receiver again within 15 minutes, the default expiry of a notification:
/// under `--replay resume`, the default, it delivers what was sent while it
/// was stopped, and under `--replay connect` it does not.
///
/// The receiver subscribes before it starts listening, since a notification
/// goes only to the subscriptions there when it arrives.
void main(List<String> args) async {
  stdout.writeln('Messaging');
  ExampleContext c = await getExampleContext(args, startsListeningItself: true);
  switch (c.role) {
    case ExampleRole.sender:
      await sender(c.atClient, c.otherAtSigns);
      break;
    case ExampleRole.receiver:
      await receiver(c.atClient, c.otherAtSigns);
      break;
  }
  exit(0);
}

Future<void> sender(AtClient atClient, Set<Atsign>? otherAtSigns) async {
  final String msgId = DateTime.now().microsecondsSinceEpoch.toString();
  String namespace = '$msgId.$subNamespace.$applicationNamespace';
  await Future.wait(
    otherAtSigns!.map((otherAtsign) {
      String msg;
      // Basic messaging - send notification, fire and forget
      msg = 'Simple fire and forget message with ID part';
      stdout.writeln('-> Sending $msg to $otherAtsign on $namespace');
      return atClient.notificationService.send(
        to: otherAtsign,
        idAndNamespace: namespace,
        body: msg,
      );
    }),
  );
  await Future.wait(
    otherAtSigns.map((otherAtsign) {
      String msg;
      // Basic messaging - send notification, fire and forget
      msg = 'Simple fire and forget message without ID part';
      String namespace = '$subNamespace.$applicationNamespace';
      stdout.writeln('-> Sending $msg to $otherAtsign on $namespace');
      return atClient.notificationService.send(
        to: otherAtsign,
        idAndNamespace: namespace,
        body: msg,
      );
    }),
  );
}

Future<void> receiver(AtClient atClient, Set<Atsign>? otherAtSigns) async {
  Completer done = Completer();
  // ignore: unused_local_variable
  StreamSubscription<AtNotification>? sub;
  sub = atClient.notificationService
      .subscribeFiltered(
        acceptedSenders: otherAtSigns,
        namespace: '$subNamespace.$applicationNamespace',
      )
      .listen((n) {
        stdout.writeln('-> Received ${n.value} from ${n.from} : ${n.key}');
      });
  atClient.notificationService.droppedEvents.listen((dropped) {
    stdout.writeln('-> Dropped ${dropped.key}: ${dropped.reason}');
  });
  atClient.notificationService.startListening();
  await done.future;
}
