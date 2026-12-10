// The messages at_lookup gives a response that never came and an atSign with
// no atDirectory entry, as literals. They are copied from at_lookup's own
// messages, which at_lookup's tests pin; a rewording there must be reflected
// here. Only the numeric and timestamp parts are parameters.

/// The message when the whole response is overdue.
String atLookupResponseOverdue(int millis) =>
    'Full response not received after $millis millis from remote atServer';

/// The message when the atServer goes quiet; [since] is what follows
/// `No response after`, a timestamp or a duration.
String atLookupServerQuiet(int millis, String since) =>
    'Waited for $millis millis. No response after $since';

/// The message when the atDirectory has no entry for [atSign].
String atLookupNoDirectoryEntry(String atSign) =>
    'No entry in atDirectory for $atSign';
