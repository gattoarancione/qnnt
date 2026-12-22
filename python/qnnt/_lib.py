"""Locating and declaring the shared library. Nothing public lives here."""

from __future__ import annotations

import ctypes as C
import os
import sys
from ctypes.util import find_library
from pathlib import Path

_SUFFIX = {"darwin": ".dylib", "win32": ".dll"}.get(sys.platform, ".so")
_NAME = ("qnnt_c" if sys.platform != "win32" else "qnnt_c")


class Error(Exception):
    """A qnnt call failed. Carries the numeric status alongside the message."""

    def __init__(self, status: int, name: str, context: str = "") -> None:
        super().__init__(f"{context}: {name}" if context else name)
        self.status = status
        self.status_name = name


def _candidates() -> list[Path]:
    """Where to look, most explicit first."""
    found: list[Path] = []

    override = os.environ.get("QNNT_LIBRARY")
    if override:
        found.append(Path(override))

    here = Path(__file__).resolve().parent

    # A checkout's own build comes first, ahead of the bundled copy. The bundled file is a
    # build artifact that `zig build wheel` drops in, and it goes stale silently: once it
    # existed, it shadowed the freshly compiled library and calls failed with dlsym errors
    # for symbols added since. An installed wheel has no zig-out above it, so it still
    # loads its bundled copy -- only a checkout is affected, and there the live build is
    # what you meant.
    found.append(here.parents[1] / "zig-out" / "lib" / f"lib{_NAME}{_SUFFIX}")

    # Bundled inside the package, which is how a wheel ships it.
    found.append(here / "_lib" / f"lib{_NAME}{_SUFFIX}")

    system = find_library(_NAME)
    if system:
        found.append(Path(system))

    return found


def load() -> C.CDLL:
    tried = _candidates()
    for path in tried:
        if path.exists() or not path.is_absolute():
            try:
                return C.CDLL(str(path))
            except OSError:
                continue
    raise Error(
        -1,
        "library not found",
        "looked in " + ", ".join(str(p) for p in tried) + " (set QNNT_LIBRARY to override)",
    )


class EventRecord(C.Structure):
    """One buffered connection event, as qnnt_poll_events writes it."""

    _fields_ = [
        ("event", C.c_int),
        ("topic", C.POINTER(C.c_char)),
        ("topic_len", C.c_size_t),
        ("peer", C.POINTER(C.c_char)),
        ("peer_len", C.c_size_t),
        ("subscribers", C.c_size_t),
        ("at_us", C.c_uint64),
    ]


class Reply(C.Structure):
    """Mirrors qnnt_reply. Pointers stay valid until the next poll_replies."""

    _fields_ = [
        ("id", C.c_uint64),
        ("status", C.c_int),
        ("procedure", C.POINTER(C.c_char)),
        ("procedure_len", C.c_size_t),
        ("data", C.POINTER(C.c_ubyte)),
        ("data_len", C.c_size_t),
    ]


class Message(C.Structure):
    _fields_ = [
        ("topic", C.POINTER(C.c_char)),
        ("topic_len", C.c_size_t),
        ("data", C.POINTER(C.c_uint8)),
        ("data_len", C.c_size_t),
        ("received_us", C.c_uint64),
    ]


class RingStateC(C.Structure):
    _fields_ = [
        ("readers", C.c_size_t),
        ("capacity", C.c_uint64),
        ("retired", C.c_size_t),
        ("upgrades", C.c_uint64),
        ("handbacks", C.c_uint64),
    ]


class ReceiverOptionsC(C.Structure):
    """Mirrors qnnt_receiver_options; zero fields are defaults."""

    _fields_ = [
        ("max_bytes", C.c_uint32),
        ("credit", C.c_uint16),
        ("keep", C.c_uint16),
        ("lease_ms", C.c_uint32),
        ("mode", C.c_int),
        ("delivery", C.c_int),
        ("schema", C.c_char_p),
        ("schema_len", C.c_size_t),
    ]


class TransmitterOptionsC(C.Structure):
    """Mirrors qnnt_transmitter_options."""

    _fields_ = [
        ("schema", C.c_char_p),
        ("schema_len", C.c_size_t),
        ("priority", C.c_uint8),
        ("delivery", C.c_int),
    ]


def declare(lib: C.CDLL) -> C.CDLL:
    """Pin argtypes/restypes so ctypes converts rather than guessing.

    Without this, a Python int passed where the ABI wants uint64 is truncated to 32 bits
    on some platforms, silently.
    """
    sig = lib.qnnt_status_name
    sig.argtypes, sig.restype = [C.c_int], C.c_char_p

    lib.qnnt_set_registry_port.argtypes = [C.c_uint16]
    lib.qnnt_set_registry_port.restype = C.c_int
    lib.qnnt_set_realtime_priority.argtypes = [C.c_uint8]
    lib.qnnt_set_realtime_priority.restype = C.c_int
    lib.qnnt_realtime_priority.argtypes = []
    lib.qnnt_realtime_priority.restype = C.c_uint8
    lib.qnnt_subscriber_count.argtypes = [C.c_char_p, C.c_size_t]
    lib.qnnt_subscriber_count.restype = C.c_size_t
    lib.qnnt_wait_for_subscriber.argtypes = [C.c_char_p, C.c_size_t, C.c_uint64]
    lib.qnnt_wait_for_subscriber.restype = C.c_bool
    lib.qnnt_wait_for_subscribers.argtypes = [C.c_char_p, C.c_size_t, C.c_size_t, C.c_uint64]
    lib.qnnt_wait_for_subscribers.restype = C.c_bool
    lib.qnnt_poll_events.argtypes = [C.POINTER(EventRecord), C.c_size_t, C.POINTER(C.c_size_t)]
    lib.qnnt_poll_events.restype = C.c_int
    lib.qnnt_events_dropped.argtypes = []
    lib.qnnt_events_dropped.restype = C.c_uint64
    lib.qnnt_set_stale_timeout.argtypes = [C.c_uint64]
    lib.qnnt_set_stale_timeout.restype = None
    lib.qnnt_stale_timeout.argtypes = []
    lib.qnnt_stale_timeout.restype = C.c_uint64
    lib.qnnt_set_lock_memory.argtypes = [C.c_uint8]
    lib.qnnt_set_lock_memory.restype = C.c_int
    lib.qnnt_lock_memory.argtypes = []
    lib.qnnt_lock_memory.restype = C.c_uint8
    lib.qnnt_set_handler_stack_bytes.argtypes = [C.c_size_t]
    lib.qnnt_set_handler_stack_bytes.restype = C.c_int
    lib.qnnt_handler_stack_bytes.argtypes = []
    lib.qnnt_handler_stack_bytes.restype = C.c_size_t
    lib.qnnt_set_local_sockets.argtypes = [C.c_uint8]
    lib.qnnt_set_local_sockets.restype = C.c_int
    lib.qnnt_local_sockets.argtypes = []
    lib.qnnt_local_sockets.restype = C.c_uint8
    lib.qnnt_set_socket_dir.argtypes = [C.c_char_p]
    lib.qnnt_set_socket_dir.restype = C.c_int
    lib.qnnt_set_keep_last.argtypes, lib.qnnt_set_keep_last.restype = [C.c_char_p], C.c_int
    lib.qnnt_set_never_block.argtypes, lib.qnnt_set_never_block.restype = [C.c_char_p], C.c_int
    lib.qnnt_set_ring_threshold.argtypes, lib.qnnt_set_ring_threshold.restype = [C.c_size_t], C.c_int
    lib.qnnt_ring_threshold.argtypes, lib.qnnt_ring_threshold.restype = [], C.c_size_t
    lib.qnnt_set_ring.argtypes, lib.qnnt_set_ring.restype = [C.c_uint8], C.c_int
    lib.qnnt_set_ring_quiet_ms.argtypes, lib.qnnt_set_ring_quiet_ms.restype = [C.c_uint64], C.c_int
    lib.qnnt_set_ring_max_bytes.argtypes, lib.qnnt_set_ring_max_bytes.restype = [C.c_size_t], C.c_int
    lib.qnnt_topic_ring.argtypes = [C.c_char_p, C.c_size_t, C.POINTER(RingStateC)]
    lib.qnnt_topic_ring.restype = C.c_int
    lib.qnnt_registry_port.argtypes, lib.qnnt_registry_port.restype = [], C.c_uint16
    lib.qnnt_version.argtypes, lib.qnnt_version.restype = [], C.c_char_p

    for name in ("qnnt_set_advertise_address", "qnnt_set_bind_address", "qnnt_set_cluster_key"):
        fn = getattr(lib, name)
        fn.argtypes, fn.restype = [C.c_char_p], C.c_int
    lib.qnnt_set_federation_port.argtypes = [C.c_uint16]
    lib.qnnt_set_federation_port.restype = C.c_int
    lib.qnnt_add_peer.argtypes = [C.c_char_p, C.c_uint16]
    lib.qnnt_add_peer.restype = C.c_int

    lib.qnnt_configure_from_environment.argtypes = []
    lib.qnnt_configure_from_environment.restype = None

    lib.qnnt_init.argtypes, lib.qnnt_init.restype = [], C.c_int
    lib.qnnt_deinit.argtypes, lib.qnnt_deinit.restype = [], None
    lib.qnnt_install_signal_handlers.argtypes = []
    lib.qnnt_stop_requested.argtypes, lib.qnnt_stop_requested.restype = [], C.c_bool
    lib.qnnt_now_micros.argtypes, lib.qnnt_now_micros.restype = [], C.c_int64
    lib.qnnt_sleep_ms.argtypes = [C.c_uint64]

    lib.qnnt_publisher_start.argtypes = [C.c_char_p, C.c_size_t, C.c_void_p, C.c_uint64, C.c_void_p]
    lib.qnnt_publisher_start.restype = C.c_int
    lib.qnnt_publish.argtypes = [C.c_char_p, C.c_size_t, C.c_void_p, C.c_size_t]
    lib.qnnt_publish.restype = C.c_int
    lib.qnnt_add_responder.argtypes = [C.c_char_p, C.c_size_t, C.c_void_p, C.c_void_p]
    lib.qnnt_add_responder.restype = C.c_int
    lib.qnnt_remove_responder.argtypes = [C.c_char_p, C.c_size_t]
    lib.qnnt_remove_responder.restype = C.c_int
    lib.qnnt_request.argtypes = [C.c_char_p, C.c_size_t, C.c_void_p, C.c_size_t,
                                 C.c_uint64, C.c_void_p, C.c_size_t, C.POINTER(C.c_size_t)]
    lib.qnnt_request.restype = C.c_int
    lib.qnnt_request_begin.argtypes = [C.c_char_p, C.c_size_t, C.c_void_p, C.c_size_t, C.c_uint64]
    lib.qnnt_request_begin.restype = C.c_uint64
    lib.qnnt_poll_replies.argtypes = [C.POINTER(Reply), C.c_size_t, C.c_int32, C.POINTER(C.c_size_t)]
    lib.qnnt_poll_replies.restype = C.c_int
    lib.qnnt_requests_in_flight.argtypes, lib.qnnt_requests_in_flight.restype = [], C.c_size_t
    lib.qnnt_rpc_status_name.argtypes, lib.qnnt_rpc_status_name.restype = [C.c_int], C.c_char_p
    lib.qnnt_remove_publisher.argtypes = [C.c_char_p, C.c_size_t]
    lib.qnnt_remove_publisher.restype = C.c_int
    lib.qnnt_remove_subscriber.argtypes = [C.c_char_p, C.c_size_t]
    lib.qnnt_remove_subscriber.restype = C.c_int

    lib.qnnt_queue_reserve.argtypes, lib.qnnt_queue_reserve.restype = [C.c_size_t], C.c_int
    lib.qnnt_queue_dropped.argtypes, lib.qnnt_queue_dropped.restype = [], C.c_uint64
    lib.qnnt_subscribe_queue.argtypes = [C.c_char_p, C.c_size_t, C.c_int]
    lib.qnnt_subscribe_queue.restype = C.c_int
    lib.qnnt_subscribe_pattern_queue.argtypes = [C.c_char_p, C.c_size_t, C.c_int, C.c_uint64]
    lib.qnnt_subscribe_pattern_queue.restype = C.c_int
    lib.qnnt_topic_matches.argtypes = [C.c_char_p, C.c_size_t, C.c_char_p, C.c_size_t]
    lib.qnnt_topic_matches.restype = C.c_bool
    lib.qnnt_poll.argtypes = [C.POINTER(Message), C.c_size_t, C.c_int32, C.POINTER(C.c_size_t)]
    lib.qnnt_poll.restype = C.c_int

    # Receive / transmit. A transmitter is an opaque pointer, kept as c_void_p.
    lib.qnnt_add_receiver_queue.argtypes = [C.c_char_p, C.c_size_t, C.POINTER(ReceiverOptionsC)]
    lib.qnnt_add_receiver_queue.restype = C.c_int
    lib.qnnt_remove_receiver.argtypes = [C.c_char_p, C.c_size_t]
    lib.qnnt_remove_receiver.restype = C.c_int
    lib.qnnt_transmitter_open.argtypes = [C.c_char_p, C.c_size_t, C.POINTER(TransmitterOptionsC)]
    lib.qnnt_transmitter_open.restype = C.c_void_p
    lib.qnnt_transmit.argtypes = [C.c_void_p, C.c_char_p, C.c_size_t, C.c_uint64]
    lib.qnnt_transmit.restype = C.c_int
    lib.qnnt_try_transmit.argtypes = [C.c_void_p, C.c_char_p, C.c_size_t]
    lib.qnnt_try_transmit.restype = C.c_int
    lib.qnnt_transmitter_heartbeat.argtypes = [C.c_void_p]
    lib.qnnt_transmitter_heartbeat.restype = C.c_int
    lib.qnnt_transmitter_credit.argtypes, lib.qnnt_transmitter_credit.restype = [C.c_void_p], C.c_uint32
    lib.qnnt_transmitter_connected.argtypes, lib.qnnt_transmitter_connected.restype = [C.c_void_p], C.c_bool
    lib.qnnt_transmitter_lease.argtypes, lib.qnnt_transmitter_lease.restype = [C.c_void_p], C.c_uint32
    lib.qnnt_transmitter_dropped.argtypes, lib.qnnt_transmitter_dropped.restype = [C.c_void_p], C.c_uint64
    lib.qnnt_transmitter_close.argtypes, lib.qnnt_transmitter_close.restype = [C.c_void_p], None
    lib.qnnt_transmit_status_name.argtypes = [C.c_int]
    lib.qnnt_transmit_status_name.restype = C.c_char_p

    return lib
