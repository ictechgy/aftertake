"""Exercise the installed pitch model as well as the two confidence scales."""
from importlib.util import find_spec

import numpy as np
import pytest

from aftertake_engine import melody


@pytest.mark.parametrize("backend", ["swift-f0", "auto"])
def test_real_swift_f0_tracks_a4(backend):
    if find_spec("swift_f0") is None:
        pytest.skip("swift-f0 is optional")
    import swift_f0

    sr = 48000
    tone = 0.3 * np.sin(2 * np.pi * 440 * np.arange(sr) / sr)
    track = melody.track(tone, sr, "vocals", backend=backend)
    assert track["algorithm"] == "swift-f0"
    voiced = [pitch for pitch in track["contour"] if pitch is not None]
    assert len(voiced) > 70
    assert np.median(voiced) == pytest.approx(69, abs=0.1)
    assert [note["pitch"] for note in track["notes"]] == [69]
    assert melody._swift_detector(swift_f0, 70, 1100) is melody._swift_detector(swift_f0, 46.875, 400)


def test_swift_confidence_boundary_and_legacy_voicing():
    result = dict(pitch_hz=[440] * 4, confidence=[0.49, 0.5, 0.8, 0.95])
    assert melody._swift_result(result)[1].tolist() == [False, True, True, True]
    assert melody._swift_result(result, calibrated=False)[1].tolist() == [False, False, False, True]
    result["voicing"] = [False] * 4
    assert not melody._swift_result(result, calibrated=False)[1].any()
