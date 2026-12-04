import os


def pytest_sessionstart() -> None:
    # mutmut 3.8.1 keeps stats mode in-process; child processes cannot report hits to pytest.
    if os.environ.get("MUTANT_UNDER_TEST") == "stats":
        del os.environ["MUTANT_UNDER_TEST"]
