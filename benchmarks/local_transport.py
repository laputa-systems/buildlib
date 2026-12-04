"""Bridge only the generated release URL to the local fixture."""

import sys
import urllib.request
from pathlib import Path
from urllib.response import addinfourl

from buildlib.__main__ import main as buildlib_main


def main() -> int:
    expected_url, fixture, *args = sys.argv[1:]
    original = urllib.request.urlopen

    def open_fixture(
        url: urllib.request.Request | str, data: object = None,
        timeout: float | None = None, *, context: object = None,
    ) -> addinfourl:
        if (not isinstance(url, urllib.request.Request) or url.full_url != expected_url
                or url.get_method() != "GET" or data is not None or context is not None):
            raise ValueError("unexpected benchmark transport request")
        response = original(Path(fixture).as_uri(), timeout=timeout)
        if not isinstance(response, addinfourl):
            response.close()
            raise ValueError("benchmark transport did not return a local file")
        return response

    transport = vars(urllib.request)
    transport["urlopen"] = open_fixture
    try:
        return buildlib_main(args)
    finally:
        transport["urlopen"] = original


if __name__ == "__main__":
    sys.exit(main())
