import 'dart:typed_data';

import 'package:control_flow_graph/control_flow_graph.dart';
import 'package:control_flow_graph/src/types.dart';
import 'package:more/graph.dart';

/// Configuration for one typed register bank in [allocateGraphColoring].
class BankConfig {
  const BankConfig({
    this.reservedStart = 0,
    this.reservedCount = 0,
    this.minRegisters = 0,
    this.registerLimit,
    this.scratchRegisters = 3,
  });

  /// Start index of a contiguous reserved register range excluded from normal
  /// coloring (for example, dedicated exception/pinned local slots).
  final int reservedStart;

  /// Number of registers in the contiguous reserved range starting at
  /// [reservedStart].
  final int reservedCount;

  /// Minimum number of registers reported in [BankAllocation.registerCount]
  /// (for example, `parameterCount + reservedCount`).
  final int minRegisters;

  /// Optional hard cap on in-frame registers for this bank.
  ///
  /// When coloring requires more than [registerLimit] registers, the allocator
  /// reserves [scratchRegisters] registers at the top of `[0, registerLimit)`
  /// starting at [BankAllocation.scratchBase] and assigns colors
  /// `>= scratchBase` to spill slots.
  final int? registerLimit;

  /// Number of scratch registers reserved at the top of the bank when spilling
  /// due to [registerLimit].
  final int scratchRegisters;
}

/// Register assignment result for one typed register bank.
class BankAllocation {
  const BankAllocation({
    required this.colors,
    required this.registerCount,
    required this.spillCount,
    required this.scratchBase,
  });

  /// Mapping from each virtual [SSA] variable in this bank to its assigned
  /// color index. When [scratchBase] >= 0, colors `>= scratchBase` correspond
  /// to spill slot `color - scratchBase`.
  final Map<SSA, int> colors;

  /// Total number of in-frame registers required for this bank.
  final int registerCount;

  /// Number of spill slots required beyond [scratchBase] (`0` when no values
  /// were spilled).
  final int spillCount;

  /// First scratch register index reserved for materializing spilled values,
  /// or `-1` when no values were spilled.
  final int scratchBase;
}

/// Allocates registers per typed bank using exact bitset dataflow liveness,
/// an interference graph, and move-coalescing preference-guided graph coloring.
///
/// Designed for multi-bank register machines (such as 3-address register VMs)
/// that do not require pre-allocation spill/reload insertion for small fixed
/// register files.
///
/// Must be called after phi removal (`removePhiNodes`). [Assign] operations
/// whose target and source share a bank are treated as coalescing preferences
/// and do not create an interference edge between target and source.
Map<int, BankAllocation> allocateGraphColoring(
  CFG graph,
  int root,
  Map<int, BasicBlock> blocks, {
  required Iterable<int> typeIds,
  Map<int, BankConfig> bankConfigs = const {},
  Map<SSA, int> pinnedRegisters = const {},
  List<int>? blockOrder,
  Iterable<int> Function(int blockId)? extraSuccessors,
}) {
  final order =
      blockOrder ?? graph.depthFirstPostOrder(root).toList().reversed.toList();
  final blockCount = order.length;
  final blockIndex = <int, int>{
    for (var i = 0; i < blockCount; i++) order[i]: i,
  };
  final rootIndex = blockIndex[root] ?? 0;

  final succs = List<List<int>>.generate(blockCount, (bi) {
    final bid = order[bi];
    final res = <int>[];
    for (final s in graph.successorsOf(bid)) {
      final si = blockIndex[s];
      if (si != null) res.add(si);
    }
    if (extraSuccessors != null) {
      for (final s in extraSuccessors(bid)) {
        final si = blockIndex[s];
        if (si != null && !res.contains(si)) res.add(si);
      }
    }
    return res;
  });

  final results = <int, BankAllocation>{};
  for (final bank in typeIds) {
    final config = bankConfigs[bank] ?? const BankConfig();
    results[bank] = _allocateBank(
      bank,
      order,
      rootIndex,
      blocks,
      succs,
      config,
      pinnedRegisters,
    );
  }
  return results;
}

BankAllocation _allocateBank(
  int bank,
  List<int> blockOrder,
  int rootIndex,
  Map<int, BasicBlock> blocks,
  List<List<int>> succs,
  BankConfig config,
  Map<SSA, int> pinnedRegisters,
) {
  // 1. Collect all virtual SSAs in this bank.
  final vars = <SSA>[];
  final varIndex = <SSA, int>{};
  int idOf(SSA v) => varIndex.putIfAbsent(v, () {
        final idx = vars.length;
        vars.add(v);
        return idx;
      });

  final bankPins = <int, int>{};
  for (final entry in pinnedRegisters.entries) {
    if (entry.key.type == bank && !entry.key.name.startsWith('@')) {
      bankPins[idOf(entry.key)] = entry.value;
    }
  }
  for (final blockId in blockOrder) {
    for (final op in blocks[blockId]!.code) {
      final w = op.writesTo;
      if (w != null && w.type == bank && !w.name.startsWith('@')) {
        idOf(w);
      }
      for (final r in op.readsFrom) {
        if (r.type == bank && !r.name.startsWith('@')) {
          idOf(r);
        }
      }
    }
  }

  final n = vars.length;
  final minRegs = config.minRegisters;
  if (n == 0) {
    return BankAllocation(
      colors: const {},
      registerCount: minRegs,
      spillCount: 0,
      scratchBase: -1,
    );
  }

  // 2. Compute per-block use/def and run backward bitset liveness fixpoint.
  final words = (n + 31) >> 5;
  final blockCount = blockOrder.length;
  final liveIn = List<Uint32List>.generate(
    blockCount,
    (_) => Uint32List(words),
  );
  final liveOut = List<Uint32List>.generate(
    blockCount,
    (_) => Uint32List(words),
  );
  final useSet = List<Uint32List>.generate(
    blockCount,
    (_) => Uint32List(words),
  );
  final defSet = List<Uint32List>.generate(
    blockCount,
    (_) => Uint32List(words),
  );

  for (var bi = 0; bi < blockCount; bi++) {
    final u = useSet[bi];
    final d = defSet[bi];
    for (final op in blocks[blockOrder[bi]]!.code) {
      for (final r in op.readsFrom) {
        if (r.type != bank || r.name.startsWith('@')) continue;
        final vi = varIndex[r]!;
        final wi = vi >> 5;
        final bit = 1 << (vi & 31);
        if ((d[wi] & bit) == 0) u[wi] |= bit;
      }
      final w = op.writesTo;
      if (w != null && w.type == bank && !w.name.startsWith('@')) {
        final vi = varIndex[w]!;
        d[vi >> 5] |= 1 << (vi & 31);
      }
    }
  }

  var changed = true;
  while (changed) {
    changed = false;
    for (var bi = blockCount - 1; bi >= 0; bi--) {
      final out = liveOut[bi];
      for (final si in succs[bi]) {
        final sIn = liveIn[si];
        for (var w = 0; w < words; w++) {
          final next = out[w] | sIn[w];
          if (next != out[w]) {
            out[w] = next;
            changed = true;
          }
        }
      }
      final inp = liveIn[bi];
      final u = useSet[bi];
      final d = defSet[bi];
      for (var w = 0; w < words; w++) {
        final next = u[w] | (out[w] & ~d[w]);
        if (next != inp[w]) {
          inp[w] = next;
          changed = true;
        }
      }
    }
  }

  // 3. Build interference graph (bitsets) and move-preference adjacency.
  final adj = List<Uint32List>.generate(n, (_) => Uint32List(words));
  final moves = List<List<int>>.generate(n, (_) => <int>[]);

  void addEdge(int a, int b) {
    if (a == b) return;
    adj[a][b >> 5] |= 1 << (b & 31);
    adj[b][a >> 5] |= 1 << (a & 31);
  }

  bool interferes(int a, int b) => (adj[a][b >> 5] & (1 << (b & 31))) != 0;

  final live = Uint32List(words);
  for (var bi = 0; bi < blockCount; bi++) {
    live.setRange(0, words, liveOut[bi]);
    final code = blocks[blockOrder[bi]]!.code;
    for (var i = code.length - 1; i >= 0; i--) {
      final op = code[i];
      if (op is Assign &&
          op.target.type == bank &&
          op.source.type == bank &&
          !op.target.name.startsWith('@') &&
          !op.source.name.startsWith('@')) {
        final di = varIndex[op.target]!;
        final si = varIndex[op.source]!;
        if (di != si) {
          moves[di].add(si);
          moves[si].add(di);
        }
        for (var w = 0; w < words; w++) {
          var bits = live[w];
          while (bits != 0) {
            final lsb = bits & -bits;
            final vi = (w << 5) + _ctz32(lsb);
            if (vi != di && vi != si) addEdge(di, vi);
            bits ^= lsb;
          }
        }
        live[di >> 5] &= ~(1 << (di & 31));
        live[si >> 5] |= 1 << (si & 31);
      } else {
        final wVar = op.writesTo;
        if (wVar != null && wVar.type == bank && !wVar.name.startsWith('@')) {
          final di = varIndex[wVar]!;
          for (var w = 0; w < words; w++) {
            var bits = live[w];
            while (bits != 0) {
              final lsb = bits & -bits;
              final vi = (w << 5) + _ctz32(lsb);
              if (vi != di) addEdge(di, vi);
              bits ^= lsb;
            }
          }
          live[di >> 5] &= ~(1 << (di & 31));
        }
        for (final r in op.readsFrom) {
          if (r.type != bank || r.name.startsWith('@')) continue;
          final ri = varIndex[r]!;
          live[ri >> 5] |= 1 << (ri & 31);
        }
      }
    }

    // At function entry, all pinned registers are simultaneously live and
    // interfere with each other and with any live-in values.
    if (bi == rootIndex && bankPins.isNotEmpty) {
      final pinIds = bankPins.keys.toList();
      for (final pi in pinIds) {
        for (var w = 0; w < words; w++) {
          var bits = live[w];
          while (bits != 0) {
            final lsb = bits & -bits;
            final vi = (w << 5) + _ctz32(lsb);
            if (vi != pi) addEdge(pi, vi);
            bits ^= lsb;
          }
        }
      }
      for (var i = 0; i < pinIds.length; i++) {
        for (var j = i + 1; j < pinIds.length; j++) {
          addEdge(pinIds[i], pinIds[j]);
        }
      }
    }
  }

  // 4. Preference-guided greedy graph coloring.
  final color = List<int>.filled(n, -1);
  var maxColor = minRegs - 1;
  for (final entry in bankPins.entries) {
    color[entry.key] = entry.value;
    if (entry.value > maxColor) maxColor = entry.value;
  }

  final degree = List<int>.filled(n, 0);
  for (var i = 0; i < n; i++) {
    var d = 0;
    for (var w = 0; w < words; w++) {
      d += _popcount32(adj[i][w]);
    }
    degree[i] = d;
  }
  final uncolored = [
    for (var i = 0; i < n; i++)
      if (color[i] < 0) i,
  ]..sort((a, b) => degree[b].compareTo(degree[a]));

  final resStart = config.reservedStart;
  final resEnd = config.reservedStart + config.reservedCount;
  final usedColors = <int>{};

  for (final u in uncolored) {
    usedColors.clear();
    final row = adj[u];
    for (var w = 0; w < words; w++) {
      var bits = row[w];
      while (bits != 0) {
        final lsb = bits & -bits;
        final v = (w << 5) + _ctz32(lsb);
        final cv = color[v];
        if (cv >= 0) usedColors.add(cv);
        bits ^= lsb;
      }
    }

    // Prefer a move-related neighbor's color if legal (coalescing).
    var chosen = -1;
    for (final m in moves[u]) {
      final cm = color[m];
      if (cm >= 0 &&
          !interferes(u, m) &&
          !usedColors.contains(cm) &&
          (cm < resStart || cm >= resEnd)) {
        chosen = cm;
        break;
      }
    }
    if (chosen < 0) {
      var c = 0;
      while (usedColors.contains(c) || (c >= resStart && c < resEnd)) {
        c++;
      }
      chosen = c;
    }
    color[u] = chosen;
    if (chosen > maxColor) maxColor = chosen;
  }

  final numRegs = maxColor + 1;
  final resultColors = <SSA, int>{
    for (var i = 0; i < n; i++) vars[i]: color[i],
  };

  final limit = config.registerLimit;
  if (limit == null || numRegs <= limit) {
    return BankAllocation(
      colors: resultColors,
      registerCount: numRegs,
      spillCount: 0,
      scratchBase: -1,
    );
  }

  final scratch = limit - config.scratchRegisters;
  if (scratch < minRegs) {
    throw StateError(
      'Bank $bank exceeds registerLimit ($limit) with minRegisters ($minRegs) '
      'and scratchRegisters (${config.scratchRegisters})',
    );
  }
  return BankAllocation(
    colors: resultColors,
    registerCount: limit,
    spillCount: numRegs - scratch,
    scratchBase: scratch,
  );
}

int _ctz32(int x) {
  var n = 0;
  if ((x & 0xFFFF) == 0) {
    n += 16;
    x >>>= 16;
  }
  if ((x & 0xFF) == 0) {
    n += 8;
    x >>>= 8;
  }
  if ((x & 0xF) == 0) {
    n += 4;
    x >>>= 4;
  }
  if ((x & 0x3) == 0) {
    n += 2;
    x >>>= 2;
  }
  if ((x & 0x1) == 0) n += 1;
  return n;
}

int _popcount32(int x) {
  x = x - ((x >>> 1) & 0x55555555);
  x = (x & 0x33333333) + ((x >>> 2) & 0x33333333);
  return (((x + (x >>> 4)) & 0x0F0F0F0F) * 0x01010101) >>> 24;
}
