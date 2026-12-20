/// An [ArgumentError] for something a person typed wrongly, such as an option
/// value or a missing secret.
///
/// An interactive session reports it as a usage mistake; any other
/// [ArgumentError] it meets is reported as a failure of the command.
class UsageMistake extends ArgumentError {
  /// Creates a mistake that reads [message].
  UsageMistake(String super.message);
}
