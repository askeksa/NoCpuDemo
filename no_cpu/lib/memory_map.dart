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
  /// size to [height] units.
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

    StringBuffer svg = StringBuffer()
      ..writeln(
        '<svg xmlns="http://www.w3.org/2000/svg" '
        'width="${n(width)}" height="${n(height)}" '
        'viewBox="0 0 ${n(width)} ${n(height)}">',
      )
      ..writeln(
        '<title>Memory map: frames $minFrame to $maxFrame, '
        '${hex(size)} bytes</title>',
      )
      ..writeln('<style>')
      ..writeln('g > rect { stroke-width: 0.1; }')
      ..writeln('.data > rect { fill: #5b8fd6; stroke: #1d3f73; }')
      ..writeln('.data > rect.reserved { fill: #c6d8f1; stroke: #86a6d4; }')
      ..writeln('.space > rect { fill: #f2a541; stroke: #8a5310; }')
      ..writeln('.space > rect.reserved { fill: #fadbb0; stroke: #d8a35a; }')
      ..writeln('g:hover > rect { fill: #e8403a; }')
      ..writeln('g:hover > rect.reserved { fill: #f5b0ad; }')
      ..writeln('.guide { pointer-events: none; fill: none; }')
      ..writeln(
        'line.page { stroke: #000; stroke-opacity: 0.15; stroke-width: 0.5; }',
      )
      ..writeln(
        'line.frame { stroke: #c00; stroke-width: 0.5; stroke-dasharray: 4 3; }',
      )
      ..writeln('</style>')
      ..writeln(
        '<rect width="${n(width)}" height="${n(height)}" fill="#fff"/>',
      );

    void drawBlock(Block block, String kind) {
      if (!timed.contains(block) || !block.isAllocated) return;
      if (block.isEmpty || block.address! < 0 || block.end > size) return;
      int usedFirst = block.firstFrame!;
      int usedLast = block.lastFrame!;
      var (first, last) = effectiveTimeRange(block);
      bool extended = first != usedFirst || last != usedLast;
      String description = switch (block) {
        Data d => "Data (${d.mutability.name})",
        _ => "Space",
      };
      String title = escape.convert(
        "$block\n"
        "$description, ${block.size} bytes\n"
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

    // 64k page boundaries.
    for (int a = 0x10000; a < size; a += 0x10000) {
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
    svg
      ..writeln(
        '<rect class="guide" width="${n(width)}" height="${n(height)}" '
        'stroke="#000" stroke-width="1"/>',
      )
      ..writeln('</svg>');
    return svg.toString();
  }
}
