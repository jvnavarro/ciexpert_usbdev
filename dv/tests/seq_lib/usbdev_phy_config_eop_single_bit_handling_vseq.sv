class usbdev_phy_config_eop_single_bit_handling_vseq extends usbdev_smoke_vseq;

  `uvm_object_utils(usbdev_phy_config_eop_single_bit_handling_vseq)

  function new(string name = "usbdev_phy_config_eop_single_bit_handling_vseq");
    super.new(name);
  endfunction

  // Restore standard 2-bit SE0 EOP after body(), 
  // in case multiple vseqs are chained
  virtual task post_start();
    if (cfg != null && cfg.m_usb20_agent_cfg != null) begin
      cfg.m_usb20_agent_cfg.single_bit_se0 = 1'b0;
    end
    super.post_start();
  endtask

  virtual task body();
    uvm_sequence_item        rsp_base;
    usb_transaction          usb_rsp;
    uvm_reg_data_t           rxfifo_val;
    bit               [31:0] word;

    // 1. Configure endpoint, supply avoutbuffer, 
    // connect device, and send Bus Reset
    configure_and_connect();

    // Phase 1 (Positive): eop_single_bit = 1 -> 1-bit SE0 EOP must be accepted
    // Enable single-bit SE0 EOP detection in the DUT PHY
    csr_wr(.ptr(ral.phy_config.eop_single_bit), .value(1'b1));
    csr_rd_check(.ptr(ral.phy_config.eop_single_bit), .compare_value(1'b1));

    // Tell usb20_driver to drive a single SE0 bit time (followed by J) as EOP
    cfg.m_usb20_agent_cfg.single_bit_se0 = 1'b1;

    // Send OUT token to our randomized endpoint (device address is 0 after Bus Reset)
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h,
                    {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == 7'h00;
            endp == ep; 
        })

    // Send randomized DATA0 packet with 1-bit
    // SE0 EOP and request the DUT handshake
    req = usb_transaction::type_id::create("req");
    start_item(req, -1, p_sequencer.usb20_sequencer_h);
    `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
                                   kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_DATA0;)
    req.want_rsp = 1'b1;
    finish_item(req);

    // Check that the DUT recognized the 1-bit EOP and replied with ACK
    get_response(rsp_base);
    `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "Failed to cast USB response")
    `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "DUT ignored OUT DATA0 packet with single-bit SE0 EOP")
    `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                 "Expected ACK for OUT DATA0 packet with single-bit SE0 EOP")

    // Verify packet was accepted into RX FIFO and payload in SRAM matches
    csr_spinwait(.ptr(ral.intr_state.pkt_received), .exp_data(1'b1));
    csr_rd(.ptr(ral.rxfifo), .value(rxfifo_val));
    `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), out_buf, "rxfifo.buffer")
    `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), ep, "rxfifo.ep")
    `DV_CHECK_EQ(get_field_val(ral.rxfifo.setup, rxfifo_val), 1'b0, "rxfifo.setup")
    `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(), "rxfifo.size")

    for (int i = 0; i < (req.data.size() + 3) / 4; i++) begin
      mem_rd(.ptr(ral.buffer), .offset(out_buf * 16 + i), .data(word));
      for (int b = 0; b < 4; b++) begin
        if (i * 4 + b < req.data.size()) begin
          `DV_CHECK_EQ(word[b*8+:8], req.data[i*4+b], $sformatf("SRAM mismatch at byte %0d",
                                                                i * 4 + b))
        end
      end
    end

    // Verify no link/RX error interrupts were raised
    csr_rd_check(.ptr(ral.intr_state.link_out_err), .compare_value(1'b0));
    csr_rd_check(.ptr(ral.intr_state.link_in_err), .compare_value(1'b0));
    csr_rd_check(.ptr(ral.intr_state.rx_crc_err), .compare_value(1'b0));
    csr_rd_check(.ptr(ral.intr_state.rx_pid_err), .compare_value(1'b0));
    csr_rd_check(.ptr(ral.intr_state.rx_bitstuff_err), .compare_value(1'b0));

    // Phase 2 (Negative): eop_single_bit = 0 -> 1-bit SE0 EOP must be rejected
    // Re-supply an available OUT buffer so rejection is purely due to EOP handling
    csr_wr(.ptr(ral.avoutbuffer), .value(out_buf));

    // Disable single-bit SE0 EOP detection (now 2 consecutives SE0 bits are required)
    csr_wr(.ptr(ral.phy_config.eop_single_bit), .value(1'b0));
    csr_rd_check(.ptr(ral.phy_config.eop_single_bit), .compare_value(1'b0));

    // Send the OUT token with a normal 2-bit SE0 EOP so
    // the DUT cleanly enters the OUT data reception state
    cfg.m_usb20_agent_cfg.single_bit_se0 = 1'b0;
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h,
                    {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == 7'h00;
            endp == ep;
        })

    // Now send the DATA1 packet with a 1-bit SE0 EOP
    cfg.m_usb20_agent_cfg.single_bit_se0 = 1'b1;
    req = usb_transaction::type_id::create("req");
    start_item(req, -1, p_sequencer.usb20_sequencer_h);
    `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
                                   kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_DATA1;)
    req.want_rsp = 1'b1;
    finish_item(req);

    // With eop_single_bit = 0, usb_fs_rx does not recognize the 1-bit SE0 as EOP;
    // the line stays Idle (J) until a bitstuff error terminates and drops the packet
    get_response(rsp_base);
    `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "Failed to cast USB response")
    `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                 "DUT should NOT respond (no ACK) to 1-bit SE0 EOP when eop_single_bit = 0")

    // Verify nothing was pushed into RX FIFO and rx_bitstuff_err was flagged
    csr_rd_check(.ptr(ral.usbstat.rx_empty), .compare_value(1'b1));
    csr_rd_check(.ptr(ral.intr_state.pkt_received), .compare_value(1'b0));
    csr_rd_check(.ptr(ral.intr_state.rx_bitstuff_err), .compare_value(1'b1));

    cfg.m_usb20_agent_cfg.single_bit_se0 = 1'b0;
  endtask
endclass : usbdev_phy_config_eop_single_bit_handling_vseq


// 51 998437574
