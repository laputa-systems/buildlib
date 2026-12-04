"""Lightweight parallel scheduling for readiness checks."""

from __future__ import annotations

from collections.abc import Callable
from graphlib import TopologicalSorter
from queue import Empty, SimpleQueue
from threading import Thread

from .dag import Graph, GraphError, Result, Task


def run_parallel(
    graph: Graph, jobs: int, order: list[Task], execute: Callable[[Task], Result],
) -> list[Result]:
    results: SimpleQueue[tuple[Task, Result | BaseException]] = SimpleQueue()
    priority = graph._priority()
    sorter = TopologicalSorter({task.name: task.needs for task in order})
    sorter.prepare()
    ready = list(sorter.get_ready())
    running: dict[str, Thread] = {}
    busy: set[str] = set()
    finished: dict[str, Result] = {}

    def perform(task: Task) -> None:
        try:
            result = execute(task)
        except BaseException as error:
            results.put((task, error))
        else:
            results.put((task, result))

    def finish(task: Task, result: Result) -> None:
        finished[task.name] = result
        sorter.done(task.name)
        ready.extend(sorter.get_ready())

    try:
        while ready or running:
            completed = len(finished)
            for name in sorted(ready, key=lambda item: (-priority[item], item)):
                task = graph.tasks[name]
                bad = [dep for dep in task.needs if finished[dep].state in ("blocked", "failed")]
                if bad:
                    ready.remove(name)
                    finish(task, Result(name, "blocked", "failed prerequisites: " + ", ".join(bad)))
                elif len(running) < jobs and not (busy & task.resources):
                    ready.remove(name)
                    worker = Thread(target=perform, args=(task,))
                    worker.start()
                    running[name] = worker
                    busy.update(task.resources)
            if running:
                while True:
                    try:
                        task, result = results.get(timeout=0.1)
                        break
                    except Empty:
                        if not any(worker.is_alive() for worker in running.values()) and results.empty():
                            raise GraphError("readiness workers exited without results") from None
                running.pop(task.name).join()
                if isinstance(result, BaseException):
                    raise result
                busy.difference_update(task.resources)
                finish(task, result)
            elif ready and len(finished) == completed:
                raise GraphError("readiness scheduler cannot make progress")
    finally:
        for worker in running.values():
            worker.join()
    return [finished[task.name] for task in order]
