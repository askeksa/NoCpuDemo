import 'custom.dart';
import 'memory.dart';

typedef RegisterCallback = void Function(int register, Label label);

/// A sequence of copper instructions.
class Copper {
  /// Data for the copperlist.
  final Data data;

  /// Is this a copperlist pointed to by COP1LC?
  final bool isPrimary;

  /// Object from which this copperlist was created, for debugging purposes.
  Object? origin;

  /// Callback to run when the copper is finalized.
  void Function(Copper)? finalizer;

  /// Is this copperlist terminated?
  bool isTerminated = false;

  final List<(Set<int>, RegisterCallback)> _watchStack = [];

  /// Create a new copperlist.
  Copper({
    int alignment = 2,
    this.isPrimary = false,
    Mutability mutability = Mutability.immutable,
    this.origin,
  }) : data = Data(
         alignment: alignment,
         singlePage: isPrimary,
         mutability: mutability,
       ) {
    data.origin = this;
    data.finalizer = (_) {
      finalizer?.call(this);
      if (!isTerminated) {
        if (isPrimary) {
          end();
        } else {
          ret();
        }
      }
    };
  }

  /// Create a new copperlist from a [CopperComponent].
  factory Copper.from(
    CopperComponent component, {
    int alignment = 2,
    bool isPrimary = false,
    Mutability mutability = Mutability.immutable,
  }) {
    var copper = Copper(
      alignment: alignment,
      isPrimary: isPrimary,
      mutability: mutability,
      origin: component,
    );
    component.addToCopper(copper);
    return copper;
  }

  /// Label at the start of the copperlist.
  Label get label => data.label;

  /// Whether the copperlist is empty.
  bool get isEmpty => data.isEmpty;

  Mutability get mutability => data.mutability;
  set mutability(Mutability value) => data.mutability = value;
  bool get isMutable => data.isMutable;

  /// Mark the copperlist as used in a given frame.
  void useInFrame(int frame) => data.useInFrame(frame);

  @override
  String toString() => "Copper: $origin";

  void _pushWatch(Iterable<int> registers, RegisterCallback callback) {
    _watchStack.add((registers.toSet(), callback));
  }

  void _popWatch() {
    _watchStack.removeLast();
  }

  void _move(int register, void Function() value, {FreeLabel? label}) {
    assert(!isTerminated);
    data.addWord(register);
    value();
    late Label valueLabel = data.addLabel() - 2;
    label?.bind(valueLabel);
    for (var (registers, callback) in _watchStack) {
      if (registers.contains(register)) {
        callback(register, valueLabel);
      }
    }
  }

  /// A copper MOVE instruction.
  ///
  /// The optional [label] is bound to the value word.
  void move(int register, int value, {FreeLabel? label}) {
    _move(register, () => data.addWord(value), label: label);
  }

  /// A copper MOVE instruction with the high word of a reference as value.
  ///
  /// The optional [label] is bound to the value word.
  void high(int register, Label target, {FreeLabel? label}) {
    _move(register, () => data.addHigh(target), label: label);
  }

  /// A copper MOVE instruction with the low word of a reference as value.
  ///
  /// The optional [label] is bound to the value word.
  void low(int register, Label target, {FreeLabel? label}) {
    _move(register, () => data.addLow(target), label: label);
  }

  /// Two copper MOVE instructions setting a full pointer value.
  void ptr(
    int register,
    Label target, {
    FreeLabel? highLabel,
    FreeLabel? lowLabel,
  }) {
    high(register, target, label: highLabel);
    low(register + 2, target, label: lowLabel);
  }

  void _waitOrSkip(
    int v,
    int h,
    int vmask,
    int hmask,
    bool blitter,
    int skipFlag,
  ) {
    assert(!isTerminated);
    assert(vmask & ~0x7F == 0x80);
    assert(hmask & ~0xFE == 0x00);
    data.addWord(((v & 0xFF) << 8) | (h & 0xFE) | 0x0001);
    data.addWord(
      (blitter ? 0x0000 : 0x8000) |
          ((vmask & 0x7F) << 8) |
          (hmask & 0xFE) |
          skipFlag,
    );
  }

  /// A copper WAIT instruction.
  void wait({
    required int v,
    int h = 0x01,
    int vmask = 0xFF,
    int hmask = 0xFE,
    bool blitter = false,
  }) {
    _waitOrSkip(v, h, vmask, hmask, blitter, 0x0000);
  }

  /// A copper WAIT instruction that just waits for the blitter.
  void waitBlit() => wait(v: 0, vmask: 0x80, hmask: 0x00, blitter: true);

  /// A copper SKIP instruction.
  void skip({
    required int v,
    int h = 0x01,
    int vmask = 0xFF,
    int hmask = 0xFE,
    bool blitter = false,
  }) {
    _waitOrSkip(v, h, vmask, hmask, blitter, 0x0001);
  }

  /// A copper SKIP instruction that just skips if the blitter is idle.
  void skipBlit() => skip(v: 0, vmask: 0x80, hmask: 0x00, blitter: true);

  /// Terminate the copperlist.
  void end() {
    data.addLongword(0xFFFFFFFE);
    isTerminated = true;
  }
}

extension CopperCall on Copper {
  /// Call a secondary copperlist.
  void call(Copper target) {
    assert(!target.isPrimary);
    if (isPrimary) {
      // Returning call
      var returnLabel = FreeLabel("return");
      low(COP1LCL, returnLabel);
      ptr(COP2LC, target.label);
      move(COPJMP2, 0);
      data.bind(returnLabel);
    } else {
      // Tail call
      ptr(COP2LC, target.label);
      move(COPJMP2, 0);
      isTerminated = true;
    }
  }

  /// Return from a called copperlist.
  void ret() {
    assert(!isPrimary);
    move(COPJMP1, 0);
    isTerminated = true;
  }
}

/// Something that can generate copper instructions.
abstract interface class CopperComponent {
  void addToCopper(Copper copper);
}

class EmptyCopperComponent implements CopperComponent {
  @override
  void addToCopper(Copper copper) {}

  @override
  String toString() => "Empty";
}

class AdHocCopperComponent implements CopperComponent {
  final void Function(Copper) callback;
  final String Function()? description;

  AdHocCopperComponent(this.callback, [this.description]);

  @override
  void addToCopper(Copper copper) => callback(copper);

  @override
  String toString() => description?.call() ?? "AdHoc";
}

extension ComponentsInCopper on Copper {
  /// Add a component to this copperlist.
  Copper addComponent(CopperComponent component) {
    component.addToCopper(this);
    return this;
  }

  /// Create a new copperlist from a component and call it from this copperlist.
  Copper callComponent(CopperComponent component) {
    var copper = Copper.from(component);
    if (!copper.isEmpty) {
      call(copper);
    }
    return this;
  }

  /// Call [callback] with this copperlist.
  Copper added(void Function(Copper) callback) =>
      addComponent(AdHocCopperComponent(callback, () => "$origin |"));

  /// Create a new copperlist, call [callback] with it, and call it from this
  /// copperlist.
  Copper called(void Function(Copper) callback) =>
      callComponent(AdHocCopperComponent(callback, () => "$origin ^"));

  /// Add a component to this copperlist.
  Copper operator <<(CopperComponent component) => addComponent(component);

  /// Create a new copperlist from a component and call it from this copperlist.
  Copper operator >>(CopperComponent component) => callComponent(component);

  /// Call [callback] with this copperlist.
  Copper operator |(void Function(Copper) callback) => added(callback);

  /// Create a new copperlist, call [callback] with it, and call it from this
  /// copperlist.
  Copper operator ^(void Function(Copper) callback) => called(callback);
}

extension CopperComponentOperators on CopperComponent {
  /// Concatenate copper components.
  CopperComponent operator +(CopperComponent other) =>
      AdHocCopperComponent((copper) {
        addToCopper(copper);
        other.addToCopper(copper);
      }, () => "$this + $other");

  /// Add a component to the end of this component.
  ///
  /// Same as [+], except for operator precedence.
  CopperComponent operator <<(CopperComponent other) =>
      AdHocCopperComponent((copper) {
        addToCopper(copper);
        copper << other;
      }, () => "$this << $other");

  /// Add a call to a component to the end of this component.
  CopperComponent operator >>(CopperComponent other) =>
      AdHocCopperComponent((copper) {
        addToCopper(copper);
        copper >> other;
      }, () => "$this >> $other");

  /// Add the instructions produced by [callback] to the end of this component.
  CopperComponent operator |(void Function(Copper) callback) =>
      AdHocCopperComponent((copper) {
        addToCopper(copper);
        copper | callback;
      }, () => "$this |");

  /// Add a call to a copperlist containing the instructions produced by
  /// [callback] to the end of this component.
  CopperComponent operator ^(void Function(Copper) callback) =>
      AdHocCopperComponent((copper) {
        addToCopper(copper);
        copper ^ callback;
      }, () => "$this ^");

  /// Register a [callback] to be called with a label pointing to the second
  /// word of the MOVE instruction when any of the specified registers are
  /// written to.
  CopperComponent watch(Iterable<int> registers, RegisterCallback callback) =>
      AdHocCopperComponent((copper) {
        copper._pushWatch(registers, callback);
        addToCopper(copper);
        copper._popWatch();
      }, () => "$this");

  /// Bind labels to the second word of the MOVE instruction when the
  /// corresponding register is written to.
  CopperComponent bind(Map<int, FreeLabel> labels) =>
      watch(labels.keys, (register, label) => labels[register]?.bind(label)) |
      (_) {
        for (var register in labels.keys) {
          var label = labels[register]!;
          if (!label.isBound) {
            String reg = register.toRadixString(16).padLeft(3, '0');
            throw Exception(
              "Label ${label.name} was not bound to register \$$reg",
            );
          }
        }
      };

  /// Bind labels to the second word of the MOVE instruction when the
  /// corresponding register is written to.
  CopperComponent operator /(Map<int, FreeLabel> labels) => bind(labels);
}

extension JoinCopperComponents on Iterable<CopperComponent> {
  CopperComponent get joined {
    return AdHocCopperComponent((copper) {
      for (var component in this) {
        component.addToCopper(copper);
      }
    }, () => join(" + "));
  }
}
