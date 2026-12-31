/// Marks caches that are currently announcing an invalidation which must not
/// trigger refetches (`refetchWatchers: false`).
///
/// Observers are notified synchronously, so [PaginatedCache] can consult this
/// from within its `onInvalidate` callback.
final Expando<bool> silentInvalidation = Expando<bool>('silentInvalidation');
