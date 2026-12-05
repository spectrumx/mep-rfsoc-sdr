"""Machine-readable local control protocol for an initialized RFSoC session."""

import json
import time

from .capture_control import CommandError


PROTOCOL_VERSION = 1
API_VERSION = "1.0"
MAX_WAIT_SECONDS = 300.0


class ProtocolError(Exception):
    """An error with a stable code suitable for an agent response."""

    def __init__(self, code, message, details=None):
        super().__init__(message)
        self.code = code
        self.message = message
        self.details = details


def _schema(properties=None, required=None):
    schema = {"type": "object", "additionalProperties": False}
    schema["properties"] = properties or {}
    if required:
        schema["required"] = required
    return schema


OPERATION_SCHEMAS = {
    "capabilities": _schema(),
    "session.status": _schema(),
    "session.shutdown": _schema(),
    "config.get": _schema(),
    "config.set": _schema(
        {"name": {"type": "string"}, "value": {}}, ["name", "value"]
    ),
    "capture.reset": _schema(),
    "capture.immediate": _schema(),
    "capture.next_pps": _schema(),
    "capture.synced_pps": _schema(),
    "tx.start": _schema(),
    "tx.stop": _schema(),
    "pll.get": _schema(
        {
            "converter_type": {"enum": ["adc", "dac"]},
            "tile": {"type": "integer"},
        },
        ["converter_type", "tile"],
    ),
    "register.list_ips": _schema(),
    "register.list": _schema({"ip": {"type": "string"}}, ["ip"]),
    "register.read": _schema(
        {
            "ip": {"type": "string"},
            "register": {"type": "string"},
            "offset": {"type": ["integer", "string"]},
        },
        ["ip"],
    ),
    "register.write": _schema(
        {
            "ip": {"type": "string"},
            "register": {"type": "string"},
            "offset": {"type": ["integer", "string"]},
            "value": {"type": ["integer", "string"]},
            "raw": {"type": "boolean"},
        },
        ["ip", "value"],
    ),
    "wait": _schema(
        {
            "field": {"type": "string"},
            "equals": {},
            "at_least": {"type": "number"},
            "poll_interval": {"type": "number"},
        },
        ["field"],
    ),
}

RESULT_SCHEMAS = {
    "capabilities": {"type": "object"},
    "session.status": {"type": "object"},
    "session.shutdown": {"type": "object"},
    "config.get": {"type": "object"},
    "config.set": {"type": "object"},
    "capture.reset": {"type": "object"},
    "capture.immediate": {"type": "object"},
    "capture.next_pps": {"type": "object"},
    "capture.synced_pps": {"type": "object"},
    "tx.start": {"type": "object"},
    "tx.stop": {"type": "object"},
    "pll.get": {"type": "object"},
    "register.list_ips": {"type": "array"},
    "register.list": {"type": "array"},
    "register.read": {"type": "object"},
    "register.write": {"type": "object"},
    "wait": {"type": "object"},
}


CONFIG_SETTERS = {
    "rx_channels": "set_rx_channels",
    "adc_if_mhz": "set_adc_if",
    "capture_mode": "set_capture_mode",
    "frequency_metadata_hz": "set_frequency_metadata",
    "sample_rate_metadata_hz": "set_sample_rate_metadata",
    "tx_channel": "set_tx_channel",
    "tx_center_freq_mhz": "set_tx_center_freq",
    "tx_offset_freq_mhz": "set_tx_offset_freq",
    "tx_amplitude_bins": "set_tx_amplitude",
    "tx_dac_rate_mhz": "set_tx_dac_rate",
    "src_ip": "set_src_ip",
    "dst_ip": "set_dst_ip",
}


def _configuration(controller):
    state = controller.status(refresh=False)
    return {
        "rx_channels": state["channels"],
        "adc_if_mhz": state["f_if_hz"] / 1e6,
        "capture_mode": state["capture_mode"],
        "adc_sample_rate_mhz": state["adc_sample_rate_mhz"],
        "frequency_metadata_hz": state["f_c_hz"],
        "sample_rate_hz": state["f_s"],
        "sample_rate_metadata_hz": state["f_s"],
        "tx_channel": ",".join(state["tx_channels"]) or "None",
        "tx_center_freq_mhz": state["tx_center_freq"],
        "tx_offset_freq_mhz": state["tx_offset_freq"],
        "tx_amplitude_bins": state["tx_amplitude_bins"],
        "tx_dac_rate_mhz": state.get("tx_dac_rate_mhz", 1024.0),
        "tx_enabled": state["tx_enabled"],
        "src_ip": (state.get("network") or {}).get("src_ip"),
        "dst_ip": (state.get("network") or {}).get("dst_ip"),
    }


class OperationRegistry:
    """Versioned operation dispatcher shared by agent and batch modes."""

    def __init__(self, controller, allow_register_writes=False, allow_tx=False):
        self.controller = controller
        self.allow_register_writes = bool(allow_register_writes)
        self.allow_tx = bool(allow_tx)
        self.shutdown_requested = False

    def capabilities(self):
        operations = []
        for name in sorted(OPERATION_SCHEMAS):
            operations.append(
                {
                    "name": name,
                    "arguments_schema": OPERATION_SCHEMAS[name],
                    "result_schema": RESULT_SCHEMAS[name],
                    "permissions": {
                        "register_writes": name == "register.write",
                        "tx": name == "tx.start",
                    },
                }
            )
        return {
            "protocol_version": PROTOCOL_VERSION,
            "api_version": API_VERSION,
            "transport": "ndjson-stdio",
            "configuration": {
                "writable_fields": sorted(CONFIG_SETTERS),
                "current": _configuration(self.controller),
            },
            "operations": operations,
            "error_codes": [
                "hardware_error",
                "invalid_arguments",
                "invalid_request",
                "invalid_timeout",
                "malformed_json",
                "permission_denied",
                "serialization_error",
                "timeout",
                "timeout_required",
                "unknown_operation",
                "unsupported_version",
                "validation_error",
            ],
            "permissions": {
                "register_writes": self.allow_register_writes,
                "tx": self.allow_tx,
            },
            "artifacts": self.controller.artifact_identity(),
            "ips": self.controller.list_ips(),
        }

    def execute(self, operation, arguments, timeout=None):
        if operation not in OPERATION_SCHEMAS:
            raise ProtocolError("unknown_operation", "Unsupported operation: %s" % operation)
        if not isinstance(arguments, dict):
            raise ProtocolError("invalid_arguments", "arguments must be a JSON object")
        timeout = self._validate_timeout(timeout)

        if operation == "capabilities":
            self._require_keys(arguments, ())
            return self.capabilities()
        if operation == "session.status":
            self._require_keys(arguments, ())
            return self.controller.status()
        if operation == "session.shutdown":
            self._require_keys(arguments, ())
            self.shutdown_requested = True
            return {"shutdown_requested": True}
        if operation == "config.get":
            self._require_keys(arguments, ())
            return _configuration(self.controller)
        if operation == "config.set":
            self._require_keys(arguments, ("name", "value"))
            name = arguments["name"]
            if name not in CONFIG_SETTERS:
                raise ProtocolError(
                    "invalid_arguments",
                    "Unsupported configuration field: %s" % name,
                    {"supported": sorted(CONFIG_SETTERS)},
                )
            return getattr(self.controller, CONFIG_SETTERS[name])(arguments["value"])
        if operation == "capture.reset":
            self._require_keys(arguments, ())
            return self.controller.reset()
        if operation == "capture.immediate":
            self._require_keys(arguments, ())
            return self.controller.capture_now()
        if operation == "capture.next_pps":
            self._require_keys(arguments, ())
            return self.controller.capture_next_pps()
        if operation == "capture.synced_pps":
            self._require_keys(arguments, ())
            return self.controller.capture_synced_pps()
        if operation == "tx.start":
            self._require_keys(arguments, ())
            if not self.allow_tx:
                raise ProtocolError(
                    "permission_denied", "TX start requires --allow-tx"
                )
            return self.controller.start_tx()
        if operation == "tx.stop":
            self._require_keys(arguments, ())
            return self.controller.stop_tx()
        if operation == "pll.get":
            self._require_keys(arguments, ("converter_type", "tile"))
            converter_type = arguments["converter_type"]
            if converter_type not in ("adc", "dac"):
                raise ProtocolError(
                    "invalid_arguments", "converter_type must be adc or dac"
                )
            return self.controller.pll_config(converter_type, arguments["tile"])
        if operation == "register.list_ips":
            self._require_keys(arguments, ())
            return self.controller.list_ips()
        if operation == "register.list":
            self._require_keys(arguments, ("ip",))
            return self.controller.list_registers(arguments["ip"])
        if operation == "register.read":
            self._require_keys(arguments, ("ip",), ("register", "offset"))
            return self.controller.read_register(
                arguments["ip"],
                register=arguments.get("register"),
                offset=arguments.get("offset"),
            )
        if operation == "register.write":
            self._require_keys(arguments, ("ip", "value"), ("register", "offset", "raw"))
            if not self.allow_register_writes:
                raise ProtocolError(
                    "permission_denied",
                    "Register writes require --allow-register-writes",
                )
            return self.controller.write_register(
                arguments["ip"],
                arguments["value"],
                register=arguments.get("register"),
                offset=arguments.get("offset"),
                raw=bool(arguments.get("raw", False)),
            )
        if operation == "wait":
            return self._wait(arguments, timeout)
        raise AssertionError("unreachable operation")

    @staticmethod
    def _require_keys(arguments, required, optional=()):
        missing = [name for name in required if name not in arguments]
        extra = sorted(set(arguments) - set(required) - set(optional))
        if missing or extra:
            raise ProtocolError(
                "invalid_arguments",
                "Invalid operation arguments",
                {"missing": missing, "unexpected": extra},
            )

    @staticmethod
    def _validate_timeout(timeout):
        if timeout is None:
            return None
        try:
            timeout = float(timeout)
        except (TypeError, ValueError):
            raise ProtocolError("invalid_timeout", "timeout must be numeric")
        if timeout <= 0 or timeout > MAX_WAIT_SECONDS:
            raise ProtocolError(
                "invalid_timeout",
                "timeout must be greater than zero and no more than %.0f seconds"
                % MAX_WAIT_SECONDS,
            )
        return timeout

    def _wait(self, arguments, timeout):
        self._require_keys(
            arguments, ("field",), ("equals", "at_least", "poll_interval")
        )
        if timeout is None:
            raise ProtocolError("timeout_required", "wait requires a bounded timeout")
        if ("equals" in arguments) == ("at_least" in arguments):
            raise ProtocolError(
                "invalid_arguments", "wait requires exactly one of equals or at_least"
            )
        interval = float(arguments.get("poll_interval", 0.1))
        if interval <= 0 or interval > min(timeout, 5.0):
            raise ProtocolError("invalid_arguments", "poll_interval is out of range")
        field = arguments["field"]
        deadline = time.monotonic() + timeout
        while True:
            state = self.controller.status()
            if field not in state:
                raise ProtocolError("invalid_arguments", "Unknown state field: %s" % field)
            actual = state[field]
            if "equals" in arguments:
                matched = actual == arguments["equals"]
            else:
                try:
                    matched = actual >= arguments["at_least"]
                except TypeError:
                    raise ProtocolError(
                        "invalid_arguments", "at_least requires a comparable numeric field"
                    )
            if matched:
                return {"field": field, "value": actual, "matched": True}
            if time.monotonic() >= deadline:
                raise ProtocolError(
                    "timeout",
                    "Condition was not met before timeout",
                    {"field": field, "last_value": actual},
                )
            time.sleep(min(interval, max(0.0, deadline - time.monotonic())))


def _error_payload(exc):
    if isinstance(exc, ProtocolError):
        payload = {"code": exc.code, "message": exc.message}
        if exc.details is not None:
            payload["details"] = exc.details
        return payload
    if isinstance(exc, (CommandError, TypeError, ValueError, KeyError)):
        return {"code": "validation_error", "message": str(exc)}
    return {"code": "hardware_error", "message": str(exc)}


def handle_request(registry, request):
    started = time.monotonic()
    request_id = request.get("request_id") if isinstance(request, dict) else None
    response = {"protocol_version": PROTOCOL_VERSION, "request_id": request_id}
    try:
        if not isinstance(request, dict):
            raise ProtocolError("invalid_request", "request must be a JSON object")
        if request.get("protocol_version") != PROTOCOL_VERSION:
            raise ProtocolError(
                "unsupported_version",
                "protocol_version must be %d" % PROTOCOL_VERSION,
            )
        if "request_id" not in request:
            raise ProtocolError("invalid_request", "request_id is required")
        if not isinstance(request["request_id"], (str, int)) or isinstance(
            request["request_id"], bool
        ):
            raise ProtocolError("invalid_request", "request_id must be a string or integer")
        operation = request.get("operation")
        if not isinstance(operation, str):
            raise ProtocolError("invalid_request", "operation must be a string")
        unknown = sorted(
            set(request)
            - {"protocol_version", "request_id", "operation", "arguments", "timeout"}
        )
        if unknown:
            raise ProtocolError(
                "invalid_request", "Unexpected request fields", {"unexpected": unknown}
            )
        response["result"] = registry.execute(
            operation, request.get("arguments", {}), request.get("timeout")
        )
        response["ok"] = True
    except Exception as exc:
        response["ok"] = False
        response["error"] = _error_payload(exc)
    response["elapsed_seconds"] = round(time.monotonic() - started, 6)
    try:
        response["state"] = registry.controller.status(refresh=False)
    except Exception:
        pass
    try:
        json.dumps(response, allow_nan=False, default=_json_default)
    except (TypeError, ValueError) as exc:
        response = {
            "protocol_version": PROTOCOL_VERSION,
            "request_id": request_id,
            "ok": False,
            "error": {
                "code": "serialization_error",
                "message": "Operation result is not valid JSON: %s" % exc,
            },
            "elapsed_seconds": round(time.monotonic() - started, 6),
        }
    return response


def handle_json_line(registry, line):
    try:
        request = json.loads(line)
    except (TypeError, ValueError) as exc:
        return {
            "protocol_version": PROTOCOL_VERSION,
            "request_id": None,
            "ok": False,
            "error": {"code": "malformed_json", "message": str(exc)},
            "elapsed_seconds": 0.0,
        }
    return handle_request(registry, request)


def run_agent(registry, input_stream, output_stream):
    """Serve NDJSON until EOF or a successful session.shutdown request."""

    for line in input_stream:
        response = handle_json_line(registry, line)
        output_stream.write(
            json.dumps(
                response,
                allow_nan=False,
                separators=(",", ":"),
                default=_json_default,
            )
        )
        output_stream.write("\n")
        output_stream.flush()
        if registry.shutdown_requested:
            break
    return 0


def _lookup_path(value, path):
    current = value
    for part in path.split(".") if path else ():
        if isinstance(current, list):
            current = current[int(part)]
        else:
            current = current[part]
    return current


def _json_default(value):
    item = getattr(value, "item", None)
    if callable(item):
        return item()
    return str(value)


def _check_assertions(response, assertions):
    failures = []
    for assertion in assertions:
        if not isinstance(assertion, dict) or set(assertion) != {"path", "equals"}:
            failures.append({"assertion": assertion, "reason": "invalid assertion"})
            continue
        try:
            actual = _lookup_path(response, assertion["path"])
        except (KeyError, IndexError, TypeError, ValueError):
            failures.append({"assertion": assertion, "reason": "path not found"})
            continue
        if actual != assertion["equals"]:
            failures.append(
                {"assertion": assertion, "reason": "not equal", "actual": actual}
            )
    return failures


def run_batch(registry, plan):
    """Execute a deterministic JSON plan and return (result document, exit code)."""

    if not isinstance(plan, dict) or plan.get("protocol_version") != PROTOCOL_VERSION:
        raise ProtocolError(
            "invalid_plan", "plan protocol_version must be %d" % PROTOCOL_VERSION
        )
    steps = plan.get("steps")
    if not isinstance(steps, list):
        raise ProtocolError("invalid_plan", "plan steps must be a JSON array")
    unknown = sorted(
        set(plan) - {"protocol_version", "steps", "stop_on_failure", "cleanup"}
    )
    if unknown:
        raise ProtocolError("invalid_plan", "Unexpected plan fields", {"unexpected": unknown})
    if plan.get("cleanup", "required") != "required":
        raise ProtocolError("invalid_plan", "cleanup must be 'required'")

    started = time.monotonic()
    step_results = []
    passed = True
    for index, step in enumerate(steps):
        if not isinstance(step, dict):
            raise ProtocolError("invalid_plan", "each plan step must be an object")
        unknown = sorted(
            set(step)
            - {
                "id",
                "operation",
                "arguments",
                "timeout",
                "assertions",
                "expect_ok",
            }
        )
        if unknown or "operation" not in step:
            raise ProtocolError(
                "invalid_plan",
                "Invalid plan step %d" % index,
                {"unexpected": unknown},
            )
        request = {
            "protocol_version": PROTOCOL_VERSION,
            "request_id": step.get("id", index),
            "operation": step["operation"],
            "arguments": step.get("arguments", {}),
        }
        if "timeout" in step:
            request["timeout"] = step["timeout"]
        response = handle_request(registry, request)
        failures = _check_assertions(response, step.get("assertions", []))
        expected_ok = step.get("expect_ok", True)
        if not isinstance(expected_ok, bool):
            raise ProtocolError("invalid_plan", "expect_ok must be boolean")
        step_passed = response["ok"] == expected_ok and not failures
        step_results.append(
            {
                "index": index,
                "id": request["request_id"],
                "passed": step_passed,
                "assertion_failures": failures,
                "request": request,
                "response": response,
            }
        )
        if not step_passed:
            passed = False
            if plan.get("stop_on_failure", True):
                break
        if registry.shutdown_requested:
            break

    result = {
        "protocol_version": PROTOCOL_VERSION,
        "passed": passed,
        "steps_planned": len(steps),
        "steps_executed": len(step_results),
        "step_results": step_results,
        "artifacts": registry.controller.artifact_identity(),
        "elapsed_seconds": round(time.monotonic() - started, 6),
        "cleanup": "required",
    }
    return result, 0 if passed else 1
