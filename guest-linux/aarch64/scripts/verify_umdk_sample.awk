{ sub(/\r+$/, "") }

FILENAME == ARGV[1] {
    if (/^\[umdk\] server pid=[0-9]+$/) { server_pid = $0; sub(/^.*=/, "", server_pid) }
    if (/^Msg received: Send message from user [0-9]+ at offset [0-9]+$/) {
        received = $0
        sub(/^Msg received: /, "", received)
        sub(/ at offset [0-9]+$/, "", received)
    }
    if (/^Response sent to client successfully$/) { response_sent = 1 }
    if (/^Msg received: Send response from server [0-9]+ at offset [0-9]+$/) {
        response_sender = $7
    }
    next
}

/^Msg write: hello,this is user [0-9]+$/ { written = substr($0, 12) }
/^Msg read: hello,this is user [0-9]+$/ { read_back = substr($0, 11) }
/^Msg sent: Send message from user [0-9]+$/ { sent = substr($0, 11) }
/^Response received: Send response from server [0-9]+ at offset [0-9]+$/ {
    response_pid = $7
}

END {
    if (!written || written != read_back || !sent || sent != received ||
        !server_pid || server_pid != response_pid ||
        (!response_sent && server_pid != response_sender)) {
        exit 1
    }
}
