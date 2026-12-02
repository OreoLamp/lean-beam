# Copyright (c) 2026 Lean FRO LLC. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

"""Hardlink when possible and make the required semantics explicit at each caller."""

import errno
import os
import shutil

from .host_skips import host_skip


_LINK_UNAVAILABLE = {errno.EXDEV, errno.EPERM, errno.EOPNOTSUPP, errno.ENOSYS, errno.EMLINK}


def _try_link(source, destination):
    try:
        os.link(source, destination)
    except OSError as error:
        if error.errno not in _LINK_UNAVAILABLE and getattr(error, "winerror", None) not in {1, 50, 1142, 1314}:
            raise
        return False
    return True


def link_or_copy(source, destination):
    if not _try_link(source, destination):
        shutil.copy2(source, destination)
    return destination


def link_for_test(source, destination, name):
    if _try_link(source, destination):
        return True
    host_skip(name, f"choose scratch with hardlink support for {source}")
    return False
