import concurrent.futures
import os
import threading
from collections.abc import Callable

import pytest

from buildlib.dag import Graph, GraphError, Probe, Result, Task, default_jobs


def idle_task(name: str, needs: tuple[str, ...] = ()) -> Task:
    return Task(name, needs, lambda: Probe(True), lambda: None, lambda: Probe(True))


@pytest.mark.parametrize(("cpu", "expected"), [(None, 4), (0, 4), (2, 2), (8, 8)])
def test_default_jobs_uses_cpu_count_or_falls_back(cpu: int | None, expected: int, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(os, "cpu_count", lambda: cpu)
    assert default_jobs() == expected


def test_graph_validation_diagnostics() -> None:
    with pytest.raises(GraphError, match=r"^duplicate task name$"):
        Graph([idle_task("same"), idle_task("same")])
    with pytest.raises(GraphError, match=r"^missing task prerequisites: a, b$"):
        Graph([idle_task("child", ("b", "a"))])
    with pytest.raises(GraphError, match=r"^unknown task 'missing'$"):
        Graph([idle_task("available")]).select(["missing"])
    with pytest.raises(GraphError, match=r"^jobs must be positive$"):
        Graph([idle_task("available")]).run(jobs=0)


def test_inspect_respects_cpu_limit_and_empty_graph(monkeypatch: pytest.MonkeyPatch) -> None:
    worker_limits: list[int | None] = []
    original = concurrent.futures.ThreadPoolExecutor

    def executor(max_workers: int | None = None) -> concurrent.futures.ThreadPoolExecutor:
        worker_limits.append(max_workers)
        return original(max_workers=max_workers)

    monkeypatch.setattr(os, "cpu_count", lambda: 2)
    monkeypatch.setattr(concurrent.futures, "ThreadPoolExecutor", executor)
    assert Graph([]).inspect() == []
    tasks = [idle_task("a"), idle_task("b"), idle_task("c")]
    assert Graph(tasks).inspect() == [(task, Probe(True)) for task in tasks]
    assert worker_limits == [1, 2]


def test_inline_run_avoids_workers_for_serial_work_and_public_run_uses_worker(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    caller = threading.get_ident()
    threads: list[int] = []

    def record() -> Probe:
        threads.append(threading.get_ident())
        return Probe(True)

    task = Task("first", (), record, lambda: None, lambda: Probe(True))
    graph = Graph([task])
    with monkeypatch.context() as single:
        def unexpected_priority(_graph: Graph) -> dict[str, int]:
            raise AssertionError("a one-task graph has no scheduling priority")

        single.setattr(Graph, "_priority", unexpected_priority)
        assert graph._run(1, inline_single=True) == [Result("first", "current")]
    assert threads.pop() == caller
    assert graph.run(1) == [Result("first", "current")]
    assert threads.pop() != caller
    assert Graph([task, idle_task("second")])._run(1, inline_single=True) == [
        Result("first", "current"),
        Result("second", "current"),
    ]
    assert threads.pop() == caller
    assert Graph([task, idle_task("second", ("first",))])._run(4, inline_single=True) == [
        Result("first", "current"),
        Result("second", "current"),
    ]
    assert threads.pop() == caller


def test_inline_run_keeps_parallel_branches_on_workers() -> None:
    caller = threading.get_ident()
    barrier = threading.Barrier(2, timeout=3)

    def overlap() -> Probe:
        assert threading.get_ident() != caller
        barrier.wait()
        return Probe(True)

    tasks = [
        idle_task("first"),
        Task("left", ("first",), overlap, lambda: None, lambda: Probe(True)),
        Task("right", ("first",), overlap, lambda: None, lambda: Probe(True)),
    ]
    assert Graph(tasks)._run(4, inline_single=True) == [
        Result("first", "current"), Result("left", "current"), Result("right", "current"),
    ]


def test_parallel_readiness_propagates_worker_interrupt() -> None:
    def interrupt() -> Probe:
        raise KeyboardInterrupt("worker interrupted")

    task = Task("first", (), interrupt, lambda: None, lambda: Probe(True))
    with pytest.raises(KeyboardInterrupt, match="worker interrupted"):
        Graph([task, idle_task("second")])._run(2, inline_single=True)


def test_parallel_readiness_dispatches_by_priority_within_worker_limit(monkeypatch: pytest.MonkeyPatch) -> None:
    from buildlib import _readiness

    class RecordingThread(threading.Thread):
        def start(self) -> None:
            assert len(workers) < 2
            workers.add(self)
            super().start()

        def join(self, timeout: float | None = None) -> None:
            super().join(timeout)
            workers.remove(self)

    workers: set[threading.Thread] = set()
    started: list[str] = []
    def schedule_thread(*, target: Callable[[Task], None], args: tuple[Task]) -> threading.Thread:
        started.append(args[0].name)
        return RecordingThread(target=target, args=args)

    tasks = [
        idle_task("a"), idle_task("b"),
        idle_task("z"),
        idle_task("next", ("z",)), idle_task("last", ("next",)),
    ]
    monkeypatch.setattr(_readiness, "Thread", schedule_thread)
    assert all(result.state == "current" for result in Graph(tasks)._run(2, inline_single=True))
    assert started[:2] == ["z", "a"]


def test_parallel_readiness_reports_lost_worker(monkeypatch: pytest.MonkeyPatch) -> None:
    from queue import Empty, SimpleQueue

    from buildlib import _readiness

    def lost_worker(**_kwargs: object) -> threading.Thread:
        return threading.Thread()

    class EmptyResults(SimpleQueue[object]):
        attempts = 0

        def get(self, block: bool = True, timeout: float | None = None) -> object:
            self.attempts += 1
            assert self.attempts == 1
            assert block
            assert timeout == 0.1
            raise Empty

    monkeypatch.setattr(_readiness, "Thread", lost_worker)
    monkeypatch.setattr(_readiness, "SimpleQueue", EmptyResults)
    with pytest.raises(GraphError, match=r"^readiness workers exited without results$"):
        Graph([idle_task("first"), idle_task("second")])._run(2, inline_single=True)


def test_parallel_readiness_waits_after_an_empty_poll(monkeypatch: pytest.MonkeyPatch) -> None:
    from queue import Empty, SimpleQueue

    from buildlib import _readiness

    release = threading.Event()

    class DelayedResults(SimpleQueue[object]):
        polled = False

        def get(self, block: bool = True, timeout: float | None = None) -> object:
            if not self.polled:
                self.polled = True
                raise Empty
            release.set()
            return super().get(block=block, timeout=timeout)

    def wait() -> Probe:
        assert release.wait(timeout=1)
        return Probe(True)

    tasks = [Task(name, (), wait, lambda: None, lambda: Probe(True)) for name in ("first", "second")]
    monkeypatch.setattr(_readiness, "SimpleQueue", DelayedResults)
    assert Graph(tasks)._run(2, inline_single=True) == [Result(name, "current") for name in ("first", "second")]


def test_inline_run_propagates_prerequisite_failures() -> None:
    first = Task("first", (), lambda: Probe(False, "conflict", True), lambda: None, lambda: Probe(True))
    second = idle_task("second", ("first",))
    assert Graph([second, first])._run(4, inline_single=True) == [
        Result("first", "failed", "conflict"),
        Result("second", "blocked", "failed prerequisites: first"),
    ]
    graph = Graph([
        first, second, idle_task("third", ("second", "first")),
    ])
    assert graph._run(4, inline_single=True) == [
        Result("first", "failed", "conflict"),
        Result("second", "blocked", "failed prerequisites: first"),
        Result("third", "blocked", "failed prerequisites: second, first"),
    ]
    independent = idle_task("other")
    assert Graph([first, second, idle_task("third", ("second", "first")), independent])._run(4, inline_single=True) == [
        Result("first", "failed", "conflict"),
        Result("other", "current"),
        Result("second", "blocked", "failed prerequisites: first"),
        Result("third", "blocked", "failed prerequisites: second, first"),
    ]
    assert Graph([
        first, idle_task("left", ("first",)), idle_task("right", ("first",)),
        idle_task("last", ("left", "right")),
    ])._run(4, inline_single=True) == [
        Result("first", "failed", "conflict"),
        Result("left", "blocked", "failed prerequisites: first"),
        Result("right", "blocked", "failed prerequisites: first"),
        Result("last", "blocked", "failed prerequisites: left, right"),
    ]


def test_run_keeps_task_outcomes_and_details() -> None:
    def unexpected_apply() -> None:
        raise AssertionError("not applied")

    def broken_probe() -> Probe:
        raise ValueError("bad probe")

    tasks = [
        Task("conflict", (), lambda: Probe(True, "already occupied", True), unexpected_apply, lambda: Probe(True)),
        Task("current", (), lambda: Probe(True, "already installed"), unexpected_apply, lambda: Probe(True)),
        Task("not-current", (), lambda: Probe(False), lambda: None, lambda: Probe(False)),
        Task("installed", (), lambda: Probe(False), lambda: None, lambda: Probe(True, "verified")),
        Task("bad-probe", (), broken_probe, unexpected_apply, lambda: Probe(True)),
    ]
    assert Graph(tasks).run(jobs=2) == [
        Result("conflict", "failed", "already occupied"),
        Result("current", "current", "already installed"),
        Result("not-current", "failed", "postcondition not satisfied"),
        Result("installed", "applied", "verified"),
        Result("bad-probe", "failed", "ValueError: bad probe"),
    ]


def test_failure_blocks_transitive_dependents_with_ordered_details() -> None:
    first = Task("first", (), lambda: Probe(False, "conflict", True), lambda: None, lambda: Probe(True))
    result = Graph([
        first, idle_task("middle", ("first",)), idle_task("sibling", ("first",)),
        idle_task("last", ("middle", "first")),
    ]).run(jobs=1)
    assert result == [
        Result("first", "failed", "conflict"),
        Result("middle", "blocked", "failed prerequisites: first"),
        Result("sibling", "blocked", "failed prerequisites: first"),
        Result("last", "blocked", "failed prerequisites: middle, first"),
    ]


@pytest.mark.parametrize("inline", [False, True])
def test_run_with_one_worker_does_not_queue_less_urgent_work(inline: bool) -> None:
    started: list[str] = []

    def task(name: str, needs: tuple[str, ...] = ()) -> Task:
        return Task(name, needs, lambda: Probe(False), lambda: started.append(name), lambda: Probe(True))

    graph = Graph([task("az"), task("z"), task("y", ("z",)), task("x", ("y",))])
    results = graph._run(1, inline_single=True) if inline else graph.run(jobs=1)
    assert all(result.state == "applied" for result in results)
    assert started == ["z", "y", "az", "x"]


def test_run_honors_explicit_worker_limit(monkeypatch: pytest.MonkeyPatch) -> None:
    worker_limits: list[int | None] = []
    original = concurrent.futures.ThreadPoolExecutor

    def executor(max_workers: int | None = None) -> concurrent.futures.ThreadPoolExecutor:
        worker_limits.append(max_workers)
        return original(max_workers=max_workers)

    monkeypatch.setattr(concurrent.futures, "ThreadPoolExecutor", executor)
    assert Graph([idle_task("a")]).run(jobs=2) == [Result("a", "current")]
    assert worker_limits == [2]


@pytest.mark.parametrize("inline", [False, True])
def test_blocked_task_does_not_delay_independent_ready_task(inline: bool) -> None:
    released = threading.Event()

    def wait_for_release() -> None:
        if not released.wait(timeout=2):
            raise TimeoutError("independent ready task never ran")

    first = Task("first", (), lambda: Probe(False, "conflict", True), lambda: None, lambda: Probe(True))
    waiting = Task("a-waiting", (), lambda: Probe(False), wait_for_release, lambda: Probe(True))
    release = Task("z-release", (), lambda: Probe(False), released.set, lambda: Probe(True))
    tasks = [first, waiting, release, idle_task("middle", ("first",)), idle_task("last", ("middle",))]
    graph = Graph(tasks)
    results = graph._run(2, inline_single=True) if inline else graph.run(jobs=2)
    assert results == [
        Result("first", "failed", "conflict"),
        Result("a-waiting", "applied"),
        Result("z-release", "applied"),
        Result("middle", "blocked", "failed prerequisites: first"),
        Result("last", "blocked", "failed prerequisites: middle"),
    ]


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


@pytest.mark.parametrize("inline", [False, True])
def test_resource_exclusion_and_parallelism(inline: bool) -> None:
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

    graph = Graph([task('a', 'shared'), task('b', 'other'), task('c', 'shared')])
    results = graph._run(3, inline_single=True) if inline else graph.run(jobs=3)
    assert all(result.state == 'applied' for result in results)
    assert not any(overlap)
