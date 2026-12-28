class usbdev_out_stall_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_out_stall_vseq)

  function new(string name = "usbdev_out_stall_vseq");
    super.new(name);
  endfunction

  virtual task body();
    configure_and_connect();

    // Stall the OUT endpoint under test; a regular OUT to it must get a STALL handshake
    csr_wr(.ptr(ral.out_stall[0]), .value(1'b1 << ep));
    send_no_pop(1'b0, 0, usb_transaction::PID_STALL);
  endtask

endclass
