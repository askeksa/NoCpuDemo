import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:path/path.dart' show dirname;
import 'package:sprintf/sprintf.dart';

import 'package:no_cpu/no_cpu.dart';

String scriptPath = dirname(Platform.script.toFilePath());
String assetsPath = "$scriptPath/../../assets";
String runnerPath = "$scriptPath/../../../NoCpuChallenge/runner";
String outputFile = "$runnerPath/chip.dat";
String memoryMapFile = "$runnerPath/memory.svg";

class DemoBase {
  late final Copper initialCopper;
  List<Copper?> displays = [];
  final Copper defaultDisplay = Copper.from(Display());
  List<Copper> frames = [];
  late final Copper endCopper;

  int? loopFrame;
  int startFrame;

  List<Block> roots = [];

  int get frameCount => frames.length;

  int getTimestamp(int position, int row) {
    // Dummy timestamp for demos without music.
    return (position * 64 + row) * 6;
  }

  CopperComponent getMusicFrame(int f) {
    // Dummy music frame for demos without music.
    return EmptyCopperComponent();
  }

  Copper getDisplay(int f) {
    return displays[f] ?? defaultDisplay;
  }

  FrameScheduler F(int position, int row, [int offset = 0]) {
    return FrameScheduler(this, [frames[getTimestamp(position, row) + offset]]);
  }

  DemoBase(int frameCount, {this.loopFrame, this.startFrame = 0}) {
    initialCopper = Copper(isPrimary: true, origin: "Initial")
      ..data.address = 0x00_0000
      ..useInFrame(-1);
    roots.add(initialCopper.data);

    displays = List.filled(frameCount, null);
    frames = List.generate(frameCount, (i) {
      return Copper(isPrimary: true, origin: i)..useInFrame(i);
    });

    // Enable sprites, 320x180, borderblank
    initialCopper.move(DMACON, 0x8020);
    initialCopper.move(DIWSTRT, 0x5281);
    initialCopper.move(DIWSTOP, 0x06C1);
    initialCopper.move(BPLCON3, 0x0020);
    initialCopper >> Display();
  }

  void _buildDispatch() {
    int initializedDisplays = displays.nonNulls.length;
    if (initializedDisplays < displays.length) {
      int first = displays.indexed.firstWhere((d) => d.$2 == null).$1;
      print("Initialized displays: $initializedDisplays / ${displays.length}");
      print("First uninitialized display at frame $first");
    }

    List<Copper> musicFrames = List.generate(frameCount, (i) {
      return Copper.from(getMusicFrame(i))..useInFrame(i);
    });

    var frameData = List.generate(frameCount, (i) {
      return Data(mutability: Mutability.unique, origin: "Frame dispatch $i")
        ..useInFrame(i);
    });
    for (int f = 0; f < frameCount - 1; f++) {
      frameData[f].addPointer(musicFrames[f + 1].label);
      frameData[f].addPointer(getDisplay(f + 1).label);
      frameData[f].addPointer(frames[f].label);
      frameData[f].addPointer(frameData[f + 1].label);
    }
    if (loopFrame != null) {
      // Loop back to loopFrame.
      frameData.last.addPointer(musicFrames[loopFrame!].label);
      frameData.last.addPointer(getDisplay(loopFrame!).label);
      frameData.last.addPointer(frames[frameCount - 1].label);
      frameData.last.addPointer(frameData[loopFrame!].label);
    } else {
      // Request demo exit by clearing Blitter Nasty.
      // Also clear bitplane and sprite DMA to blank the screen.
      endCopper = Copper(origin: "End");
      endCopper.move(DMACON, 0x052F);
      endCopper.move(BPLCON3, 0x0020);
      endCopper.move(COLOR00, 0x000);
      endCopper.end();

      frameData.last.addPointer(Copper().label);
      frameData.last.addPointer(endCopper.label);
      frameData.last.addPointer(frames[frameCount - 1].label);
      frameData.last.addPointer(frameData.last.label);
    }

    var dispatchCopper =
        Copper(
            isPrimary: true,
            mutability: Mutability.mutable,
            origin: "Dispatch",
          )
          ..useInFrame(-1)
          ..useInFrame(frameCount);

    void callAndBind(Copper target, FreeLabel label) {
      CopperComponent call = AdHocCopperComponent((c) {
        c.call(target);
      });
      dispatchCopper.addComponent(call / {COP2LCH: label});
    }

    void copyPointer(FreeLabel label) {
      dispatchCopper <<
          (Blit()
            ..channelMask = enableB | enableD
            ..dPtr = label
            ..dStride = 4
            ..minterms = B
            ..height = 2);
    }

    var musicPtr = FreeLabel("musicPtr");
    var displayPtr = FreeLabel("displayPtr");
    var framePtr = FreeLabel("framePtr");
    var dataPtr = FreeLabel("dataPtr");
    var dataStart = frameData[startFrame].label;
    callAndBind(musicFrames[startFrame], musicPtr);
    callAndBind(getDisplay(startFrame), displayPtr);
    dispatchCopper.waitBlit();
    dispatchCopper.ptr(BLTBPT, dataStart, highLabel: dataPtr);
    copyPointer(musicPtr);
    copyPointer(displayPtr);
    copyPointer(framePtr);
    copyPointer(dataPtr);
    dispatchCopper.ptr(COP1LC, frames[startFrame].label, highLabel: framePtr);
    dispatchCopper.move(COPJMP1, 0);

    roots.add(dispatchCopper.data);

    initialCopper.finalizer = (c) => c.ptr(COP1LC, dispatchCopper.label);
    for (int i = 0; i < frames.length; i++) {
      frames[i].finalizer = (c) => c.ptr(COP1LC, dispatchCopper.label);
    }
  }

  void build({List<(String, String)>? categories}) {
    _buildDispatch();

    Memory m = Memory.fromRoots(
      0x20_0000,
      roots,
      frameCount: frames.length,
      loopFrame: loopFrame,
    );

    void p(String title) {
      print(
        sprintf("%-15s   %9d    %9d  %9d   %9d", [
          title,
          m.dataBlocks.where((b) => b.origin is Copper).length,
          m.dataBlocks.where((b) => b.origin is Copper).map((b) => b.size).sum,
          m.dataBlocks.map((b) => b.size).sum,
          m.spaceBlocks.map((b) => b.size).sum,
        ]),
      );
    }

    print("                Copperlists  Copper size  Data size  Space size");
    p("Initial");
    m.finalize();
    p("After finalize");
    m.deduplicate();
    p("After dedup");
    final Uint8List chipData;
    try {
      chipData = m.build();
    } finally {
      // Write the memory map even if allocation fails.
      File(memoryMapFile).writeAsStringSync(m.memoryMapSvg());
    }
    File(outputFile).writeAsBytesSync(chipData);

    if (categories != null) {
      List<RegExp> patterns = categories.map((c) => RegExp(c.$2)).toList();
      List<int> sizes = List.filled(categories.length, 0);
      for (Data b in m.dataBlocks) {
        for (int i = 0; i < patterns.length; i++) {
          if (patterns[i].hasMatch(b.origin.toString())) {
            sizes[i] += b.size;
            break;
          }
        }
      }
      print("");
      int maxLength = categories.map((c) => c.$1.length).max;
      for (var (i, (name, _)) in categories.indexed) {
        print(
          sprintf("%-${maxLength}s %9d %7.1fk", [
            name,
            sizes[i],
            sizes[i] / 1024,
          ]),
        );
      }
    }

    print("");
    print("Final file size: ${chipData.length}");
  }
}

class MusicDemoBase extends DemoBase {
  final Music music;

  @override
  int getTimestamp(int position, int row) {
    return music.getTimestamp(position, row);
  }

  int musicFrame(Object f) {
    return switch (f) {
      (int p, int r) => getTimestamp(p, r),
      (int p, int r, int o) => getTimestamp(p, r) + o,
      _ => throw Exception("Invalid frame specifier: $f"),
    };
  }

  MusicDemoBase(
    this.music, {
    super.startFrame = 0,
    int? frameCount,
    int? loopFrame,
    int? loopCount,
  }) : super(
         frameCount ??
             (loopCount != null
                 ? music.restart! +
                       loopCount * (music.frames.length - music.restart!)
                 : music.frames.length),
         loopFrame: loopFrame ?? music.restart,
       ) {
    music.optimize();
  }

  MusicDemoBase.withProtrackerFile(
    String filename, {
    int startFrame = 0,
    int? frameCount,
    int? loopFrame,
    int? loopCount,
  }) : this(
         ProtrackerPlayer(ProtrackerModule.readFromFile(filename)).toMusic(),
         startFrame: startFrame,
         frameCount: frameCount,
         loopFrame: loopFrame,
         loopCount: loopCount,
       );

  @override
  CopperComponent getMusicFrame(int f) {
    return music.frames[f < music.frames.length
        ? f
        : loopFrame! +
              ((f - music.frames.length) % (music.frames.length - loopFrame!))
                  .toInt()];
  }
}

extension FrameIndex on Copper {
  int get index {
    if (isPrimary && origin is int) {
      return origin as int;
    } else {
      throw Exception("'$this' is not a frame copperlist");
    }
  }
}

class FrameScheduler {
  final DemoBase demo;
  final List<Copper> frames;

  FrameScheduler(this.demo, this.frames);

  int _frame(Object f) {
    int frame = switch (f) {
      (int p, int r) => demo.getTimestamp(p, r),
      (int p, int r, int o) => demo.getTimestamp(p, r) + o,
      int i => frames.last.index + i,
      _ => throw Exception("Invalid frame specifier: $f"),
    };
    if (frame <= frames.last.index) {
      throw Exception(
        "Frame $f is before the last frame by ${frames.last.index - frame}",
      );
    }
    return frame;
  }

  FrameScheduler operator +(Object f) {
    int frame = _frame(f);
    frames.add(demo.frames[frame]);
    return this;
  }

  FrameScheduler operator -(Object f) {
    int frame = _frame(f);
    for (int i = frames.last.index + 1; i <= frame; i++) {
      frames.add(demo.frames[i]);
    }
    return this;
  }

  void setDisplay(Copper display) {
    for (final f in frames) {
      int i = f.index;
      if (demo.displays[i] != null) {
        throw Exception("Display for frame $i is already set");
      }
      demo.displays[i] = display..useInFrame(i);
    }
  }

  FrameScheduler operator <<(CopperComponent component) {
    for (final f in frames) {
      f << component;
    }
    return this;
  }

  FrameScheduler operator >>(CopperComponent component) {
    for (final f in frames) {
      f >> component;
    }
    return this;
  }

  FrameScheduler operator >>>(CopperComponent component) {
    setDisplay(Copper.from(component));
    return this;
  }

  FrameScheduler operator |(void Function(int, Copper) callback) {
    for (final (i, f) in frames.indexed) {
      f | (c) => callback(i, c);
    }
    return this;
  }

  FrameScheduler operator ^(void Function(int, Copper) callback) {
    for (final (i, f) in frames.indexed) {
      f ^ (c) => callback(i, c);
    }
    return this;
  }

  FrameScheduler operator &(void Function(int, FrameScheduler) callback) {
    for (final (i, f) in frames.indexed) {
      callback(i, FrameScheduler(demo, [f]));
    }
    return this;
  }
}
