///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler.v
//
// ARP/ICMP handler and destination MAC resolver for the 10G interface
//
// Instantiates the RX parser, the reply RAM, the reply generator, the ARP
// resolver, the TX output mux and the AXI4-Lite registers. Clock domains:
// rx_aclk (MAC RX stream), tx_aclk (MAC TX stream and the address outputs)
// and s00_axi_aclk (registers).
//
// CDC: RX to TX through the dual-clock reply RAM and two xpm_cdc_handshake
// instances (reply handoff, accepted ARP replies). The configuration,
// status and counter crossings are inside arp_icmp_handler_regs.
//
// Reset/boot: rx_reset is asynchronous and synchronized here; tx_aresetn
// is synchronous to tx_aclk. After a TX reset dst_valid stays low until
// the destination answers an ARP request.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler: the addresses of the 10G interface. Answers ARP
// requests for its IPv4 address and ICMP echo requests (ping), resolves the
// destination's MAC by ARP, and drives the interface and destination
// addresses to the UDP streams. Written from the specifications (RFC 826,
// 791, 792, 1071, 1624; IEEE 802.3; AMD PG210).
//
// Top level: wiring only. Every clock-domain crossing is an XPM primitive
// instantiated here or in arp_icmp_handler_regs:
//   rx_aclk  (MAC RX clock): arp_icmp_handler_rx, RAM write port
//   tx_aclk  (MAC TX clock): arp_icmp_handler_tx, arp_icmp_handler_arp,
//                            arp_icmp_handler_txmux, RAM read port
//   s00_axi_aclk:            arp_icmp_handler_regs
//
// s_axis_rx: the MAC's RX stream (no tready; tuser = bad frame at tlast).
// m_axis_tx: replies and ARP requests, one frame at a time, to a switch
//            input.
// src_mac .. dst_valid: the addresses for the UDP streams, on tx_aclk (the
//            streams' header logic must run on the same clock). src_mac is
//            the constant MAC_ADDR.
module arp_icmp_handler #(
    // Reply RAM depth and AXI4-Lite bus widths
    parameter integer ADDR_W = 8,                  // reply RAM 2**ADDR_W x 64
    parameter integer C_S00_AXI_DATA_WIDTH = 32,
    parameter integer C_S00_AXI_ADDR_WIDTH = 6,
    // Interface MAC and the IP_ADDR / DST_IP reset values
    parameter [47:0]  MAC_ADDR = 48'h024D_4550_0001,
    parameter [31:0]  DEFAULT_IP = 32'hC0A8_0463,
    parameter [31:0]  DEFAULT_DST_IP = 32'hC0A8_0401,
    // Resolver timing: millisecond tick, request periods, stale threshold
    parameter integer TICK_CYCLES = 156250,        // tx_aclk cycles per ms
    parameter integer RETRY_MS = 1000,
    parameter integer REFRESH_MS = 60000,
    parameter integer STALE_MISSES = 3
) (
    // AXI4-Lite slave interface S00_AXI (s00_axi_aclk)
    input  wire                            s00_axi_aclk,
    input  wire                            s00_axi_aresetn,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0] s00_axi_awaddr,
    input  wire [2:0]                      s00_axi_awprot,
    input  wire                            s00_axi_awvalid,
    output wire                            s00_axi_awready,
    input  wire [C_S00_AXI_DATA_WIDTH-1:0] s00_axi_wdata,
    input  wire [3:0]                      s00_axi_wstrb,
    input  wire                            s00_axi_wvalid,
    output wire                            s00_axi_wready,
    output wire [1:0]                      s00_axi_bresp,
    output wire                            s00_axi_bvalid,
    input  wire                            s00_axi_bready,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0] s00_axi_araddr,
    input  wire [2:0]                      s00_axi_arprot,
    input  wire                            s00_axi_arvalid,
    output wire                            s00_axi_arready,
    output wire [C_S00_AXI_DATA_WIDTH-1:0] s00_axi_rdata,
    output wire [1:0]                      s00_axi_rresp,
    output wire                            s00_axi_rvalid,
    input  wire                            s00_axi_rready,

    // MAC RX stream (rx_aclk; no tready)
    input  wire                            rx_aclk,
    input  wire                            rx_reset,       // active high
    input  wire                            s_axis_rx_tvalid,
    input  wire [63:0]                     s_axis_rx_tdata,
    input  wire [7:0]                      s_axis_rx_tkeep,
    input  wire                            s_axis_rx_tlast,
    input  wire                            s_axis_rx_tuser,

    // MAC TX clock and reset; replies and ARP requests to a switch input
    input  wire                            tx_aclk,
    input  wire                            tx_aresetn,
    output wire                            m_axis_tx_tvalid,
    input  wire                            m_axis_tx_tready,
    output wire [63:0]                     m_axis_tx_tdata,
    output wire [7:0]                      m_axis_tx_tkeep,
    output wire                            m_axis_tx_tlast,

    // Addresses for the UDP streams (tx_aclk)
    output wire [47:0]                     src_mac,
    output wire [31:0]                     src_ip,
    output wire [31:0]                     dst_ip,
    output wire [47:0]                     dst_mac,
    output wire                            dst_valid
);
    // Reply handoff width (payload layout in arp_icmp_handler_rx)
    localparam integer HS_W = ADDR_W + 186;

    // ------------------------------------------------------------------
    // Resets: the RX reset comes from the MAC and is synchronized here; the
    // TX reset is already synchronous to tx_aclk.
    // ------------------------------------------------------------------
    wire rx_rst;
    xpm_cdc_async_rst #(
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .RST_ACTIVE_HIGH(1)
    ) u_rx_rst (
        .src_arst(rx_reset),
        .dest_clk(rx_aclk),
        .dest_arst(rx_rst)
    );
    wire tx_rst = !tx_aresetn;

    // ------------------------------------------------------------------
    // Registers
    // ------------------------------------------------------------------
    // RX-clock configuration and counters, TX-clock addresses and status
    wire        cfg_arp_en, cfg_icmp_en;
    wire [31:0] cfg_ip;
    wire [31:0] cnt_arp, cnt_icmp, cnt_drop;
    wire        tx_cfg_valid;
    wire [31:0] tx_cfg_ip, tx_cfg_dst_ip;
    wire [31:0] arp_status, cnt_req, cnt_res;

    // AXI registers and all configuration, status and counter crossings
    arp_icmp_handler_regs #(
        .C_S00_AXI_ADDR_WIDTH(C_S00_AXI_ADDR_WIDTH),
        .MAC_ADDR(MAC_ADDR),
        .DEFAULT_IP(DEFAULT_IP),
        .DEFAULT_DST_IP(DEFAULT_DST_IP)
    ) u_regs (
        .s00_axi_aclk(s00_axi_aclk),
        .s00_axi_aresetn(s00_axi_aresetn),
        .s00_axi_awaddr(s00_axi_awaddr),
        .s00_axi_awvalid(s00_axi_awvalid),
        .s00_axi_awready(s00_axi_awready),
        .s00_axi_wdata(s00_axi_wdata),
        .s00_axi_wstrb(s00_axi_wstrb),
        .s00_axi_wvalid(s00_axi_wvalid),
        .s00_axi_wready(s00_axi_wready),
        .s00_axi_bresp(s00_axi_bresp),
        .s00_axi_bvalid(s00_axi_bvalid),
        .s00_axi_bready(s00_axi_bready),
        .s00_axi_araddr(s00_axi_araddr),
        .s00_axi_arvalid(s00_axi_arvalid),
        .s00_axi_arready(s00_axi_arready),
        .s00_axi_rdata(s00_axi_rdata),
        .s00_axi_rresp(s00_axi_rresp),
        .s00_axi_rvalid(s00_axi_rvalid),
        .s00_axi_rready(s00_axi_rready),
        .rx_clk(rx_aclk),
        .rx_rst(rx_rst),
        .cfg_arp_en(cfg_arp_en),
        .cfg_icmp_en(cfg_icmp_en),
        .cfg_ip(cfg_ip),
        .cnt_arp(cnt_arp),
        .cnt_icmp(cnt_icmp),
        .cnt_drop(cnt_drop),
        .tx_clk(tx_aclk),
        .tx_rst(tx_rst),
        .tx_cfg_valid(tx_cfg_valid),
        .tx_cfg_ip(tx_cfg_ip),
        .tx_cfg_dst_ip(tx_cfg_dst_ip),
        .st_dst_mac(dst_mac),
        .st_status(arp_status),
        .cnt_req(cnt_req),
        .cnt_res(cnt_res)
    );

    // ------------------------------------------------------------------
    // RX side
    // ------------------------------------------------------------------
    // RAM write port and the two RX-to-TX handoff sources
    wire              ram_we;
    wire [ADDR_W-1:0] ram_waddr;
    wire [63:0]       ram_din;
    wire              hs_send, hs_rcv;
    wire [HS_W-1:0]   hs_src;
    wire              lrn_send, lrn_rcv;
    wire [111:0]      lrn_src;

    // Frame parser and accept rules: RAM write, reply and ARP reply
    // handoffs, reply and drop counters
    arp_icmp_handler_rx #(
        .ADDR_W(ADDR_W),
        .HS_W(HS_W),
        .MAC_ADDR(MAC_ADDR)
    ) u_rx (
        .clk(rx_aclk),
        .rst(rx_rst),
        .cfg_arp_en(cfg_arp_en),
        .cfg_icmp_en(cfg_icmp_en),
        .cfg_ip(cfg_ip),
        .s_tvalid(s_axis_rx_tvalid),
        .s_tdata(s_axis_rx_tdata),
        .s_tkeep(s_axis_rx_tkeep),
        .s_tlast(s_axis_rx_tlast),
        .s_tuser(s_axis_rx_tuser),
        .ram_we(ram_we),
        .ram_addr(ram_waddr),
        .ram_din(ram_din),
        .hs_send(hs_send),
        .hs_rcv(hs_rcv),
        .hs_data(hs_src),
        .lrn_send(lrn_send),
        .lrn_rcv(lrn_rcv),
        .lrn_data(lrn_src),
        .cnt_arp(cnt_arp),
        .cnt_icmp(cnt_icmp),
        .cnt_drop(cnt_drop)
    );

    // ------------------------------------------------------------------
    // Reply RAM (RX writes, TX reads) and the reply handoff
    // ------------------------------------------------------------------
    // RAM read port (tx_aclk)
    wire              ram_re;
    wire [ADDR_W-1:0] ram_raddr;
    wire [63:0]       ram_dout;

    // Reply RAM: 2**ADDR_W x 64 bits, written on rx_aclk, read on tx_aclk
    // with read latency 1
    xpm_memory_sdpram #(
        .ADDR_WIDTH_A(ADDR_W),
        .ADDR_WIDTH_B(ADDR_W),
        .BYTE_WRITE_WIDTH_A(64),
        .CLOCKING_MODE("independent_clock"),
        .MEMORY_INIT_FILE("none"),
        .MEMORY_PRIMITIVE("auto"),
        .MEMORY_SIZE(64 * (1 << ADDR_W)),
        .MESSAGE_CONTROL(0),
        .READ_DATA_WIDTH_B(64),
        .READ_LATENCY_B(1),
        .USE_MEM_INIT(0),
        .WRITE_DATA_WIDTH_A(64),
        .WRITE_MODE_B("no_change")
    ) u_reply_ram (
        .clka(rx_aclk),
        .ena(1'b1),
        .wea(ram_we),
        .addra(ram_waddr),
        .dina(ram_din),
        .clkb(tx_aclk),
        .rstb(1'b0),
        .enb(ram_re),
        .regceb(1'b1),
        .addrb(ram_raddr),
        .doutb(ram_dout),
        .sleep(1'b0),
        .injectsbiterra(1'b0),
        .injectdbiterra(1'b0),
        .sbiterrb(),
        .dbiterrb()
    );

    // Committed reply fields, RX to TX. The TX side acknowledges after the
    // last beat (DEST_EXT_HSK = 1), so the RX side stays busy until then.
    wire            hs_req, hs_ack;
    wire [HS_W-1:0] hs_dest;

    xpm_cdc_handshake #(
        .DEST_EXT_HSK(1),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(HS_W)
    ) u_reply_cdc (
        .src_clk(rx_aclk),
        .src_in(hs_src),
        .src_send(hs_send),
        .src_rcv(hs_rcv),
        .dest_clk(tx_aclk),
        .dest_req(hs_req),
        .dest_ack(hs_ack),
        .dest_out(hs_dest)
    );

    // ARP replies for the resolver (RX to TX).
    wire         lrn_valid;
    wire [111:0] lrn_dest;

    // dest_req is a one-cycle pulse per reply (no external acknowledge)
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(112)
    ) u_learn_cdc (
        .src_clk(rx_aclk),
        .src_in(lrn_src),
        .src_send(lrn_send),
        .src_rcv(lrn_rcv),
        .dest_clk(tx_aclk),
        .dest_req(lrn_valid),
        .dest_ack(1'b0),
        .dest_out(lrn_dest)
    );

    // ------------------------------------------------------------------
    // TX side: replies, the resolver and its requests, and the output mux
    // ------------------------------------------------------------------
    // Reply stream (input a) and request stream (input b) to the mux
    wire        rep_tvalid, rep_tready, rep_tlast;
    wire [63:0] rep_tdata;
    wire [7:0]  rep_tkeep;
    wire        req_tvalid, req_tready, req_tlast;
    wire [63:0] req_tdata;
    wire [7:0]  req_tkeep;

    // Reply generator: reads the RAM and sends each committed reply
    arp_icmp_handler_tx #(
        .ADDR_W(ADDR_W),
        .HS_W(HS_W)
    ) u_tx (
        .clk(tx_aclk),
        .rst(tx_rst),
        .hs_req(hs_req),
        .hs_data(hs_dest),
        .hs_ack(hs_ack),
        .ram_en(ram_re),
        .ram_addr(ram_raddr),
        .ram_dout(ram_dout),
        .m_tvalid(rep_tvalid),
        .m_tready(rep_tready),
        .m_tdata(rep_tdata),
        .m_tkeep(rep_tkeep),
        .m_tlast(rep_tlast)
    );

    // ARP resolver: address outputs, status, counters and request frames
    arp_icmp_handler_arp #(
        .MAC_ADDR(MAC_ADDR),
        .DEFAULT_IP(DEFAULT_IP),
        .DEFAULT_DST_IP(DEFAULT_DST_IP),
        .TICK_CYCLES(TICK_CYCLES),
        .RETRY_MS(RETRY_MS),
        .REFRESH_MS(REFRESH_MS),
        .STALE_MISSES(STALE_MISSES)
    ) u_arp (
        .clk(tx_aclk),
        .rst(tx_rst),
        .cfg_valid(tx_cfg_valid),
        .cfg_ip(tx_cfg_ip),
        .cfg_dst_ip(tx_cfg_dst_ip),
        .lrn_valid(lrn_valid),
        .lrn_data(lrn_dest),
        .src_ip(src_ip),
        .dst_ip(dst_ip),
        .dst_mac(dst_mac),
        .dst_valid(dst_valid),
        .status(arp_status),
        .cnt_req(cnt_req),
        .cnt_res(cnt_res),
        .m_tvalid(req_tvalid),
        .m_tready(req_tready),
        .m_tdata(req_tdata),
        .m_tkeep(req_tkeep),
        .m_tlast(req_tlast)
    );
    // The interface MAC is fixed at build time
    assign src_mac = MAC_ADDR;

    // Output mux: a pending reply goes before a request, whole frames only
    arp_icmp_handler_txmux u_txmux (
        .clk(tx_aclk),
        .rst(tx_rst),
        .a_tvalid(rep_tvalid),
        .a_tready(rep_tready),
        .a_tdata(rep_tdata),
        .a_tkeep(rep_tkeep),
        .a_tlast(rep_tlast),
        .b_tvalid(req_tvalid),
        .b_tready(req_tready),
        .b_tdata(req_tdata),
        .b_tkeep(req_tkeep),
        .b_tlast(req_tlast),
        .m_tvalid(m_axis_tx_tvalid),
        .m_tready(m_axis_tx_tready),
        .m_tdata(m_axis_tx_tdata),
        .m_tkeep(m_axis_tx_tkeep),
        .m_tlast(m_axis_tx_tlast)
    );
endmodule

`default_nettype wire
