///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_regs.v
//
// AXI4-Lite registers and clock crossings for the ARP/ICMP handler
//
// Clock domains: s00_axi_aclk (AXI4-Lite slave and register storage),
// rx_clk (configuration out, RX counters in) and tx_clk (addresses out,
// resolver status and counters in). Register map below and in
// ../README.md.
//
// A write is taken only when AW and W are both valid; reads and writes
// are one at a time and always respond OKAY. Writes to read-only or
// unused offsets are ignored; unused offsets read as 0.
//
// Reset/boot: s00_axi_aresetn restores CTRL, IP_ADDR and DST_IP to their
// defaults. The RX configuration outputs reset to the same defaults on
// rx_rst and hold them until the next configuration transfer.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler_regs: AXI4-Lite registers of the ARP/ICMP handler.
//
//   0x00 CTRL          RW  bit 0 answer ARP, bit 1 answer ICMP echo  (0x3)
//   0x04 MAC_LSB       RO  MAC bytes 2-5 (MAC_ADDR, fixed at build time)
//   0x08 MAC_MSB       RO  MAC bytes 0-1 in bits 15:0
//   0x0C IP_ADDR       RW  interface IPv4 address, first byte in 31:24
//                          (DEFAULT_IP)
//   0x10 ARP_REPLIES   RO  ARP replies committed
//   0x14 ICMP_REPLIES  RO  echo replies committed
//   0x18 DROPPED       RO  requests not answered (busy or too long)
//   0x1C DST_IP        RW  destination IPv4 address (DEFAULT_DST_IP)
//   0x20 DST_MAC_LSB   RO  resolved destination MAC bytes 2-5
//   0x24 DST_MAC_MSB   RO  resolved destination MAC bytes 0-1 in bits 15:0
//   0x28 ARP_STATUS    RO  bit 0 resolved, bit 1 stale, bit 2 reply awaited,
//                          bits 15:8 consecutive unanswered requests
//                          while resolved, bits 31:16 seconds
//                          since the last accepted reply (both saturating)
//   0x2C ARP_REQUESTS  RO  ARP requests sent
//   0x30 ARP_RESOLVES  RO  ARP replies accepted from DST_IP
// Byte 0 of a MAC is the first byte on the wire.
//
// Configuration crossings (xpm_cdc_handshake, resent continuously, so each
// side also recovers its settings after its own reset):
//   to the RX clock: CTRL and IP_ADDR (accept rules, reply fields)
//   to the TX clock: IP_ADDR and DST_IP together (the resolver)
// Status crossings: the resolved MAC and ARP_STATUS by a handshake from the
// TX clock, resent continuously; counters through xpm_cdc_gray (each
// changes by at most one per source clock).
module arp_icmp_handler_regs #(
    parameter integer C_S00_AXI_ADDR_WIDTH = 6,
    parameter [47:0]  MAC_ADDR = 48'h024D_4550_0001,
    parameter [31:0]  DEFAULT_IP = 32'hC0A8_0463,
    parameter [31:0]  DEFAULT_DST_IP = 32'hC0A8_0401
) (
    // AXI4-Lite slave interface S00_AXI (no AWPROT/ARPROT)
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
    output reg  [31:0]                     cfg_ip,
    input  wire [31:0]                     cnt_arp,
    input  wire [31:0]                     cnt_icmp,
    input  wire [31:0]                     cnt_drop,

    // TX clock domain
    input  wire                            tx_clk,
    input  wire                            tx_rst,
    output wire                            tx_cfg_valid,   // one-cycle pulse
    output wire [31:0]                     tx_cfg_ip,
    output wire [31:0]                     tx_cfg_dst_ip,
    input  wire [47:0]                     st_dst_mac,
    input  wire [31:0]                     st_status,
    input  wire [31:0]                     cnt_req,
    input  wire [31:0]                     cnt_res
);
    // Register offsets (see the register map above)
    localparam [5:0] REG_CTRL = 6'h00, REG_MAC_LSB = 6'h04, REG_MAC_MSB = 6'h08,
                     REG_IP = 6'h0C, REG_ARP = 6'h10, REG_ICMP = 6'h14,
                     REG_DROP = 6'h18, REG_DST_IP = 6'h1C, REG_DMAC_LSB = 6'h20,
                     REG_DMAC_MSB = 6'h24, REG_STATUS = 6'h28, REG_REQ = 6'h2C,
                     REG_RES = 6'h30;

    // Every access responds OKAY
    assign s00_axi_bresp = 2'b00;
    assign s00_axi_rresp = 2'b00;

    // Writable registers (s00_axi_aclk)
    reg [1:0]  ctrl;
    reg [31:0] ip_addr;
    reg [31:0] dst_ip;

    // Counters and resolver status, synchronized to s00_axi_aclk
    wire [31:0] arp_axi, icmp_axi, drop_axi, req_axi, res_axi;
    wire [47:0] dmac_axi;
    wire [31:0] status_axi;

    // Merge write data into the old value by byte strobe
    function [31:0] apply_strb(input [31:0] old, input [31:0] wd, input [3:0] st);
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1)
                apply_strb[8*b +: 8] = st[b] ? wd[8*b +: 8] : old[8*b +: 8];
        end
    endfunction

    // Word-aligned offsets; wr marks the cycle a write is taken
    wire [5:0] waddr = {s00_axi_awaddr[5:2], 2'b00};
    wire [5:0] raddr = {s00_axi_araddr[5:2], 2'b00};
    wire       wr = s00_axi_awready && s00_axi_awvalid && s00_axi_wready && s00_axi_wvalid;

    // Write channel: accept address and data together, then respond.
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            s00_axi_awready <= 1'b0;
            s00_axi_wready <= 1'b0;
            s00_axi_bvalid <= 1'b0;
            ctrl <= 2'b11;
            ip_addr <= DEFAULT_IP;
            dst_ip <= DEFAULT_DST_IP;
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
                // Write decode
                case (waddr)
                    REG_CTRL:   ctrl <= apply_strb({30'd0, ctrl}, s00_axi_wdata, s00_axi_wstrb) & 32'h3;
                    REG_IP:     ip_addr <= apply_strb(ip_addr, s00_axi_wdata, s00_axi_wstrb);
                    REG_DST_IP: dst_ip <= apply_strb(dst_ip, s00_axi_wdata, s00_axi_wstrb);
                    default: ;     // read-only and unused offsets ignore writes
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
                // Read decode; unused offsets read 0
                case (raddr)
                    REG_CTRL:     s00_axi_rdata <= {30'd0, ctrl};
                    REG_MAC_LSB:  s00_axi_rdata <= MAC_ADDR[31:0];
                    REG_MAC_MSB:  s00_axi_rdata <= {16'd0, MAC_ADDR[47:32]};
                    REG_IP:       s00_axi_rdata <= ip_addr;
                    REG_ARP:      s00_axi_rdata <= arp_axi;
                    REG_ICMP:     s00_axi_rdata <= icmp_axi;
                    REG_DROP:     s00_axi_rdata <= drop_axi;
                    REG_DST_IP:   s00_axi_rdata <= dst_ip;
                    REG_DMAC_LSB: s00_axi_rdata <= dmac_axi[31:0];
                    REG_DMAC_MSB: s00_axi_rdata <= {16'd0, dmac_axi[47:32]};
                    REG_STATUS:   s00_axi_rdata <= status_axi;
                    REG_REQ:      s00_axi_rdata <= req_axi;
                    REG_RES:      s00_axi_rdata <= res_axi;
                    default:      s00_axi_rdata <= 32'd0;
                endcase
            end else if (s00_axi_rvalid && s00_axi_rready) begin
                s00_axi_rvalid <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // Configuration to the RX clock, resent continuously.
    // ------------------------------------------------------------------
    // Payload {ctrl, ip_addr}
    localparam integer CFG_W = 2 + 32;
    reg              cfg_send;
    reg  [CFG_W-1:0] cfg_src;
    wire             cfg_rcv;
    wire             cfg_req;
    wire [CFG_W-1:0] cfg_out;

    // Source side: capture the registers and send them again as soon as
    // the previous transfer has completed
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            cfg_send <= 1'b0;
            cfg_src <= {CFG_W{1'b0}};
        end else if (!cfg_send && !cfg_rcv) begin
            cfg_src <= {ctrl, ip_addr};
            cfg_send <= 1'b1;
        end else if (cfg_send && cfg_rcv) begin
            cfg_send <= 1'b0;
        end
    end

    // AXI to RX clock; dest_req is a one-cycle pulse per transfer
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

    // RX-clock copy of the configuration (defaults on rx_rst)
    always @(posedge rx_clk) begin
        if (rx_rst) begin
            cfg_arp_en <= 1'b1;
            cfg_icmp_en <= 1'b1;
            cfg_ip <= DEFAULT_IP;
        end else if (cfg_req) begin
            {cfg_icmp_en, cfg_arp_en, cfg_ip} <= cfg_out;
        end
    end

    // ------------------------------------------------------------------
    // Addresses to the TX clock (both IPs in one transfer), resent
    // continuously. The resolver acts only when they differ from its own.
    // ------------------------------------------------------------------
    // Payload {ip_addr, dst_ip}
    reg         tcfg_send;
    reg  [63:0] tcfg_src;
    wire        tcfg_rcv;

    // Source side: capture both IPs and send them again as soon as the
    // previous transfer has completed
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn) begin
            tcfg_send <= 1'b0;
            tcfg_src <= 64'd0;
        end else if (!tcfg_send && !tcfg_rcv) begin
            tcfg_src <= {ip_addr, dst_ip};
            tcfg_send <= 1'b1;
        end else if (tcfg_send && tcfg_rcv) begin
            tcfg_send <= 1'b0;
        end
    end

    // AXI to TX clock; tx_cfg_valid is a one-cycle pulse per transfer
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(64)
    ) u_tcfg_cdc (
        .src_clk(s00_axi_aclk),
        .src_in(tcfg_src),
        .src_send(tcfg_send),
        .src_rcv(tcfg_rcv),
        .dest_clk(tx_clk),
        .dest_req(tx_cfg_valid),
        .dest_ack(1'b0),
        .dest_out({tx_cfg_ip, tx_cfg_dst_ip})
    );

    // ------------------------------------------------------------------
    // Resolver status to the AXI clock, resent continuously.
    // ------------------------------------------------------------------
    // Payload {st_dst_mac, st_status}
    localparam integer ST_W = 48 + 32;
    reg             st_send;
    reg  [ST_W-1:0] st_src;
    wire            st_rcv;
    wire            st_req;
    wire [ST_W-1:0] st_out;
    reg  [ST_W-1:0] st_axi;

    // Source side (tx clock): capture the status and send it again as
    // soon as the previous transfer has completed
    always @(posedge tx_clk) begin
        if (tx_rst) begin
            st_send <= 1'b0;
            st_src <= {ST_W{1'b0}};
        end else if (!st_send && !st_rcv) begin
            st_src <= {st_dst_mac, st_status};
            st_send <= 1'b1;
        end else if (st_send && st_rcv) begin
            st_send <= 1'b0;
        end
    end

    // TX to AXI clock
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(ST_W)
    ) u_st_cdc (
        .src_clk(tx_clk),
        .src_in(st_src),
        .src_send(st_send),
        .src_rcv(st_rcv),
        .dest_clk(s00_axi_aclk),
        .dest_req(st_req),
        .dest_ack(1'b0),
        .dest_out(st_out)
    );

    // AXI-clock copy of the latest status, split for the read decode
    always @(posedge s00_axi_aclk) begin
        if (!s00_axi_aresetn)
            st_axi <= {ST_W{1'b0}};
        else if (st_req)
            st_axi <= st_out;
    end
    assign dmac_axi = st_axi[ST_W-1 -: 48];
    assign status_axi = st_axi[31:0];

    // ------------------------------------------------------------------
    // Counters to the AXI clock.
    // ------------------------------------------------------------------
    // From the RX clock: ARP_REPLIES, ICMP_REPLIES, DROPPED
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
    // From the TX clock: ARP_REQUESTS, ARP_RESOLVES
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) u_cnt_req_cdc (
        .src_clk(tx_clk), .src_in_bin(cnt_req),
        .dest_clk(s00_axi_aclk), .dest_out_bin(req_axi)
    );
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) u_cnt_res_cdc (
        .src_clk(tx_clk), .src_in_bin(cnt_res),
        .dest_clk(s00_axi_aclk), .dest_out_bin(res_axi)
    );
endmodule

`default_nettype wire
