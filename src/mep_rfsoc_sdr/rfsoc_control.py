#!/usr/bin/env python3

"""Direct-on-Zynq RFSoC control entry point."""

import contextlib
import json
import logging
import signal
import sys

from .agent_interface import (
    OperationRegistry,
    ProtocolError,
    _error_payload,
    _json_default,
    run_agent,
    run_batch,
)
from .capture_control import (
    CaptureController,
    InstanceLockError,
    acquire_instance_lock,
    release_instance_lock,
)
from .cli_options import build_direct_parser
from .control_tui import TuiExit, run_tui


def build_ipython_namespace(controller, args):
    """Return the deliberately small namespace exposed after the TUI handoff."""

    return {
        "ol": controller.ol,
        "ctl": controller,
        "state": controller.status,
        "args": args,
    }


def _ipython_banner(controller):
    status = controller.status(refresh=False)
    identity = controller.artifact_identity()
    return (
        "RFSoC direct-control session\n"
        "  clock={clock} state={state} RX={rx} TX={tx}\n"
        "  bitfile={bitfile}\n"
        "Objects: ol (overlay), ctl (high-level controller), state() (snapshot), args\n"
        "Examples: ctl.reset(); ctl.capture_now(); ctl.capture_next_pps(); ctl.capture_synced_pps(); state()"
    ).format(
        clock=identity["clock_source"],
        state=status["state"],
        rx=",".join(status["channels"]),
        tx=",".join(status["tx_channels"]) or "off",
        bitfile=identity["bitfile_path"],
    )


def enter_ipython(controller, args):
    from IPython import embed

    embed(
        user_ns=build_ipython_namespace(controller, args),
        banner1=_ipython_banner(controller),
    )


def _load_plan(path):
    with open(path, "r") as source:
        return json.load(source)


def _write_json(stream, value):
    stream.write(
        json.dumps(
            value,
            allow_nan=False,
            indent=2,
            sort_keys=True,
            default=_json_default,
        )
    )
    stream.write("\n")
    stream.flush()


def _run_interface(args, controller):
    if args.interface == "tui":
        outcome = run_tui(controller)
        if outcome == TuiExit.IPYTHON:
            enter_ipython(controller, args)
        return 0

    registry = OperationRegistry(
        controller,
        allow_register_writes=args.allow_register_writes,
        allow_tx=args.allow_tx,
    )
    if args.interface == "agent":
        return run_agent(registry, sys.stdin, sys.stdout)
    if args.interface == "run":
        try:
            result, exit_code = run_batch(registry, _load_plan(args.test_plan))
        except Exception as exc:
            result = {
                "protocol_version": 1,
                "passed": False,
                "error": _error_payload(
                    exc
                    if isinstance(exc, ProtocolError)
                    else ProtocolError("invalid_plan", str(exc))
                ),
                "cleanup": "required",
            }
            exit_code = 2
        _write_json(sys.stdout, result)
        return exit_code
    raise AssertionError("unreachable interface")


def _install_signal_handlers():
    def terminate(signum, frame):
        raise SystemExit(128 + signum)

    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT, signal.SIGABRT):
        signal.signal(signum, terminate)


def main(argv=None):
    parser = build_direct_parser()
    args = parser.parse_args(argv)
    if args.interface == "run" and not args.test_plan:
        parser.error("run requires TEST_PLAN.json")
    if args.interface != "run" and args.test_plan:
        parser.error("TEST_PLAN.json is valid only with run")
    if args.interface in ("agent", "run") and args.tx_start and not args.allow_tx:
        parser.error("--tx-start in agent/run mode requires --allow-tx")

    logging.basicConfig(
        level=getattr(logging, args.log_level),
        format="%(asctime)s - %(levelname)s - %(message)s",
        stream=sys.stderr,
    )
    _install_signal_handlers()

    try:
        lock_file = acquire_instance_lock()
    except InstanceLockError as exc:
        print(str(exc), file=sys.stderr)
        return 1

    controller = CaptureController()
    try:
        # Some board libraries print informational messages. Keep machine-mode
        # stdout reserved for protocol/result JSON during overlay startup too.
        output_context = (
            contextlib.redirect_stdout(sys.stderr)
            if args.interface in ("agent", "run")
            else contextlib.nullcontext()
        )
        with output_context:
            controller.initialize(args, start_capture=False)
        return _run_interface(args, controller)
    except KeyboardInterrupt:
        logging.info("Interrupted; safely shutting down")
        return 130
    except SystemExit:
        raise
    except Exception:
        logging.exception("RFSoC direct-control failure")
        return 1
    finally:
        try:
            controller.safe_shutdown()
        finally:
            release_instance_lock(lock_file)


if __name__ == "__main__":
    sys.exit(main())
