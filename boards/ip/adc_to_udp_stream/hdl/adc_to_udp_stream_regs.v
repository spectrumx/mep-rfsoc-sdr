///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_regs.v
//
// AXI4-Lite registers of adc_to_udp_stream
//
// Single clock: the S00 AXI clock (clk) with its active-low asynchronous
// reset (rstn). Holds every software-controlled value (CTRL, frequency
// index, UDP ports, sample-index offset, sample rate) and returns the
// read-only status (RECEIVED_COUNTER, PPS_COUNTER, DROPPED_NO_DST), which
// the top level has already brought into this clock domain.
//
// When an armed PPS arrives (pps_detect with enable_next_pps set), CTRL's
// user_reset and enable_next_pps both clear, which starts the capture.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream_regs #
(
    // AXI4-Lite bus widths
    parameter integer C_S00_AXI_DATA_WIDTH = 32,
    parameter integer C_S00_AXI_ADDR_WIDTH = 7,

    // Power-up UDP source and destination port
    parameter integer UDP_PORT = 60133
)
(
    // S00 AXI clock and reset
    input  wire clk,
    input  wire rstn,

    // AXI4-Lite slave (AWPROT and ARPROT are not used)
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0]     s_axi_awaddr,
    input  wire                                s_axi_awvalid,
    output wire                                s_axi_awready,
    input  wire [C_S00_AXI_DATA_WIDTH-1:0]     s_axi_wdata,
    input  wire [(C_S00_AXI_DATA_WIDTH/8)-1:0] s_axi_wstrb,
    input  wire                                s_axi_wvalid,
    output wire                                s_axi_wready,
    output wire [1:0]                          s_axi_bresp,
    output wire                                s_axi_bvalid,
    input  wire                                s_axi_bready,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0]     s_axi_araddr,
    input  wire                                s_axi_arvalid,
    output wire                                s_axi_arready,
    output reg  [C_S00_AXI_DATA_WIDTH-1:0]     s_axi_rdata,
    output wire [1:0]                          s_axi_rresp,
    output wire                                s_axi_rvalid,
    input  wire                                s_axi_rready,

    // Software-controlled values (S00 clock domain)
    output reg         user_reset,
    output reg         enable_next_pps,
    output reg  [31:0] frequency_idx,
    output reg  [63:0] sample_rate_numerator,
    output reg  [63:0] sample_rate_denominator,
    output reg  [63:0] sample_idx_offset,
    output reg  [15:0] udp_src_port,
    output reg  [15:0] udp_dst_port,

    // Status, already in the S00 clock domain
    input  wire        pps_detect,
    input  wire [31:0] received_counter,
    input  wire [31:0] pps_counter,
    input  wire [31:0] dropped_no_dst
);

    // Register byte offsets
    localparam [6:0] REG_CTRL                    = 7'h00;
    localparam [6:0] REG_FREQUENCY_IDX           = 7'h04;
    localparam [6:0] REG_RECEIVED_COUNTER        = 7'h08;
    localparam [6:0] REG_IP_SRC_PORT             = 7'h1C;
    localparam [6:0] REG_IP_DST_PORT             = 7'h20;
    localparam [6:0] REG_SAMPLE_IDX_OFFSET_LSB   = 7'h24;
    localparam [6:0] REG_SAMPLE_IDX_OFFSET_MSB   = 7'h28;
    localparam [6:0] REG_PPS_COUNTER             = 7'h2C;
    localparam [6:0] REG_SAMPLE_RATE_NUM_LSB     = 7'h30;
    localparam [6:0] REG_SAMPLE_RATE_NUM_MSB     = 7'h34;
    localparam [6:0] REG_SAMPLE_RATE_DEN_LSB     = 7'h38;
    localparam [6:0] REG_SAMPLE_RATE_DEN_MSB     = 7'h3C;
    localparam [6:0] REG_DROPPED_NO_DST          = 7'h40;

    // Power-up values (the UDP ports and sample-index offset keep these
    // until written; the others are also restored by rstn)
    initial begin
        user_reset = 1'b1;
        enable_next_pps = 1'b0;
        frequency_idx = 32'd0;
        sample_rate_numerator = 64'd1228800000; // Default 1.2288 GS/s
        sample_rate_denominator = 64'd16;       // Default 16x divisor
        sample_idx_offset = 64'd0;
        udp_src_port = UDP_PORT[15:0];
        udp_dst_port = UDP_PORT[15:0];
    end

    assign s_axi_bresp = 2'b00;
    assign s_axi_rresp = 2'b00;

    // Merge AXI byte-lane writes into a 32-bit register image. 
    function automatic [31:0] apply_wstrb;
        input [31:0] old_value;
        input [31:0] new_value;
        input [3:0]  wstrb;
        begin
            apply_wstrb[7:0]   = wstrb[0] ? new_value[7:0]   : old_value[7:0];
            apply_wstrb[15:8]  = wstrb[1] ? new_value[15:8]  : old_value[15:8];
            apply_wstrb[23:16] = wstrb[2] ? new_value[23:16] : old_value[23:16];
            apply_wstrb[31:24] = wstrb[3] ? new_value[31:24] : old_value[31:24];
        end
    endfunction

    // Current register values as 32-bit words, the base for WSTRB merges
    wire [31:0] ctrl_word         = {30'h0, enable_next_pps, user_reset};
    wire [31:0] udp_src_port_word = {16'h0, udp_src_port};
    wire [31:0] udp_dst_port_word = {16'h0, udp_dst_port};

    // ---------------------------------------------------------------------
    // AXI4-Lite handshake state
    // ---------------------------------------------------------------------
    // Latched AW/W and response valids. 
    reg [C_S00_AXI_ADDR_WIDTH-1:0] pending_aw_addr;
    reg pending_aw;
    reg [C_S00_AXI_DATA_WIDTH-1:0] pending_w_data;
    reg [(C_S00_AXI_DATA_WIDTH/8)-1:0] pending_w_strb;
    reg pending_w;
    reg bvalid_reg;
    reg rvalid_reg;
    wire write_commit = pending_aw && pending_w && !bvalid_reg;

    // Latched write data merged into each register's value by WSTRB
    wire [31:0] merged_ctrl                = apply_wstrb(ctrl_word, pending_w_data, pending_w_strb);
    wire [31:0] merged_freq_idx            = apply_wstrb(frequency_idx, pending_w_data, pending_w_strb);
    wire [31:0] merged_sample_idx_lsb      = apply_wstrb(sample_idx_offset[31:0], pending_w_data, pending_w_strb);
    wire [31:0] merged_sample_idx_msb      = apply_wstrb(sample_idx_offset[63:32], pending_w_data, pending_w_strb);
    wire [31:0] merged_sample_rate_num_lsb = apply_wstrb(sample_rate_numerator[31:0], pending_w_data, pending_w_strb);
    wire [31:0] merged_sample_rate_num_msb = apply_wstrb(sample_rate_numerator[63:32], pending_w_data, pending_w_strb);
    wire [31:0] merged_sample_rate_den_lsb = apply_wstrb(sample_rate_denominator[31:0], pending_w_data, pending_w_strb);
    wire [31:0] merged_sample_rate_den_msb = apply_wstrb(sample_rate_denominator[63:32], pending_w_data, pending_w_strb);
    wire [31:0] merged_udp_src_port        = apply_wstrb(udp_src_port_word, pending_w_data, pending_w_strb);
    wire [31:0] merged_udp_dst_port        = apply_wstrb(udp_dst_port_word, pending_w_data, pending_w_strb);

    assign s_axi_awready = !pending_aw && !bvalid_reg;
    assign s_axi_wready  = !pending_w  && !bvalid_reg;
    assign s_axi_arready = !rvalid_reg;
    assign s_axi_bvalid  = bvalid_reg;
    assign s_axi_rvalid  = rvalid_reg;

    // AW channel: accept and latch address independently
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            pending_aw_addr <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
            pending_aw      <= 1'b0;
        end else begin
            if (s_axi_awvalid && s_axi_awready) begin
                pending_aw_addr <= s_axi_awaddr;
                pending_aw      <= 1'b1;
            end else if (bvalid_reg && s_axi_bready) begin
                pending_aw      <= 1'b0;
            end
        end
    end

    // W channel: accept and latch data/strb independently
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            pending_w_data <= {C_S00_AXI_DATA_WIDTH{1'b0}};
            pending_w_strb <= {(C_S00_AXI_DATA_WIDTH/8){1'b0}};
            pending_w      <= 1'b0;
        end else begin
            if (s_axi_wvalid && s_axi_wready) begin
                pending_w_data <= s_axi_wdata;
                pending_w_strb <= s_axi_wstrb;
                pending_w      <= 1'b1;
            end else if (bvalid_reg && s_axi_bready) begin
                pending_w      <= 1'b0;
            end
        end
    end

    // B channel: assert BVALID on write commit, hold until BREADY
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            bvalid_reg <= 1'b0;
        end else begin
            if (write_commit) begin
                bvalid_reg <= 1'b1;
            end else if (bvalid_reg && s_axi_bready) begin
                bvalid_reg <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------------
    // Register writes and the PPS start
    // ---------------------------------------------------------------------
    always @(posedge clk or negedge rstn) begin
        if (~rstn) begin
            sample_rate_numerator[63:0] <= 64'd1228800000;
            sample_rate_denominator[63:0] <= 64'd16;
            frequency_idx[31:0] <= 32'd0;
            user_reset <= 1'b1;
            enable_next_pps <= 1'b0;
        end else begin
            if (write_commit) begin
                case (pending_aw_addr[6:0])
                    REG_CTRL: begin
                        user_reset <= merged_ctrl[0];
                        enable_next_pps <= merged_ctrl[1];
                    end
                    REG_FREQUENCY_IDX: begin
                        frequency_idx <= merged_freq_idx;
                    end
                    REG_IP_SRC_PORT: begin
                        udp_src_port <= merged_udp_src_port[15:0];
                    end
                    REG_IP_DST_PORT: begin
                        udp_dst_port <= merged_udp_dst_port[15:0];
                    end
                    REG_SAMPLE_IDX_OFFSET_LSB: begin
                        sample_idx_offset[31:0] <= merged_sample_idx_lsb;
                    end
                    REG_SAMPLE_IDX_OFFSET_MSB: begin
                        sample_idx_offset[63:32] <= merged_sample_idx_msb;
                    end
                    REG_SAMPLE_RATE_NUM_LSB: begin
                        sample_rate_numerator[31:0] <= merged_sample_rate_num_lsb;
                    end
                    REG_SAMPLE_RATE_NUM_MSB: begin
                        sample_rate_numerator[63:32] <= merged_sample_rate_num_msb;
                    end
                    REG_SAMPLE_RATE_DEN_LSB: begin
                        sample_rate_denominator[31:0] <= merged_sample_rate_den_lsb;
                    end
                    REG_SAMPLE_RATE_DEN_MSB: begin
                        sample_rate_denominator[63:32] <= merged_sample_rate_den_msb;
                    end
                    default: begin
                    end
                endcase
            end

            // Armed PPS detected: clear user_reset and enable_next_pps
            if (pps_detect && enable_next_pps) begin
                user_reset <= 1'b0;
                enable_next_pps <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------------
    // Register reads
    // ---------------------------------------------------------------------
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            s_axi_rdata <= 32'h0;
            rvalid_reg <= 1'b0;
        end else begin
            if (rvalid_reg && s_axi_rready) begin
                rvalid_reg <= 1'b0;
            end else if (s_axi_arvalid && s_axi_arready) begin
                rvalid_reg <= 1'b1;
                case (s_axi_araddr[6:0])
                    REG_CTRL: s_axi_rdata <= {30'h0, enable_next_pps, user_reset};
                    REG_FREQUENCY_IDX: s_axi_rdata <= frequency_idx;
                    REG_RECEIVED_COUNTER: s_axi_rdata <= received_counter;
                    REG_IP_SRC_PORT: s_axi_rdata <= {16'h0, udp_src_port};
                    REG_IP_DST_PORT: s_axi_rdata <= {16'h0, udp_dst_port};
                    REG_SAMPLE_IDX_OFFSET_LSB: s_axi_rdata <= sample_idx_offset[31:0];
                    REG_SAMPLE_IDX_OFFSET_MSB: s_axi_rdata <= sample_idx_offset[63:32];
                    REG_PPS_COUNTER: s_axi_rdata <= pps_counter;
                    REG_SAMPLE_RATE_NUM_LSB: s_axi_rdata <= sample_rate_numerator[31:0];
                    REG_SAMPLE_RATE_NUM_MSB: s_axi_rdata <= sample_rate_numerator[63:32];
                    REG_SAMPLE_RATE_DEN_LSB: s_axi_rdata <= sample_rate_denominator[31:0];
                    REG_SAMPLE_RATE_DEN_MSB: s_axi_rdata <= sample_rate_denominator[63:32];
                    REG_DROPPED_NO_DST: s_axi_rdata <= dropped_no_dst;
                    default: s_axi_rdata <= 32'h0;
                endcase
            end
        end
    end

    // ---------------------------------------------------------------------
    // Formal properties (formal_adc_to_udp_stream.bash, group f2)
    // ---------------------------------------------------------------------
`ifdef FORMAL
`define ADC_STREAM_PROPS
`endif
`ifdef ASSERT_SIM
`define ADC_STREAM_PROPS
`endif
`ifdef ADC_STREAM_PROPS
`include "adc_to_udp_stream_props.vh"
    // Previous-cycle copies
    reg f_past = 1'b0;
    reg f_past_rstn, f_past_bvalid, f_past_bready, f_past_rvalid, f_past_rready;
    reg f_past_commit, f_past_ar_hs, f_past_pps_start;
    reg [C_S00_AXI_DATA_WIDTH-1:0] f_past_rdata;
    reg [6:0]  f_past_waddr, f_past_raddr;
    reg [31:0] f_past_wdata;
    reg [3:0]  f_past_wstrb;
    reg [31:0] f_past_freq;
    // A write response is owed for each AW and W accepted since the last B
    reg f_aw_seen = 1'b0, f_w_seen = 1'b0;
    always @(posedge clk) begin
        f_past <= 1'b1;
        f_past_rstn <= rstn;
        f_past_bvalid <= s_axi_bvalid;
        f_past_bready <= s_axi_bready;
        f_past_rvalid <= s_axi_rvalid;
        f_past_rready <= s_axi_rready;
        f_past_rdata <= s_axi_rdata;
        f_past_commit <= write_commit;
        f_past_waddr <= pending_aw_addr[6:0];
        f_past_wdata <= pending_w_data;
        f_past_wstrb <= pending_w_strb;
        f_past_ar_hs <= s_axi_arvalid && s_axi_arready;
        f_past_raddr <= s_axi_araddr[6:0];
        f_past_freq <= frequency_idx;
        f_past_pps_start <= pps_detect && enable_next_pps;
        if (!rstn) begin
            f_aw_seen <= 1'b0;
            f_w_seen <= 1'b0;
        end else begin
            if (s_axi_awvalid && s_axi_awready) f_aw_seen <= 1'b1;
            else if (s_axi_bvalid && s_axi_bready) f_aw_seen <= 1'b0;
            if (s_axi_wvalid && s_axi_wready) f_w_seen <= 1'b1;
            else if (s_axi_bvalid && s_axi_bready) f_w_seen <= 1'b0;
        end
    end

    `PROP_ALWAYS begin
`ifdef FORMAL
        if (!f_past) `ASSUME("regs_init_reset", !rstn);
`endif
        if (f_past && f_past_rstn && rstn) begin
            // R1: BVALID stays until BREADY
            if (f_past_bvalid && !f_past_bready) `ASSERT("R1_bvalid", s_axi_bvalid);
            // R2: RVALID and RDATA stay until RREADY
            if (f_past_rvalid && !f_past_rready) begin
                `ASSERT("R2_rvalid", s_axi_rvalid);
                `ASSERT("R2_rdata", s_axi_rdata == f_past_rdata);
            end
            // R4: no write accepted while its response is pending, no read
            // accepted while a read response is pending
            if (s_axi_bvalid) `ASSERT("R4_no_aw", !s_axi_awready && !s_axi_wready);
            if (s_axi_rvalid) `ASSERT("R4_no_ar", !s_axi_arready);
            // R5: a write response only after both its AW and its W
            if (s_axi_bvalid && !f_past_bvalid) `ASSERT("R5_b_after_aw_w", f_aw_seen && f_w_seen);
            `ASSERT("R5_aw_seen", f_aw_seen == pending_aw);
            `ASSERT("R5_w_seen", f_w_seen == pending_w);
            // R6: FREQUENCY_IDX changes only by a write to its offset, and
            // takes the WSTRB merge of the old value and the write data
            if (frequency_idx != f_past_freq)
                `ASSERT("R6_freq_only_by_write", f_past_commit && f_past_waddr == REG_FREQUENCY_IDX);
            if (f_past_commit && f_past_waddr == REG_FREQUENCY_IDX)
                `ASSERT("R6_freq_merge", frequency_idx == apply_wstrb(f_past_freq, f_past_wdata, f_past_wstrb));
            // R7: a read of FREQUENCY_IDX returns its value at the AR
            // handshake; reserved offsets 0x0C-0x18 read 0
            if (f_past_ar_hs && f_past_raddr == REG_FREQUENCY_IDX)
                `ASSERT("R7_read_freq", s_axi_rdata == f_past_freq);
            if (f_past_ar_hs && f_past_raddr >= 7'h0C && f_past_raddr <= 7'h18)
                `ASSERT("R7_read_reserved", s_axi_rdata == 32'h0);
            // R8: an armed PPS clears user_reset and enable_next_pps
            if (f_past_pps_start) `ASSERT("R8_pps_start", !user_reset && !enable_next_pps);
`ifdef FORMAL_SELFTEST_F2
            // Must fail: write responses are given
            `ASSERT("F2_selftest", !s_axi_bvalid);
`endif
            `COVER("C_write_freq", f_past_commit && f_past_waddr == REG_FREQUENCY_IDX);
            `COVER("C_read_freq", f_past_ar_hs && f_past_raddr == REG_FREQUENCY_IDX);
            `COVER("C_pps_start", f_past_pps_start);
        end
        // R3: responses are always OKAY
        `ASSERT("R3_bresp", s_axi_bresp == 2'b00);
        `ASSERT("R3_rresp", s_axi_rresp == 2'b00);
    end
`endif

endmodule
