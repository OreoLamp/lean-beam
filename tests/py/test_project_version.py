# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

import pytest
from beam_test.project_version import read_project_version

pytestmark = pytest.mark.unit


@pytest.mark.parametrize(
    ("source", "expected", "error"),
    [
        ('def projectVersion : String :=\n  "8.9.10-rc1"\n\ndef other := "1.2.3"\n', "8.9.10-rc1", None),
        ('def other := "1.2.3"\n', None, "found 0"),
        ('def projectVersion : String :=\n  "8.9.10"\n\ndef projectVersion := "1.2.3"\n', None, "found 2"),
        ('def projectVersion : String :=\n  "8.9.10" ++ "-dev"\n', None, "standalone string literal"),
    ],
    ids=["reads-product-literal", "missing-declaration", "duplicate-declaration", "computed-version"],
)
def test_read_project_version(tmp_path, source, expected, error):
    version_file = tmp_path / "Beam/Version.lean"
    version_file.parent.mkdir()
    version_file.write_text(source, encoding="utf-8")
    if error is None:
        assert read_project_version(tmp_path) == expected
    else:
        with pytest.raises(ValueError, match=error):
            read_project_version(tmp_path)
