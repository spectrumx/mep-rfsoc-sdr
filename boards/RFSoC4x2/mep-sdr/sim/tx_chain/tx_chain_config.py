#!/usr/bin/env python3
"""IP settings for the TX chain simulation, taken from the block design.

bd2tcl <block_design.tcl> <out.tcl>
    Read the CONFIG lists of the stream FIFOs, the output FIFO and the
    switch from block_design.tcl and write them as a Tcl dict for
    tx_chain_sim.tcl. Prints NUM_SI on stdout.

check-xci <created_params.txt> <bd ip dir>
    Compare every parameter of the IPs created for the simulation with the
    block design's generated .xci files, so the simulation cannot drift
    from the build. Exit 1 on any difference or missing file.
"""
import json
import re
import sys

# Parameters the block design propagates from the connected interfaces
# (adc_to_udp_stream's 64-bit stream with tkeep and tlast); they are not in
# the CONFIG lists of block_design.tcl.
PROPAGATED = {"TDATA_NUM_BYTES": "8", "HAS_TKEEP": "1", "HAS_TLAST": "1"}

STREAM_CELLS = ["axis_data_fifo_A", "axis_data_fifo_B", "axis_data_fifo_C",
                "axis_data_fifo_D"]
MODULES = {
    # simulation module name: (block design cells, IP name)
    "txc_stream_fifo": (STREAM_CELLS, "axis_data_fifo"),
    "txc_out_fifo": (["axis_data_fifo_0"], "axis_data_fifo"),
    "txc_switch": (["axis_switch_0"], "axis_switch"),
}


def cell_config(text, cell):
    pattern = (r"create_bd_cell -type ip -vlnv xilinx\.com:ip:(\w+):\S+ "
               + re.escape(cell) + r" \]\s*\n\s*set_property -dict \[ list(.*?)\] \$"
               + re.escape(cell) + r"\b")
    m = re.search(pattern, text, re.S)
    if not m:
        sys.exit(f"error: no CONFIG list for {cell} in block_design.tcl")
    cfg = dict(re.findall(r"CONFIG\.(\w+) \{([^}]*)\}", m.group(2)))
    return m.group(1), cfg


def bd2tcl(bd_tcl, out_tcl):
    text = open(bd_tcl).read()
    lines = ["set cfg [dict create]"]
    num_si = None
    for mod, (cells, ipname) in MODULES.items():
        configs = [cell_config(text, c) for c in cells]
        first = configs[0]
        for c, other in zip(cells, configs):
            if other != first:
                sys.exit(f"error: {c} differs from {cells[0]}; the simulation "
                         "uses one model for all stream FIFOs")
        found_ip, cfg = first
        if found_ip != ipname:
            sys.exit(f"error: {cells[0]} is {found_ip}, expected {ipname}")
        merged = dict(PROPAGATED)
        merged.update(cfg)
        if mod == "txc_switch":
            num_si = merged["NUM_SI"]
        pairs = " ".join(f"{k} {{{v}}}" for k, v in sorted(merged.items()))
        lines.append(f"dict set cfg {mod} [list {ipname} [list {pairs}]]")
    with open(out_tcl, "w") as fh:
        fh.write("\n".join(lines) + "\n")
    print(num_si)


def check_xci(created_file, ip_dir):
    created = {}
    for line in open(created_file):
        parts = line.rstrip("\n").split(" ", 2)
        if len(parts) == 3:
            created.setdefault(parts[0], {})[parts[1]] = parts[2]
    bad = 0
    for mod, (cells, _ipname) in MODULES.items():
        for cell in cells:
            name = f"block_design_{cell}_0"
            path = f"{ip_dir}/{name}/{name}.xci"
            try:
                xci = json.load(open(path))
            except OSError:
                print(f"FAIL: tx chain config: missing {path}; generate the "
                      "block design first")
                bad += 1
                continue
            params = xci["ip_inst"]["parameters"]["component_parameters"]
            for key, val in params.items():
                if key == "Component_Name":
                    continue
                want = val[0]["value"]
                have = created.get(mod, {}).get(key)
                if have is None or have.lower() != want.lower():
                    print(f"FAIL: tx chain config: {cell}.{key} is {want} in "
                          f"the block design, {have} in the simulation")
                    bad += 1
    if bad:
        sys.exit(1)
    print("TX_CHAIN_CONFIG_MATCHES_BLOCK_DESIGN")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "bd2tcl":
        bd2tcl(sys.argv[2], sys.argv[3])
    elif len(sys.argv) == 4 and sys.argv[1] == "check-xci":
        check_xci(sys.argv[2], sys.argv[3])
    else:
        sys.exit(__doc__)
