class usbdev_in_rand_trans_vseq
    extends usbdev_random_length_out_transaction_vseq;

  `uvm_object_utils(usbdev_in_rand_trans_vseq)

  function new(string name = "usbdev_in_rand_trans_vseq");
    super.new(name);
  endfunction

  virtual task body();

    int requested_length;
    usb_bytes_t expected_data;

    // Select the payload length.
    if (!$value$plusargs("num_of_bytes=%d", requested_length)) begin
      requested_length = $urandom_range(64, 0);
    end

    `DV_CHECK_FATAL(requested_length inside {[0:64]},
                    "Invalid USB payload length")

    randomize_length = 1'b0;
    num_of_bytes = requested_length;

    `uvm_info(get_type_name(),
              $sformatf("Starting OUT/IN transaction with %0d bytes",
                        num_of_bytes),
              UVM_LOW)

    // Reuse the existing OUT transaction verification.
    super.body();

    // Preserve the expected payload before reusing req.
        expected_data = new[req.data.size()];
    foreach (req.data[i]) begin
      expected_data[i] = unsigned'(req.data[i]);
    end

    `DV_CHECK_EQ(expected_data.size(), num_of_bytes,
                 "Unexpected OUT payload length")

    // Provide the expected IN payload to the scoreboard.
    uvm_config_db#(usb_bytes_t)::set(
        null,
        "uvm_test_top.env.scoreboard",
        "dados_in_esperados",
        expected_data
    );

    uvm_config_db#(bit)::set(
        null,
        "uvm_test_top.env.scoreboard",
        "verificar_etapa10",
        1'b1
    );

    // Enable protocol checks for DUT DATA packets.
    cfg.m_usb20_agent_cfg.check_dut_crc16 = 1'b1;
    cfg.m_usb20_agent_cfg.check_dut_bitstuff = 1'b1;

    configure_in_trans();
    send_in_packet();
    check_pkt_sent();

    cfg.m_usb20_agent_cfg.check_dut_crc16 = 1'b0;
    cfg.m_usb20_agent_cfg.check_dut_bitstuff = 1'b0;

    `uvm_info(get_type_name(),
              "IN transaction verification completed",
              UVM_LOW)

  endtask

  // Configure IN transmission using the received OUT buffer.
  virtual task configure_in_trans();

    uvm_reg_data_t reg_value;
    uvm_reg_data_t in_mask;

    in_mask = 32'h1 << ep_default;

    csr_rd(.ptr(ral.ep_in_enable[0]), .value(reg_value));

    csr_wr(.ptr(ral.ep_in_enable[0]),
           .value(reg_value | in_mask));

    csr_wr(.ptr(ral.configin[ep_default]),
           .value(32'h80000000 |
                  (uvm_reg_data_t'(num_of_bytes) << 8) |
                  uvm_reg_data_t'(out_buffer_id)));

    `uvm_info(get_type_name(),
              $sformatf("Configured IN endpoint %0d, buffer %0d, length %0d",
                        ep_default, out_buffer_id, num_of_bytes),
              UVM_LOW)

  endtask

  // Send an IN token and acknowledge the DUT DATA0 response.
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

    `DV_CHECK_EQ(usb_rsp.data.size(), num_of_bytes,
                 "Unexpected IN payload length")

    `uvm_info(get_type_name(),
              $sformatf("DUT DATA0 received with %0d payload bytes",
                        usb_rsp.data.size()),
              UVM_LOW)

    // Send ACK without additional CSR accesses.
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_NORMAL;
      pid == usb_transaction::PID_ACK;
      dir_in == 1'b1;
    })

    `uvm_info(get_type_name(),
              "Host ACK sent after DUT DATA0",
              UVM_LOW)

  endtask

  // Verify successful completion of the IN transaction.
  virtual task check_pkt_sent();

    uvm_reg_data_t pkt_sent;

    pkt_sent = 0;

    for (int i = 0; i < 10; i++) begin
      csr_rd(.ptr(ral.intr_state.pkt_sent),
             .value(pkt_sent));

      if (pkt_sent == 1'b1) break;
    end

    `DV_CHECK_EQ(pkt_sent, 1'b1,
                 "USBDEV IN transaction not completed")

    csr_rd_check(.ptr(ral.in_sent[0].sent[ep_default]),
                 .compare_value(1'b1));

    `uvm_info(get_type_name(),
              $sformatf("IN transmission completion checked on endpoint %0d",
                        ep_default),
              UVM_LOW)

  endtask

endclass : usbdev_in_rand_trans_vseq
