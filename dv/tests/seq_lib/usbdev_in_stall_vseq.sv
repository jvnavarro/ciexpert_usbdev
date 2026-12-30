class usbdev_in_stall_vseq extends usbdev_smoke_vseq;
  `uvm_object_utils(usbdev_in_stall_vseq)

  function new(string name = "usbdev_in_stall_vseq");
    super.new(name);
  endfunction

  virtual task body();
    usb_transaction usb_rsp;

    configure_and_connect();

    // Arm the IN endpoint: it has data ready, so without the stall it would answer DATA
    arm_in_endpoint(8);

    // Stall the IN endpoint under test; an IN token to it must get a STALL handshake
    csr_wr(.ptr(ral.in_stall[0]), .value(1'b1 << ep));
    send_in_token(usb_rsp);
    `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_STALL, "expected PID_STALL")
  endtask
endclass
