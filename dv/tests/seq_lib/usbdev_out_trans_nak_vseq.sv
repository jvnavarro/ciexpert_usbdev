class usbdev_out_trans_nak_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_out_trans_nak_vseq)

  function new(string name = "usbdev_out_trans_nak_vseq");
    super.new(name);
  endfunction

  virtual task body();
    configure_and_connect();

    // Disable OUT reception on every endpoint; an OUT to the endpoint under test must be NAKed
    csr_wr(.ptr(ral.rxenable_out), .value(1'b0));
    send_no_pop(1'b0, 0, usb_transaction::PID_NAK);
  endtask

endclass
