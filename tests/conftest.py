import pytest
import os
import subprocess
import sys

from sqlalchemy.engine import make_url

# Live HTTP checks are disabled in tests; they are covered by a dedicated unit test.
os.environ.setdefault("REPORT_LIVE_CHECK", "false")
# Ignore the developer's .env: it may carry a real provider key, prices or
# feature flags that would make the suite slow, costly or order-dependent.
os.environ.setdefault("ENV_FILE", ".env.tests-ignore")
# Never spend real provider credits in the test suite. A local .env may carry a
# real LLM_PROVIDER; tests always run on mock unless the caller exports a provider
# explicitly (LLM_PROVIDER=openai_compatible pytest ...).
os.environ.setdefault("LLM_PROVIDER", "mock")
os.environ.setdefault("LLM_MODEL", "mock-v1")
# Public-form limits are for the open internet; integration tests create several
# requests from the same TestClient address.
os.environ.setdefault("PUBLIC_REQUESTS_PER_IP_PER_DAY", "1000")
os.environ.setdefault("PUBLIC_REQUESTS_PER_DAY", "1000")

# The suite is destructive (it deletes llm_usage rows, creates scans and writes
# rate-limit counters), so it must never be able to reach the development or
# production database. Two guards, because a silent misroute has already
# happened once (a stray "Cost probe" scan in ``storyaudit``):
#
# 1. TEST_DATABASE_URL is mandatory for database tests and its database name
#    must contain "test";
# 2. without it, the effective DATABASE_URL points at a closed port instead of
#    falling back to the default ``storyaudit`` database, so an accidental
#    session fails loudly instead of wiping real rows.
_USELESS_DATABASE_URL = (
    "postgresql+psycopg://storyaudit:storyaudit@127.0.0.1:1/storyaudit_no_database"
    "?connect_timeout=1"
)


def _database_name(url: str) -> str:
    try:
        return (make_url(url).database or "").lower()
    except Exception as exc:  # noqa: BLE001 - any parse failure is a config error
        raise RuntimeError(f"TEST_DATABASE_URL is not a valid database URL: {url!r}") from exc


TEST_URL = os.environ.get("TEST_DATABASE_URL", "").strip()
if TEST_URL:
    name = _database_name(TEST_URL)
    if "test" not in name:
        raise RuntimeError(
            "TEST_DATABASE_URL must point at a test database (its name has to "
            f"contain 'test'), got {name or '<no database name>'!r}. The test "
            "suite deletes rows."
        )
    os.environ["DATABASE_URL"] = TEST_URL
else:
    # Database tests skip themselves, but a unit test can still touch the session
    # factory by accident; a refused connection is much better than live writes.
    os.environ["DATABASE_URL"] = _USELESS_DATABASE_URL


def pytest_configure(config):
    if not TEST_URL:
        return
    subprocess.run([sys.executable, "-m", "alembic", "upgrade", "head"], check=True)
    _reset_rate_limit_counters()


def _reset_rate_limit_counters():
    """Rate-limit windows are wall-clock based, so counters would accumulate
    between local runs and eventually trip the daily scan limit."""
    try:
        from sqlalchemy import text

        from app.db import get_session_factory

        with get_session_factory()() as session:
            session.execute(text("DELETE FROM rate_limit_counters"))
            session.commit()
    except Exception:  # noqa: BLE001 - the table may not exist yet on a broken run
        pass


@pytest.fixture(autouse=True, scope="session")
def _database_is_not_live():
    """Defence in depth: the engine must never resolve to a non-test database."""
    if not TEST_URL:
        # No database for this run: the dead URL above makes usage fail fast.
        return
    from app.db import get_engine

    name = (get_engine().url.database or "").lower()
    if "test" not in name:
        raise RuntimeError(
            f"The test engine points at {name or '<no database name>'!r}, which "
            "is not a test database. Refusing to run destructive tests."
        )


@pytest.fixture(autouse=True)
def _reset_llm_throttle():
    """Pacing/cooldown state is process-wide; a 429 test must not slow the next one."""
    from app.llm import reset_throttle_state

    reset_throttle_state()
    yield
    reset_throttle_state()
