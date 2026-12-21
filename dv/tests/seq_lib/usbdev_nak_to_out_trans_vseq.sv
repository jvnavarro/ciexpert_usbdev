class usbdev_nak_to_out_trans_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_nak_to_out_trans_vseq)

  function new(string name = "usbdev_nak_to_out_trans_vseq");
    super.new(name);
  endfunction

  virtual task body();
    // 1. rx_full body: the AV OUT FIFO is empty and the RX FIFO is full
    super.body();

    // 2. One more OUT packet (endpoint still enabled): the DUT cannot take it, expect NAK.
    // After the SETUP the endpoint expects DATA1 (odd index); a wrong toggle would get an ACK instead
    send_no_pop(1'b0, RX_FIFO_DEPTH + 1, usb_transaction::PID_NAK);
  endtask

endclass
