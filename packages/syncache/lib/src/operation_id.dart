import 'dart:math';

/// Generates a collision-resistant idempotency key in UUID-v4 shape.
///
/// Uses [Random.secure] and requires no external dependency. The value is
/// unique per call; the mutation queue generates one per record and
/// persists it, so the id stays stable across retries and crash-replay
/// (see `PendingMutationRecord.operationId`).
String generateOperationId() {
  final rng = Random.secure();
  String hex(int count) => List.generate(
        count,
        (_) => rng.nextInt(16).toRadixString(16),
      ).join();

  final variant = '89ab'[rng.nextInt(4)];
  return '${hex(8)}-${hex(4)}-4${hex(3)}-$variant${hex(3)}-${hex(12)}';
}
