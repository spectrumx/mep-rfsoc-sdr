try:
    from ._version import __version__, __version_tuple__
except ImportError:
    pass


def __getattr__(name):
    """Delay board-only PYNQ/xrfclk imports until SDROverlay is requested."""

    if name == "SDROverlay":
        from .sdr_overlay import SDROverlay

        return SDROverlay
    raise AttributeError("module %r has no attribute %r" % (__name__, name))


__all__ = ["SDROverlay"]
