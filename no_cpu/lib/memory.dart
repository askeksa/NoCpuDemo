import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:sorted/sorted.dart';

extension IsAlignedTo on int {
  bool isAlignedTo(int alignment) => this & ((1 << alignment) - 1) == 0;
}

/// Hub for chip memory contents
class Memory {
  List<Data> dataBlocks = [];
  List<Space> spaceBlocks = [];

  bool isFinalized = false;
  bool isDeduplicated = false;

  Iterable<Block> get blocks => [...dataBlocks, ...spaceBlocks];

  final int size;
  int? frameCount;
  int? loopFrame;

  late final int dataSize;

  Memory(this.size, {this.frameCount, this.loopFrame});

  /// Create a new memory instance from a set of root blocks.
  ///
  /// All blocks transitively referenced from the root blocks will form part
  /// of the new memory image.
  ///
  /// If [frameCount] and [loopFrame] are specified, they will be used in block
  /// liveness analysis, such that all blocks that are live across the
  /// [loopFrame] will be considered live until [frameCount].
  factory Memory.fromRoots(
    int size,
    Iterable<Block> roots, {
    int? frameCount,
    int? loopFrame,
  }) {
    Set<Block> blocks = {};
    List<Block> worklist = List.from(roots);
    while (worklist.isNotEmpty) {
      Block block = worklist.removeLast();
      if (blocks.add(block)) {
        worklist.addAll(block.dependencies);
      }
    }

    Memory memory = Memory(size, frameCount: frameCount, loopFrame: loopFrame);
    memory.dataBlocks.addAll(blocks.whereType<Data>());
    memory.spaceBlocks.addAll(blocks.whereType<Space>());

    return memory;
  }

  bool _memoryOverlap(Block a, Block b) {
    if (a.address! >= b.end) return false;
    if (a.end <= b.address!) return false;
    return true;
  }

  bool _timeOverlap(Block a, Block b) {
    var (aFirst, aLast) = effectiveTimeRange(a);
    var (bFirst, bLast) = effectiveTimeRange(b);
    if (aLast < bFirst || bLast < aFirst) return false;
    return true;
  }

  /// The range of frames (inclusive) during which [block] occupies memory.
  ///
  /// Data blocks are live from the start (frame -1), and blocks that are live
  /// across the [loopFrame] stay live until [frameCount].
  (int, int) effectiveTimeRange(Block block) {
    var first = block.firstFrame!;
    var last = block.lastFrame!;
    if (block is Data) first = -1;
    if (loopFrame != null && first < loopFrame! && last >= loopFrame!) {
      last = frameCount!;
    }
    return (first, last);
  }

  void _inferLiveness() {
    void propagate(
      int? Function(Block) read,
      bool Function(Block, int) update,
      String when,
    ) {
      Set<Block> roots = blocks.where((b) => read(b) != null).toSet();
      List<Block> worklist = List.from(roots);
      while (worklist.isNotEmpty) {
        Block block = worklist.removeLast();
        for (Block dependency in block.dependencies) {
          if (!roots.contains(dependency) && update(dependency, read(block)!)) {
            worklist.add(dependency);
          }
        }
      }

      for (Block block in blocks) {
        if (read(block) == null) {
          throw Exception("No $when frame inferred for block '$block'");
        }
      }
    }

    propagate((b) => b.firstFrame, (b, f) => b._updateFirstFrame(f), "first");
    propagate((b) => b.lastFrame, (b, f) => b._updateLastFrame(f), "last");
  }

  void _deduplicate() {
    List<List<Data>> clusters = [
      dataBlocks.where((b) => b.canBeDeduplicated).toList(),
    ];

    List<List<Data>> clusterBy(bool Function(Data, Data) equals) {
      List<List<Data>> newClusters = [];
      for (List<Data> cluster in clusters) {
        List<List<Data>> newSubclusters = [];
        for (Data data in cluster) {
          bool found = false;
          for (List<Data> subcluster in newSubclusters) {
            if (equals(data, subcluster.first)) {
              subcluster.add(data);
              found = true;
              break;
            }
          }
          if (!found) {
            newSubclusters.add([data]);
          }
        }
        newClusters.addAll(newSubclusters);
      }

      for (int i = 0; i < newClusters.length; i++) {
        for (Data data in newClusters[i]) {
          data._clusterIndex = i;
        }
      }
      return newClusters;
    }

    // Cluster by shape.
    clusters = clusterBy((d1, d2) {
      if (d1._size != d2._size) return false;
      if (d1.references.length != d2.references.length) return false;
      if (d1._dataHash != d2._dataHash) return false;
      if (!d1._data.rangeEquals(0, d1._size, d2._data)) return false;
      for (int i = 0; i < d1.references.length; i++) {
        Reference r1 = d1.references[i];
        Reference r2 = d2.references[i];
        if (r1.offsetInBlock != r2.offsetInBlock) return false;
        if (r1.shift != r2.shift) return false;
        if (r1.target.offsetInBlock != r2.target.offsetInBlock) return false;
      }
      return true;
    });

    // Cluster by references until no more splits occur.
    int oldSize;
    do {
      oldSize = clusters.length;
      clusters = clusterBy((d1, d2) {
        assert(d1._clusterIndex == d2._clusterIndex);
        for (int i = 0; i < d1.references.length; i++) {
          if (d1.references[i].target.block._clusterIndex !=
              d2.references[i].target.block._clusterIndex) {
            return false;
          }
        }
        return true;
      });
      assert(clusters.length >= oldSize);
    } while (clusters.length > oldSize);

    // Merge the blocks in each cluster.
    dataBlocks.removeWhere((b) {
      if (b._clusterIndex < 0) return false;
      Data representative = clusters[b._clusterIndex].first;
      if (b == representative) return false;
      representative.duplicity += 1;
      representative.alignment = max(representative.alignment, b.alignment);
      representative.singlePage |= b.singlePage;
      representative.extraDependencies.addAll(b.extraDependencies);
      representative._updateFirstFrame(b.firstFrame!);
      representative._updateLastFrame(b.lastFrame!);
      // Redirect references.
      b.label.block = representative;
      return true;
    });
  }

  void _assignAddresses() {
    _Free? freeList = _Free(0, size, null);
    void allocate(Block block, {bool absolute = false}) {
      // Find a free block that fits the requested size.
      for (
        _Free? prev, curr = freeList;
        curr != null;
        prev = curr, curr = curr.next
      ) {
        if (curr.end - curr.start < block.size) continue;
        if (!absolute) {
          block._allocateAfter(curr.start);
        }
        if (block.address! >= curr.start && block.end <= curr.end) {
          // Success
          if (block.address == curr.start) {
            if (block.end == curr.end) {
              // Exact fit, remove the free block.
              if (prev != null) {
                prev.next = curr.next;
              } else {
                freeList = curr.next;
              }
            } else {
              // Trim the free block at the start.
              curr.start = block.end;
            }
          } else {
            if (block.end == curr.end) {
              // Trim the free block at the end.
              curr.end = block.address!;
            } else {
              // Split the free block in two.
              curr.next = _Free(block.end, curr.end, curr.next);
              curr.end = block.address!;
            }
          }
          return;
        }
      }
      if (!absolute) {
        // Don't leave a bogus address behind for the memory map.
        block.address = null;
      }
      throw Exception(
        "Data block '$block'${absolute ? " (absolute)" : ""} does not fit in memory",
      );
    }

    // Allocate fixed blocks
    for (Block fixed in dataBlocks.where((b) => b.isAllocated)) {
      allocate(fixed, absolute: true);
    }

    // Allocate data blocks
    MergeSortingStrategy<Data>().sort(
      dataBlocks,
      (b1, b2) => b2.lastFrame! - b1.lastFrame!,
    );
    for (var block in dataBlocks) {
      if (!block.isAllocated) {
        allocate(block);
      }
    }

    SplayTreeMap<int, List<Block>> allocated = SplayTreeMap.fromIterable(
      dataBlocks,
      key: (b) => -b.end,
      value: (b) => [b],
    );

    // Allocate space blocks
    MergeSortingStrategy<Space>().sort(
      spaceBlocks,
      (b1, b2) =>
          (b2.lastFrame! - b2.firstFrame!) - (b1.lastFrame! - b1.firstFrame!),
    );
    for (var block in spaceBlocks) {
      if (!block.isAllocated) {
        block._allocateBefore(size);
        for (Block allocatedBlock in allocated.values.flattened) {
          if (allocatedBlock.end <= block.address!) break;
          if (_memoryOverlap(block, allocatedBlock) &&
              _timeOverlap(block, allocatedBlock)) {
            block._allocateBefore(allocatedBlock.address!);
          }
        }
        allocated.putIfAbsent(-block.end, () => []).add(block);
      }
      if (block.address! < 0) {
        throw Exception("Space block '$block' does not fit in memory");
      }
    }

    dataSize = dataBlocks.map((b) => b.end).max;
  }

  void _resolveReferences() {
    for (Data block in dataBlocks) {
      block._resolveReferences();
    }
  }

  /// Run the finalizers for all data blocks.
  void finalize() {
    assert(!isFinalized);
    for (Data data in dataBlocks) {
      data.finalizer?.call(data);
    }
    isFinalized = true;
  }

  void deduplicate() {
    assert(!isDeduplicated);
    _inferLiveness();
    _deduplicate();
    isDeduplicated = true;
  }

  /// Build the final memory image.
  Uint8List build() {
    if (!isFinalized) {
      finalize();
    }

    if (!isDeduplicated) {
      deduplicate();
    }

    _assignAddresses();
    _resolveReferences();
    Uint8List contents = Uint8List(dataSize);
    for (Data block in dataBlocks) {
      contents.setAll(block.address!, block.bytes);
    }
    return contents;
  }
}

class _Free {
  int start;
  int end;
  _Free? next;

  _Free(this.start, this.end, this.next);
}

/// A label pointing to a location inside a block.
abstract base class Label {
  int get address;
  Block get block;
  int get offsetInBlock;

  void assertMutable();

  Label add(int offset) => OffsetLabel(this, offset);

  Label operator +(int offset) => add(offset);

  Label operator -(int offset) => add(-offset);

  int diff(Label other) {
    if (block != other.block) {
      throw Exception("Labels '$this' and '$other' are in different blocks");
    }
    return other.offsetInBlock - offsetInBlock;
  }

  int operator ^(Label other) => diff(other);

  bool isAlignedTo(int alignment) =>
      block.alignment >= alignment && offsetInBlock.isAlignedTo(alignment);

  @override
  String toString() => "$block + $offsetInBlock";
}

/// The label at the start of a block.
final class BlockLabel extends Label {
  @override
  Block block;

  BlockLabel(this.block);

  @override
  int get address =>
      block.address ?? (throw Exception("Block '$block' not allocated"));

  @override
  int get offsetInBlock => 0;

  @override
  void assertMutable() {
    if (!block.isMutable) {
      throw Exception("Block '$block' is not mutable");
    }
  }
}

/// A label pointing to an offset from another label.
final class OffsetLabel extends Label {
  final Label target;
  final int offset;

  OffsetLabel(this.target, this.offset) {
    assert(offset.isAlignedTo(1));
  }

  @override
  int get address => target.address + offset;

  @override
  Block get block => target.block;

  @override
  int get offsetInBlock => target.offsetInBlock + offset;

  @override
  void assertMutable() => target.assertMutable();
}

/// A late-bound label.
final class FreeLabel extends Label {
  String name;
  bool? requireMutable;

  Label? _target;

  FreeLabel([this.name = "unnamed"]);

  Label get target => _target ?? (throw Exception("Label '$name' not bound"));

  void bind(Label target) {
    if (_target != null) {
      throw Exception("Label '$name' already bound");
    }
    _target = target;
    if (requireMutable ?? false) {
      target.assertMutable();
    }
  }

  bool get isBound => _target != null;

  @override
  int get address => target.address;

  @override
  Block get block => target.block;

  @override
  int get offsetInBlock => target.offsetInBlock;

  @override
  void assertMutable() {
    requireMutable ??= true;
    if (requireMutable! && isBound) {
      target.assertMutable();
    }
  }
}

/// A word in a data block containing part of the address of a label in the
/// same or a different block.
class Reference {
  final int offsetInBlock;
  final Label target;
  final int shift;

  Reference(this.offsetInBlock, this.target, this.shift);

  int get value => (target.address >> shift) & 0xFFFF;
}

/// Mutability of a data block.
enum Mutability {
  /// Immutable. Writing to the block will produce an error.
  /// Can be de-duplicated with other immutable blocks.
  immutable,

  /// Generally mutable. Can't be de-duplicated.
  mutable,

  /// Mutable, but always modified immediately before or during use.
  /// Can be de-duplicated with other locally mutable blocks.
  local,

  /// Immutable, but inhibits de-duplication.
  unique;

  /// Whether the block can be targeted by a blit.
  bool get isMutable => this == Mutability.mutable || this == Mutability.local;

  /// Whether the block can be de-duplicated with identical blocks.
  bool get canBeDeduplicated =>
      this == Mutability.immutable || this == Mutability.local;

  factory Mutability.fromProperties({
    required bool isMutable,
    required bool canBeDeduplicated,
  }) {
    if (isMutable) {
      return canBeDeduplicated ? Mutability.local : Mutability.mutable;
    } else {
      return canBeDeduplicated ? Mutability.immutable : Mutability.unique;
    }
  }

  Mutability combineWith(Mutability other) {
    return Mutability.fromProperties(
      isMutable: isMutable || other.isMutable,
      canBeDeduplicated: canBeDeduplicated && other.canBeDeduplicated,
    );
  }

  Mutability operator |(Mutability other) => combineWith(other);
}

/// Base class for memory blocks.
abstract base class Block {
  /// Alignment of the block, specifying the power of two that its address must
  /// be aligned to.
  int alignment;

  /// Whether the block should be allocated within a single 64k page.
  bool singlePage;

  /// Object from which this block was created, for debugging purposes.
  Object? origin;

  /// Explicit dependencies on top of those implied by the references.
  final List<Block> extraDependencies = [];

  /// The memory address of the block.
  ///
  /// This can be set explicitly to assign a fixed address to the block.
  /// Otherwise, the block will be assigned an address when the memory image
  /// is built.
  int? address;

  /// The first frame where the block is used.
  ///
  /// This can be set explicitly to manually specify when the block is first
  /// used. Otherwise, the first frame will be inferred from other blocks for
  /// which this block is a dependency.
  int? firstFrame;

  /// The last frame where the block is used.
  ///
  /// This can be set explicitly to manually specify when the block is last
  /// used. Otherwise, the last frame will be inferred from other blocks for
  /// which this block is a dependency.
  int? lastFrame;

  /// Label pointing to the start of the block.
  late final BlockLabel label = BlockLabel(this);

  late int _clusterIndex = _nextClusterIndex--;
  static int _nextClusterIndex = -1;

  Block({this.alignment = 1, this.singlePage = false, this.origin}) {
    assert(alignment >= 1 && alignment <= 20);
  }

  /// Blocks that this block depends on. May contain duplicates.
  Iterable<Block> get dependencies;

  /// The size of the block.
  int get size;

  /// The end address of the block.
  int get end => address! + size;

  /// Whether the block is empty.
  bool get isEmpty => size == 0;

  /// Whether the block has been allocated to a specific address.
  bool get isAllocated => address != null;

  /// Whether the block can be targeted by a blit.
  bool get isMutable;

  /// Add a block as an explicit dependency.
  void addDependency(Block block) {
    extraDependencies.add(block);
  }

  /// Mark the block as used in a given frame.
  void useInFrame(int frame) {
    _updateFirstFrame(frame);
    _updateLastFrame(frame);
  }

  bool _updateFirstFrame(int frame) {
    if (firstFrame == null || frame < firstFrame!) {
      firstFrame = frame;
      return true;
    }
    return false;
  }

  bool _updateLastFrame(int frame) {
    if (lastFrame == null || frame > lastFrame!) {
      lastFrame = frame;
      return true;
    }
    return false;
  }

  /// Set a label at a given offset from the start of the block.
  Label setLabel(int offset) => label + offset;

  @override
  String toString() => origin.toString();

  bool get _isSinglePage => (address! & 0xFFFF) + size <= 0x10000;

  void _allocateAfter(int start) {
    address = (start + (1 << alignment) - 1) & ~((1 << alignment) - 1);
    if (singlePage && !_isSinglePage) {
      if (size > 0x10000) {
        throw Exception("Block '$this' too large to fit in a single 64k page");
      }
      address = (address! & ~0xFFFF) + 0x10000;
    }
  }

  void _allocateBefore(int end) {
    address = (end - size) & ~((1 << alignment) - 1);
    if (singlePage && !_isSinglePage) {
      if (size > 0x10000) {
        throw Exception("Block '$this' too large to fit in a single 64k page");
      }
      address = ((end & ~0xFFFF) - size) & ~((1 << alignment) - 1);
    }
  }
}

/// Memory block containing initialized data.
///
/// The block can contain references, which are resolved after all blocks have
/// been assigned specific addresses.
final class Data extends Block with DataContainer {
  final List<Reference> references = [];

  /// Mutability of the block, controlling whether the block can be targeted by
  /// blits and whether it can be deduplicated with other identical blocks.
  Mutability mutability;

  /// Callback to run when the block is finalized.
  void Function(Data)? finalizer;

  /// How many data blocks are merged together to form this data block during
  /// deduplication.
  int duplicity = 1;

  late final int _dataHash = ListEquality().hash(bytes);

  // Create a new, initially empty data block.
  Data({
    super.alignment,
    super.singlePage,
    this.mutability = Mutability.immutable,
    super.origin,
  });

  /// Create a block of a given size, initially filled with zeros.
  factory Data.blank(
    int size, {
    int alignment = 1,
    bool singlePage = false,
    Mutability mutability = Mutability.immutable,
    Object? origin,
  }) {
    return Data(
      alignment: alignment,
      singlePage: singlePage,
      mutability: mutability,
      origin: origin,
    )..addSpace(size);
  }

  /// Create a block initialized from a list of bytes.
  factory Data.fromBytes(
    List<int> bytes, {
    int alignment = 1,
    bool singlePage = false,
    Mutability mutability = Mutability.immutable,
    Object? origin,
  }) {
    return Data(
      alignment: alignment,
      singlePage: singlePage,
      mutability: mutability,
      origin: origin,
    )..addBytes(bytes);
  }

  /// Create a block initialized from a list of words.
  factory Data.fromWords(
    List<int> words, {
    int alignment = 1,
    bool singlePage = false,
    Mutability mutability = Mutability.immutable,
    Object? origin,
  }) {
    return Data(
      alignment: alignment,
      singlePage: singlePage,
      mutability: mutability,
      origin: origin,
    )..addWords(words);
  }

  /// Create a block initialized from a list of longwords.
  factory Data.fromLongwords(
    List<int> longwords, {
    int alignment = 2,
    bool singlePage = false,
    Mutability mutability = Mutability.immutable,
    Object? origin,
  }) {
    return Data(
      alignment: alignment,
      singlePage: singlePage,
      mutability: mutability,
      origin: origin,
    )..addLongwords(longwords);
  }

  @override
  Iterable<Block> get dependencies =>
      references.map((r) => r.target.block).followedBy(extraDependencies);

  @override
  bool get isMutable => mutability.isMutable;

  bool get canBeDeduplicated => mutability.canBeDeduplicated;

  /// Add a label at the end of the block.
  Label addLabel() => setLabel(size);

  /// Bind a free label at the end of the block.
  void bind(FreeLabel label) {
    label.bind(addLabel());
  }

  /// Set a reference at a given offset from the start of the block.
  void setReference(int offsetInBlock, Label target, int shift) {
    assert(offsetInBlock.isAlignedTo(1));
    references.add(Reference(offsetInBlock, target, shift));
  }

  /// Set the high word of a reference at a given offset from the start of the
  /// block.
  void setHigh(int offsetInBlock, Label target) {
    setReference(offsetInBlock, target, 16);
  }

  /// Set the low word of a reference at a given offset from the start of the
  /// block.
  void setLow(int offsetInBlock, Label target) {
    setReference(offsetInBlock, target, 0);
  }

  /// Add a reference at the end of the block.
  void addReference(Label target, int shift) {
    setReference(size, target, shift);
    addWord(0);
  }

  /// Add the high word of a reference at the end of the block.
  void addHigh(Label target) {
    addReference(target, 16);
  }

  /// Add the low word of a reference at the end of the block.
  void addLow(Label target) {
    addReference(target, 0);
  }

  /// Add a full pointer (high word and low word) at the end of the block.
  void addPointer(Label target) {
    addHigh(target);
    addLow(target);
  }

  /// Add the contents of another data block to this block.
  ///
  /// The block should not have labels referenced from other blocks. Internal
  /// references and references to other blocks are fine.
  void addData(Data data) {
    Label dataLabel = addLabel();
    for (Reference reference in data.references) {
      Label target = reference.target.block == data
          ? dataLabel + reference.target.offsetInBlock
          : reference.target;
      setReference(size + reference.offsetInBlock, target, reference.shift);
    }
    addBytes(data.bytes);
  }

  void _resolveReferences() {
    for (Reference reference in references) {
      setWord(reference.offsetInBlock, reference.value);
    }
  }
}

/// Uninitialized memory block.
final class Space extends Block {
  @override
  int size;

  Space(this.size, {super.alignment, super.singlePage, super.origin});

  @override
  Iterable<Block> get dependencies => extraDependencies;

  @override
  bool get isMutable => true;
}

mixin DataContainer {
  ByteData _data = ByteData(16);
  int _size = 0;

  Uint8List get bytes => Uint8List.view(_data.buffer, 0, _size);

  int get size => _size;

  void _setSize(int newSize) {
    int capacity = _data.lengthInBytes;
    if (newSize > capacity) {
      while (newSize > capacity) {
        capacity *= 2;
      }
      _data = (Uint8List(
        capacity,
      )..setAll(0, _data.buffer.asUint8List())).buffer.asByteData();
    }
    _size = newSize;
  }

  int _addSize(int addition) {
    int oldSize = _size;
    _setSize(_size + addition);
    return oldSize;
  }

  void setByte(int offset, int value) {
    assert(offset + 1 <= _size);
    _data.setUint8(offset, value);
  }

  void setWord(int offset, int value) {
    assert(offset.isAlignedTo(1));
    assert(offset + 2 <= _size);
    _data.setUint16(offset, value, Endian.big);
  }

  void setLongword(int offset, int value) {
    assert(offset.isAlignedTo(1));
    assert(offset + 4 <= _size);
    _data.setUint32(offset, value, Endian.big);
  }

  void setBytes(int offset, List<int> values) {
    assert(offset + values.length <= _size);
    for (int i = 0; i < values.length; i++) {
      _data.setUint8(offset + i, values[i]);
    }
  }

  void setWords(int offset, List<int> values) {
    assert(offset.isAlignedTo(1));
    assert(offset + values.length * 2 <= _size);
    for (int i = 0; i < values.length; i++) {
      _data.setUint16(offset + i * 2, values[i], Endian.big);
    }
  }

  void setLongwords(int offset, List<int> values) {
    assert(offset.isAlignedTo(1));
    assert(offset + values.length * 4 <= _size);
    for (int i = 0; i < values.length; i++) {
      _data.setUint32(offset + i * 4, values[i], Endian.big);
    }
  }

  void addByte(int value) => setByte(_addSize(1), value);

  void addWord(int value) => setWord(_addSize(2), value);

  void addLongword(int value) => setLongword(_addSize(4), value);

  void addBytes(List<int> values) => setBytes(_addSize(values.length), values);

  void addWords(List<int> values) =>
      setWords(_addSize(values.length * 2), values);

  void addLongwords(List<int> values) =>
      setLongwords(_addSize(values.length * 4), values);

  void addSpace(int size) => _addSize(size);
}

extension SetAtTarget on Label {
  Data get _data {
    if (block is! Data) {
      throw Exception("Block '$block' is not a data block");
    }
    return block as Data;
  }

  void setByte(int value) => _data.setByte(offsetInBlock, value);

  void setWord(int value) => _data.setWord(offsetInBlock, value);

  void setLongword(int value) => _data.setLongword(offsetInBlock, value);

  void setBytes(List<int> values) => _data.setBytes(offsetInBlock, values);

  void setWords(List<int> values) => _data.setWords(offsetInBlock, values);

  void setLongwords(List<int> values) =>
      _data.setLongwords(offsetInBlock, values);

  void setReference(Label target, int shift) =>
      _data.setReference(offsetInBlock, target, shift);

  void setHigh(Label target) => _data.setHigh(offsetInBlock, target);

  void setLow(Label target) => _data.setLow(offsetInBlock, target);
}
