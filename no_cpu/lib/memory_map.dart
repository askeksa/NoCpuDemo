import 'dart:convert';
import 'dart:math';

import 'memory.dart';

/// Visualization of the memory layout produced by [Memory.build].
extension MemoryMap on Memory {
  /// Render the memory map as an SVG image.
  ///
  /// Time (frames) runs horizontally and memory address vertically, with the
  /// lowest address at the bottom. Each block is drawn as a rectangle covering
  /// its address range and the frames where it is used. Where the allocator
  /// reserves the block for longer (data blocks from the start, blocks live
  /// across the loop point until the end), the extra frames are drawn in a
  /// lighter color. The frame span is scaled to [width] units and the memory
  /// size to [height] units. Labeled markers for every minute (3000 frames)
  /// and every half megabyte run along the bottom and left edges, in a margin
  /// outside this area.
  ///
  /// Only blocks that have been assigned an address within memory are drawn,
  /// so this can also be called after a failed [Memory.build] to see how far
  /// allocation got. Liveness must have been inferred (by [Memory.deduplicate]).
  String memoryMapSvg({double width = 800, double height = 800}) {
    Set<Block> timed = blocks
        .where((b) => b.firstFrame != null && b.lastFrame != null)
        .toSet();

    int minFrame = 0;
    int maxFrame = (frameCount ?? 1) - 1;
    for (Block block in timed) {
      var (first, last) = effectiveTimeRange(block);
      minFrame = min(minFrame, first);
      maxFrame = max(maxFrame, last);
    }
    double xScale = width / (maxFrame + 1 - minFrame);
    double yScale = height / size;

    String n(double v) {
      String s = v.toStringAsFixed(4);
      return s.contains('.') ? s.replaceFirst(RegExp(r'\.?0+$'), '') : s;
    }

    String hex(int a) =>
        "0x${a.toRadixString(16).toUpperCase().padLeft(6, '0')}";
    double x(int frame) => (frame - minFrame) * xScale;
    double y(int address) => height - address * yScale;
    const escape = HtmlEscape(HtmlEscapeMode.element);

    // Spacing of the labeled markers and their grid lines: one per minute (at
    // 50 frames per second) and one per half megabyte.
    const framesPerMinute = 50 * 60;
    const halfMegabyte = 0x80000;

    // Margins around the map for the axis labels.
    const double left = 56, right = 16, top = 10, bottom = 24;
    double totalWidth = left + width + right;
    double totalHeight = top + height + bottom;

    StringBuffer svg = StringBuffer()
      ..writeln(
        '<svg xmlns="http://www.w3.org/2000/svg" '
        'width="${n(totalWidth)}" height="${n(totalHeight)}" '
        'viewBox="0 0 ${n(totalWidth)} ${n(totalHeight)}">',
      )
      ..writeln(
        '<title>Memory map: frames $minFrame to $maxFrame, '
        '${hex(size)} bytes</title>',
      )
      ..writeln('<style>')
      ..writeln('.data > rect, .space > rect { stroke-width: 0.1; }')
      ..writeln('.data > rect { fill: #5b8fd6; stroke: #1d3f73; }')
      ..writeln('.data > rect.reserved { fill: #c6d8f1; stroke: #86a6d4; }')
      ..writeln('.space > rect { fill: #f2a541; stroke: #8a5310; }')
      ..writeln('.space > rect.reserved { fill: #fadbb0; stroke: #d8a35a; }')
      ..writeln('.data:hover > rect, .space:hover > rect { fill: #e8403a; }')
      ..writeln(
        '.data:hover > rect.reserved, .space:hover > rect.reserved '
        '{ fill: #f5b0ad; }',
      )
      ..writeln('.guide { pointer-events: none; fill: none; }')
      ..writeln(
        'line.page { stroke: #000; stroke-opacity: 0.15; stroke-width: 0.5; }',
      )
      ..writeln(
        'line.frame { stroke: #c00; stroke-width: 0.5; stroke-dasharray: 4 3; }',
      )
      ..writeln('.axis line { stroke: #000; stroke-width: 1; }')
      ..writeln('.axis line.grid { stroke-opacity: 0.4; stroke-width: 0.75; }')
      ..writeln('.axis text { font: 12px sans-serif; fill: #333; }')
      ..writeln('.axis text.time { text-anchor: middle; }')
      ..writeln(
        '.axis text.address { text-anchor: end; dominant-baseline: middle; }',
      )
      ..writeln('</style>')
      ..writeln(
        '<rect width="${n(totalWidth)}" height="${n(totalHeight)}" '
        'fill="#fff"/>',
      )
      ..writeln('<g transform="translate(${n(left)} ${n(top)})">');

    void drawBlock(Block block, String kind) {
      if (!timed.contains(block) || !block.isAllocated) return;
      if (block.isEmpty || block.address! < 0 || block.end > size) return;
      int usedFirst = block.firstFrame!;
      int usedLast = block.lastFrame!;
      var (first, last) = effectiveTimeRange(block);
      bool extended = first != usedFirst || last != usedLast;
      String description = switch (block) {
        Data d =>
          "Data (${d.mutability.name}), ${d.size} bytes, "
              "duplicity ${d.duplicity}",
        _ => "Space, ${block.size} bytes",
      };
      String title = escape.convert(
        "$block\n"
        "$description\n"
        "${hex(block.address!)}-${hex(block.end)}\n"
        "Used in frames $usedFirst to $usedLast"
        "${extended ? "\nReserved in frames $first to $last" : ""}",
      );
      String rect(int first, int last, [String attributes = '']) =>
          '<rect$attributes x="${n(x(first))}" y="${n(y(block.end))}" '
          'width="${n(x(last + 1) - x(first))}" '
          'height="${n(block.size * yScale)}"/>';
      svg.writeln(
        '<g class="$kind"><title>$title</title>'
        '${extended ? rect(first, last, ' class="reserved"') : ''}'
        '${rect(usedFirst, usedLast)}</g>',
      );
    }

    for (Data block in dataBlocks) {
      drawBlock(block, "data");
    }
    for (Space block in spaceBlocks) {
      drawBlock(block, "space");
    }

    // 64k page boundaries, except where a half megabyte grid line goes.
    for (int a = 0x10000; a < size; a += 0x10000) {
      if (a % halfMegabyte == 0) continue;
      svg.writeln(
        '<line class="guide page" x1="0" x2="${n(width)}" '
        'y1="${n(y(a))}" y2="${n(y(a))}"/>',
      );
    }
    // Start of the frame sequence and the loop point.
    for (int frame in {0, ?loopFrame}) {
      if (frame <= minFrame || frame > maxFrame) continue;
      svg.writeln(
        '<line class="guide frame" y1="0" y2="${n(height)}" '
        'x1="${n(x(frame))}" x2="${n(x(frame))}"/>',
      );
    }
    svg.writeln(
      '<rect class="guide" width="${n(width)}" height="${n(height)}" '
      'stroke="#000" stroke-width="1"/>',
    );

    // Labeled markers along the bottom and left, with grid lines across.
    const double tick = 5;
    svg.writeln('<g class="axis">');
    for (int f = 0; f <= maxFrame + 1; f += framesPerMinute) {
      String fx = n(x(f));
      svg
        ..writeln(
          '<line class="guide grid" x1="$fx" x2="$fx" '
          'y1="0" y2="${n(height)}"/>',
        )
        ..writeln(
          '<line x1="$fx" x2="$fx" y1="${n(height)}" '
          'y2="${n(height + tick)}"/>',
        )
        ..writeln(
          '<text class="time" x="$fx" y="${n(height + tick + 13)}">'
          '${f ~/ framesPerMinute}:00</text>',
        );
    }
    for (int a = 0; a <= size; a += halfMegabyte) {
      String ay = n(y(a));
      svg
        ..writeln(
          '<line class="guide grid" x1="0" x2="${n(width)}" '
          'y1="$ay" y2="$ay"/>',
        )
        ..writeln('<line x1="${n(-tick)}" x2="0" y1="$ay" y2="$ay"/>')
        ..writeln(
          '<text class="address" x="${n(-tick - 3)}" y="$ay">'
          '${n(a / 0x100000)} MB</text>',
        );
    }
    svg
      ..writeln('</g>')
      ..writeln('</g>')
      ..writeln('</svg>');
    return svg.toString();
  }
}
