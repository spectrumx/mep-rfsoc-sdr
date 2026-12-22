# Build-time addresses of the 10G data interface.
#
# The interface's MAC is fixed in the image; its IPv4 address and the
# destination IPv4 address are reset values of arp_icmp_handler_0 registers
# that software can change at run time. The streams take all three from the
# handler's ports (block_design.tcl), so these values are defined only here.
#
# Override at project creation (make project / make build):
#   make build ETH_MAC=02:4d:45:50:00:02 ETH_IP=192.168.4.98 ETH_DST_IP=192.168.4.1
# The Makefile passes them as MEP_ETH_MAC, MEP_ETH_IP and MEP_ETH_DST_IP.
#
# Defaults: 02:4d:45:50:00:01 is a locally administered unicast address
# ("MEP" in bytes 1-3, board number in bytes 4-5). Every board on one LAN
# needs its own ETH_MAC.

namespace eval eth_addr {
    variable defaults {
        MEP_ETH_MAC    02:4d:45:50:00:01
        MEP_ETH_IP     192.168.4.99
        MEP_ETH_DST_IP 192.168.4.1
    }

    # 48-bit MAC "aa:bb:cc:dd:ee:ff" -> 12 hex digits, or an error.
    proc mac_hex {name value} {
        set v [string tolower [string trim $value]]
        if {![regexp {^([0-9a-f]{2}):([0-9a-f]{2}):([0-9a-f]{2}):([0-9a-f]{2}):([0-9a-f]{2}):([0-9a-f]{2})$} \
                  $v -> a b c d e f]} {
            error "$name: '$value' is not a MAC address (aa:bb:cc:dd:ee:ff)"
        }
        if {[scan $a %x] & 1} {
            error "$name: '$value' is a multicast address; the first byte must be even"
        }
        if {"$a$b$c$d$e$f" eq "000000000000"} {
            error "$name: the all-zero MAC is not a valid address"
        }
        return "$a$b$c$d$e$f"
    }

    # Dotted-quad IPv4 -> 8 hex digits, or an error.
    proc ip_hex {name value} {
        set v [string trim $value]
        if {![regexp {^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$} $v -> a b c d]} {
            error "$name: '$value' is not an IPv4 address (a.b.c.d)"
        }
        foreach o [list $a $b $c $d] {
            if {[scan $o %d] > 255} { error "$name: '$value' has an octet above 255" }
        }
        set hex [format %02x%02x%02x%02x [scan $a %d] [scan $b %d] [scan $c %d] [scan $d %d]]
        if {$hex eq "00000000" || $hex eq "ffffffff"} {
            error "$name: '$value' is not a usable host address"
        }
        if {[scan $a %d] >= 224} {
            error "$name: '$value' is a multicast or reserved address"
        }
        return $hex
    }

    # Value of one setting: the environment override or the default.
    proc raw {var} {
        variable defaults
        if {[info exists ::env($var)] && [string trim $::env($var)] ne ""} {
            return [string trim $::env($var)]
        }
        return [dict get $defaults $var]
    }

    # Returns a dict with the checked values: mac, ip, dst_ip (text) and
    # mac_hex, ip_hex, dst_ip_hex (for the IP parameters).
    proc resolve {} {
        set mac [raw MEP_ETH_MAC]
        set ip [raw MEP_ETH_IP]
        set dst [raw MEP_ETH_DST_IP]
        set r [dict create mac [string tolower $mac] ip $ip dst_ip $dst \
                   mac_hex [mac_hex ETH_MAC $mac] ip_hex [ip_hex ETH_IP $ip] \
                   dst_ip_hex [ip_hex ETH_DST_IP $dst]]
        if {[dict get $r ip_hex] eq [dict get $r dst_ip_hex]} {
            error "ETH_DST_IP: '$dst' equals ETH_IP; the destination must be another host"
        }
        set first [scan [string range [dict get $r mac_hex] 0 1] %x]
        if {!($first & 2)} {
            puts "WARNING: ETH_MAC [dict get $r mac] is not locally administered (02:... is);\
                  make sure this address is assigned to this board"
        }
        return $r
    }

    # True when a setting was given in the environment (not the default).
    proc overridden {var} {
        return [expr {[info exists ::env($var)] && [string trim $::env($var)] ne ""}]
    }
}

set eth_addr_values [eth_addr::resolve]
puts "ETH_ADDR mac=[dict get $eth_addr_values mac] ip=[dict get $eth_addr_values ip]\
      dst_ip=[dict get $eth_addr_values dst_ip]"
