import 'package:at_client/src/client/at_client_spec.dart' show AtClient;

/// The `kid`s of the keys each client's own enrollment has a link for, as last
/// read from its `_apsk`; absent until something has read them.
final Expando<Set<String>> _ownLinkedKids = Expando('ownLinkedKids');

/// Records [kids] as the keys [client]'s own enrollment has a link for.
void recordOwnLinkedKids(AtClient client, Set<String> kids) =>
    _ownLinkedKids[client] = Set.unmodifiable(kids);

/// What [recordOwnLinkedKids] last recorded for [client], or null when nothing
/// has.
Set<String>? ownLinkedKidsOf(AtClient client) => _ownLinkedKids[client];
