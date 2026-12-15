import 'package:control_flow_graph/control_flow_graph.dart';
import 'package:test/test.dart';

class _PureLoad extends Operation {
  _PureLoad(this.target, this.slot);
  final SSA target;
  final int slot;
  @override
  SSA get writesTo => target;
  @override
  Set<SSA> get readsFrom => const {};
  @override
  Operation copyWith({Set<SSA>? readsFrom, SSA? writesTo}) =>
      _PureLoad(writesTo ?? target, slot);
}

class _Branch extends Operation {
  _Branch(this.cond);
  final SSA cond;
  @override
  Set<SSA> get readsFrom => {cond};
  @override
  Operation copyWith({Set<SSA>? readsFrom, SSA? writesTo}) =>
      _Branch(readsFrom?.single ?? cond);
}

class _Use extends Operation {
  _Use(this.value);
  final SSA value;
  @override
  Set<SSA> get readsFrom => {value};
  @override
  Operation copyWith({Set<SSA>? readsFrom, SSA? writesTo}) =>
      _Use(readsFrom?.single ?? value);
}

void main() {
  test('sinks pure load past early-return guard', () {
    final cfg = ControlFlowGraph();
    final cond = SSA('cond');
    final cap = SSA('cap');
    final entry = BasicBlock([
      _PureLoad(cond, 0),
      _PureLoad(cap, 1),
      _Branch(cond),
    ], label: 'entry');
    final earlyExit = BasicBlock<Operation>([], label: 'early');
    final body = BasicBlock<Operation>([_Use(cap)], label: 'body');
    cfg.root = entry;
    cfg.link(entry, earlyExit);
    cfg.link(entry, body);
    cfg.insertPhiNodes();
    cfg.computeSemiPrunedSSA();

    sinkToCommonDominator(cfg, (op) => op is _PureLoad && op.slot == 1);

    expect(entry.code.whereType<_PureLoad>().map((o) => o.slot), [0]);
    expect(body.code.first, isA<_PureLoad>());
    expect((body.code.first as _PureLoad).slot, 1);
  });

  test('does not sink pure load into a loop', () {
    final cfg = ControlFlowGraph();
    final cap = SSA('cap');
    final cond = SSA('cond');
    final entry = BasicBlock<Operation>([_PureLoad(cap, 1)], label: 'entry');
    final header = BasicBlock<Operation>([
      _Use(cap),
      _PureLoad(cond, 0),
      _Branch(cond),
    ], label: 'header');
    final exit = BasicBlock<Operation>([], label: 'exit');
    cfg.root = entry;
    cfg.link(entry, header);
    cfg.link(header, header);
    cfg.link(header, exit);
    cfg.insertPhiNodes();
    cfg.computeSemiPrunedSSA();

    sinkToCommonDominator(cfg, (op) => op is _PureLoad && op.slot == 1);

    expect(entry.code.whereType<_PureLoad>().map((o) => o.slot), [1]);
    expect(header.code.whereType<_PureLoad>().map((o) => o.slot), [0]);
  });
}
