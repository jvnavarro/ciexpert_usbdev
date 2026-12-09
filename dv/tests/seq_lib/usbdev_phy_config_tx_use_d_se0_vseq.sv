class usbdev_phy_config_tx_use_d_se0_vseq extends usbdev_smoke_vseq;

  `uvm_object_utils(usbdev_phy_config_tx_use_d_se0_vseq)

  function new(string name = "usbdev_phy_config_tx_use_d_se0_vseq");
    super.new(name);
  endfunction

  virtual task configure_and_connect();
    uvm_hdl_data_t tx_d_se0_val;

    // 1. Disconnect the controller before changing PHY configuration
    csr_wr(.ptr(ral.usbctrl.enable), .value(1'b0));

    // 2. Configure PHY to transmit using D/SE0 outputs instead of DP/DN
    ral.phy_config.use_diff_rcvr.set(1'b0);
    ral.phy_config.pinflip.set(1'b0);
    ral.phy_config.tx_use_d_se0.set(1'b1);
    csr_wr(.ptr(ral.phy_config), .value(ral.phy_config.get()));

    csr_rd_check(.ptr(ral.phy_config.tx_use_d_se0), .compare_value(1'b1));

    // Ensure agent is in normal (non-flipped) pin orientation
    cfg.m_usb20_agent_cfg.pinflip = 1'b0;

    // 3. Enable endpoint and supply available SETUP/OUT buffers
    csr_wr(.ptr(ral.ep_out_enable[0]),  .value(1'b1 << ep));
    csr_wr(.ptr(ral.ep_in_enable[0]),   .value(1'b1 << ep));
    csr_wr(.ptr(ral.rxenable_setup[0]), .value(1'b1 << ep));
    csr_wr(.ptr(ral.rxenable_out),      .value(1'b1 << ep));

    csr_wr(.ptr(ral.avsetupbuffer),     .value(setup_buf));
    csr_wr(.ptr(ral.avoutbuffer),       .value(out_buf));

    // 4. Connect the device
    csr_wr(.ptr(ral.usbctrl.enable), .value(1'b1));

    // 5. Wait for the DUT to drive the D+ pullup
    do begin
      cfg.clk_rst_vif.wait_clks(1);
      void'(uvm_hdl_read("tb.dut.usb_dp_pullup_o", pullup_val));
    end while (pullup_val[0] !== 1'b1);

    // 6. Verify the DUT asserts usb_tx_use_d_se0_o for D/SE0 TX mode
    void'(uvm_hdl_read("tb.dut.usb_tx_use_d_se0_o", tx_d_se0_val));
    `DV_CHECK_EQ(tx_d_se0_val[0], 1'b1, "usb_tx_use_d_se0_o must be 1 when tx_use_d_se0=1")
    `uvm_info(get_type_name(), "D/SE0 TX mode confirmed (usb_tx_use_d_se0_o=1), sending bus reset", UVM_LOW)

    // 7. Host bus reset -> LinkActiveNoSOF
    `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
      kind == usb_transaction::USB_ITEM_BUS_RESET;
    })

    csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkActiveNoSOF));
  endtask

endclass : usbdev_phy_config_tx_use_d_se0_vseq
