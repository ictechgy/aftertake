"""Shared by tests that need something only some systems (or some users) can do."""
import os
import stat
from pathlib import Path

import pytest


def symlink(link: Path, target) -> None:
    """Make a symlink, or skip the test where this user may not (Windows without developer mode or admin)."""
    try:
        Path(link).symlink_to(target, target_is_directory=Path(target).is_dir())
    except (OSError, NotImplementedError) as e:
        pytest.skip(f"cannot make a symlink here: {e}")


# macOS's "locked" file flag: a file that will not be removed or replaced, for the cleanup tests
needs_immutable_flag = pytest.mark.skipif(
    not (hasattr(os, "chflags") and hasattr(stat, "UF_IMMUTABLE")), reason="no file flags on this system")
