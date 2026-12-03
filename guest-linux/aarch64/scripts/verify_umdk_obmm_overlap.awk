{ sub(/\r+$/, "") }

/^\[ub_obmm_pool\] import_all -> ok remote_slots=/ { imported = ($NF == "remote_slots=" (node_count - 1)) }
/^\[ub_obmm_pool\] round verify owner=[0-9]+ -> ok slot=[0-9]+$/ {
    split($4, owner, "=")
    verified[owner[2]] = 1
}
/^\[ub_obmm_pool\] stress start / { stress_start = NR }
/^Msg received: Send message from user [0-9]+ at offset [0-9]+$/ { rx_request = NR }
/^Msg write: hello,this is user [0-9]+$/ { tx_write = NR }
/^Response sent to client successfully$|^Msg received: Send response from server [0-9]+ at offset [0-9]+$/ { tx_response = NR }
/^Response received: Send response from server [0-9]+ at offset [0-9]+$/ { rx_response = NR }
/^\[ub_obmm_pool\] stress done / {
    if ($4 == "iters=" stress_iters && $5 == "remote_slots=" (node_count - 1)) {
        stress_end = NR
    }
}
/^\[ub_obmm_pool\] pass$/ { passed = 1 }

END {
    for (owner_index = 1; owner_index <= node_count; owner_index++) {
        if (!verified[owner_index]) { exit 1 }
    }
    server_overlap = stress_start < rx_request && rx_request <= tx_response && tx_response < stress_end
    client_overlap = stress_start < tx_write && tx_write <= rx_response && rx_response < stress_end
    exit !(node_count >= 2 && imported && passed && stress_start && stress_end && (server_overlap || client_overlap))
}
