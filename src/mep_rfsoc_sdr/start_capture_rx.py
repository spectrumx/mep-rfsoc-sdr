#!/usr/bin/env python3

"""MQTT service adapter for the shared RFSoC capture controller."""

import json
import logging
import os
import signal
import sys
import time

import paho.mqtt.client as mqtt

if __package__ in (None, ""):
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import capture_control as cc
    from cli_options import build_service_parser
else:
    from . import capture_control as cc
    from .cli_options import build_service_parser


SERVICE_NAME = "rfsoc"
MQTT_BROKER = "192.168.20.1"
MQTT_PORT = 1883
MQTT_CMD_TOPIC = f"{SERVICE_NAME}/command"
MQTT_STATUS_TOPIC = f"{SERVICE_NAME}/status"
LOG_DIR = os.path.join(os.sep, "var", "log", "spectrumx")
LOCK_FILE = cc.LOCK_FILE

# Re-export established helpers so existing imports continue to work.
SCRIPT_DIR = cc.SCRIPT_DIR
BITFILE_NAME = cc.BITFILE_NAME
ADC_SAMPLE_FREQUENCY_MHZ = cc.ADC_SAMPLE_FREQUENCY_MHZ
DAC_SAMPLE_FREQUENCY_MHZ = cc.DAC_SAMPLE_FREQUENCY_MHZ
ADC_DECIMATION = cc.ADC_DECIMATION
ADC_IF_MHZ = cc.ADC_IF_MHZ
OVERLAY_SETTLE_TIME_S = cc.OVERLAY_SETTLE_TIME_S
ALL_CHANNELS = cc.ALL_CHANNELS
TX_CHANNEL_CHOICES = cc.TX_CHANNEL_CHOICES
TX_WAVEFORM_SINE_COS = cc.TX_WAVEFORM_SINE_COS
TX_BASEBAND_NYQUIST_MHZ = cc.TX_BASEBAND_NYQUIST_MHZ
TX_MAX_AMPLITUDE_BINS = cc.TX_MAX_AMPLITUDE_BINS
TX_DEFAULT_PHASE = cc.TX_DEFAULT_PHASE
TX_DEFAULT_OFFSET = cc.TX_DEFAULT_OFFSET
TX_DEFAULT_OFFSET_FREQ_MHZ = cc.TX_DEFAULT_OFFSET_FREQ_MHZ
TX_FREQUENCY_REG_BITS = cc.TX_FREQUENCY_REG_BITS
TX_CHANNEL_CONFIG = cc.TX_CHANNEL_CONFIG
PLL_LOCKED = cc.PLL_LOCKED
PLL_LOCKED_SOURCE = cc.PLL_LOCKED_SOURCE
Ctrl = cc.Ctrl
CommandError = cc.CommandError
CaptureData = cc.CaptureData
status_number = cc.status_number
status_payload = cc.status_payload
update_state = cc.update_state
get_bitfile_path = cc.get_bitfile_path
adc_sample_rate_hz = cc.adc_sample_rate_hz
tx_amplitude_bins_to_q15 = cc.tx_amplitude_bins_to_q15
encode_signed_frequency_hz = cc.encode_signed_frequency_hz
parse_capture_channels = cc.parse_capture_channels
parse_tx_channels = cc.parse_tx_channels
parse_tx_offset_mhz = cc.parse_tx_offset_mhz
parse_tx_amplitude_bins = cc.parse_tx_amplitude_bins
set_tx_dac_nco = cc.set_tx_dac_nco
get_tx_function_generator = cc.get_tx_function_generator
set_tx_function_generator_amplitude = cc.set_tx_function_generator_amplitude
configure_tx_function_generator = cc.configure_tx_function_generator
disable_all_tx = cc.disable_all_tx
apply_tx_center_freq = cc.apply_tx_center_freq
require_tx_ready_to_start = cc.require_tx_ready_to_start
start_tx = cc.start_tx
stop_tx = cc.stop_tx
configure_initial_tx = cc.configure_initial_tx
stream_for = cc.stream_for
write_sample_rate_metadata = cc.write_sample_rate_metadata
write_frequency_metadata = cc.write_frequency_metadata
update_adc_nco = cc.update_adc_nco
set_channel_ctrl = cc.set_channel_ctrl
hold_capture_in_reset = cc.hold_capture_in_reset
capture_now = cc.capture_now
capture_next_pps = cc.capture_next_pps
capture_synced_pps = cc.capture_synced_pps
verify_pll_locks = cc.verify_pll_locks
check_stream_registers_readable = cc.check_stream_registers_readable
initialize_hardware = cc.initialize_hardware
start_initial_capture = cc.start_initial_capture
read_pps_counter = cc.read_pps_counter
refresh_pps_count = cc.refresh_pps_count


exit_flag = False
data = CaptureData()


def send_status(data):
    if data.mqtt_client is None:
        return None
    payload = json.dumps(status_payload(data), allow_nan=False)
    return data.mqtt_client.publish(MQTT_STATUS_TOPIC, payload, retain=True)


def publish_status(data, reason=""):
    try:
        return send_status(data)
    except Exception:
        if reason:
            logging.exception("Failed to publish status after %s", reason)
        else:
            logging.exception("Failed to publish status")
        return None


def signal_handler(sig, frame):
    global exit_flag
    logging.info("Exiting RF capture")
    exit_flag = True


def read_mqtt_message(msg):
    try:
        message = json.loads(msg.payload.decode())
    except UnicodeDecodeError as exc:
        raise CommandError("MQTT payload is not valid UTF-8") from exc
    except json.JSONDecodeError as exc:
        raise CommandError(f"MQTT payload is not valid JSON: {exc}") from exc
    if not isinstance(message, dict):
        raise CommandError("MQTT payload must be a JSON object")
    command = message.get("task_name")
    if not command:
        raise CommandError("MQTT command missing task_name")
    return command, message.get("arguments", "")


def reject_before_init(msg, data):
    logging.warning(
        "Rejected MQTT command before hardware initialization complete: "
        "topic=%s payload=%r",
        msg.topic,
        msg.payload,
    )
    publish_status(data, "early command rejection")


def on_connect(client, userdata, flags, rc):
    if rc != 0:
        logging.error("Failed to connect to MQTT broker, return code %s", rc)
        return
    logging.info("Connected to MQTT broker")
    client.subscribe(MQTT_CMD_TOPIC)
    if data.accept_commands:
        publish_status(data, "MQTT reconnect")


def on_message(client, userdata, msg):
    if not data.accept_commands:
        reject_before_init(msg, data)
        return
    try:
        command, args = read_mqtt_message(msg)
        logging.debug("Received MQTT command=%s args=%r", command, args)
        with data.hardware_lock:
            handle_command(command, args, data)
    except CommandError as exc:
        logging.warning("Invalid MQTT command: %s", exc)
    except Exception:
        logging.exception("Error processing MQTT message")
        publish_status(data, "unexpected command failure")


def publish_current_status(data, reason):
    refresh_pps_count(data)
    publish_status(data, reason)


def get_request_name(args):
    if isinstance(args, str):
        return args
    if isinstance(args, list) and len(args) == 1 and isinstance(args[0], str):
        return args[0]
    return None


def handle_command(command, args, data):
    try:
        _handle_command(command, args, data)
    except cc.net.DestinationUnresolved as exc:
        # The start was refused before anything changed; the status shows
        # why (network.last_error) and that the destination is unresolved.
        logging.error("%s refused: %s", command, exc)
        publish_status(data, f"{command} refused")


def _handle_command(command, args, data):
    if command == "reset":
        set_channel_ctrl(Ctrl.RESET, data)
        publish_status(data, "reset")
    elif command == "capture":
        capture_now(data)
        publish_status(data, "capture")
    elif command == "capture_next_pps":
        capture_next_pps(data)
        publish_status(data, "capture_next_pps")
    elif command == "capture_synced_pps":
        capture_synced_pps(data)
        publish_status(data, "capture_synced_pps")
    elif command == "set":
        handle_set(args, data)
    elif command == "get":
        handle_get(args, data)
    elif command == "status":
        publish_current_status(data, "status")
    elif command == "set_pps_publish_interval":
        set_pps_publish_interval(args, data)
    elif command == "tx_start":
        start_tx(data)
        publish_status(data, "tx_start")
    elif command == "tx_stop":
        stop_tx(data)
        publish_status(data, "tx_stop")
    elif command == "clear_saturation":
        cc.clear_decimator_saturation(data)
        publish_status(data, "clear_saturation")
    else:
        logging.warning("Unknown command: %s", command)


def handle_set(args, data):
    if not isinstance(args, str):
        raise CommandError("set arguments must be a string")
    try:
        name, value = args.split(" ", 1)
    except ValueError as exc:
        raise CommandError("set requires: <parameter> <value>") from exc
    if name == "freq_metadata":
        write_frequency_metadata(value, data)
        publish_status(data, "set freq_metadata")
    elif name == "freq_IF":
        set_adc_if(value, data)
    elif name == "capture_mode":
        set_capture_mode(value, data)
    elif name == "channel":
        set_rx_channels(value, data)
    elif name == "tx_center_freq":
        set_tx_center_freq(value, data)
    elif name == "tx_offset_freq":
        set_tx_offset_freq(value, data)
    elif name == "tx_amplitude":
        set_tx_amplitude(value, data)
    elif name == "tx_dac_rate":
        cc.set_tx_dac_rate(value, data)
        publish_status(data, "set tx_dac_rate")
    elif name == "src_ip":
        cc.set_src_ip(value, data)
        publish_status(data, "set src_ip")
    elif name == "dst_ip":
        cc.set_dst_ip(value, data)
        publish_status(data, "set dst_ip")
    elif name == "tx_channel":
        set_tx_channel(value, data)
    else:
        logging.warning("Unknown set parameter: %s value %r", name, value)


def set_adc_if(value, data):
    try:
        cc.set_adc_if(value, data)
    except Exception:
        logging.exception("Runtime retune to %s failed", value)
        publish_status(data, "failed freq_IF retune")
        return
    publish_status(data, "set freq_IF")


def set_capture_mode(value, data):
    try:
        cc.set_capture_mode(value, data)
    except Exception:
        logging.exception("Capture mode change to %s failed", value)
        publish_status(data, "failed capture_mode")
        return
    publish_status(data, "set capture_mode")


def set_rx_channels(value, data):
    cc.set_rx_channels(value, data)
    publish_status(data, "set channel")


def set_tx_center_freq(value, data):
    cc.set_tx_center_freq(value, data)
    publish_status(data, "set tx_center_freq")


def set_tx_offset_freq(value, data):
    cc.set_tx_offset_freq(value, data)
    publish_status(data, "set tx_offset_freq")


def set_tx_amplitude(value, data):
    cc.set_tx_amplitude(value, data)
    publish_status(data, "set tx_amplitude")


def set_tx_channel(value, data):
    cc.set_tx_channel(value, data)
    reason = "set tx_channel None" if not data.tx_channels else "set tx_channel"
    publish_status(data, reason)


def handle_get(args, data):
    request = get_request_name(args)
    if request in ("tlm", "status", "src_ip", "dst_ip", "network"):
        publish_current_status(data, f"get {request}")
    elif isinstance(request, str) and request.startswith("pll_config"):
        publish_pll_config(request, data)
    else:
        logging.warning("Unknown get command: %r", args)


def publish_pll_config(args, data):
    parts = args.split()
    if len(parts) != 3:
        logging.warning("get pll_config requires: pll_config <adc|dac> <tile>")
        return
    _, converter_type, tile_text = parts
    try:
        tile = int(tile_text)
    except ValueError:
        logging.warning("pll_config tile must be an integer, got %r", tile_text)
        return
    try:
        result = data.ol.get_pll_config(converter_type, tile)
    except Exception:
        logging.exception("get pll_config failed")
        return
    data.mqtt_client.publish(
        f"{SERVICE_NAME}/pll_config",
        json.dumps(result, allow_nan=False),
        retain=False,
    )


def set_pps_publish_interval(args, data):
    try:
        data.pps_publish_interval_s = float(args)
    except (TypeError, ValueError):
        logging.warning("Invalid pps_publish_interval value: %r", args)
        return
    logging.info("PPS publish interval set to %ss", data.pps_publish_interval_s)
    publish_status(data, "set_pps_publish_interval")


def setup_logging(args):
    os.makedirs(LOG_DIR, exist_ok=True)
    log_filename = f"rfsoc_capture_{time.strftime('%Y%m%d_%H%M%S')}.log"
    logging.basicConfig(
        level=args.log_level,
        format="%(asctime)s - %(levelname)s - %(message)s",
        filename=os.path.join(LOG_DIR, log_filename),
    )
    console = logging.StreamHandler()
    console.setLevel(args.log_level)
    logging.getLogger().addHandler(console)


def setup_mqtt_client():
    mqtt_client = mqtt.Client(client_id=SERVICE_NAME)
    mqtt_client.on_message = on_message
    mqtt_client.on_connect = on_connect
    mqtt_client.will_set(
        MQTT_STATUS_TOPIC,
        payload=json.dumps({"state": "offline"}),
        qos=0,
        retain=True,
    )
    mqtt_client.connect(MQTT_BROKER, MQTT_PORT, 60)
    mqtt_client.loop_start()
    return mqtt_client


def publish_starting(mqtt_client):
    mqtt_client.publish(
        MQTT_STATUS_TOPIC,
        payload=json.dumps(status_payload(data), allow_nan=False),
        qos=0,
        retain=True,
    )


def publish_startup_error(mqtt_client, error):
    data.state = "error"
    info = mqtt_client.publish(
        MQTT_STATUS_TOPIC,
        payload=json.dumps(
            {
                **status_payload(data),
                "phase": "startup",
                "message": str(error),
                "timestamp": time.time(),
            },
            allow_nan=False,
        ),
        qos=0,
        retain=True,
    )
    try:
        info.wait_for_publish(timeout=1.0)
    except Exception:
        logging.warning(
            "Could not publish retained error status; startup failure is recorded "
            "in the journal only."
        )


def main_loop(data):
    pps_last_seen = None
    pps_last_publish = 0.0
    while not exit_flag:
        time.sleep(0.1)
        should_publish = False
        with data.hardware_lock:
            pps = refresh_pps_count(data)
            if pps_last_seen is not None and pps < pps_last_seen:
                logging.info(
                    "PPS counter reset or wrapped: previous=%s current=%s",
                    pps_last_seen,
                    pps,
                )
            pps_last_seen = pps
            now = time.monotonic()
            if (
                data.pps_publish_interval_s > 0
                and now - pps_last_publish >= data.pps_publish_interval_s
            ):
                should_publish = True
                pps_last_publish = now
        if should_publish:
            publish_status(data, "PPS interval")


def shutdown(mqtt_client, data):
    logging.info("Exiting and resetting channels")
    data.accept_commands = False
    cc.safe_shutdown(data)
    try:
        info = mqtt_client.publish(
            MQTT_STATUS_TOPIC,
            payload=json.dumps(status_payload(data), allow_nan=False),
            qos=0,
            retain=True,
        )
        try:
            info.wait_for_publish(timeout=1.0)
        except Exception:
            pass
        mqtt_client.disconnect()
    except Exception:
        logging.exception("Failed to publish offline status on shutdown")
    finally:
        mqtt_client.loop_stop()


def run(args):
    global data
    setup_logging(args)
    logging.info(
        "Starting RF capture on ADC channels %s at %.3f MHz",
        args.channels,
        args.freq,
    )
    data.f_if_hz = args.freq * 1e6
    data.mqtt_client = setup_mqtt_client()
    publish_starting(data.mqtt_client)
    try:
        with data.hardware_lock:
            initialize_hardware(args, data)
            data.channels = parse_capture_channels(args.channels)
            start_initial_capture(args, data)
            # The first "ready" status below carries the controller state
            # (None without a controller, as before).
            cc.refresh_pps_sync(data)
            data.state = "ready"
            update_state(data)
            data.accept_commands = True
            send_status(data)
    except Exception as exc:
        logging.exception("Fatal RFSoC initialization failure; exiting for restart")
        try:
            publish_startup_error(data.mqtt_client, exc)
            data.mqtt_client.disconnect()
            data.mqtt_client.loop_stop()
        except Exception:
            pass
        raise SystemExit(1)
    try:
        main_loop(data)
    except Exception:
        logging.exception("RF capture service failure")
        publish_status(data, "service failure")
        raise
    finally:
        shutdown(data.mqtt_client, data)


def build_parser():
    return build_service_parser()


def acquire_instance_lock():
    try:
        return cc.acquire_instance_lock()
    except cc.InstanceLockError as exc:
        print(str(exc))
        raise SystemExit(1)


def release_instance_lock(lock_file):
    cc.release_instance_lock(lock_file)


def main():
    for sig in (
        signal.SIGINT,
        signal.SIGTERM,
        signal.SIGHUP,
        signal.SIGQUIT,
        signal.SIGABRT,
    ):
        signal.signal(sig, signal_handler)
    args = build_parser().parse_args()
    lock_file = acquire_instance_lock()
    try:
        run(args)
    finally:
        release_instance_lock(lock_file)


if __name__ == "__main__":
    main()
