import '../cfg.dart';
import '../operation.dart';
import '../ssa.dart';

/// Sinks pure, control-independent SSA definitions down the dominator tree to
/// the lowest common dominator of all their uses without increasing loop depth.
///
/// [canSink] must return `true` only for operations that have no side effects,
/// cannot throw, and produce the same value regardless of where they execute
/// between their original definition and their uses (for example, immutable
/// constants or closure-environment capture loads).
///
/// The graph must describe normal control flow (skip functions with `EnterTry`
/// catch edges that can branch out of the middle of a block).
void sinkToCommonDominator(
  ControlFlowGraph graph,
  bool Function(Operation op) canSink, {
  bool refresh = true,
}) {
  if (!graph.inSSAForm) {
    throw StateError('Code sinking requires SSA form');
  }
  final rootId = graph.root.id;
  if (rootId == null) return;

  final tree = graph.dominatorTree;
  final idom = <int, int>{rootId: rootId};
  final depth = <int, int>{rootId: 0};
  final domOrder = <int>[];

  void dfs(int id, int d) {
    domOrder.add(id);
    for (final child in tree.successorsOf(id)) {
      if (child != id && !idom.containsKey(child)) {
        idom[child] = id;
        depth[child] = d + 1;
        dfs(child, d + 1);
      }
    }
  }

  dfs(rootId, 0);

  bool dominates(int a, int b) {
    var cur = b;
    final da = depth[a]!;
    var dc = depth[cur]!;
    while (dc > da) {
      cur = idom[cur]!;
      dc--;
    }
    return cur == a;
  }

  int lca(int a, int b) {
    var x = a;
    var y = b;
    var dx = depth[x]!;
    var dy = depth[y]!;
    while (dx > dy) {
      x = idom[x]!;
      dx--;
    }
    while (dy > dx) {
      y = idom[y]!;
      dy--;
    }
    while (x != y) {
      x = idom[x]!;
      y = idom[y]!;
    }
    return x;
  }

  // Compute exact natural loop depth for every reachable block from back-edges
  // so callers do not need to run liveness analysis first.
  final loopDepth = <int, int>{};
  for (final u in domOrder) {
    for (final v in graph.graph.successorsOf(u)) {
      if (depth.containsKey(v) && dominates(v, u)) {
        final members = <int>{v, u};
        final stack = <int>[if (u != v) u];
        while (stack.isNotEmpty) {
          final cur = stack.removeLast();
          for (final pred in graph.graph.predecessorsOf(cur)) {
            if (depth.containsKey(pred) && members.add(pred)) {
              stack.add(pred);
            }
          }
        }
        for (final b in members) {
          loopDepth[b] = (loopDepth[b] ?? 0) + 1;
        }
      }
    }
  }

  // Record every block where each SSA value is consumed.
  final useBlocks = <SSA, List<int>>{};
  for (final id in domOrder) {
    for (final op in graph[id]!.code) {
      if (op is PhiNode) {
        if (op.incoming.isNotEmpty) {
          for (final entry in op.incoming.entries) {
            if (depth.containsKey(entry.key)) {
              useBlocks.putIfAbsent(entry.value, () => []).add(entry.key);
            }
          }
        } else {
          final preds = graph.graph.predecessorsOf(id);
          for (final src in op.sources) {
            final list = useBlocks.putIfAbsent(src, () => []);
            for (final p in preds) {
              if (depth.containsKey(p)) list.add(p);
            }
          }
        }
      } else {
        for (final src in op.readsFrom) {
          useBlocks.putIfAbsent(src, () => []).add(id);
        }
      }
    }
  }

  // Process blocks top-down in dominator order so operands are placed before
  // dependents if both sink into the same target block.
  final sunk = <int, List<Operation>>{};
  var changed = false;

  for (final id in domOrder) {
    final code = graph[id]!.code;
    final defLoopDepth = loopDepth[id] ?? 0;
    List<Operation>? kept;
    for (var i = 0; i < code.length; i++) {
      final op = code[i];
      final targetSsa = op.writesTo;
      if (op is PhiNode || targetSsa == null || !canSink(op)) {
        kept?.add(op);
        continue;
      }
      final uses = useBlocks[targetSsa];
      if (uses == null || uses.isEmpty) {
        kept?.add(op);
        continue;
      }
      var dest = uses[0];
      for (var j = 1; j < uses.length; j++) {
        dest = lca(dest, uses[j]);
        if (dest == id) break;
      }
      if (dest == id || !dominates(id, dest)) {
        kept?.add(op);
        continue;
      }
      // Never sink into a deeper loop than the original definition.
      while (dest != id && (loopDepth[dest] ?? 0) > defLoopDepth) {
        dest = idom[dest]!;
      }
      if (dest == id) {
        kept?.add(op);
        continue;
      }
      kept ??= code.sublist(0, i);
      sunk.putIfAbsent(dest, () => []).add(op);
      changed = true;
    }
    if (kept != null) {
      code
        ..clear()
        ..addAll(kept);
    }
  }

  if (!changed) return;

  for (final entry in sunk.entries) {
    final code = graph[entry.key]!.code;
    var insertAt = 0;
    while (insertAt < code.length && code[insertAt] is PhiNode) {
      insertAt++;
    }
    code.insertAll(insertAt, entry.value);
  }

  if (refresh) graph.refreshSSA();
}
