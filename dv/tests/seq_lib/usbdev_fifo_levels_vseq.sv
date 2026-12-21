/*Verify the DUT response to SETUP/OUT data packets under the various possible states of
 the Available OUT/SETUP Buffer FIFOs and Rx FIFO.

- Choose levels for each of the FIFOs at random and populate the FIFOs accordingly, i.e.
 in the case of Av OUT/SETUP buffer FIFOs supply the appropriate number of buffers for use,
 and for the Rx FIFO send that number of SETUP DATA packets without removing them from the FIFO.

- Use ascending endpoint numbers for each transmitted packet so that there is no issue
of a data toggle mismatch leading to packet drops.

- Choose at random whether to send a SETUP DATA packet, a regular OUT DATA packet
or an Isochronous OUT DATA packet.

- Predict the response of the device, which may be either ACK, NAK or no response.

- Send the packet and verify that the DUT produces the expected response.*/

class usbdev_fifo_levels_vseq extends usbdev_fifo_rst_vseq;  // reuses check_levels and the depth constants
  `uvm_object_utils(usbdev_fifo_levels_vseq)

  function new(string name = "usbdev_fifo_levels_vseq");
    super.new(name);
  endfunction

  virtual task body();
    // Boundary levels only: empty, almost empty, full (RX: empty, one before full, full)
    int levels_out[3]   = '{0, 1, 8};
    int levels_setup[3] = '{0, 1, 4};
    int levels_rx[3]    = '{0, 7, 8};

    int       lvl_out, lvl_setup, lvl_rx;           // levels chosen for this run
    int       exp_out, exp_setup, exp_rx;           // levels expected after the packet
    int       pkt_type;                             // 0 = SETUP, 1 = OUT, 2 = isochronous OUT
    bit       no_resp;                              // 1 = the DUT must not answer
    bit [4:0] avbuf;                                // buffer number; never used, any value works
    usb_transaction::usb_pid_e exp_pid;

    lvl_out   = levels_out[$urandom_range(0, 2)];
    lvl_setup = levels_setup[$urandom_range(0, 2)];
    lvl_rx    = levels_rx[$urandom_range(0, 2)];
    pkt_type  = $urandom_range(0, 2);

    `uvm_info(get_type_name(), $sformatf("levels out %0d setup %0d rx %0d, packet type %0d", lvl_out, lvl_setup, lvl_rx, pkt_type), UVM_LOW)

    configure_and_connect();  // provides 1 AV SETUP and 1 AV OUT buffer, and connects

    // 1. Fill the RX FIFO first: each SETUP consumes one AV SETUP buffer
    for (int i = 0; i < lvl_rx; i++) begin
      avbuf = $urandom_range(0, 31);
      if (i > 0) csr_wr(.ptr(ral.avsetupbuffer), .value(avbuf));  // the 1st buffer is already there
      send_no_pop(1'b1, 0);
    end

    // 2. Empty the AV FIFOs (the reset needs the device disconnected), then reconnect
    csr_wr(.ptr(ral.usbctrl.enable), .value(0));
    csr_wr(.ptr(ral.fifo_ctrl.avout_rst),   .value(1));
    csr_wr(.ptr(ral.fifo_ctrl.avsetup_rst), .value(1));
    csr_wr(.ptr(ral.usbctrl.enable), .value(1));
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_BUS_RESET;
    })
    csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkActiveNoSOF));

    // 3. Fill the AV FIFOs up to the chosen levels
    for (int i = 0; i < lvl_out; i++) begin
      avbuf = $urandom_range(0, 31);
      csr_wr(.ptr(ral.avoutbuffer), .value(avbuf));
    end
    for (int i = 0; i < lvl_setup; i++) begin
      avbuf = $urandom_range(0, 31);
      csr_wr(.ptr(ral.avsetupbuffer), .value(avbuf));
    end
    check_levels(lvl_out, lvl_setup, lvl_rx);

    // 4. Predict the response and the levels after the packet
    exp_out = lvl_out;  exp_setup = lvl_setup;  exp_rx = lvl_rx;
    no_resp = 1'b0;
    exp_pid = usb_transaction::PID_ACK;
    if (pkt_type == 0) begin
      // A SETUP is never NAKed: if it cannot be taken, it is dropped
      if (lvl_setup == 0 || lvl_rx == RX_FIFO_DEPTH) no_resp = 1'b1;
      else begin exp_setup--; exp_rx++; end
    end else begin
      // The last RX entry is reserved for SETUP, so an OUT is refused at 7
      if (lvl_out == 0 || lvl_rx >= RX_FIFO_DEPTH - 1) exp_pid = usb_transaction::PID_NAK;
      else begin exp_out--; exp_rx++; end
      // An isochronous packet never gets a handshake
      if (pkt_type == 2) no_resp = 1'b1;
    end

    // 5. Send the packet and check the response
    if (pkt_type == 2) begin
      // Control (SETUP) config has precedence over isochronous: remove SETUP from the endpoint
      csr_wr(.ptr(ral.rxenable_setup[0]), .value(0));
      csr_wr(.ptr(ral.out_iso[0]),        .value(1'b1 << ep));
    end
    // The bus reset after the reconnect cleared the data toggles, so every packet is DATA0
    if (no_resp) send_no_response(pkt_type == 0);
    else         send_no_pop(pkt_type == 0, 0, exp_pid);

    // 6. The levels must have changed as predicted
    check_levels(exp_out, exp_setup, exp_rx);
  endtask

  // Sends token + DATA and checks that the DUT does not answer
  virtual task send_no_response(bit is_setup);
    usb_transaction            usb_rsp;
    uvm_sequence_item          rsp_base;
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid  == (is_setup ? usb_transaction::PID_SETUP : usb_transaction::PID_OUT);
      addr == 7'h00;
      endp == ep;
    })

    req = usb_transaction::type_id::create("req");
    start_item(req, -1, p_sequencer.usb20_sequencer_h);
    if (!req.randomize() with {
          kind == usb_transaction::USB_ITEM_NORMAL;
          pid  == usb_transaction::PID_DATA0;
          is_setup -> data.size() == 8;
        })
      `uvm_fatal(get_type_name(), "randomization failed")
    req.want_rsp = 1'b1;
    finish_item(req);

    get_response(rsp_base);
    if (!$cast(usb_rsp, rsp_base))
      `uvm_fatal(get_type_name(), "response is not a usb_transaction")
    `DV_CHECK_EQ(usb_rsp.no_response, 1, "the DUT answered a packet that must get no response")
  endtask
endclass
