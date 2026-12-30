class usbdev_setup_trans_ignored_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_setup_trans_ignored_vseq)

  function new(string name = "usbdev_setup_trans_ignored_vseq");
    super.new(name);
  endfunction

  virtual task body();
    uvm_reg_data_t rd_data;

    configure_and_connect();

    // Disable SETUP reception; a SETUP to the endpoint under test must be ignored
    csr_wr(.ptr(ral.rxenable_setup[0]), .value(1'b0));
    send_no_response(1'b1);

    // Ignored means nothing was stored: the RX FIFO must still be empty
    csr_rd(.ptr(ral.usbstat.rx_depth), .value(rd_data));
    `DV_CHECK_EQ(rd_data, 0)
  endtask

endclass
