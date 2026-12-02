/// A transient, validated native media supply failure. No URLs or credentials.
/// Callers may retry the still-selected entry once; control cancellation and
/// identity/authorization failures must never be converted to this exception.
class FeedSupplyFailure implements Exception {
  const FeedSupplyFailure();
}
