"""Serve exact benchmark URLs from local fixtures without network fallback."""

import sys
import urllib.error
import urllib.request
from collections.abc import Generator, Mapping
from contextlib import contextmanager
from pathlib import Path
from urllib.response import addinfourl


@contextmanager
def local_transport(fixtures: Mapping[str, Path | None], requests: list[str] | None = None) -> Generator[None]:
    original = urllib.request.urlopen

    def open_fixture(
        url: urllib.request.Request | str, data: object = None,
        timeout: float | None = None, *, context: object = None,
    ) -> addinfourl:
        if (not isinstance(url, urllib.request.Request) or url.full_url not in fixtures
                or url.get_method() != "GET" or data is not None or context is not None):
            raise ValueError("unexpected benchmark transport request")
        if requests is not None:
            requests.append(url.full_url)
        fixture = fixtures[url.full_url]
        if fixture is None:
            raise urllib.error.URLError("fixture mirror unavailable")
        response = original(fixture.as_uri(), timeout=timeout)
        if not isinstance(response, addinfourl):
            response.close()
            raise ValueError("benchmark transport did not return a local file")
        return response

    transport = vars(urllib.request)
    transport["urlopen"] = open_fixture
    try:
        yield
    finally:
        transport["urlopen"] = original


def main() -> int:
    from buildlib.__main__ import main as buildlib_main

    args = sys.argv[1:]
    fixtures: dict[str, Path | None] = {}
    while args[0] != "tools":
        fixtures[args[0]] = Path(args[1])
        del args[:2]
    with local_transport(fixtures):
        return buildlib_main(args)


if __name__ == "__main__":
    sys.exit(main())
