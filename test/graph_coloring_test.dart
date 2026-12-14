import 'package:control_flow_graph/control_flow_graph.dart';
import 'package:test/test.dart';

import 'sample_ir.dart';

class _TestInsn extends Instruction {
  _TestInsn(this.kind, [this.target]);
  final String kind;
  final int? target;

  @override
  String toString() => target == null ? kind : '$kind($target)';
}

void main() {
  group('allocateRegistersGraphColoring', () {
    test(
        'coalesces non-interfering Assign moves and separates interfering values',
        () {
      final cfg = ControlFlowGraph();
      final a = SSA('a', version: 0, type: 0);
      final b = SSA('b', version: 0, type: 0);
      final c = SSA('c', version: 0, type: 0);
      final d = SSA('d', version: 0, type: 0);
      final entry = BasicBlock([
        LoadImmediate(a, 1),
        LoadImmediate(b, 2),
        Assign(c, a),
        Add(d, c, b),
        Return(d),
      ]);
      cfg.append(entry);
      cfg.root = entry;
      cfg.insertPhiNodes();
      cfg.computeSemiPrunedSSA();
      cfg.removePhiNodes(Assign.new);

      final alloc = cfg.allocateRegistersGraphColoring(
        typeIds: const [0],
      )[0]!;

      // Find the renamed SSAs from the block code.
      final code = entry.code;
      final a0 = code[0].writesTo!;
      final b0 = code[1].writesTo!;
      final c0 = code[2].writesTo!;
      final d0 = code[3].writesTo!;

      expect(alloc.colors[a0], isNot(equals(alloc.colors[b0])));
      // c0 is an Assign from a0 after a0's last use -> coalesced!
      expect(alloc.colors[c0], equals(alloc.colors[a0]));
      expect(alloc.colors[d0], isNotNull);
      expect(alloc.registerCount, lessThanOrEqualTo(2));
      expect(alloc.spillCount, equals(0));
      expect(alloc.scratchBase, equals(-1));
    });

    test('respects pinned registers, reserved ranges, and separate banks', () {
      final cfg = ControlFlowGraph();
      final p0 = SSA('p0', version: 0, type: 0);
      final p1 = SSA('p1', version: 0, type: 0);
      final x = SSA('x', version: 0, type: 0);
      final y = SSA('y', version: 0, type: 1);
      final entry = BasicBlock([
        Add(x, p0, p1),
        LoadImmediate(y, 3),
        Return(x),
      ]);
      cfg.append(entry);
      cfg.root = entry;
      cfg.insertPhiNodes();
      cfg.computeSemiPrunedSSA();
      cfg.removePhiNodes(Assign.new);

      final code = entry.code;
      final reads = code[0].readsFrom.toList();
      final x0 = code[0].writesTo!;
      final y0 = code[1].writesTo!;

      final alloc = cfg.allocateRegistersGraphColoring(
        typeIds: const [0, 1],
        bankConfigs: const {
          0: BankConfig(reservedStart: 2, reservedCount: 2, minRegisters: 4),
          1: BankConfig(),
        },
        pinnedRegisters: {
          reads[0]: 0,
          reads[1]: 1,
        },
      );

      expect(alloc[0]!.colors[reads[0]], equals(0));
      expect(alloc[0]!.colors[reads[1]], equals(1));
      // x0 must not be placed in reserved slots [2, 4).
      expect(alloc[0]!.colors[x0], isNot(inInclusiveRange(2, 3)));
      expect(alloc[0]!.registerCount, greaterThanOrEqualTo(4));
      expect(alloc[1]!.colors[y0], equals(0));
      expect(alloc[1]!.registerCount, equals(1));
    });

    test('spills into scratch registers when registerLimit is exceeded', () {
      final cfg = ControlFlowGraph();
      final v0 = SSA('v0', version: 0, type: 0);
      final v1 = SSA('v1', version: 0, type: 0);
      final v2 = SSA('v2', version: 0, type: 0);
      final v3 = SSA('v3', version: 0, type: 0);
      final s0 = SSA('s0', version: 0, type: 0);
      final s1 = SSA('s1', version: 0, type: 0);
      final s2 = SSA('s2', version: 0, type: 0);
      final entry = BasicBlock([
        LoadImmediate(v0, 1),
        LoadImmediate(v1, 2),
        LoadImmediate(v2, 3),
        LoadImmediate(v3, 4),
        Add(s0, v0, v1),
        Add(s1, s0, v2),
        Add(s2, s1, v3),
        Return(s2),
      ]);
      cfg.append(entry);
      cfg.root = entry;
      cfg.insertPhiNodes();
      cfg.computeSemiPrunedSSA();
      cfg.removePhiNodes(Assign.new);

      final alloc = cfg.allocateRegistersGraphColoring(
        typeIds: const [0],
        bankConfigs: const {
          0: BankConfig(registerLimit: 3, scratchRegisters: 2),
        },
      )[0]!;

      expect(alloc.registerCount, equals(3));
      expect(alloc.scratchBase, equals(1));
      expect(alloc.spillCount, greaterThan(0));
    });
  });

  group('layoutBlocks invertBranch', () {
    test('inverts conditional branch when taken target lands immediately next',
        () {
      final blocks = <int, List<_TestInsn>>{
        0: [_TestInsn('body'), _TestInsn('br_false', 1), _TestInsn('jmp', 0)],
        1: [_TestInsn('ret')],
      };

      final laidOut = layoutBlocks<_TestInsn>(
        blocks,
        jumpTarget: (i) => i.kind == 'jmp' ? i.target : null,
        branchTarget: (i) =>
            i.kind == 'br_false' || i.kind == 'br_true' ? i.target : null,
        retargetBranch: (i, t) => _TestInsn(i.kind, t),
        invertBranch: (i, t) =>
            i.kind == 'br_false' ? _TestInsn('br_true', t) : null,
      );

      expect(laidOut.keys.toList(), equals([0, 1]));
      expect(laidOut[0]!.map((i) => i.toString()).toList(),
          equals(['body', 'br_true(0)']));
    });
  });
}
