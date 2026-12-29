class usbdev_nak_trans_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_nak_trans_vseq)

  function new(string name = "usbdev_nak_trans_vseq");
    super.new(name);
  endfunction

  virtual task body();
    uvm_reg_data_t rd_data;

    configure_and_connect();

    // With set_nak_out, hardware clears rxenable_out after each accepted OUT
    csr_wr(.ptr(ral.set_nak_out[0]), .value(1'b1 << ep));

    // First OUT is accepted, then rxenable_out must be cleared by hardware
    send_no_pop(1'b0, 0);
    csr_rd(.ptr(ral.rxenable_out), .value(rd_data));
    `DV_CHECK_EQ(rd_data, 0)

    // Give a new buffer, so the NAK below can only come from the cleared rxenable_out
    csr_wr(.ptr(ral.avoutbuffer), .value(in_buf));
    send_no_pop(1'b0, 1, usb_transaction::PID_NAK);
  endtask

endclass
