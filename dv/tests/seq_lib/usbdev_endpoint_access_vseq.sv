class usbdev_endpoint_access_vseq
    extends usbdev_in_rand_trans_vseq;

  `uvm_object_utils(usbdev_endpoint_access_vseq)

  localparam int NUM_ENDPOINTS = 12;

  usb_bytes_t expected_payload;

  function new(string name = "usbdev_endpoint_access_vseq");
    super.new(name);
  endfunction

  virtual task body();

    // Initialize the USB link only once.
    initialize_out_transaction();

    // Enable the packet sent interrupt.
    csr_wr(.ptr(ral.intr_enable.pkt_sent),
           .value(1'b1));

    // Enable protocol checks for DUT DATA packets.
    cfg.m_usb20_agent_cfg.check_dut_crc16 = 1'b1;
    cfg.m_usb20_agent_cfg.check_dut_bitstuff = 1'b1;

    for (int ep = 0; ep < NUM_ENDPOINTS; ep++) begin

      ep_default = ep;

      randomize_length = 1'b0;
      num_of_bytes = $urandom_range(64, 0);

      `uvm_info(get_type_name(),
                $sformatf("Starting endpoint %0d access with %0d bytes",
                          ep_default, num_of_bytes),
                UVM_LOW)

      // Verify the initial completion status.
      csr_rd_check(.ptr(ral.in_sent[0].sent[ep_default]),
                   .compare_value(1'b0));

      csr_rd_check(.ptr(ral.intr_state.pkt_sent),
                   .compare_value(1'b0));

      // Perform and verify the OUT transaction.
      configure_out_trans();
      send_out_packet();
      check_pkt_received();

      // Preserve the OUT payload for IN verification.
      expected_payload = new[req.data.size()];

      foreach (req.data[i]) begin
        expected_payload[i] = unsigned'(req.data[i]);
      end

      `DV_CHECK_EQ(expected_payload.size(), num_of_bytes,
                   "Unexpected OUT payload length")

      // Perform and verify the IN transaction.
      configure_in_trans();
      send_in_packet();
      check_pkt_sent();

      // Clear the completion status for this endpoint.
      csr_wr(.ptr(ral.in_sent[0]),
             .value(uvm_reg_data_t'(1) << ep_default));

      csr_rd_check(.ptr(ral.in_sent[0].sent[ep_default]),
                   .compare_value(1'b0));

      // Clear the packet sent interrupt before the next endpoint.
      csr_wr(.ptr(ral.intr_state),
             .value(uvm_reg_data_t'(1) <<
                    ral.intr_state.pkt_sent.get_lsb_pos()));

      csr_rd_check(.ptr(ral.intr_state.pkt_sent),
                   .compare_value(1'b0));

      `uvm_info(get_type_name(),
                $sformatf("Endpoint %0d OUT and IN access verified",
                          ep_default),
                UVM_LOW)

    end

    cfg.m_usb20_agent_cfg.check_dut_crc16 = 1'b0;
    cfg.m_usb20_agent_cfg.check_dut_bitstuff = 1'b0;

    `uvm_info(get_type_name(),
              "All 12 endpoints verified in OUT and IN directions",
              UVM_LOW)

  endtask

  // Verify each IN response independently.
  virtual task send_in_packet();

    uvm_sequence_item rsp_base;
    usb_transaction usb_rsp;

    req = usb_transaction::type_id::create("req");

    start_item(req, -1, p_sequencer.usb20_sequencer_h);

    `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_IN;
      addr == 7'h12;
      endp == ep_default;
      dir_in == 1'b1;
    )

    req.want_rsp = 1'b1;

    finish_item(req);

    get_response(rsp_base);

    `DV_CHECK_FATAL($cast(usb_rsp, rsp_base),
                    "Failed to cast USB response")

    `DV_CHECK_FATAL(!usb_rsp.no_response,
                    "DUT did not respond to IN token")

    `DV_CHECK_FATAL(usb_rsp.pid == usb_transaction::PID_DATA0,
                    "Expected DATA0 response")

    `DV_CHECK_FATAL(
        usb_rsp.data.size() == expected_payload.size(),
        "Unexpected IN payload length")

    // Compare every byte against the original OUT payload.
    foreach (expected_payload[i]) begin

      `DV_CHECK_EQ(unsigned'(usb_rsp.data[i]),
                   expected_payload[i],
                   $sformatf("Endpoint %0d: IN payload mismatch at byte %0d",
                             ep_default, i))

    end

    `uvm_info(get_type_name(),
              $sformatf("Endpoint %0d: IN payload checked (%0d bytes)",
                        ep_default, usb_rsp.data.size()),
              UVM_LOW)

    // Acknowledge the DUT DATA0 response.
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_ACK;
      dir_in == 1'b1;
    })

    `uvm_info(get_type_name(),
              "Host ACK sent after DUT DATA0",
              UVM_LOW)

  endtask

endclass : usbdev_endpoint_access_vseq
