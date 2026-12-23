import pytest

from slip import ScriptRunner
from slip.slip_core import Scope


@pytest.fixture(scope="module")
def shared_runner():
    """Module-level tests share the same lifetime as a test class."""
    with ScriptRunner() as value:
        yield value


@pytest.fixture
def runner(shared_runner):
    """Reuse the initialized library, not the previous test's script state."""
    value = shared_runner
    if not value.loaded:
        initialized = value.handle_script('none')
        assert initialized.status == 'ok', initialized.error_message
    root = value.root_scope
    bindings = root.bindings
    root.bindings = bindings.copy()
    random_state = root.random.getstate()
    value.scope = Scope(parent=root)
    try:
        yield value
    finally:
        if value.services is not None:
            value.services.close()
            value.services = None
        root.bindings = bindings
        root.random.setstate(random_state)
        value.resources.modules.clear()
        value.source_dir = None
        value._metadata.cache_clear()
