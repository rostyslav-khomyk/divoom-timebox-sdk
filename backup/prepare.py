"""Build a digest-locked reader in a temporary build directory."""

import sys
from pathlib import Path

from simulate import HERE, digest, model, require

out = Path(sys.argv[1])
code, _ = model()
require(
    len(code) == 51596
    and digest(code) == "6a8cdbb0cdca67acbdf9c85200e72b6cf64c33b0cc666b9a3f3ccdde1abad678",
    "reader mismatch",
)
(out / "reader.bin").write_bytes(code)
trace = (HERE.parent / "build/load.bin").read_bytes()
require(
    digest(trace) == "3b45c62c17de7fea34d6955fb4195090c4bd756527191099aefa56454edeec10",
    "reference changes",
)
# Only the earlier 13 RAM loads, 13 comparisons and start. No stock SPI commands.
(out / "load.bin").write_bytes(trace[: 27 * 16])
print("load trace", digest(trace[: 27 * 16]))
