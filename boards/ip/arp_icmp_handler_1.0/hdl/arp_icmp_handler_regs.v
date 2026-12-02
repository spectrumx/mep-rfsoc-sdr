`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler_regs: AXI4-Lite registers of the ARP/ICMP handler.
//
//   0x00 CTRL          RW  bit 0 answer ARP, bit 1 answer ICMP echo  (0x3)
//   0x04 MAC_LSB       RW  MAC bytes 2-5                       (0x2B3C4D5E)
//   0x08 MAC_MSB       RW  MAC bytes 0-1 in bits 15:0          (0x0000001A)
//   0x0C IP_ADDR       RW  IPv4 address, first byte in 31:24   (0xC0A80463)
//   0x10 ARP_REPLIES   RO  ARP replies committed
//   0x14 ICMP_REPLIES  RO  echo replies committed
//   0x18 DROPPED       RO  requests not answered (busy or too long)
// Byte 0 of the MAC is the first byte on the wire, as in adc_to_udp_stream.
//
// The configuration reaches the RX clock through an xpm_cdc_handshake that
// is resent continuously, so the RX side also recovers its settings after
// its own reset. The counters count in the RX clock and are read through
// xpm_cdc_gray (they change by at most one per RX clock).
module arp_icmp_handler_regs #(
    parameter integer C_S00_AXI_ADDR_WIDTH = 5,
    parameter [47:0]  DEFAULT_MAC = 48'h001A_2B3C_4D5E,
    parameter [31:0]  DEFAULT_IP = 32'hC0A8_0463
) (
    input  wire                            s00_axi_aclk,
    input  wire                            s00_axi_aresetn,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0] s00_axi_awaddr,
    input  wire                            s00_axi_awvalid,
    output reg                             s00_axi_awready,
    input  wire [31:0]                     s00_axi_wdata,
    input  wire [3:0]                      s00_axi_wstrb,
    input  wire                            s00_axi_wvalid,
    output reg                             s00_axi_wready,
    output wire [1:0]                      s00_axi_bresp,
    output reg                             s00_axi_bvalid,
    input  wire                            s00_axi_bready,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0] s00_axi_araddr,
    input  wire                            s00_axi_arvalid,
    output reg                             s00_axi_arready,
    output reg  [31:0]                     s00_axi_rdata,
    output wire [1:0]                      s00_axi_rresp,
    output reg                             s00_axi_rvalid,
    input  wire                            s00_axi_rready,

    // RX clock domain
    input  wire                            rx_clk,
    input  wire                            rx_rst,
    output reg                             cfg_arp_en,
    output reg                             cfg_icmp_en,
    output reg  [47:0]                     cfg_mac,
    output reg  [31:0]                     cfg_ip,
    input  wire [31:0]                     cnt_arp,
    input  wire [31:0]                     cnt_icmp,
    input  wire [31:0]                     cnt_drop
);
    localparam [4:0] REG_CTRL = 5'h00, REG_MAC_LSB = 5'h04, REG_MAC_MSB = 5'h08,
                     REG_IP = 5'h0C, REG_ARP = 5'h10, REG_ICMP = 5'h14,
                     REG_DROP = 5'h18;

    assign s00_axi_bresp = 2'b00;
    assign s00_axi_rresp = 2'b00;

    reg [1:0]  ctrl;
    reg [31:0] mac_lsb;
    reg [15:0] mac_msb;
    reg [31:0] ip_addr;

    wire [31:0] arp_axi, icmp_axi, drop_axi;

    function [31:0] apply_strb(input [31:0] old, input [31:0] wd, input [3:0] st);
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1)
                apply_strb[8*b +: 8] = st[b] ? wd[8*b +: 8] : old[8*b +: 8];
        end
    endfunction

    wire [4:0] waddr = {s00_axi_awaddr[4:2], 2'b00};
    wire [4:0] raddr = {s00_axi_araddr[4:2], 2'b00};
    wire       wr = s00_axi_awready && s00_axi_awvalid && s00_axi_wready && s00_axi_wvalid;

    // Write channel: accept address and data together, then respond.
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            s00_axi_awready <= 1'b0;
            s00_axi_wready <= 1'b0;
            s00_axi_bvalid <= 1'b0;
            ctrl <= 2'b11;
            mac_lsb <= DEFAULT_MAC[31:0];
            mac_msb <= DEFAULT_MAC[47:32];
            ip_addr <= DEFAULT_IP;
        end else begin
            if (s00_axi_awready) begin
                s00_axi_awready <= 1'b0;
                s00_axi_wready <= 1'b0;
            end else if (s00_axi_awvalid && s00_axi_wvalid && !s00_axi_bvalid) begin
                s00_axi_awready <= 1'b1;
                s00_axi_wready <= 1'b1;
            end
            if (wr) begin
                s00_axi_bvalid <= 1'b1;
                case (waddr)
                    REG_CTRL:    ctrl <= apply_strb({30'd0, ctrl}, s00_axi_wdata, s00_axi_wstrb) & 32'h3;
                    REG_MAC_LSB: mac_lsb <= apply_strb(mac_lsb, s00_axi_wdata, s00_axi_wstrb);
                    REG_MAC_MSB: mac_msb <= apply_strb({16'd0, mac_msb}, s00_axi_wdata, s00_axi_wstrb) & 32'hFFFF;
                    REG_IP:      ip_addr <= apply_strb(ip_addr, s00_axi_wdata, s00_axi_wstrb);
                    default: ;
                endcase
            end else if (s00_axi_bvalid && s00_axi_bready) begin
                s00_axi_bvalid <= 1'b0;
            end
        end
    end

    // Read channel.
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            s00_axi_arready <= 1'b0;
            s00_axi_rvalid <= 1'b0;
            s00_axi_rdata <= 32'd0;
        end else begin
            if (s00_axi_arready) begin
                s00_axi_arready <= 1'b0;
            end else if (s00_axi_arvalid && !s00_axi_rvalid) begin
                s00_axi_arready <= 1'b1;
            end
            if (s00_axi_arready && s00_axi_arvalid) begin
                s00_axi_rvalid <= 1'b1;
                case (raddr)
                    REG_CTRL:    s00_axi_rdata <= {30'd0, ctrl};
                    REG_MAC_LSB: s00_axi_rdata <= mac_lsb;
                    REG_MAC_MSB: s00_axi_rdata <= {16'd0, mac_msb};
                    REG_IP:      s00_axi_rdata <= ip_addr;
                    REG_ARP:     s00_axi_rdata <= arp_axi;
                    REG_ICMP:    s00_axi_rdata <= icmp_axi;
                    REG_DROP:    s00_axi_rdata <= drop_axi;
                    default:     s00_axi_rdata <= 32'd0;
                endcase
            end else if (s00_axi_rvalid && s00_axi_rready) begin
                s00_axi_rvalid <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // Configuration to the RX clock, resent continuously.
    // ------------------------------------------------------------------
    localparam integer CFG_W = 2 + 48 + 32;
    reg              cfg_send;
    reg  [CFG_W-1:0] cfg_src;
    wire             cfg_rcv;
    wire             cfg_req;
    wire [CFG_W-1:0] cfg_out;

    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            cfg_send <= 1'b0;
            cfg_src <= {CFG_W{1'b0}};
        end else if (!cfg_send && !cfg_rcv) begin
            cfg_src <= {ctrl, mac_msb, mac_lsb, ip_addr};
            cfg_send <= 1'b1;
        end else if (cfg_send && cfg_rcv) begin
            cfg_send <= 1'b0;
        end
    end

    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(CFG_W)
    ) u_cfg_cdc (
        .src_clk(s00_axi_aclk),
        .src_in(cfg_src),
        .src_send(cfg_send),
        .src_rcv(cfg_rcv),
        .dest_clk(rx_clk),
        .dest_req(cfg_req),
        .dest_ack(1'b0),
        .dest_out(cfg_out)
    );

    always @(posedge rx_clk) begin
        if (rx_rst) begin
            cfg_arp_en <= 1'b1;
            cfg_icmp_en <= 1'b1;
            cfg_mac <= DEFAULT_MAC;
            cfg_ip <= DEFAULT_IP;
        end else if (cfg_req) begin
            {cfg_icmp_en, cfg_arp_en, cfg_mac, cfg_ip} <= cfg_out;
        end
    end

    // ------------------------------------------------------------------
    // Counters to the AXI clock.
    // ------------------------------------------------------------------
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) u_cnt_arp_cdc (
        .src_clk(rx_clk), .src_in_bin(cnt_arp),
        .dest_clk(s00_axi_aclk), .dest_out_bin(arp_axi)
    );
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) u_cnt_icmp_cdc (
        .src_clk(rx_clk), .src_in_bin(cnt_icmp),
        .dest_clk(s00_axi_aclk), .dest_out_bin(icmp_axi)
    );
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) u_cnt_drop_cdc (
        .src_clk(rx_clk), .src_in_bin(cnt_drop),
        .dest_clk(s00_axi_aclk), .dest_out_bin(drop_axi)
    );
endmodule

`default_nettype wire
