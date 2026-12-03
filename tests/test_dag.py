import threading

import pytest

from buildlib.dag import Graph, GraphError, Probe, Task


def test_select_validate_and_block_failures() -> None:
    called: list[str] = []
    failed = Task('first', (), lambda: Probe(False, 'conflict', True), lambda: called.append('first'), lambda: Probe(True))
    child = Task('child', ('first',), lambda: Probe(False), lambda: called.append('child'), lambda: Probe(True))
    unused = Task('unused', (), lambda: Probe(True), lambda: None, lambda: Probe(True))
    results = Graph([failed, child, unused]).select(['child']).run()
    assert [(item.name, item.state) for item in results] == [('first', 'failed'), ('child', 'blocked')]
    assert called == []
    with pytest.raises(GraphError, match='cycle'):
        Graph([Task('a', ('b',), lambda: Probe(True), lambda: None, lambda: Probe(True)),
               Task('b', ('a',), lambda: Probe(True), lambda: None, lambda: Probe(True))])
    with pytest.raises(GraphError, match='missing task prerequisites'):
        Graph([child])


def test_reconciliation_and_postcondition() -> None:
    called: list[str] = []
    current = Task('current', (), lambda: Probe(True), lambda: called.append('current'), lambda: Probe(True))
    reconcile = Task('reconcile', (), lambda: Probe(True), lambda: called.append('reconcile'), lambda: Probe(False, 'still missing'), reconcile=True)
    graph = Graph([current, reconcile])
    assert all(probe.current for _, probe in graph.inspect())
    assert called == []
    result = {item.name: item for item in graph.run(jobs=1)}
    assert result['current'].state == 'current'
    assert result['reconcile'].state == 'failed'
    assert result['reconcile'].detail == 'still missing'
    assert called == ['reconcile']


def test_resource_exclusion_and_parallelism() -> None:
    barrier = threading.Barrier(2, timeout=3)
    active: set[str] = set()
    lock = threading.Lock()
    overlap: list[bool] = []

    def task(name: str, resource: str) -> Task:
        def apply() -> None:
            with lock:
                overlap.append(resource in active)
                active.add(resource)
            if name in ('a', 'b'):
                barrier.wait()
            with lock:
                active.remove(resource)
        return Task(name, (), lambda: Probe(False), apply, lambda: Probe(True), frozenset({resource}))

    results = Graph([task('a', 'shared'), task('b', 'other'), task('c', 'shared')]).run(jobs=3)
    assert all(result.state == 'applied' for result in results)
    assert not any(overlap)
