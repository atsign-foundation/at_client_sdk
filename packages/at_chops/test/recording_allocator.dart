import 'dart:ffi';
import 'dart:typed_data';

import 'package:at_chops/src/algorithm/ffi/secret_buffer.dart';
import 'package:ffi/ffi.dart';
import 'package:test/test.dart';

/// Wraps [calloc] and records, for each buffer freed, its size and whether
/// every byte was zero at the moment of the free.
class RecordingAllocator implements Allocator {
  final Map<int, int> _live = {};
  final List<({int length, bool cleared})> freed = [];

  /// How many more allocations succeed before one throws; null never throws.
  int? allocationsBeforeFailure;

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    final int? left = allocationsBeforeFailure;
    if (left != null) {
      if (left == 0) throw StateError('no memory');
      allocationsBeforeFailure = left - 1;
    }
    final Pointer<T> p = calloc.allocate<T>(byteCount, alignment: alignment);
    _live[p.address] = byteCount;
    return p;
  }

  @override
  void free(Pointer<NativeType> pointer) {
    final int length = _live.remove(pointer.address)!;
    final Uint8List bytes = pointer.cast<Uint8>().asTypedList(length);
    freed.add((length: length, cleared: bytes.every((b) => b == 0)));
    calloc.free(pointer);
  }

  int get liveCount => _live.length;

  /// A view onto each buffer still allocated.
  List<Uint8List> get live => [
    for (final MapEntry<int, int> e in _live.entries)
      Pointer<Uint8>.fromAddress(e.key).asTypedList(e.value),
  ];
}

/// Records the secret buffers allocated for the rest of the current test.
RecordingAllocator recordSecretBuffers() {
  final RecordingAllocator recorder = RecordingAllocator();
  secretBufferAllocator = recorder;
  addTearDown(() => secretBufferAllocator = calloc);
  return recorder;
}
